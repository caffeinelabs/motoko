// This module is only enabled when compiling the RTS for IC or WASI.

pub mod partitioned_memory;

pub mod enhanced_memory;

use super::Memory;

// Provided by generated code
unsafe extern "C" {
    pub(crate) fn gc_reserve_level() -> i32;
}

pub(crate) unsafe fn get_aligned_heap_base() -> usize {
    enhanced_memory::get_aligned_heap_base()
}

/// Provides a `Memory` implementation, to be used in functions compiled for IC or WASI. The
/// `Memory` implementation allocates in Wasm heap with Wasm `memory.grow` instruction.
pub struct IcMemory;

/// Grow memory without memory reserve (except the last WASM page).
/// Used during RTS initialization.
pub(crate) unsafe fn allocate_wasm_memory(memory_size: crate::types::Bytes<usize>) {
    enhanced_memory::allocate_wasm_memory(memory_size);
}
