pub mod array_slicing;
pub mod mark_bitmap;
pub mod mark_stack;
pub mod partitioned_heap;
pub mod roots;
pub mod sort;
pub mod text_iter;
pub mod time;
pub mod validation;

pub fn test() {
    println!("Testing incremental GC ...");
    unsafe {
        array_slicing::test();
        mark_bitmap::test();
        mark_stack::test();
        partitioned_heap::test();
        sort::test();
        roots::test();
        text_iter::test();
        time::test();
        validation::test();
    }
}
