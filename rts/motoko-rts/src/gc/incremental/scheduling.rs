//! Heuristics for GC scheduling.
//! Tuned for 64-bit main memory with unknown IC memory capacity.
//!
//! The memory demand is the heap size plus the GC reserve. It decides on the scheduling mode:
//! * Critical: The heap size exceeds 80% of the maximum memory that the IC offers:
//!   - Schedule a GC start with a frequency of 1% of the heap growth.
//! * High: The demand exceeds 80% of the known memory capacity:
//!   - Schedule a GC start with a frequency of 20% of the heap growth.
//! * Medium: The demand exceeds 50% of the known memory capacity:
//!   - Schedule a GC start with a frequency of 35% of the heap growth.
//! * Low: The demand is below 50% of the known memory capacity.
//!   - Schedule a GC start with a frequency of 65% of the heap growth.
//!
//! The IC does not provide runtime information about the memory limit of a canister. Probing
//! the limit is not possible either, because growing beyond `wasm_memory_limit` traps. Therefore,
//! the known capacity is the memory that the canister has already allocated, with a minimum to
//! avoid frequent GC runs on small heaps. A canister with a low limit can thus reclaim its garbage
//! before it reaches the limit.

use core::cmp::max;

use crate::constants::GB;
use crate::gc::incremental::{
    GcReserve, get_incremental_gc_state, get_partitioned_heap, partitioned_heap::PARTITION_SIZE,
};
use crate::memory::ic::enhanced_memory::allocated_wasm_memory;
use crate::memory::ic::partitioned_memory::{get_heap_size, get_total_allocations};
use crate::types::Bytes;

/// Memory capacity assumed while the canister has allocated less memory.
const MINIMUM_KNOWN_CAPACITY: Bytes<usize> = Bytes(GB);

/// Maximum Wasm memory of a 64-bit canister, regardless of its settings.
/// If a newer IC version offers more, the maximum is assumed to increase in steps of 2 GB.
const IC_MEMORY_CAPACITY: Bytes<usize> = Bytes(6 * GB);
const IC_MEMORY_CAPACITY_GRANULARITY: usize = 2 * GB;

/// Determine whether a new GC run should be started based on the heap growth since
/// the last GC completion.
pub unsafe fn should_start_gc() -> bool {
    let heap_size = get_heap_size();

    const CRITICAL_GROWTH_THRESHOLD: f64 = 0.01;
    const HIGH_GROWTH_THRESHOLD: f64 = 0.20;
    const MEDIUM_GROWTH_THRESHOLD: f64 = 0.35;
    const LOW_GROWTH_THRESHOLD: f64 = 0.65;

    let gc_reserve = Bytes(get_partitioned_heap().gc_reserve(GcReserve::Full) * PARTITION_SIZE);
    let memory_demand = (heap_size + gc_reserve).as_usize();
    let allocated_memory = allocated_wasm_memory();
    let known_capacity = max(allocated_memory, MINIMUM_KNOWN_CAPACITY).as_usize();
    let maximum_capacity = max(allocated_memory, IC_MEMORY_CAPACITY)
        .next_multiple_of(IC_MEMORY_CAPACITY_GRANULARITY)
        .as_usize();
    let growth_threshold = if heap_size.as_usize() > maximum_capacity / 10 * 8 {
        CRITICAL_GROWTH_THRESHOLD
    } else if memory_demand > known_capacity / 10 * 8 {
        HIGH_GROWTH_THRESHOLD
    } else if memory_demand > known_capacity / 2 {
        MEDIUM_GROWTH_THRESHOLD
    } else {
        LOW_GROWTH_THRESHOLD
    };

    let current_allocations = get_total_allocations();
    let state = get_incremental_gc_state();
    debug_assert!(current_allocations >= state.statistics.last_allocations);
    let absolute_growth = current_allocations - state.statistics.last_allocations;
    let relative_growth = absolute_growth.0 as f64 / heap_size.as_usize() as f64;
    relative_growth > growth_threshold && heap_size.as_usize() >= PARTITION_SIZE
}
