//! Incremental evacuation-compacting GC.
//!
//! Properties:
//! - All GC pauses have bounded short time.
//! - Full-heap snapshot-at-the-beginning marking.
//! - Focus on reclaiming high-garbage partitions.
//! - Compacting heap space with partition evacuations.
//! - Incremental copying enabled by forwarding pointers.
//!
//! The entire GC state including the scheduling statistics must be
//! retained across upgrades and therefore be stored part of the
//! persistent metadata, cf. `persistence::PersistentMetadata`.

use motoko_rts_macros::ic_mem_fn;

use crate::{memory::Memory, stable_option::StableOption, types::*, visitor::visit_pointer_fields};

use self::{
    partitioned_heap::{PartitionedHeap, PartitionedHeapIterator, has_low_memory_limit},
    phases::{
        evacuation_increment::EvacuationIncrement,
        mark_increment::{MarkIncrement, MarkState},
        update_increment::UpdateIncrement,
    },
    roots::Roots,
    time::BoundedTime,
};

pub mod array_slicing;
pub mod barriers;
pub mod mark_bitmap;
pub mod mark_stack;
pub mod partitioned_heap;
mod phases;
pub mod roots;
#[cfg(feature = "memory_check")]
pub mod sanity_checks;
#[cfg(feature = "ic")]
mod scheduling;
pub mod sort;
pub mod time;

#[ic_mem_fn(ic_only)]
unsafe fn initialize_incremental_gc<M: Memory>(mem: &mut M) {
    initialize(mem);
    // Instantiation reset the `__running_gc` global, but under EOP the persisted phase may be mid-cycle.
    get_incremental_gc_state().resync_running_gc_cache();
}

#[cfg(feature = "ic")]
unsafe fn initialize<M: Memory>(_mem: &mut M) {
    use crate::persistence::initialize_memory;
    initialize_memory::<M>();
}

#[ic_mem_fn(ic_only)]
unsafe fn schedule_incremental_gc<M: Memory>(mem: &mut M) {
    let state = get_incremental_gc_state();
    // A stale `__running_gc` cache silently skips barriers, so check it against the authoritative phase.
    #[cfg(debug_assertions)]
    assert_eq!(get_running_gc(), (state.phase() != Phase::Pause) as i32);
    let running = state.phase() != Phase::Pause;
    let should_start =
        !running && scheduling::should_start_gc() && state.partitioned_heap.can_start_collection();
    let starting = should_start && !scheduling::postpone_start();
    if running || starting {
        ALLOCATION_STEPS = scheduling::allocation_steps();
        incremental_gc(mem);
        ALLOCATION_STEPS = 0;
    }
    if should_start || scheduling::needs_memory_limit() {
        MEMORY_LIMIT_REQUESTED = true;
        scheduling::record_memory_limit_request();
    }
    scheduling::record_message(running || starting);
}

/// Additional time for the current GC increment, see `scheduling::allocation_steps`.
static mut ALLOCATION_STEPS: usize = 0;

/// Whether the generated code should ask the IC for the memory limit at the end of the message.
#[cfg(feature = "ic")]
static mut MEMORY_LIMIT_REQUESTED: bool = false;

#[cfg(feature = "ic")]
#[unsafe(no_mangle)]
unsafe extern "C" fn take_memory_limit_request() -> bool {
    core::mem::replace(&mut *(&raw mut MEMORY_LIMIT_REQUESTED), false)
}

#[ic_mem_fn(ic_only)]
unsafe fn incremental_gc<M: Memory>(mem: &mut M) {
    use self::roots::root_set;
    let state = get_incremental_gc_state();
    assert!(state.phase() != Phase::Stop);
    if state.phase() == Phase::Pause {
        record_gc_start::<M>();
    }
    IncrementalGC::instance(mem, state).empty_call_stack_increment(root_set());
    if state.phase() == Phase::Pause {
        record_gc_stop::<M>();
    }
}

