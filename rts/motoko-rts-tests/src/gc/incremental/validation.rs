use motoko_rts::{
    gc::incremental::{
        IncrementalGC,
        array_slicing::slice_array,
        mark_stack::{MarkStack, STACK_TABLE_CAPACITY},
        partitioned_heap::PARTITION_SIZE,
        roots::validation::{
            DEDUP_TABLE_LENGTH, copy_migration_list, find_malformed_migration, is_dedup_table,
        },
        set_incremental_gc_state,
    },
    memory::{alloc_array, alloc_blob},
    types::{
        Array, Bytes, NULL_POINTER, Obj, TAG_ARRAY_I, TAG_ARRAY_M, TAG_ARRAY_T, TAG_BLOB_B,
        TAG_BLOB_T, Tag, Value,
    },
};

use super::partitioned_heap::PartitionedTestHeap;

pub unsafe fn test() {
    println!("  Testing validation of metadata slots...");
    let mut heap = PartitionedTestHeap::new(2 * PARTITION_SIZE);
    let state = IncrementalGC::<PartitionedTestHeap>::initial_gc_state(heap.heap_base());
    set_incremental_gc_state(Some(state));
    test_leftover_values(&mut heap);
    test_dedup_table(&mut heap);
    test_mark_stack(&mut heap);
    test_migration_list(&mut heap);
    test_cut_migration_list(&mut heap);
    set_incremental_gc_state(None);
}

/// Values that are neither a dedup table, nor a mark stack, nor a migration list.
unsafe fn leftover_values(heap: &mut PartitionedTestHeap) -> Vec<Value> {
    let blob = heap.allocate_blob(1024);
    let payload = blob.as_blob_mut().payload_addr() as usize;
    for offset in 0..1024 {
        *(payload as *mut u8).add(offset) = offset as u8;
    }
    let blob_end = heap.heap_pointer();
    // Beyond all allocations of the test.
    let free_space = blob_end + PARTITION_SIZE / 4;
    let mut values: Vec<Value> = [
        0,
        1,
        2,
        42,
        0x0040_1234_0051_0002,
        usize::MAX,
        usize::MAX - 1,
    ]
    .into_iter()
    .map(Value::from_raw)
    .collect();
    values.push(NULL_POINTER);
    for address in [
        8,
        heap.heap_base() - 8,
        free_space,
        free_space + 8,
        heap.heap_base() + PARTITION_SIZE,
        heap.heap_base() + 1024 * PARTITION_SIZE,
        1 << 62,
        blob.get_ptr(),
        blob.get_ptr() + 2,
        blob.get_ptr() + 8,
        payload,
        blob_end - 8,
    ] {
        values.push(Value::from_ptr(address));
    }
    values
}

unsafe fn test_leftover_values(heap: &mut PartitionedTestHeap) {
    for value in leftover_values(heap) {
        assert!(!is_dedup_table(&heap.inner, value));
        assert!(!MarkStack::is_valid(&heap.inner, value));
        assert!(sanitized(heap, value) == NULL_POINTER);
    }
}

unsafe fn test_dedup_table(heap: &mut PartitionedTestHeap) {
    let table = allocate_array(heap, TAG_ARRAY_M, &[NULL_POINTER; DEDUP_TABLE_LENGTH]);
    assert!(is_dedup_table(&heap.inner, table));
    assert!(!MarkStack::is_valid(&heap.inner, table));

    // The GC visits the table in slices, potentially across multiple messages.
    let array = table.get_ptr() as *mut Array;
    while slice_array(array) < DEDUP_TABLE_LENGTH {
        assert_ne!((*array).header.tag, TAG_ARRAY_M);
        assert!(is_dedup_table(&heap.inner, table));
    }
    assert_eq!((*array).header.tag, TAG_ARRAY_M);

    let copy = allocate_array(heap, TAG_ARRAY_M, &[NULL_POINTER; DEDUP_TABLE_LENGTH]);
    set_forward(table, copy);
    assert!(is_dedup_table(&heap.inner, table));
    for value in leftover_values(heap) {
        set_forward(table, value);
        assert!(!is_dedup_table(&heap.inner, table));
    }
    set_forward(table, copy);
    set_forward(copy, table);
    assert!(!is_dedup_table(&heap.inner, table));

    let immutable = allocate_array(heap, TAG_ARRAY_I, &[NULL_POINTER; DEDUP_TABLE_LENGTH]);
    assert!(!is_dedup_table(&heap.inner, immutable));
    let short = allocate_array(heap, TAG_ARRAY_M, &[NULL_POINTER; DEDUP_TABLE_LENGTH - 1]);
    assert!(!is_dedup_table(&heap.inner, short));
    // The payload would exceed the occupied heap.
    (*(short.get_ptr() as *mut Array)).len = DEDUP_TABLE_LENGTH;
    assert!(!is_dedup_table(&heap.inner, short));
}

