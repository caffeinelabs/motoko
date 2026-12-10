//! Orthogonal persistence support
//!
//! Persistent metadata table, located at 6MB, in the static partition space.

pub mod compatibility;

use motoko_rts_macros::ic_mem_fn;

use crate::gc::incremental::mark_stack::MarkStack;
use crate::{
    barriers::write_with_barrier,
    constants::{KB, MB},
    gc::incremental::{
        State, StoreCounts, StorePartitions, get_partitioned_heap,
        partitioned_heap::{PARTITION_SIZE, allocate_initial_memory},
    },
    memory::{Memory, alloc_blob},
    persistence::compatibility::memory_compatible,
    region::{
        LEGACY_VERSION_NO_STABLE_MEMORY, LEGACY_VERSION_REGIONS, LEGACY_VERSION_SOME_STABLE_MEMORY,
        VERSION_GRAPH_COPY_NO_REGIONS, VERSION_GRAPH_COPY_REGIONS,
        VERSION_GRAPH_COPY_V1_NO_REGIONS, VERSION_GRAPH_COPY_V1_REGIONS,
        VERSION_GRAPH_COPY_V2_NO_REGIONS, VERSION_GRAPH_COPY_V2_REGIONS,
        VERSION_STABLE_HEAP_NO_REGIONS, VERSION_STABLE_HEAP_REGIONS,
    },
    rts_trap_with,
    stable_mem::read_persistence_version,
    types::{Bytes, NULL_POINTER, TAG_BLOB_B, Value},
};

use self::compatibility::TypeDescriptor;

const FINGERPRINT: [char; 32] = [
    'M', 'O', 'T', 'O', 'K', 'O', ' ', 'O', 'R', 'T', 'H', 'O', 'G', 'O', 'N', 'A', 'L', ' ', 'P',
    'E', 'R', 'S', 'I', 'S', 'T', 'E', 'N', 'C', 'E', ' ', '6', '4',
];
const VERSION: usize = 1;
/// The `Value` representation in the default-initialized Wasm memory.
/// The GC ignores this value since it is a scalar representation.
const DEFAULT_VALUE: Value = Value::from_scalar(0);

/// The persistent metadata stored at the defined location `METADATA_ADDRESS` in memory.
/// Use a long-term representation by relying on C layout.
/// The `Value` references belong to the GC root set and require forwarding pointer resolution.
#[repr(C)]
struct PersistentMetadata {
    /// Predefined character sequence in the memory to double check the orthogonal persistence mode.
    fingerprint: [char; 32],
    /// Version of the orthogonal persistence. To be increased on every persistent memory layout modification.
    version: usize,
    /// Reference to the stable sub-record of the actor, comprising all stable actor fields. Set before upgrade.
    /// Constitutes a GC root and requires pointer forwarding.
    stable_actor: Value,
    /// Reference to the stable type descriptor, serving for heap compatibility checks on upgrades.
    /// The blob in the descriptor serves as a GC root and requires pointer forwarding.
    stable_type: TypeDescriptor,
    /// The state of the incremental GC including the partitioned heap description.
    /// The GC continues work after upgrades.
    incremental_gc_state: State,
    /// Upgrade performance statistics: Total number of instructions consumed by the last upgrade.
    upgrade_instructions: u64,
    /// A Value representing a pointer to a MarkStack object
    /// used to collect weak references during the GC marking phase.
    weak_ref_registry: Value,
    /// Dedup metadata object. The dedup metadata object is an implementation of a hash table
    /// which works like an array of a fixed size, and for collisions we have a linked list.
    /// The implementation is done in the Motoko prelude file internals.mo, so it is entirely user-space.
    /// We keep a pointer to this here so that we can keep if alive across upgrades.
    /// To keep the dedup table live, we need to add it to roots as well.
    dedup_table: Value,
    /// Migration function list. This is an RTS root that holds the head of a linked list of the the names (strings) of the migration functions.
    /// This is for the purpose of multi-migration tracking such that a single migration function
    /// cannot be executed multiple times, removing the risk of data loss.
    migration_functions: Value,
    /// The word in which earlier runtimes kept the address of a native-table store of an older
    /// layout. This runtime leaves it as it is: such a store is ignored, never misread, and its
    /// partitions stay taken.
    former_native_store: usize,
    /// The word in which earlier runtimes kept the address of a store whose memory ended at
    /// 64 GiB. This runtime leaves it as it is, as `former_native_store`.
    former_native_store_64: usize,
    /// The count of native tables the canister has made, from a start `nt_create` takes from the
    /// time while the count is 0. Each table's id holds the count before it, so no table's id
    /// equals an earlier table's, also once the store is gone and built again, and after an
    /// upgrade by graph copy, which carries the count. An upgrade from a runtime without it reads
    /// 0, as below.
    native_tables_made: u64,
    /// Address of the first state page of the native-table store whose memory ends at 500 GiB, 0
    /// while no store exists; a store of another size has another layout and needs another word.
    /// Every runtime has this field, also one without native tables, so a canister keeps its
    /// tables when it switches runtimes across upgrades. The version is unchanged: an upgrade
    /// from a runtime without the field reads 0, since the metadata reserve is zero there. It is
    /// the last field.
    native_store: usize,
}

