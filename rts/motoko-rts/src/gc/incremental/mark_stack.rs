//! In-heap extendable mark stack for the incremental GC.
//!
//! The mark stack cannot grow contiguously as new objects can be allocated
//! during the GC run and thus during the mark phase. This is why the stack
//! is represented as multiple tables.
//!
//! Doubly linked list of stack tables, each containing a series of entries.
//! A table is represented as a blob with the following internal layout:
//!
//! ┌──────────┬─────────┬──────────┬─────────┬──────────────┬────────┐
//! │ previous │   next  | entry[0] |  ...    | entry[top-1] | (free) |
//! └──────────┴─────────┴──────────┴─────────┴──────────────┴────────┘
//!
//! The list is doubly linked for the following purpose:
//! * `previous` to return to the previous table with preceding entries.
//! * `next` avoid repeated allocations when the stack shrinks and regrows.
//!
//! Whenever a table is full and an entry needs to be pushed on the stack,
//! a new stack table is allocated and linked, unless there already exists
//! a next table. Only the last table can have free entry space.
//!
//! The entries represent pointers to objects to be visited by the GC.
//! (being conceptually gray in the incremental tri-color mark scheme).
//!
//! NOTES:
//! * The tables reside in temporary partitions that the GC frees after marking.
//! * Tables in the heap are blobs, as their entries must not be analyzed by the GC. They become
//!   garbage after the GC run. The GC only uses such a table when the memory is almost full.

use core::ptr::null_mut;

use crate::gc::incremental::partitioned_heap::PartitionedHeap;
use crate::memory::{Memory, alloc_blob};
use crate::types::{Blob, TAG_BLOB_B, Value, size_of};

#[repr(C)]
pub struct MarkStack {
    last: *mut StackTable,
    top: usize, // index of next free entry in the last stack table
}

pub const STACK_TABLE_CAPACITY: usize = 1018;

pub const STACK_EMPTY: Value = Value::from_ptr(0);

#[repr(C)]
struct StackTable {
    pub header: Blob,
    pub previous: *mut StackTable,
    pub next: *mut StackTable,
    pub entries: [Value; STACK_TABLE_CAPACITY],
}

impl MarkStack {
    pub unsafe fn new<M: Memory>(mem: &mut M) -> MarkStack {
        Self::with_table(Self::allocate_blob(mem))
    }

    /// Returns `None` if there is not enough memory for the stack.
    pub unsafe fn new_temporary<M: Memory>(
        mem: &mut M,
        heap: &mut PartitionedHeap,
    ) -> Option<MarkStack> {
        Some(Self::with_table(Self::allocate_temporary(mem, heap)?))
    }

    unsafe fn with_table(table: *mut StackTable) -> MarkStack {
        (*table).previous = null_mut();
        (*table).next = null_mut();
        MarkStack {
            last: table,
            top: 0,
        }
    }

    pub unsafe fn push<M: Memory>(&mut self, mem: &mut M, value: Value) {
        self.push_or_extend(value, || Some(Self::allocate_blob(mem)));
    }

    /// Returns false if there is not enough memory to push the value.
    #[must_use]
    pub unsafe fn try_push<M: Memory>(
        &mut self,
        mem: &mut M,
        heap: &mut PartitionedHeap,
        value: Value,
    ) -> bool {
        self.push_or_extend(value, || Self::allocate_temporary(mem, heap))
    }

    #[inline(always)]
    unsafe fn push_or_extend<F: FnOnce() -> Option<*mut StackTable>>(
        &mut self,
        value: Value,
        allocate_table: F,
    ) -> bool {
        debug_assert!(value != STACK_EMPTY);
        debug_assert!(self.last != null_mut());
        if self.top == STACK_TABLE_CAPACITY {
            if (*self.last).next == null_mut() {
                let Some(table) = allocate_table() else {
                    return false;
                };
                (*table).previous = self.last;
                (*table).next = null_mut();
                (*self.last).next = table;
                self.last = table;
            } else {
                self.last = (*self.last).next;
            }
            self.top = 0;
        }
        debug_assert!(self.top < STACK_TABLE_CAPACITY);
        (*self.last).entries[self.top] = value;
        self.top += 1;
        true
    }

    /// Returns the sentinel `STACK_EMPTY` for an empty stack.
    pub unsafe fn pop(&mut self) -> Value {
        debug_assert!(self.last != null_mut());
        if self.top == 0 {
            if (*self.last).previous == null_mut() {
                return STACK_EMPTY;
            }
            self.last = (*self.last).previous;
            self.top = STACK_TABLE_CAPACITY;
        }
        debug_assert!(self.top > 0);
        self.top -= 1;
        debug_assert!(self.top < STACK_TABLE_CAPACITY);
        (*self.last).entries[self.top]
    }

    /// Memory of the empty stack that can be reused after marking. Null if it is too small.
    pub unsafe fn reuse(&mut self, length: usize) -> *mut usize {
        debug_assert!(self.is_empty());
        if length <= STACK_TABLE_CAPACITY {
            &raw mut (*self.last).entries as *mut usize
        } else {
            null_mut()
        }
    }

    pub unsafe fn is_empty(&self) -> bool {
        debug_assert!(self.last != null_mut());
        self.top == 0 && (*self.last).previous == null_mut()
    }

    unsafe fn allocate_blob<M: Memory>(mem: &mut M) -> *mut StackTable {
        // No post allocation barrier as this RTS-internal blob will be collected by the GC.
        alloc_blob(mem, TAG_BLOB_B, size_of::<StackTable>().to_bytes()).as_blob_mut()
            as *mut StackTable
    }

    unsafe fn allocate_temporary<M: Memory>(
        mem: &mut M,
        heap: &mut PartitionedHeap,
    ) -> Option<*mut StackTable> {
        heap.allocate_temporary(mem, size_of::<StackTable>().to_bytes().as_usize())
            .map(|address| address as *mut StackTable)
    }
}
