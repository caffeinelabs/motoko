use crate::constants::{GB, WASM_PAGE_SIZE};
use crate::gc::incremental::{GcReserve, get_partitioned_heap, required_gc_reserve};
use crate::persistence::{get_wasm_memory_limit, set_wasm_memory_limit};
use crate::rts_trap_with;
use crate::types::Bytes;
use core::arch::wasm64;
use core::cmp::{max, min};

pub(crate) unsafe fn get_aligned_heap_base() -> usize {
    crate::persistence::HEAP_START
}

/// The IC's default `wasm_memory_limit`, assumed until the IC has reported the actual limit.
const DEFAULT_MEMORY_LIMIT: usize = 3 * GB;

/// Up to this size, only the `wasm_memory_limit` restricts the memory of a canister. Beyond, the IC
/// may have less memory than the limit allows, which only shows by allocating the memory.
/// Excludes the last Wasm page (Rust call stack overflow detection, see `compile.ml`).
const GUARANTEED_MEMORY_CAPACITY: usize = 4 * GB - WASM_PAGE_SIZE.0;

/// Below the limit, do not allocate more than this reserve in advance to check that the IC has it.
const MAXIMUM_PROBED_RESERVE: usize = GB;

/// Assumption (not correctness-critical): The IC offers main memory in multiple of 2 GB.
/// This helps to avoid overly frequent memory probing when the heap grows.
/// The capacity granularity only serves as a heuristics for GC scheduling.
const IC_MEMORY_CAPACITY_GRANULARITY: usize = 2 * GB;

pub(crate) fn allocated_memory() -> usize {
    wasm64::memory_size(0) * WASM_PAGE_SIZE.as_usize()
}

/// The memory limit as last reported by the IC, or `None` if it is not yet known.
/// The limit can change at any time. More allocated memory indicates that it has been raised.
pub(crate) unsafe fn known_memory_limit() -> Option<usize> {
    match get_wasm_memory_limit() {
        0 => None,
        limit => Some(max(limit as usize, allocated_memory())),
    }
}

/// The known memory limit, or the IC's default unless the canister already exceeds it.
pub(crate) unsafe fn assumed_memory_limit() -> Option<usize> {
    known_memory_limit()
        .or_else(|| (allocated_memory() <= DEFAULT_MEMORY_LIMIT).then_some(DEFAULT_MEMORY_LIMIT))
}

/// Called by generated code when the IC has reported the `wasm_memory_limit` of the canister.
#[unsafe(no_mangle)]
unsafe extern "C" fn set_memory_limit(limit: u64) {
    // The IC denotes the absence of a limit by zero.
    set_wasm_memory_limit(if limit == 0 { u64::MAX } else { limit });
}

/// Page allocation. Ensures that the memory up to, but excluding, the given pointer is allocated,
/// and that enough memory remains for the GC, depending on the canister state.
pub(crate) unsafe fn grow_memory(ptr: usize) {
    let heap = get_partitioned_heap();
    let demand = match required_gc_reserve() {
        GcReserve::None => ptr,
        GcReserve::Callback => {
            // The IC does not enforce the limit in callbacks, but rejects all later updates if a
            // callback exceeds it. Therefore, check the limit instead of growing by the reserve.
            let demand = max(ptr, heap.used_size() + heap.gc_reserve(GcReserve::Callback));
            if known_memory_limit().is_some_and(|limit| demand > limit) {
                rts_trap_with("Cannot grow memory");
            }
            ptr
        }
        GcReserve::Upgrade => {
            let demand = heap.used_size() + heap.gc_reserve(GcReserve::Upgrade);
            if known_memory_limit().is_some_and(|limit| demand > limit) {
                // The limit may have been raised. Let the IC check it.
                max(ptr, demand)
            } else {
                ptr
            }
        }
        GcReserve::Full => {
            let reserve = heap.gc_reserve(GcReserve::Full);
            let demand = heap.used_size() + reserve;
            let probed_demand = heap.used_size() + min(reserve, MAXIMUM_PROBED_RESERVE);
            let limit = known_memory_limit();
            // Allocate the reserve to check that it is available. The IC traps at the current
            // limit, such that this is also correct if the limit has changed in the meantime.
            if limit.is_some_and(|limit| demand > limit) {
                max(ptr, demand)
            } else if probed_demand
                > limit.map_or(DEFAULT_MEMORY_LIMIT, |_| GUARANTEED_MEMORY_CAPACITY)
            {
                max(ptr, probed_demand)
            } else {
                ptr
            }
        }
    };
    allocate_wasm_memory(Bytes(demand));
}

/// Supposed minimum memory capacity used for GC scheduling heuristics, regardless of the limit.
/// The result may increase after time. This is because the actual capacity is
/// not known upfront and can only derived by memory allocation probing.
/// Moreover, the IC may increase the canister main memory capacity in newer versions.
pub(crate) fn minimum_memory_capacity() -> Bytes<usize> {
    let unrounded_capacity = max(allocated_memory(), GUARANTEED_MEMORY_CAPACITY);
    Bytes(unrounded_capacity).next_multiple_of(IC_MEMORY_CAPACITY_GRANULARITY)
}

/// Grow memory without memory reserve. Used during RTS initialization and by the ordinary
/// reserve-conscious memory-grow operation (`Memory::grow_memory`).
pub(crate) unsafe fn allocate_wasm_memory(memory_size: Bytes<usize>) {
    const LAST_PAGE_LIMIT: usize = 0xFFFF_FFFF_FFFF_0000;
    debug_assert_eq!(LAST_PAGE_LIMIT, usize::MAX - WASM_PAGE_SIZE.as_usize() + 1);
    // Never allocate the last page (shadow call stack overflow detection, see `compile.ml`).
    if memory_size.as_usize() > LAST_PAGE_LIMIT {
        rts_trap_with("Cannot grow memory");
    }
    if !probe_wasm_memory(memory_size) {
        // replica signals that there is not enough memory
        rts_trap_with("Cannot grow memory");
    }
}

/// Try to allocate an amount of Wasm memory by growing the Wasm memory space if needed.
/// Returns true if the memory has been allocated and is available.
/// Otherwise, it returns false if there does not exist enough Wasm memory.
pub(crate) unsafe fn probe_wasm_memory(memory_size: Bytes<usize>) -> bool {
    let page_size = WASM_PAGE_SIZE.as_usize();
    let total_pages_needed = (memory_size.as_usize() + page_size - 1) / page_size;
    let current_pages = wasm64::memory_size(0);
    if total_pages_needed > current_pages {
        wasm64::memory_grow(0, total_pages_needed - current_pages) != usize::MAX
    } else {
        true
    }
}
