//! Validation of the persistent metadata slots that were added after the first release of
//! enhanced orthogonal persistence. An older runtime system never wrote these slots, such that
//! they can contain arbitrary leftover bytes when its heap is adopted on an upgrade.
//!
//! The checks accept arbitrary values and only read inside the occupied heap. They hold for heaps
//! in any GC phase: Objects can be forwarded, and large arrays can carry a slice tag.

use core::ptr::null_mut;

use crate::{
    barriers::allocation_barrier,
    constants::WORD_SIZE,
    gc::incremental::partitioned_heap::PartitionedHeap,
    memory::{Memory, alloc_array},
    types::{
        Array, Blob, NULL_POINTER, Obj, TAG_ARRAY_M, TAG_ARRAY_SLICE_MIN, TAG_ARRAY_T, TAG_BLOB_T,
        Value, start_of_slice, tag_of_slice,
    },
};

/// Number of entries in the dedup table, see `HASH_ARRAY_SIZE` in `internals.mo`.
pub const DEDUP_TABLE_LENGTH: usize = 16_384;

/// Resolve the forwarding of an arbitrary value.
/// Returns `None` if the value does not refer to the header of an object `T` in the heap.
unsafe fn resolve<T>(heap: &PartitionedHeap, value: Value) -> Option<*mut T> {
    if !value.is_non_null_ptr() || !heap.is_occupied(value.get_ptr(), size_of::<Obj>()) {
        return None;
    }
    let target = (*(value.get_ptr() as *const Obj)).forward;
    if !target.is_non_null_ptr() || !heap.is_occupied(target.get_ptr(), size_of::<T>()) {
        return None;
    }
    let object = target.get_ptr() as *mut Obj;
    // Forwarding is at most one step.
    if (*object).forward != target {
        return None;
    }
    Some(object as *mut T)
}

unsafe fn resolve_array(heap: &PartitionedHeap, value: Value, len: usize) -> Option<*mut Array> {
    let array = resolve::<Array>(heap, value)?;
    let size = size_of::<Array>() + len * WORD_SIZE;
    ((*array).len == len && heap.is_occupied(array as usize, size)).then_some(array)
}

/// Check for a mutable array of the dedup table size.
pub unsafe fn is_dedup_table(heap: &PartitionedHeap, value: Value) -> bool {
    let Some(array) = resolve_array(heap, value, DEDUP_TABLE_LENGTH) else {
        return false;
    };
    let tag = (*array).header.tag;
    // The GC may currently visit the table in slices.
    tag == TAG_ARRAY_M
        || tag >= TAG_ARRAY_SLICE_MIN
            && tag_of_slice(tag) == TAG_ARRAY_M
            && start_of_slice(tag) < DEDUP_TABLE_LENGTH
}

/// Resolve a list node, being a pair of a migration name and the remaining list.
unsafe fn resolve_migration(heap: &PartitionedHeap, value: Value) -> Option<*mut Array> {
    let node = resolve_array(heap, value, 2)?;
    if (*node).header.tag != TAG_ARRAY_T {
        return None;
    }
    // Migration names are text literals and thus never ropes.
    let name = resolve::<Blob>(heap, node.get(0))?;
    let size = size_of::<Blob>().saturating_add((*name).len.as_usize());
    ((*name).header.tag == TAG_BLOB_T && heap.is_occupied(name as usize, size)).then_some(node)
}

/// Check the migration list. Returns `None` if the list is well-formed, or otherwise the number of
/// well-formed nodes in front of the first malformed node.
pub unsafe fn find_malformed_migration(heap: &PartitionedHeap, list: Value) -> Option<usize> {
    const NODE_SIZE: usize = size_of::<Array>() + 2 * WORD_SIZE;
    let mut tail = list;
    for index in 0..heap.occupied_size().as_usize() / NODE_SIZE {
        if tail == NULL_POINTER {
            return None;
        }
        let Some(node) = resolve_migration(heap, tail) else {
            return Some(index);
        };
        tail = node.get(1);
    }
    // More nodes than the heap can hold: The leftover value refers to a cycle.
    Some(0)
}

/// Copy the first `length` nodes of a migration list. These nodes must be well-formed.
/// This drops a leftover value, also if migrations have already been registered on top of it, while
/// retaining these migrations. The original nodes are not modified: A leftover value can accidentally
/// refer to a pair in the user data that looks like a node, e.g. of type `(Text, Nat)`.
pub unsafe fn copy_migration_list<M: Memory>(mem: &mut M, list: Value, length: usize) -> Value {
    let mut copy = NULL_POINTER;
    let mut last: *mut Array = null_mut();
    let mut tail = list;
    for _ in 0..length {
        let node = tail.as_array();
        let new_node = alloc_array(mem, TAG_ARRAY_T, 2);
        let array = new_node.as_array();
        array.initialize(0, node.get(0), mem);
        array.initialize(1, NULL_POINTER, mem);
        allocation_barrier(new_node);
        if last == null_mut() {
            copy = new_node;
        } else {
            // No barrier: This replaces a null pointer by a new object that is not forwarded.
            last.set_raw(1, new_node);
        }
        last = array;
        tail = node.get(1);
    }
    copy
}