#[cfg(feature = "ic")]
unsafe fn record_gc_start<M: Memory>() {
    use crate::memory::ic::partitioned_memory;

    let state = get_incremental_gc_state();
    state.statistics.last_allocations = partitioned_memory::get_total_allocations();
}

#[cfg(feature = "ic")]
unsafe fn record_gc_stop<M: Memory>() {
    use crate::memory::ic::{self, partitioned_memory};

    let heap_size = partitioned_memory::get_heap_size();
    let static_size = Bytes(ic::get_aligned_heap_base());
    debug_assert!(heap_size >= static_size);
    let dynamic_size = heap_size - static_size;
    let state = get_incremental_gc_state();
    state.statistics.max_live = ::core::cmp::max(state.statistics.max_live, dynamic_size);
}

// Persistent GC statistics used for scheduling and diagnostics.
// Part of the persistent GC state: use a long-term representation by relying on C layout.
#[repr(C)]
struct Statistics {
    // Total number of allocation at the start of the last GC run.
    last_allocations: Bytes<u64>,
    // Maximum heap size the end of a GC run.
    max_live: Bytes<usize>,
}

/// GC phases per run. Each of the following phases is performed in potentially multiple increments.
/// 1. Marking: Incremental full-heap snapshot-at-the-beginning marking.
///    Must start on empty call stack.
///     * Concurrent allocations are conservatively marked.
///     * Concurrent pointer writes are handled by the write barrier.
/// 2. Evacuation: Incremental evacuation-compaction of high-garbage partitions.
///     * Copying live objects out of the selected partitions to new partitions.
///     * Concurrent accesses to old object locations are handled by pointer forwarding.
/// 3. Updating: Incremental updates of all old pointers to their new forwarded addresses.
///    Must complete on empty call stack.
///     * Concurrent copying of old pointer values is intercepted to resolve forwarding.
/// Finally, all the evacuated and temporary partitions are freed.
/// The temporary partitions store mark bitmaps and the mark stack.

/// The limit on the GC increment has a fixed base with a linear increase depending on the number of
/// allocations that were performed during a running GC. The allocation-proportional term adapts
/// to the allocation rate and helps the GC to reduce reclamation latency.
const INCREMENT_BASE_LIMIT: usize = 5_000_000; // Increment limit without concurrent allocations.
const INCREMENT_ALLOCATION_FACTOR: usize = 50; // Additional time factor per concurrent allocation.

// Performance note: Storing the phase-specific state in the enum would be nicer but it is much slower.
#[derive(Clone, Copy, PartialEq)]
#[repr(C)]
pub enum Phase {
    Stop,     // GC stopped during canister upgrade and explicit stabilization/destabilization.
    Pause,    // Inactive, waiting for the next GC run.
    Mark,     // Incremental marking.
    Evacuate, // Incremental evacuation compaction.
    Update,   // Incremental pointer updates.
}

/// GC state retained over multiple GC increments.
/// Use a long-term representation by relying on C layout.
#[repr(C)]
pub struct State {
    /// Only assign through `set_phase`, which mirrors the running flag into the backend `__running_gc` global.
    phase_inner: Phase,
    partitioned_heap: PartitionedHeap,
    allocation_count: usize, // Number of allocations during an active GC run.
    mark_state: StableOption<MarkState>,
    iterator_state: StableOption<PartitionedHeapIterator>,
    statistics: Statistics,
}

// An in-place EOP upgrade reinterprets these bytes, so reordering or resizing fields needs a `persistence::VERSION` bump.
const _: () = assert!(core::mem::offset_of!(State, phase_inner) == 0);
const _: () = assert!(core::mem::size_of::<Phase>() == 4);
const _: () = assert!(core::mem::offset_of!(Statistics, last_allocations) == 0);
const _: () = assert!(core::mem::offset_of!(Statistics, max_live) == core::mem::size_of::<u64>());

#[cfg(feature = "ic")]
unsafe extern "C" {
    // Exported by generated code, lets barriers skip the RTS call while the GC is paused.
    fn set_running_gc(state: i32);
}