/// Location of the persistent metadata. Prereserved and fixed forever.
const METADATA_ADDRESS: usize = 4 * MB + 512 * KB;
/// The reserved maximum size of the metadata, contains a reserve for future extension of the metadata.
const METADATA_RESERVE: usize = 512 * KB;

pub const HEAP_START: usize = METADATA_ADDRESS + METADATA_RESERVE;

const _: () = assert!(core::mem::size_of::<PersistentMetadata>() <= METADATA_RESERVE);

impl PersistentMetadata {
    fn get() -> *mut Self {
        METADATA_ADDRESS as *mut Self
    }

    unsafe fn is_initialized(self: *mut Self) -> bool {
        // Wasm memory is zero-initialized according to the Wasm specification.
        let initialized = (*self).version != 0;
        assert!(
            initialized
                || (*self).fingerprint == ['\0'; 32]
                    && (*self).stable_actor == DEFAULT_VALUE
                    && (*self).stable_type.is_default()
        );
        initialized
    }

    unsafe fn check_version(self: *const Self) {
        if (*self).version != VERSION {
            panic!(
                "Incompatible persistent memory version: {} instead of {}.",
                (*self).version,
                VERSION
            );
        }
    }

    unsafe fn initialize<M: Memory>(self: *mut Self) {
        use crate::gc::incremental::IncrementalGC;
        (*self).fingerprint = FINGERPRINT;
        (*self).version = VERSION;
        (*self).stable_actor = DEFAULT_VALUE;
        (*self).stable_type = TypeDescriptor::default();
        (*self).incremental_gc_state = IncrementalGC::<M>::initial_gc_state(HEAP_START);
        (*self).upgrade_instructions = 0;
        // Initialize the weak reference registry as the null pointer.
        (*self).weak_ref_registry = NULL_POINTER;
        // Initialize the dedup table as the null pointer.
        (*self).dedup_table = NULL_POINTER;
        // Initialize the migration functions list as the null pointer.
        (*self).migration_functions = NULL_POINTER;
        (*self).former_native_store = 0;
        (*self).former_native_store_64 = 0;
        (*self).native_tables_made = 0;
        (*self).native_store = 0;
    }
}

/// Initialize fresh persistent memory after the canister installation or reuse
/// the persistent memory on a canister upgrade if enhanced orthogonal persistence
/// is active. For graph-copy-based destabilization, the memory is reinitialized.
pub unsafe fn initialize_memory<M: Memory>() {
    allocate_initial_memory(Bytes(HEAP_START));
    let metadata = PersistentMetadata::get();
    if use_enhanced_orthogonal_persistence() && metadata.is_initialized() {
        metadata.check_version();
        // Explicit migration from a version of the RTS without weak reference support.
        if (*metadata).weak_ref_registry.get_raw() == 0 {
            // This is the first upgrade from a version of the RTS without weak reference
            // support. We need to initialize the weak reference registry to NULL_POINTER.
            (*metadata).weak_ref_registry = NULL_POINTER;
        }
        // Explicit migration from a version of the RTS without dedup table support.
        if (*metadata).dedup_table.get_raw() == 0 {
            // This is the first upgrade from a version of the RTS without dedup table support.
            // We need to initialize the dedup table to NULL_POINTER.
            (*metadata).dedup_table = NULL_POINTER;
        }
        // Explicit migration from a version of the RTS without migration functions support.
        if (*metadata).migration_functions.get_raw() == 0 {
            // This is the first upgrade from a version of the RTS without migration functions support.
            // We need to initialize the migration functions array to NULL_POINTER.
            (*metadata).migration_functions = NULL_POINTER;
        }
    } else {
        metadata.initialize::<M>();
    }
}

