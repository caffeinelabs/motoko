//! Heuristics for GC scheduling.
//!
//! The heap growth since the last GC run determines when to start the next one:
//! * Close to the memory limit: Start when most of the room below the limit has been consumed, and
//!   when only the reserve of the GC is left, before the last partition is full. Also adapt the pace
//!   of the GC run, such that it finishes before the room is used up.
//! * Critical: The heap exceeds 80% of the memory that the IC offers, regardless of the limit:
//!   - Schedule a GC start with a frequency of 1% of the heap growth.
//! * Medium: The heap exceeds 50% of the known memory capacity:
//!   - Schedule a GC start with a frequency of 35% of the heap growth.
//! * Low: The heap is below 50% of the known memory capacity.
//!   - Schedule a GC start with a frequency of 65% of the heap growth.
//!
//! The canister asks the IC for its memory limit when a GC run starts. The IC may offer less memory
//! than the limit allows. Therefore, the memory capacity below the limit is determined by probing.

use crate::constants::KB;
use crate::gc::incremental::{
    GcReserve, get_incremental_gc_state, get_partitioned_heap, partitioned_heap::PARTITION_SIZE,
};
use crate::memory::ic::enhanced_memory::{
    allocated_memory, assumed_memory_limit, known_memory_limit, minimum_memory_capacity,
    probe_wasm_memory,
};
use crate::memory::ic::partitioned_memory::{get_heap_size, get_total_allocations};
use crate::types::Bytes;
use core::cmp::min;

const CRITICAL_GROWTH_THRESHOLD: f64 = 0.01;
const MEDIUM_GROWTH_THRESHOLD: f64 = 0.35;
const LOW_GROWTH_THRESHOLD: f64 = 0.65;

/// Start a GC run if the heap growth exceeds this multiple of the room below the memory limit.
const LIMIT_GROWTH_FACTOR: usize = 4;

/// Heap growth, relative to the heap size, that starts a new GC run regardless of the memory limit.
unsafe fn growth_threshold(heap_size: Bytes<usize>) -> f64 {
    let capacity = minimum_memory_capacity().as_usize();
    if heap_size.as_usize() > capacity / 10 * 8 {
        // Growing beyond the limit traps instead of failing. Only probe the memory below the limit.
        let can_probe = known_memory_limit().is_some_and(|limit| capacity < limit);
        if can_probe && !probe_wasm_memory(Bytes(capacity + 1)) {
            CRITICAL_GROWTH_THRESHOLD
        } else {
            MEDIUM_GROWTH_THRESHOLD
        }
    } else if heap_size.as_usize() > capacity / 2 {
        MEDIUM_GROWTH_THRESHOLD
    } else {
        LOW_GROWTH_THRESHOLD
    }
}

/// Memory that updates can still allocate below the limit, except for free space in partitions.
unsafe fn remaining_room() -> Option<usize> {
    let heap = get_partitioned_heap();
    let demand = heap.used_size() + heap.gc_reserve(GcReserve::Full);
    assumed_memory_limit().map(|limit| limit.saturating_sub(demand))
}

/// Whether the heap growth has consumed most of the room for allocations below the memory limit.
unsafe fn is_close_to_limit(growth: usize) -> bool {
    let heap = get_partitioned_heap();
    let (Some(limit), Some(remaining_room)) = (assumed_memory_limit(), remaining_room()) else {
        return false;
    };
    let room = limit.saturating_sub(heap.used_size() + heap.target_reserve());
    if room >= PARTITION_SIZE {
        growth / LIMIT_GROWTH_FACTOR > room
    } else {
        // The live data may need the target reserve. Do not run the GC all the time in this case.
        growth > remaining_room / 2
    }
}