#[cfg(all(feature = "ic", debug_assertions))]
unsafe extern "C" {
    // Only exported under `--sanity-checks`, which is exactly when the debug RTS gets linked.
    fn get_running_gc() -> i32;
}

impl State {
    pub fn phase(&self) -> Phase {
        self.phase_inner
    }

    pub fn set_phase(&mut self, new: Phase) {
        let was_running = self.phase_inner != Phase::Pause;
        let now_running = new != Phase::Pause;
        self.phase_inner = new;
        #[cfg(feature = "ic")]
        if was_running != now_running {
            unsafe { set_running_gc(now_running as i32) }
        }
    }

    /// `set_phase` only pushes the flag on transitions, so after instantiation resets the global
    /// the persisted phase must be pushed once explicitly, before any barrier runs.
    #[cfg(feature = "ic")]
    pub fn resync_running_gc_cache(&self) {
        unsafe { set_running_gc((self.phase_inner != Phase::Pause) as i32) }
    }
}

/// Temporary state during message execution, not part of the persistent metadata.
static mut RUNNING_GC_INCREMENT: bool = false;

/// Incremental GC.
/// Each GC call has its new GC instance that shares the common GC state.
pub struct IncrementalGC<'a, M: Memory> {
    mem: &'a mut M,
    state: &'a mut State,
    time: BoundedTime,
}