unsafe fn use_enhanced_orthogonal_persistence() -> bool {
    match read_persistence_version() {
        VERSION_STABLE_HEAP_NO_REGIONS | VERSION_STABLE_HEAP_REGIONS => true,
        VERSION_GRAPH_COPY_NO_REGIONS
        | VERSION_GRAPH_COPY_REGIONS
        | VERSION_GRAPH_COPY_V1_NO_REGIONS
        | VERSION_GRAPH_COPY_V1_REGIONS
        | VERSION_GRAPH_COPY_V2_NO_REGIONS
        | VERSION_GRAPH_COPY_V2_REGIONS
        | LEGACY_VERSION_NO_STABLE_MEMORY
        | LEGACY_VERSION_SOME_STABLE_MEMORY
        | LEGACY_VERSION_REGIONS => false,
        _ => rts_trap_with("Unsupported persistence version"),
    }
}

/// Returns the availability of the stable actor record (false on (re-)install, true on upgrade)
#[unsafe(no_mangle)]
pub unsafe extern "C" fn has_stable_actor() -> bool {
    let metadata = PersistentMetadata::get();
    !((*metadata).stable_actor.forward_if_possible() == DEFAULT_VALUE)
}

/// Returns the stable sub-record of the actor of the upgraded canister version.
/// Returns scalar 0 if no actor is stored after on a fresh memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn load_stable_actor() -> Value {
    let metadata = PersistentMetadata::get();
    (*metadata).stable_type.assert_initialized();
    (*metadata).stable_actor.forward_if_possible()
}

/// Save the stable sub-record, the stable variables, of a canister before an upgrade.
#[ic_mem_fn]
pub unsafe fn save_stable_actor<M: Memory>(mem: &mut M, actor: Value) {
    assert!(actor != DEFAULT_VALUE);
    let metadata: *mut PersistentMetadata = PersistentMetadata::get();
    (*metadata).stable_type.assert_initialized();
    let location = &mut (*metadata).stable_actor as *mut Value;
    write_with_barrier(mem, location, actor);
}

/// Free the stable actor sub-record after a completed upgrade.
/// Allow garbage collection for unused stable variables that are no longer declared
/// in the new program version.
#[ic_mem_fn]
pub unsafe fn free_stable_actor<M: Memory>(mem: &mut M) {
    let metadata: *mut PersistentMetadata = PersistentMetadata::get();
    let location = &mut (*metadata).stable_actor as *mut Value;
    write_with_barrier(mem, location, DEFAULT_VALUE);
}

/// GC root pointer required for GC marking and updating.
pub(crate) unsafe fn stable_actor_location() -> *mut Value {
    let metadata = PersistentMetadata::get();
    &mut (*metadata).stable_actor as *mut Value
}

/// Determine whether an object contains a specific field.
/// Used for upgrading to an actor with additional stable fields.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn contains_field(actor: Value, field_hash: usize) -> bool {
    use crate::constants::WORD_SIZE;

    let object = actor.as_object();
    let hash_blob = (*object).hash_blob.as_blob();
    assert_eq!(hash_blob.len().as_usize() % WORD_SIZE, 0);
    let number_of_fields = hash_blob.len().as_usize() / WORD_SIZE;
    let mut current_address = hash_blob.payload_const() as usize;
    for _ in 0..number_of_fields {
        let hash_address = current_address as *mut usize;
        let hash_value = *hash_address;
        // The hash sequence is sorted: Stop when the hash matches or cannot exist.
        if hash_value >= field_hash {
            return hash_value == field_hash;
        }
        current_address += WORD_SIZE;
    }
    false
}

unsafe fn update_stable_type<M: Memory>(
    mem: &mut M,
    new_candid_data: Value,
    new_type_offsets: Value,
    check_compatibility: bool,
) {
    assert_eq!(new_candid_data.tag(), TAG_BLOB_B);
    assert_eq!(new_type_offsets.tag(), TAG_BLOB_B);
    let mut new_type = TypeDescriptor::new(new_candid_data, new_type_offsets);
    let metadata = PersistentMetadata::get();
    let old_type = &mut (*metadata).stable_type;
    if check_compatibility
        && !old_type.is_default()
        && !memory_compatible(mem, old_type, &mut new_type)
    {
        rts_trap_with("Memory-incompatible program upgrade");
    }
    (*metadata).stable_type.assign(mem, &new_type);
}