/// Determine whether a new GC run should be started based on the heap growth since
/// the last GC completion.
pub unsafe fn should_start_gc() -> bool {
    let heap_size = get_heap_size();
    if heap_size.as_usize() < PARTITION_SIZE {
        return false;
    }
    let current_allocations = get_total_allocations();
    let state = get_incremental_gc_state();
    debug_assert!(current_allocations >= state.statistics.last_allocations);
    let absolute_growth = (current_allocations - state.statistics.last_allocations).0 as usize;
    let relative_growth = absolute_growth as f64 / heap_size.as_usize() as f64;
    if relative_growth > growth_threshold(heap_size) {
        return true;
    }
    let is_full = remaining_room().is_some_and(|room| room < PARTITION_SIZE);
    if is_full && absolute_growth > get_partitioned_heap().allocation_space() {
        // Start before the program fills the last partition, as failing messages do not advance the GC.
        return true;
    }
    // On a full heap, failing allocations do not count as growth. The program may have dropped its
    // data, so also start a GC run after enough messages.
    let message_growth = if is_full {
        MESSAGES_SINCE_GC * MINIMUM_MESSAGE_GROWTH
    } else {
        0
    };
    let minimum_growth = absolute_growth + message_growth;
    minimum_growth as f64 / heap_size.as_usize() as f64 > CRITICAL_GROWTH_THRESHOLD
        && is_close_to_limit(minimum_growth)
}

/// On a full heap, count each message as at least this heap growth.
const MINIMUM_MESSAGE_GROWTH: usize = 32 * KB;

/// Temporary state, not part of the persistent metadata.
static mut MESSAGES_SINCE_GC: usize = 0;

/// Total allocations at the end of the last message. Zero after an upgrade.
static mut RECORDED_ALLOCATIONS: usize = 0;

/// Whether a previous message has postponed the GC start, see `postpone_start`.
static mut IS_POSTPONED: bool = false;

pub unsafe fn record_message(gc_running: bool) {
    IS_POSTPONED &= !gc_running;
    MESSAGES_SINCE_GC = if gc_running { 0 } else { MESSAGES_SINCE_GC + 1 };
    RECORDED_ALLOCATIONS = get_total_allocations().0 as usize;
}

/// Additional time for a GC increment, in proportion to the size of the allocations in this message.
/// A GC run takes about one step per four bytes of the heap. Therefore, it finishes before new
/// allocations have consumed about a quarter of the free memory below the limit, unless a message
/// reaches `MAXIMUM_STEPS`, which limits the additional work per message.
pub unsafe fn allocation_steps() -> usize {
    const MAXIMUM_STEPS: usize = 100_000_000;
    let (Some(remaining_room), true) = (remaining_room(), RECORDED_ALLOCATIONS > 0) else {
        return 0;
    };
    let allocated = get_total_allocations().0 as usize - RECORDED_ALLOCATIONS;
    let heap = get_partitioned_heap();
    let free = remaining_room + heap.allocation_space();
    let steps = allocated as f64 * heap.used_size() as f64 / free as f64;
    min(steps as usize, MAXIMUM_STEPS)
}

/// The memory limit is unknown on a new canister and after upgrading from an older RTS version. The
/// GC may not start before reaching a low limit, so do not wait for it. Also notice a lowered limit
/// while the heap grows. Small heaps need no GC.
pub unsafe fn needs_memory_limit() -> bool {
    let has_grown = get_partitioned_heap().used_size() > REQUESTED_SIZE;
    get_heap_size().as_usize() >= PARTITION_SIZE && (known_memory_limit().is_none() || has_grown)
}

/// Used memory at the last request for the memory limit. Zero after an upgrade.
static mut REQUESTED_SIZE: usize = 0;

pub unsafe fn record_memory_limit_request() {
    REQUESTED_SIZE = get_partitioned_heap().used_size();
}

/// The actual limit may be lower than the last known one, or unknown. Then, growing the memory to
/// start the GC can trap, which also reverts a request for the limit in the same message. Therefore,
/// start the GC one message later. Until the answer arrives, messages that start the GC can trap.
pub unsafe fn postpone_start() -> bool {
    let heap = get_partitioned_heap();
    let postpone = !IS_POSTPONED && !heap.can_start_collection_within(allocated_memory());
    IS_POSTPONED |= postpone;
    postpone
}