impl<'a, M: Memory + 'a> IncrementalGC<'a, M> {
    /// (Re-)Initialize the entire incremental garbage collector.
    /// Called on a runtime system start with incremental GC and also during RTS testing.
    pub unsafe fn initial_gc_state(heap_base: usize) -> State {
        let partitioned_heap = PartitionedHeap::new(heap_base);
        let statistics = Statistics {
            last_allocations: Bytes(0),
            max_live: Bytes(0),
        };
        State {
            phase_inner: Phase::Pause,
            partitioned_heap,
            allocation_count: 0,
            mark_state: StableOption::None,
            iterator_state: StableOption::None,
            statistics,
        }
    }

    /// Each GC schedule point can get a new GC instance that shares the common GC state.
    /// This is because the memory implementation is not stored as global variable.
    pub unsafe fn instance(mem: &'a mut M, state: &'a mut State) -> IncrementalGC<'a, M> {
        debug_assert!(state.partitioned_heap.is_initialized());
        let limit = usize::saturating_add(
            INCREMENT_BASE_LIMIT,
            usize::saturating_mul(state.allocation_count, INCREMENT_ALLOCATION_FACTOR),
        )
        .saturating_add(ALLOCATION_STEPS);
        state.allocation_count = 0;
        let time = BoundedTime::new(limit);
        IncrementalGC { mem, state, time }
    }

    /// Regular GC increment invoked when the call stack is guaranteed to be empty.
    /// As the GC cannot scan or use write barriers on the call stack, we need to ensure:
    /// * The mark phase can only be started on an empty call stack.
    /// * The update phase can only be completed on an empty call stack.
    pub unsafe fn empty_call_stack_increment(&mut self, roots: Roots) {
        debug_assert!(!RUNNING_GC_INCREMENT);
        RUNNING_GC_INCREMENT = true;
        if self.pausing() && self.state.partitioned_heap.can_start_collection() {
            self.start_marking(roots);
        }
        if self.state.phase() == Phase::Mark {
            let mut increment = MarkIncrement::instance(self.mem, self.state, &mut self.time);
            increment.run();
            if increment.out_of_memory {
                MarkIncrement::<M>::abort(self.state);
            }
        }
        if self.mark_completed() {
            self.start_evacuating(roots);
        }
        if self.state.phase() == Phase::Evacuate {
            // With a low limit, the program allocates in the same partitions as the evacuation, so do
            // not let it continue in between. The evacuated size is small in this case.
            let mut unlimited = BoundedTime::new(usize::MAX);
            let time = if has_low_memory_limit(false) {
                &mut unlimited
            } else {
                &mut self.time
            };
            EvacuationIncrement::instance(self.mem, self.state, time).run();
        }
        if self.evacuation_completed() {
            self.start_updating(roots);
        }
        if self.state.phase() == Phase::Update {
            UpdateIncrement::instance(self.state, &mut self.time).run();
        }
        if self.updating_completed() {
            self.complete_run(roots);
        }
        RUNNING_GC_INCREMENT = false;
    }

    unsafe fn pausing(&mut self) -> bool {
        self.state.phase() == Phase::Pause
    }

    /// Only to be called when the call stack is empty as pointers on stack are not collected as roots.
    unsafe fn start_marking(&mut self, roots: Roots) {
        debug_assert!(self.pausing());

        self.state.set_phase(Phase::Mark);
        MarkIncrement::start_phase(self.mem, self.state, &mut self.time);
        let mut increment = MarkIncrement::instance(self.mem, self.state, &mut self.time);
        increment.mark_roots(roots);
        if increment.out_of_memory {
            MarkIncrement::<M>::abort(self.state);
        }
    }

    unsafe fn mark_completed(&mut self) -> bool {
        self.state.phase() == Phase::Mark && MarkIncrement::<M>::mark_completed(self.state)
    }

    unsafe fn check_mark_completion(&mut self, _roots: Roots) {
        #[cfg(feature = "memory_check")]
        {
            sanity_checks::check_memory(
                self.mem,
                &mut self.state.partitioned_heap,
                _roots,
                sanity_checks::CheckerMode::MarkCompletion,
            );
        }
    }

    unsafe fn start_evacuating(&mut self, roots: Roots) {
        self.check_mark_completion(roots);
        debug_assert!(self.mark_completed());
        // There may be no free memory for the plan.
        let length = self.state.partitioned_heap.number_of_partitions();
        let mark_state = self.state.mark_state.as_mut().unwrap();
        let buffer = mark_state.mark_stack.reuse(length);
        MarkIncrement::<M>::complete_phase(self.state);
        self.state.set_phase(Phase::Evacuate);
        EvacuationIncrement::<M>::start_phase(self.mem, self.state, buffer);
    }

    unsafe fn evacuation_completed(&self) -> bool {
        self.state.phase() == Phase::Evacuate
            && EvacuationIncrement::<M>::evacuation_completed(self.state)
    }

    unsafe fn start_updating(&mut self, roots: Roots) {
        debug_assert!(self.evacuation_completed());
        EvacuationIncrement::<M>::complete_phase(self.state);
        self.state.set_phase(Phase::Update);
        UpdateIncrement::start_phase(self.state);
        let mut increment = UpdateIncrement::instance(self.state, &mut self.time);
        increment.update_roots(roots);
    }

    unsafe fn updating_completed(&self) -> bool {
        self.state.phase() == Phase::Update && UpdateIncrement::update_completed(self.state)
    }

    /// Only to be called when the call stack is empty as pointers on stack are not updated.
    unsafe fn complete_run(&mut self, roots: Roots) {
        debug_assert!(self.updating_completed());
        UpdateIncrement::complete_phase(self.state);
        self.state.set_phase(Phase::Pause);
        self.check_update_completion(roots);
    }

    unsafe fn check_update_completion(&mut self, _roots: Roots) {
        #[cfg(feature = "memory_check")]
        {
            sanity_checks::check_memory(
                self.mem,
                &mut self.state.partitioned_heap,
                _roots,
                sanity_checks::CheckerMode::UpdateCompletion,
            );
        }
    }
}

/// Write barrier to be called BEFORE a potential overwrite of a pointer value.
/// `overwritten_value` (skewed if a pointer) denotes the value that will be overwritten.
/// The barrier can be conservatively called even if the overwritten value is not a pointer.
/// The barrier is only effective while the GC is in the mark phase.
unsafe fn pre_write_barrier<M: Memory>(mem: &mut M, state: &mut State, overwritten_value: Value) {
    if state.phase() == Phase::Mark {
        let base_address = state.partitioned_heap.base_address();
        if overwritten_value.points_to_or_beyond(base_address) {
            debug_assert_ne!(overwritten_value, NULL_POINTER);
            mark_in_barrier(mem, state, overwritten_value);
        }
    }
}

