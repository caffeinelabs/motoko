use crate::{
    gc::incremental::{
        Phase, State,
        array_slicing::slice_array,
        mark_stack::{MarkStack, STACK_EMPTY},
        partitioned_heap::PartitionedHeap,
        roots::{Roots, visit_roots},
        time::BoundedTime,
    },
    memory::Memory,
    stable_option::StableOption,
    types::*,
    visitor::visit_pointer_fields,
};

#[cfg(feature = "ic")]
use crate::persistence::{
    clear_weak_ref_registry, get_or_create_weak_ref_registry, get_weak_ref_registry,
};

/// Use a long-term representation by relying on C layout.
#[repr(C)]
pub struct MarkState {
    pub mark_stack: MarkStack,
    complete: bool,
}

pub struct MarkIncrement<'a, M: Memory> {
    mem: &'a mut M,
    time: &'a mut BoundedTime,
    heap: &'a mut PartitionedHeap,
    mark_stack: &'a mut MarkStack,
    complete: &'a mut bool,
    /// The mark stack could not grow. The caller must abort the GC run.
    pub out_of_memory: bool,
}

impl<'a, M: Memory + 'a> MarkIncrement<'a, M> {
    pub unsafe fn start_phase(mem: &mut M, state: &mut State, time: &mut BoundedTime) {
        state.partitioned_heap.start_collection(mem, time);
        debug_assert!(state.mark_state.is_none());
        let mark_stack = MarkStack::new_temporary(mem, &mut state.partitioned_heap)
            .unwrap_or_else(|| MarkStack::new(mem));

        state.mark_state = StableOption::Some(MarkState {
            mark_stack,
            complete: false,
        });
    }

    pub unsafe fn complete_phase(state: &mut State) {
        debug_assert!(Self::mark_completed(state));
        state.mark_state = StableOption::None;
        #[cfg(feature = "ic")]
        {
            // The weak reference registry must be empty at the end of the marking phase.
            debug_assert!(get_weak_ref_registry().is_none_or(|registry| registry.is_empty()));
            // Clear weak_ref_registry in persistent metadata for the next GC run.
            clear_weak_ref_registry();
        }
    }

    /// Without enough memory for the mark stack, give up the GC run without any effect. The program
    /// continues, and a later run can succeed, for example when the program has dropped data.
    pub unsafe fn abort(state: &mut State) {
        let mark_stack = &mut state.mark_state.as_mut().unwrap().mark_stack;
        loop {
            let value = mark_stack.pop();
            if value == STACK_EMPTY {
                break;
            }
            if value.tag() >= TAG_ARRAY_SLICE_MIN {
                let array = value.get_ptr() as *mut Array;
                array.restore_tag(array.get_slice_start().0);
            }
        }
        #[cfg(feature = "ic")]
        clear_weak_ref_registry();
        state.mark_state = StableOption::None;
        state.partitioned_heap.complete_collection();
        state.statistics.last_allocations = state.partitioned_heap.total_allocated_size();
        state.set_phase(Phase::Pause);
    }

    pub unsafe fn mark_completed(state: &State) -> bool {
        let mark_state = state.mark_state.as_ref().unwrap();
        debug_assert!(!mark_state.complete || mark_state.mark_stack.is_empty());
        #[cfg(feature = "ic")]
        debug_assert!(
            !mark_state.complete
                || get_weak_ref_registry().is_none_or(|registry| registry.is_empty())
        );
        mark_state.complete
    }

    pub unsafe fn instance(
        mem: &'a mut M,
        state: &'a mut State,
        time: &'a mut BoundedTime,
    ) -> MarkIncrement<'a, M> {
        let heap = &mut state.partitioned_heap;
        let mark_state = state.mark_state.as_mut().unwrap();
        MarkIncrement {
            mem,
            time,
            heap,
            mark_stack: &mut mark_state.mark_stack,
            complete: &mut mark_state.complete,
            out_of_memory: false,
        }
    }

    pub unsafe fn mark_roots(&mut self, roots: Roots) {
        visit_roots(roots, self.heap.base_address(), self, |gc, field| {
            gc.mark_object(*field);
            gc.time.tick();
        });
    }

    pub unsafe fn run(&mut self) {
        if *self.complete {
            // Allocation after complete marking: Wait until the next GC increment.
            debug_assert!(self.mark_stack.is_empty());
            return;
        }
        loop {
            let value = self.mark_stack.pop();

            debug_assert!(value.is_non_null_ptr());

            if value == STACK_EMPTY {
                self.complete_marking();
                return;
            }

            self.mark_fields(value.as_obj());

            self.time.tick();
            if self.time.is_over() || self.out_of_memory {
                return;
            }
        }
    }

    pub unsafe fn mark_object(&mut self, value: Value) {
        self.time.tick();

        debug_assert_ne!(value, NULL_POINTER);

        debug_assert!((value.get_ptr() >= self.heap.base_address()));
        debug_assert!(!value.is_forwarded());

        let object = value.as_obj();
        if self.heap.mark_object(object) {
            // A write barrier after a completed mark phase must see the object as already marked.
            debug_assert!(!*self.complete);
            debug_assert!(is_object_tag(object.tag()));
            if !self.mark_stack.try_push(self.mem, self.heap, value) {
                self.out_of_memory = true;
            }

            #[cfg(feature = "ic")]
            {
                use crate::types::is_weak_ref_tag;
                let tag = value.as_obj().tag();
                if is_weak_ref_tag(tag) {
                    // Collecting the weak references here ensures that
                    // no weak reference is collected twice.
                    // That is because the mark_object() primitive above
                    // ensures that we do not mark the same object twice.
                    let registered = get_or_create_weak_ref_registry(self.mem, self.heap)
                        .is_some_and(|registry| registry.try_push(self.mem, self.heap, value));
                    if !registered {
                        self.out_of_memory = true;
                    }
                }
            }
        }
    }

    unsafe fn mark_fields(&mut self, object: *mut Obj) {
        #[cfg(feature = "ic")]
        {
            use crate::types::is_weak_ref_tag;
            if is_weak_ref_tag(object.tag()) {
                // Don't visit the field (i.e., the target of the weak reference)
                // because we don't want to mark the target as live through the weak reference.
                return;
            }
        }

        visit_pointer_fields(
            self,
            object,
            object.tag(),
            self.heap.base_address(),
            |gc, field_address| {
                let field_value = *field_address;
                gc.mark_object(field_value);
            },
            |gc, slice_start, array| {
                let length = slice_array(array);
                if (*array).header.tag >= TAG_ARRAY_SLICE_MIN {
                    let value = Value::from_ptr(array as usize);
                    if !gc.mark_stack.try_push(gc.mem, gc.heap, value) {
                        gc.out_of_memory = true;
                        array.restore_tag(array.get_slice_start().0);
                    }
                }
                gc.time.advance(1 + length - slice_start);
                length
            },
        );
    }

    unsafe fn complete_marking(&mut self) {
        debug_assert!(!*self.complete);
        *self.complete = true;

        #[cfg(feature = "ic")]
        if let Some(registry) = get_weak_ref_registry() {
            // Process all weak references collected during marking.
            // If the target object is not marked, clear the weak reference.
            loop {
                let weak_ref_value = registry.pop();
                if weak_ref_value == STACK_EMPTY {
                    break;
                }
                let weak_ref_obj = weak_ref_value.get_ptr() as *mut crate::types::WeakRef;
                let target = (*weak_ref_obj).field;
                if target.is_non_null_ptr() {
                    let target_obj = target.as_obj();
                    if !self.heap.is_object_marked(target_obj) {
                        (*weak_ref_obj).field = NULL_POINTER;
                    }
                }
            }
        }
    }
}
