//! Heuristics for GC scheduling.
//!
//! The heap growth since the last GC run determines when to start the next one:
//! * Close to the memory limit: Start when most of the room below the limit has been consumed.
//!   Also adapt the pace of the GC run, such that it finishes before the room is used up.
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
    assumed_memory_limit, known_memory_limit, minimum_memory_capacity, probe_wasm_memory,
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

/// Whether the heap growth has consumed most of the room for allocations below the memory limit.
unsafe fn is_close_to_limit(growth: usize) -> bool {
    let heap = get_partitioned_heap();
    let demand = heap.used_size() + heap.gc_reserve(GcReserve::Full);
    assumed_memory_limit().is_some_and(|limit| {
        let room = limit.saturating_sub(demand);
        room < PARTITION_SIZE || growth / LIMIT_GROWTH_FACTOR > room
    })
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
    // On a full heap, failing allocations do not count as growth. The program may have dropped its
    // data, so also start a GC run after enough messages.
    let minimum_growth = absolute_growth + MESSAGES_SINCE_GC * MINIMUM_MESSAGE_GROWTH;
    minimum_growth as f64 / heap_size.as_usize() as f64 > CRITICAL_GROWTH_THRESHOLD
        && is_close_to_limit(minimum_growth)
}

/// Close to the limit, count each message as at least this heap growth.
const MINIMUM_MESSAGE_GROWTH: usize = 8 * KB;

/// Temporary state, not part of the persistent metadata.
static mut MESSAGES_SINCE_GC: usize = 0;

/// Total allocations at the end of the last message. Zero after an upgrade.
static mut RECORDED_ALLOCATIONS: usize = 0;

pub unsafe fn record_message(gc_running: bool) {
    MESSAGES_SINCE_GC = if gc_running { 0 } else { MESSAGES_SINCE_GC + 1 };
    RECORDED_ALLOCATIONS = get_total_allocations().0 as usize;
}

/// Additional time for a GC increment, in proportion to the size of the allocations in this message.
/// A GC run takes about one step per four bytes of the heap. Therefore, it finishes before new
/// allocations have consumed about a quarter of the free memory below the limit, unless a message
/// reaches `MAXIMUM_STEPS`, which keeps the increment far below the instruction limit.
pub unsafe fn allocation_steps() -> usize {
    const MAXIMUM_STEPS: usize = 100_000_000;
    let (Some(limit), true) = (assumed_memory_limit(), RECORDED_ALLOCATIONS > 0) else {
        return 0;
    };
    let allocated = get_total_allocations().0 as usize - RECORDED_ALLOCATIONS;
    let used = get_partitioned_heap().used_size();
    let steps = allocated as f64 * used as f64 / limit.saturating_sub(used) as f64;
    min(steps as usize, MAXIMUM_STEPS)
}

/// The memory limit is unknown on a new canister and after upgrading from an older RTS version. The
/// GC may not start before reaching a low limit, so do not wait for it. Small heaps need no GC.
pub unsafe fn needs_memory_limit() -> bool {
    known_memory_limit().is_none() && get_heap_size().as_usize() >= PARTITION_SIZE
}
