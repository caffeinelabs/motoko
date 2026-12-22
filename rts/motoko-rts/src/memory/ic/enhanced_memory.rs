use crate::constants::WASM_PAGE_SIZE;
use crate::rts_trap_with;
use crate::types::Bytes;
use core::arch::wasm64;

pub(crate) unsafe fn get_aligned_heap_base() -> usize {
    crate::persistence::HEAP_START
}

/// The Wasm memory that the canister has obtained so far.
/// There is no function to query the memory limit of a canister, and growing beyond the limit
/// (`wasm_memory_limit`) traps instead of failing. Only already allocated memory is thus known to
/// be available.
pub(crate) fn allocated_wasm_memory() -> Bytes<usize> {
    Bytes(wasm64::memory_size(0) * WASM_PAGE_SIZE.as_usize())
}

/// Page allocation. Ensures that the memory up to, but excluding, the given size is allocated.
pub(crate) unsafe fn allocate_wasm_memory(memory_size: Bytes<usize>) {
    const LAST_PAGE_LIMIT: usize = 0xFFFF_FFFF_FFFF_0000;
    debug_assert_eq!(LAST_PAGE_LIMIT, usize::MAX - WASM_PAGE_SIZE.as_usize() + 1);
    // Never allocate the last page (shadow call stack overflow detection, see `compile.ml`).
    if memory_size.as_usize() > LAST_PAGE_LIMIT {
        rts_trap_with("Cannot grow memory");
    }
    let page_size = WASM_PAGE_SIZE.as_usize();
    let total_pages_needed = (memory_size.as_usize() + page_size - 1) / page_size;
    let current_pages = wasm64::memory_size(0);
    if total_pages_needed > current_pages
        && wasm64::memory_grow(0, total_pages_needed - current_pages) == usize::MAX
    {
        // replica signals that there is not enough memory
        rts_trap_with("Cannot grow memory");
    }
}
