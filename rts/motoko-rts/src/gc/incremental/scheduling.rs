//! Heuristics for GC scheduling.
//!
//! The heap growth since the last GC run determines when to start the next one:
//! * Close to the memory limit: Start when most of the room below the limit has been consumed.
//! * Critical: The heap exceeds 80% of the memory that the IC offers, regardless of the limit:
//!   - Schedule a GC start with a frequency of 1% of the heap growth.
//! * Medium: The heap exceeds 50% of the known memory capacity:
//!   - Schedule a GC start with a frequency of 35% of the heap growth.
//! * Low: The heap is below 50% of the known memory capacity.
//!   - Schedule a GC start with a frequency of 65% of the heap growth.
//!
//! The canister asks the IC for its memory limit when a GC run starts. The IC may offer less memory
//! than the limit allows. Therefore, the memory capacity below the limit is determined by probing.

use crate::gc::incremental::{
    GcReserve, get_incremental_gc_state, get_partitioned_heap, partitioned_heap::PARTITION_SIZE,
};
use crate::memory::ic::enhanced_memory::{
    assumed_memory_limit, known_memory_limit, minimum_memory_capacity, probe_wasm_memory,
};
use crate::memory::ic::partitioned_memory::{get_heap_size, get_total_allocations};
use crate::types::Bytes;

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
    assumed_memory_limit()
        .is_some_and(|limit| growth / LIMIT_GROWTH_FACTOR > limit.saturating_sub(demand))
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
    relative_growth > growth_threshold(heap_size)
        || relative_growth > CRITICAL_GROWTH_THRESHOLD && is_close_to_limit(absolute_growth)
}

/// The memory limit is unknown on a new canister and after upgrading from an older RTS version. The
/// GC may not start before reaching a low limit, so do not wait for it. Small heaps need no GC.
pub unsafe fn needs_memory_limit() -> bool {
    known_memory_limit().is_none() && get_heap_size().as_usize() >= PARTITION_SIZE
}