/// Restore the old stable type from graph-copy stabilization metadata into
/// the freshly initialized persistent metadata so that `register_stable_type`
/// can check compatibility when the migration chain runs after destabilization.
pub unsafe fn restore_stable_type<M: Memory>(mem: &mut M, old_type: &TypeDescriptor) {
    let metadata = PersistentMetadata::get();
    (*metadata).stable_type.assign(mem, old_type);
}

/// Register the stable actor type on canister initialization and upgrade.
/// The type is stored in the persistent metadata memory for later retrieval on canister upgrades.
/// On an upgrade, the memory compatibility between the new and existing stable type is checked.
/// The `new_type` value points to a blob encoding the new stable actor type.
#[ic_mem_fn]
pub unsafe fn register_stable_type<M: Memory>(
    mem: &mut M,
    new_candid_data: Value,
    new_type_offsets: Value,
) {
    update_stable_type(mem, new_candid_data, new_type_offsets, true);
}

/// Update the stable actor type without compatibility checks.
/// The type is stored in the persistent metadata memory for later retrieval on canister upgrades.
/// The `new_type` value points to a blob encoding the new stable actor type.
#[ic_mem_fn]
pub unsafe fn assign_stable_type<M: Memory>(
    mem: &mut M,
    new_candid_data: Value,
    new_type_offsets: Value,
) {
    update_stable_type(mem, new_candid_data, new_type_offsets, false);
}

pub(crate) unsafe fn stable_type_descriptor() -> &'static mut TypeDescriptor {
    let metadata = PersistentMetadata::get();
    &mut (*metadata).stable_type
}

pub(crate) unsafe fn get_incremental_gc_state() -> &'static mut State {
    let metadata = PersistentMetadata::get();
    &mut (*metadata).incremental_gc_state
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn get_upgrade_instructions() -> u64 {
    let metadata = PersistentMetadata::get();
    (*metadata).upgrade_instructions
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn set_upgrade_instructions(instructions: u64) {
    let metadata = PersistentMetadata::get();
    (*metadata).upgrade_instructions = instructions;
}

/// Only used in WASI mode: Get a static temporary print buffer that resides in 32-bit address range.
/// This buffer has a fix length of 512 bytes, and resides at the end of the metadata reserve.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn buffer_in_32_bit_range() -> usize {
    use crate::types::size_of;

    const BUFFER_SIZE: usize = 512;
    assert!(size_of::<PersistentMetadata>().to_bytes().as_usize() + BUFFER_SIZE < METADATA_RESERVE);
    METADATA_ADDRESS + METADATA_RESERVE - BUFFER_SIZE
}

/// Accessor method for the weak reference registry.
pub(crate) unsafe fn get_weak_ref_registry<M: Memory>(mem: &mut M) -> &'static mut MarkStack {
    debug_assert!((*PersistentMetadata::get()).weak_ref_registry.get_raw() != 0);

    // Lazy initialization of the weak reference registry.
    if is_weak_ref_registry_null() {
        // This can be run during an increment from a version of the RTS without weak reference
        // support. In this case, the weak reference registry is NULL_POINTER (see the initial migration
        // in function `initialize_memory`).
        // We need to properly initialize it so that it can be used if needed.
        // Also certain assertions in the weak reference code rely on an existing
        // weak reference registry on which we can call is_empty().
        initialize_weak_ref_registry(mem);
    }

    let metadata = PersistentMetadata::get();
    let registry_value = (*metadata).weak_ref_registry;
    let markstack_ptr = registry_value.get_ptr() as *mut MarkStack;
    &mut *markstack_ptr
}