/// Read barrier to be called AFTER loading a pointer value out of a weak reference.
/// `value` (skewed if a pointer) denotes the loaded target.
/// The barrier can be conservatively called even if the loaded value is not a pointer:
/// scalars and the null pointer are ignored by `points_to_or_beyond`.
/// The barrier is only effective while the GC is in the mark phase, where it marks the
/// loaded target. This is symmetric to `pre_write_barrier` and keeps the marked set a
/// superset of the snapshot-at-the-beginning.
unsafe fn pre_read_barrier<M: Memory>(mem: &mut M, state: &mut State, value: Value) {
    if state.phase() == Phase::Mark {
        let base_address = state.partitioned_heap.base_address();
        if value.points_to_or_beyond(base_address) {
            mark_in_barrier(mem, state, value);
        }
    }
}

/// The mark stack may need to grow. Like a GC increment, use the memory reserve for this, such that
/// a program can still drop its data when the heap is full.
unsafe fn mark_in_barrier<M: Memory>(mem: &mut M, state: &mut State, value: Value) {
    debug_assert!(!RUNNING_GC_INCREMENT);
    RUNNING_GC_INCREMENT = true;
    let mut time = BoundedTime::new(0);
    let mut increment = MarkIncrement::instance(mem, state, &mut time);
    increment.mark_object(value);
    if increment.out_of_memory {
        MarkIncrement::<M>::abort(state);
    }
    RUNNING_GC_INCREMENT = false;
}

/// Allocation barrier to be called AFTER a new object allocation.
/// `new_object` is the skewed pointer of the newly allocated and initialized object.
/// The new object needs to be fully initialized, except for the payload of a blob.
/// The barrier is only effective during a running GC.
unsafe fn post_allocation_barrier(state: &mut State, new_object: Value) {
    if state.phase() == Phase::Mark || state.phase() == Phase::Evacuate {
        mark_new_allocation(state, new_object);
    } else if state.phase() == Phase::Update {
        update_new_allocation(state, new_object);
    }
}

/// Mark a new object during the mark phase and evacuation phase.
/// `new_object` is the skewed pointer of a newly allocated object.
///
/// Incremental GC allocation scheme:
/// * During the pause:
///   - No marking. New objects can be reclaimed in the next GC round if they become garbage by then.
/// * During the mark phase:
///   - New allocated objects are conservatively marked and cannot be reclaimed in the
///     current GC run. This is necessary because the incremental GC does neither scan
///     nor use write barriers on the call stack. The fields in the newly allocated array
///     do not need to be visited during the mark phase due to the snapshot-at-the-beginning
///     consistency.
/// * During the evacuation phase:
///   - Mark new objects such that their fields are updated in the subsequent update phase.
///     The fields may still point to old object locations that are forwarded.
/// * During the update phase
///   - New objects do not need to be marked as they are allocated in non-evacuated partitions.
unsafe fn mark_new_allocation(state: &mut State, new_object: Value) {
    debug_assert!(state.phase() == Phase::Mark || state.phase() == Phase::Evacuate);
    let object = new_object.get_ptr() as *mut Obj;
    let unmarked_before = state.partitioned_heap.mark_object(object);
    debug_assert!(unmarked_before);
}