unsafe fn test_mark_stack(heap: &mut PartitionedTestHeap) {
    // Same representation as the weak reference registry.
    let registry = alloc_blob(heap, TAG_BLOB_B, Bytes(size_of::<MarkStack>()));
    let stack = registry.get_ptr() as *mut MarkStack;
    *stack = MarkStack::new(heap);
    assert!(MarkStack::is_valid(&heap.inner, registry));
    for _ in 0..STACK_TABLE_CAPACITY + 1 {
        (*stack).push(heap, registry);
        assert!(MarkStack::is_valid(&heap.inner, registry));
    }
    while !(*stack).is_empty() {
        (*stack).pop();
        assert!(MarkStack::is_valid(&heap.inner, registry));
    }
    let top = (registry.get_ptr() as *mut usize).add(1);
    *top = STACK_TABLE_CAPACITY + 1;
    assert!(!MarkStack::is_valid(&heap.inner, registry));
    *top = 0;
    for value in leftover_values(heap) {
        *(registry.get_ptr() as *mut usize) = value.get_raw().wrapping_add(1);
        assert!(!MarkStack::is_valid(&heap.inner, registry));
    }
}

unsafe fn test_migration_list(heap: &mut PartitionedTestHeap) {
    let mut list = NULL_POINTER;
    let mut nodes = vec![];
    for length in 0..10 {
        let name = alloc_blob(heap, TAG_BLOB_T, Bytes(length));
        list = allocate_array(heap, TAG_ARRAY_T, &[name, list]);
        nodes.push(list);
        assert!(sanitized(heap, list) == list);
        assert_eq!(list_length(list), length + 1);
    }

    // Relocated name and nodes.
    let name = nodes[5].as_array().get(0);
    set_forward(name, alloc_blob(heap, TAG_BLOB_T, Bytes(5)));
    for node in [nodes[3], nodes[9]] {
        let array = node.as_array();
        let copy = allocate_array(heap, TAG_ARRAY_T, &[array.get(0), array.get(1)]);
        set_forward(node, copy);
    }
    assert!(sanitized(heap, list) == list);
    assert_eq!(list_length(list), 10);
}

unsafe fn test_cut_migration_list(heap: &mut PartitionedTestHeap) {
    let name = alloc_blob(heap, TAG_BLOB_T, Bytes(3));
    for leftover in leftover_values(heap) {
        // Migrations that have been registered on top of a leftover value are retained.
        let first = allocate_array(heap, TAG_ARRAY_T, &[name, NULL_POINTER]);
        set_raw(first, 1, leftover);
        let second = allocate_array(heap, TAG_ARRAY_T, &[name, first]);
        let retained = sanitized(heap, second);
        assert_eq!(list_length(retained), 2);
        assert!(retained.as_array().get(0) == name);
        assert!(retained.as_array().get(1).as_array().get(0) == name);
        // The original nodes are unchanged, since they could be user data.
        assert!(second.as_array().get(1) == first);
        assert!(first.as_array().get(1) == leftover);

        let unnamed = allocate_array(heap, TAG_ARRAY_T, &[NULL_POINTER, NULL_POINTER]);
        set_raw(unnamed, 0, leftover);
        assert!(sanitized(heap, unnamed) == NULL_POINTER);
    }
    let elements = [name, NULL_POINTER, NULL_POINTER];
    for malformed in [
        allocate_array(heap, TAG_ARRAY_I, &elements[..2]),
        allocate_array(heap, TAG_ARRAY_T, &elements[..1]),
        allocate_array(heap, TAG_ARRAY_T, &elements),
    ] {
        assert!(sanitized(heap, malformed) == NULL_POINTER);
    }

    let cycle = allocate_array(heap, TAG_ARRAY_T, &[name, NULL_POINTER]);
    set_raw(cycle, 1, cycle);
    assert!(sanitized(heap, cycle) == NULL_POINTER);

    (*name.as_blob_mut()).len = Bytes(usize::MAX);
    let oversized = allocate_array(heap, TAG_ARRAY_T, &[name, NULL_POINTER]);
    assert!(sanitized(heap, oversized) == NULL_POINTER);
}

unsafe fn sanitized(heap: &mut PartitionedTestHeap, list: Value) -> Value {
    match find_malformed_migration(&heap.inner, list) {
        Some(length) => copy_migration_list(heap, list, length),
        None => list,
    }
}

unsafe fn list_length(mut list: Value) -> usize {
    let mut length = 0;
    while list != NULL_POINTER {
        length += 1;
        list = list.as_array().get(1);
    }
    length
}

unsafe fn allocate_array(heap: &mut PartitionedTestHeap, tag: Tag, elements: &[Value]) -> Value {
    let array = alloc_array(heap, tag, elements.len());
    for (index, element) in elements.iter().enumerate() {
        set_raw(array, index, *element);
    }
    array
}

unsafe fn set_raw(array: Value, index: usize, value: Value) {
    (array.get_ptr() as *mut Array).set_raw(index, value);
}

unsafe fn set_forward(object: Value, target: Value) {
    (*(object.get_ptr() as *mut Obj)).forward = target;
}
