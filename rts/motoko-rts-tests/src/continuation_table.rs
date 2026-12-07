use std::array::from_fn;

use crate::memory::{initialize_test_memory, reset_test_memory};

use motoko_rts::continuation_table::{
    continuation_count, peek_future_continuation, recall_continuation, remember_continuation,
};
use motoko_rts::memory::{alloc_array, alloc_blob};
use motoko_rts::types::{Bytes, TAG_ARRAY_T, TAG_BLOB_B, Value};

pub unsafe fn test() {
    println!("Testing continuation table ...");

    assert_eq!(continuation_count(), 0);

    const N: usize = 2000; // >256, to exercise `double_continuation_table`

    let mut heap = initialize_test_memory();

    let pointers: [Value; N] = from_fn(|_| alloc_blob(&mut heap, TAG_BLOB_B, Bytes(0)));

    let mut references: [usize; N] = [0; N];
    for i in 0..N {
        references[i] = remember_continuation(&mut heap, pointers[i]);
        assert_eq!(continuation_count(), i + 1);
    }

    for i in 0..N / 2 {
        let c = recall_continuation(&mut heap, references[i]);
        assert_eq!(c.get_ptr(), pointers[i].get_ptr());
        assert_eq!(continuation_count(), N - i - 1);
    }

    for i in 0..N / 2 {
        references[i] = remember_continuation(&mut heap, pointers[i]);
        assert_eq!(continuation_count(), N / 2 + i + 1);
    }

    for i in (0..N).rev() {
        assert_eq!(
            recall_continuation(&mut heap, references[i]).get_ptr(),
            pointers[i].get_ptr(),
        );
        assert_eq!(continuation_count(), i);
    }

    // A self-send entry is a 4-tuple with the future in its last slot.
    // Peeking hands out the future once and clears the slot.
    let future = alloc_blob(&mut heap, TAG_BLOB_B, Bytes(0));
    let entry = alloc_array(&mut heap, TAG_ARRAY_T, 4);
    for i in 0..3 {
        entry.as_array().set_raw(i, Value::from_scalar(0));
    }
    entry.as_array().set_raw(3, future);
    let idx = remember_continuation(&mut heap, entry);
    assert_eq!(
        peek_future_continuation(&mut heap, idx).get_ptr(),
        future.get_ptr()
    );
    assert!(entry.as_array().get(3).is_scalar());
    assert_eq!(continuation_count(), 1);
    assert_eq!(
        recall_continuation(&mut heap, idx).get_ptr(),
        entry.get_ptr()
    );
    assert_eq!(continuation_count(), 0);

    reset_test_memory();
}