/// Initialize the weak reference registry in persistent metadata.
unsafe fn initialize_weak_ref_registry<M: Memory>(mem: &mut M) {
    debug_assert!((*PersistentMetadata::get()).weak_ref_registry == NULL_POINTER);
    // Allocate a pointer to a MarkStack object explicitly on the heap, through a blob.
    // No barrier needed, the lifetime of the whole weak reference registry
    // is just during the GC marking phase. After this it can be garbage collected.
    // Every GC phase will reinitialize the weak reference registry.
    let markstack_blob = alloc_blob(mem, TAG_BLOB_B, Bytes(size_of::<MarkStack>()));
    let markstack_ptr = markstack_blob.as_blob_mut() as *mut MarkStack;
    // Initialize the MarkStack object inside this pointer.
    *markstack_ptr = MarkStack::new(mem);

    let metadata = PersistentMetadata::get();
    // Barrier is not needed here, as object is transitional and
    // thus marking of previous weak ref object is not needed.
    (*metadata).weak_ref_registry = Value::from_ptr(markstack_ptr as usize);
}

/// Clear the weak reference registry in persistent metadata.
/// This is done only after the marking phase is finished.
pub(crate) unsafe fn clear_weak_ref_registry() {
    let metadata = PersistentMetadata::get();
    (*metadata).weak_ref_registry = NULL_POINTER;
}

/// Check if the weak reference registry is NULL_POINTER.
unsafe fn is_weak_ref_registry_null() -> bool {
    let metadata = PersistentMetadata::get();
    // Barrier is not needed here, as object is transitional and
    // thus marking of previous weak ref object is not needed.
    (*metadata).weak_ref_registry == NULL_POINTER
}

/// Accessor method for the dedup table.
pub(crate) unsafe fn get_dedup_table_ptr() -> &'static mut Value {
    let metadata = PersistentMetadata::get();
    &mut (*metadata).dedup_table
}

/// Setter method for the dedup table.
pub(crate) unsafe fn set_dedup_table_ptr<M: Memory>(mem: &mut M, dedup_table: Value) {
    let metadata = PersistentMetadata::get();
    // Use barrier in case the dedup table is set during a GC phase.
    write_with_barrier(mem, &mut (*metadata).dedup_table, dedup_table);
}

/// Accessor method for the migration functions list.
pub(crate) unsafe fn get_migration_functions_ptr() -> &'static mut Value {
    let metadata = PersistentMetadata::get();
    &mut (*metadata).migration_functions
}

/// Setter method for the migration functions list.
pub(crate) unsafe fn set_migration_functions_ptr<M: Memory>(
    mem: &mut M,
    migration_functions: Value,
) {
    let metadata = PersistentMetadata::get();
    // Use barrier in case the migration functions list is set during a GC phase.
    write_with_barrier(
        mem,
        &mut (*metadata).migration_functions,
        migration_functions,
    );
}

/// Whether a store that an earlier runtime wrote, which this one ignores, still holds tables.
pub unsafe fn former_native_store() -> bool {
    let metadata = PersistentMetadata::get();
    (*metadata).former_native_store != 0 || (*metadata).former_native_store_64 != 0
}

/// The persistent word that holds the native-table store's first state page.
pub unsafe fn native_store_location() -> &'static mut usize {
    let metadata = PersistentMetadata::get();
    &mut (*metadata).native_store
}

/// The persistent count of native tables the canister has made.
pub unsafe fn native_tables_made() -> &'static mut u64 {
    let metadata = PersistentMetadata::get();
    &mut (*metadata).native_tables_made
}

/// Drops the native-table store whose state page `store` names, when one exists: every store
/// partition goes back to the heap, and `store` becomes 0. It reads only the state page's
/// partition bits, which follow its counts in every runtime, and copies them first: the state page
/// lies in the first store partition, which goes back with the others.
pub unsafe fn drop_native_store(store: &mut usize) {
    if *store == 0 {
        return;
    }
    let bits = *((*store as *const StoreCounts).add(1) as *const StorePartitions);
    let heap = get_partitioned_heap();
    for (word, &bits) in bits.iter().enumerate() {
        let mut bits = bits;
        while bits != 0 {
            let index = word * 64 + bits.trailing_zeros() as usize;
            bits &= bits - 1;
            heap.free_store_partition(index * PARTITION_SIZE);
        }
    }
    *store = 0;
}

/// At the end of an install or upgrade, after the migration: drops the native-table store, when
/// one exists. A program that links this runtime, without native tables, has no field that holds
/// a table; the runtime with native tables frees only the tables no such field holds.
#[cfg(not(feature = "native_table"))]
#[ic_mem_fn]
pub unsafe fn free_unheld_tables<M: Memory>(_mem: &mut M, _ids: Value) {
    drop_native_store(native_store_location());
}