/// Update the pointer fields during the update phase.
/// This is to ensure that new allocation do not contain any old pointers referring to
/// forwarded objects.
/// The object must be fully initialized, except for the payload of a blob.
/// `new_object` is the skewed pointer of a newly allocated and initialized object.
///
/// Incremental GC update scheme:
/// * During the mark phase and a pause:
///   - No pointers to forwarded pointers exist in alive objects.
/// * During the evacuation phase:
///   - The fields may point to old locations that are forwarded.
/// * During the update phase:
///   - All old pointers to forwarded objects must be updated to refer to the corresponding
///     new object locations. Since the mutator may copy old pointers around, all allocations
///     and pointer writes must be handled by barriers.
///   - Allocation barrier: Resolve the forwarding for all pointers in the new allocation.
///   - Write barrier: Resolve forwarding for the written pointer value.
unsafe fn update_new_allocation(state: &State, new_object: Value) {
    debug_assert!(state.phase() == Phase::Update);
    if state.partitioned_heap.updates_needed() {
        let object = new_object.get_ptr() as *mut Obj;
        visit_pointer_fields(
            &mut (),
            object,
            object.tag(),
            state.partitioned_heap.base_address(),
            |_, field| {
                *field = (*field).forward_if_possible();
            },
            |_, _, array| array.len(),
        );
    }
}

/// Count a concurrent allocation to increase the next scheduled GC increment.
unsafe fn count_allocation(state: &mut State) {
    if state.phase() != Phase::Pause {
        state.allocation_count += 1;
    }
}

pub unsafe fn get_partitioned_heap() -> &'static mut PartitionedHeap {
    debug_assert!(get_incremental_gc_state().partitioned_heap.is_initialized());
    &mut get_incremental_gc_state().partitioned_heap
}

#[cfg(feature = "ic")]
pub unsafe fn get_incremental_gc_state() -> &'static mut State {
    crate::persistence::get_incremental_gc_state()
}

#[cfg(feature = "ic")]
pub unsafe fn get_max_live_size() -> Bytes<usize> {
    get_incremental_gc_state().statistics.max_live
}

/// Stop the GC. Called before stabilzation and destabilization.
pub unsafe fn stop_gc() {
    let state = get_incremental_gc_state();
    state.set_phase(Phase::Stop);
}

/// Resume the stopped GC. Called after completed destabilization.
pub unsafe fn resume_gc() {
    let state = get_incremental_gc_state();
    assert!(state.phase() == Phase::Stop);
    state.set_phase(Phase::Pause);
    // The allocation during destabilization should not count as concurrent
    // mutator allocation. Therefore, reset the allocation count.
    state.allocation_count = 0;
}

pub unsafe fn is_gc_stopped() -> bool {
    get_incremental_gc_state().phase() == Phase::Stop
}

/// For RTS unit testing only.
#[cfg(not(feature = "ic"))]
static mut TEST_GC_STATE: Option<State> = None;

/// For RTS unit testing only.
#[cfg(not(feature = "ic"))]
pub unsafe fn get_incremental_gc_state() -> &'static mut State {
    let state = TEST_GC_STATE.as_mut().unwrap();
    // Read the statistics to get rid of unused warnings.
    assert!(state.statistics.last_allocations == Bytes(0));
    assert!(state.statistics.max_live == Bytes(0));
    state
}

/// For RTS unit testing only.
#[cfg(not(feature = "ic"))]
pub unsafe fn set_incremental_gc_state(state: Option<State>) {
    TEST_GC_STATE = state;
}

/// Free memory that an allocation has to leave to the GC.
pub enum GcReserve {
    /// GC increments and queries can use all memory.
    None,
    /// Callbacks only leave a minimum. The IC does not enforce the memory limit there.
    Callback,
    /// Upgrades also leave the minimum. The IC enforces the memory limit at the end.
    Upgrade,
    /// Updates and the first initialization leave enough for a GC run to start and finish.
    Full,
}

#[cfg(feature = "ic")]
pub(crate) unsafe fn required_gc_reserve() -> GcReserve {
    if RUNNING_GC_INCREMENT {
        return GcReserve::None;
    }
    match crate::memory::ic::gc_reserve_level() {
        0 => GcReserve::None,
        1 => GcReserve::Callback,
        2 => GcReserve::Upgrade,
        _ => GcReserve::Full,
    }
}
