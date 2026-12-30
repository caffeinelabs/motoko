//! The implementation of the Text type in Motoko
//!
//! One main goal of this datastructure (inspired by ropes and similar) is to support constant time
//! concatenation, by having a dedicated heap object for the concatenation of two strings.
//!
//! The first goal was to wire up this Rust code with the RTS that encapsulates the internals of
//! strings.
//!
//! This encapsulation is not complete (and likely never will)
//!  * the compiler needs to emit static text literals,
//!  * the garbage collector needs to know some of the internals.
//!
//! In a subsequent step, the actual concatenation node has been introduced.
//!
//! From here on, there are stretch goals like:
//!  - maybe rebalancing

// Layout of a concat node:
//
// ┌────────────┬─────────┬───────┬───────┐
// │ obj header │ n_bytes │ text1 │ text2 │
// └────────────┴─────────┴───────┴───────┘
//
// The object header includes tag (`TAG_CONCAT`) and forwarding pointer.
// Note that `CONCAT_LEN` and `BLOB_LEN` are identical, so no need to check the tag to know the
// size of the text.

use crate::barriers::allocation_barrier;
use crate::mem_utils::memcpy_bytes;
use crate::memory::{Memory, alloc_blob};
use crate::rts_trap_with;
use crate::types::{Blob, Bytes, Concat, TAG_BLOB_T, TAG_CONCAT, Value, size_of};

use alloc::string::String;
use core::cmp::{Ordering, min};
use core::mem::MaybeUninit;
use core::{slice, str};

use crate::libc_declarations::memcmp;

use motoko_rts_macros::ic_mem_fn;

const MAX_STR_SIZE: Bytes<usize> = Bytes((1 << (usize::BITS - 2)) - 1);

// Strings smaller than this must be blobs
// Make this MAX_STR_SIZE to disable the use of ropes completely, e.g. for debugging
const MIN_CONCAT_SIZE: Bytes<usize> = Bytes(9);

// Note: Post allocation barrier needs to be applied after initilization.
unsafe fn alloc_text_blob<M: Memory>(mem: &mut M, size: Bytes<usize>) -> Value {
    if size > MAX_STR_SIZE {
        rts_trap_with("alloc_text_blob: Text too large");
    }
    alloc_blob(mem, TAG_BLOB_T, size)
}

#[ic_mem_fn]
pub unsafe fn text_of_ptr_size<M: Memory>(mem: &mut M, buf: *const u8, n: Bytes<usize>) -> Value {
    let blob = alloc_text_blob(mem, n);
    let payload_addr = blob.as_blob_mut().payload_addr();
    memcpy_bytes(payload_addr as usize, buf as usize, n);
    allocation_barrier(blob)
}

pub unsafe fn text_of_str<M: Memory>(mem: &mut M, s: &str) -> Value {
    text_of_ptr_size(mem, s.as_ptr(), Bytes(s.len()))
}

#[ic_mem_fn]
pub unsafe fn text_concat<M: Memory>(mem: &mut M, s1: Value, s2: Value) -> Value {
    let blob1_len = text_size(s1);
    let blob2_len = text_size(s2);

    if blob1_len == Bytes(0) {
        return s2;
    }

    if blob2_len == Bytes(0) {
        return s1;
    }

    let new_len = blob1_len + blob2_len;

    // Short texts are copied into a single blob
    if new_len < MIN_CONCAT_SIZE {
        // Because lengths of texts are smaller than MIN_CONCAT_SIZE we know both are blobs so the
        // casts are safe
        let blob1 = s1.as_blob();
        let blob2 = s2.as_blob();

        let r = alloc_text_blob(mem, new_len);
        let r_payload: *mut u8 = r.as_blob_mut().payload_addr();
        memcpy_bytes(
            r_payload as usize,
            blob1.payload_const() as usize,
            blob1_len,
        );
        memcpy_bytes(
            r_payload.add(blob1_len.as_usize()) as usize,
            blob2.payload_const() as usize,
            blob2_len,
        );
        return allocation_barrier(r);
    }

    // Check max size
    if new_len > MAX_STR_SIZE {
        rts_trap_with("text_concat: Text too large");
    }

    // Create concat node
    let r = mem.alloc_words(size_of::<Concat>());
    let r_concat = r.get_ptr() as *mut Concat;
    (*r_concat).header.tag = TAG_CONCAT;
    (*r_concat).header.init_forward(r);
    (*r_concat).n_bytes = new_len;
    (*r_concat).text1 = s1.forward_if_possible();
    (*r_concat).text2 = s2.forward_if_possible();
    allocation_barrier(r)
}

// Leaving breadcrumbs in the destination buffer for which concat node/blob to continue
// serializing
#[repr(packed)]
struct Crumb {
    /// Pointer to the concat node/blob to serialize
    t: Value,
    /// Where to serialize the concat node/blob
    next: *const Crumb,
}

#[unsafe(no_mangle)]
unsafe extern "C" fn text_to_buf(mut s: Value, mut buf: *mut u8) {
    let mut next_crumb: *const Crumb = core::ptr::null();

    loop {
        let s_ptr = s.as_obj();
        if s_ptr.tag() == TAG_BLOB_T {
            let blob = s_ptr.as_blob();
            memcpy_bytes(buf as usize, blob.payload_addr() as usize, blob.len());

            if next_crumb.is_null() {
                return;
            }

            buf = next_crumb as *mut u8;
            s = (*next_crumb).t;
            next_crumb = (*next_crumb).next;
        } else {
            let concat = s_ptr.as_concat();
            let s1 = concat.text1();
            let s2 = concat.text2();

            let s1_len = text_size(s1);
            let s2_len = text_size(s2);

            if s2_len < Bytes(core::mem::size_of::<Crumb>()) {
                // If second string is smaller than size of a crumb just do it directly
                text_to_buf(s2, buf.add(s1_len.as_usize()));
                s = s1;
            } else {
                // Otherwise leave a breadcrumb to the location of the second string
                let new_crumb: *mut Crumb = buf.add(s1_len.as_usize()) as *mut Crumb;
                (*new_crumb).t = s2;
                (*new_crumb).next = next_crumb;
                next_crumb = new_crumb;
                s = s1;
            }
        }
    }
}

// Straighten into contiguous memory, if needed (e.g. for system calls)
#[ic_mem_fn]
pub unsafe fn blob_of_text<M: Memory>(mem: &mut M, s: Value) -> Value {
    let obj = s.as_obj();
    if obj.tag() == TAG_BLOB_T {
        s
    } else {
        let concat = obj.as_concat();
        let r = alloc_text_blob(mem, (*concat).n_bytes);
        text_to_buf(s, r.as_blob_mut().payload_addr());
        allocation_barrier(r)
    }
}

/// Size of the text, in bytes
#[unsafe(no_mangle)]
pub unsafe extern "C" fn text_size(s: Value) -> Bytes<usize> {
    // We don't know whether the string is a blob or concat, but both types have the length in same
    // location so using any of the types to get the length is fine
    // NB. We can't use `s.as_blob()` here as that method checks the tag in debug mode
    s.check_forwarding_pointer();
    (s.forward().get_ptr() as *mut Blob).len()
}

/// A concat node whose left operand a `Leaves` cursor is in
#[derive(Clone, Copy)]
struct Pending {
    concat: Value,
    /// Offset of the node's right operand in the text
    start2: usize,
    /// Number of nodes above this one
    depth: usize,
}

/// Far more than the 2 * log(depth) + 1 nodes that `Leaves::thin_out` keeps.
const MAX_PENDING: usize = 1024;

/// Cursor over the first `end` bytes of a text, leaf by leaf from left to right.
///
/// `pending` is a stack of the nodes whose right operand is still to be read. There can be millions
/// of them, and a stack on the heap would leave that much garbage behind on every comparison. So
/// when the stack is full, `thin_out` drops some nodes, and `advance` finds them again from the
/// next node above them.
///
/// Finding `g` dropped nodes takes `g` steps, but `thin_out` only drops them when the cursor is at
/// least `g` nodes below, and must finish those first. Each node counts for at most log(depth) such
/// gaps, so reading a text takes O(nodes * log(depth)) steps.
struct Leaves {
    /// Unread part of the current leaf
    ptr: *const u8,
    len: usize,
    /// Offset of `ptr` in the text
    pos: usize,
    end: usize,
    pending: *mut Pending,
    n_pending: usize,
}

impl Leaves {
    unsafe fn new(s: Value, end: usize, pending: &mut MaybeUninit<[Pending; MAX_PENDING]>) -> Self {
        let mut leaves = Leaves {
            ptr: core::ptr::null(),
            len: 0,
            pos: 0,
            end,
            pending: pending.as_mut_ptr() as *mut Pending,
            n_pending: 0,
        };
        leaves.descend(s, 0, 0);
        leaves
    }

    /// Consumes `n` bytes of the current leaf. There must be more bytes to read after them.
    unsafe fn advance(&mut self, n: usize) {
        self.ptr = self.ptr.add(n);
        self.len -= n;
        self.pos += n;
        if self.len == 0 {
            self.n_pending -= 1;
            let node = *self.pending.add(self.n_pending);
            let concat = node.concat.as_concat();
            if node.start2 == self.pos {
                self.descend(concat.text2(), self.pos, node.depth + 1);
            } else {
                // Dropped nodes in the left operand come first
                self.n_pending += 1;
                let start = node.start2 - text_size(concat.text1()).as_usize();
                self.descend(concat.text1(), start, node.depth + 1);
            }
        }
    }

    /// Moves to the leaf at `pos`, which must be in the text `s` that starts at `start`.
    unsafe fn descend(&mut self, mut s: Value, mut start: usize, mut depth: usize) {
        loop {
            let obj = s.as_obj();
            if obj.tag() != TAG_CONCAT {
                debug_assert_eq!(obj.tag(), TAG_BLOB_T);
                debug_assert_eq!(start, self.pos);
                let blob = obj.as_blob();
                self.ptr = blob.payload_addr();
                self.len = blob.len().as_usize();
                return;
            }

            let concat = obj.as_concat();
            let start2 = start + text_size(concat.text1()).as_usize();
            if self.pos < start2 {
                if start2 < self.end {
                    self.push(Pending {
                        concat: s,
                        start2,
                        depth,
                    });
                }
                s = concat.text1();
            } else {
                s = concat.text2();
                start = start2;
            }
            depth += 1;
        }
    }

    unsafe fn push(&mut self, node: Pending) {
        if self.n_pending == MAX_PENDING {
            self.thin_out(node.depth);
        }
        *self.pending.add(self.n_pending) = node;
        self.n_pending += 1;
    }

    /// Drops a node if the closest kept node above it is at most twice as far from `depth` as the
    /// next node below it. This keeps at most 2 * log(depth) + 1 nodes.
    #[cold]
    unsafe fn thin_out(&mut self, depth: usize) {
        let mut above = *self.pending;
        let mut n = 1;
        for i in 1..self.n_pending {
            let is_last = i + 1 == self.n_pending;
            if is_last || depth - above.depth > 2 * (depth - (*self.pending.add(i + 1)).depth) {
                above = *self.pending.add(i);
                *self.pending.add(n) = above;
                n += 1;
            }
        }
        self.n_pending = n;
    }
}

/// Compares the first `n` bytes of two texts, which must be at least that long.
unsafe fn text_compare_prefix(s1: Value, s2: Value, mut n: usize) -> i32 {
    if n == 0 {
        return 0;
    }

    let mut pending1 = MaybeUninit::uninit();
    let mut pending2 = MaybeUninit::uninit();
    let mut leaves1 = Leaves::new(s1, n, &mut pending1);
    let mut leaves2 = Leaves::new(s2, n, &mut pending2);

    loop {
        let k = min(n, min(leaves1.len, leaves2.len));
        let cmp = memcmp(leaves1.ptr as *const _, leaves2.ptr as *const _, k);
        n -= k;
        if cmp != 0 || n == 0 {
            return cmp;
        }
        leaves1.advance(k);
        leaves2.advance(k);
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn text_compare(s1: Value, s2: Value) -> isize {
    let n1 = text_size(s1);
    let n2 = text_size(s2);
    let n = min(n1, n2);

    let cmp = if s1.tag() == TAG_BLOB_T && s2.tag() == TAG_BLOB_T {
        memcmp(
            s1.as_blob().payload_const() as *const _,
            s2.as_blob().payload_const() as *const _,
            n.as_usize(),
        )
    } else {
        text_compare_prefix(s1, s2, n.as_usize())
    };

    match cmp.cmp(&0) {
        Ordering::Less => -1,
        Ordering::Greater => 1,
        Ordering::Equal => {
            if n1 > n {
                1
            } else if n2 > n {
                -1
            } else {
                0
            }
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn blob_compare(s1: Value, s2: Value) -> isize {
    let n1 = text_size(s1);
    let n2 = text_size(s2);
    let n = min(n1, n2);

    let payload1 = s1.as_blob().payload_const();
    let payload2 = s2.as_blob().payload_const();
    let cmp = memcmp(payload1 as *const _, payload2 as *const _, n.as_usize()) as isize;

    if cmp == 0 {
        if n1 < n2 {
            -1
        } else if n1 > n2 {
            1
        } else {
            0
        }
    } else {
        cmp
    }
}

/// Length in characters
#[unsafe(no_mangle)]
pub unsafe extern "C" fn text_len(mut text: Value) -> usize {
    let mut n_chars = 0;

    // Recurse only into the smaller operand: it has at most half of the bytes, so the recursion
    // depth is logarithmic in the size of the text, whatever its shape.
    while text.tag() == TAG_CONCAT {
        let concat = text.as_concat();
        let (text1, text2) = (concat.text1(), concat.text2());
        if text_size(text1) < text_size(text2) {
            n_chars += text_len(text1);
            text = text2;
        } else {
            n_chars += text_len(text2);
            text = text1;
        }
    }

    let blob = text.as_blob();
    n_chars
        + str::from_utf8_unchecked(slice::from_raw_parts(
            blob.payload_const() as *const u8,
            blob.len().as_usize(),
        ))
        .chars()
        .count()
}

/// Decodes the character at the pointer. Returns the character, the size via the `size` parameter
pub unsafe fn decode_code_point(s: *const u8, size: *mut usize) -> u32 {
    // 0xxxxxxx
    // 110xxxxx 10xxxxxx
    // 1110xxxx 10xxxxxx 10xxxxxx
    // 11110xxx 10xxxxxx 10xxxxxx 10xxxxxx

    let (size, mut value) = {
        let leading_ones = (*s).leading_ones() as usize;
        if leading_ones == 0 {
            *size = 1;
            return *s as u32;
        } else {
            *size = leading_ones;
            (leading_ones, ((*s << leading_ones) >> leading_ones) as u32)
        }
    };

    for i in 1..size {
        value <<= 6;
        value += ((*s.add(i)) & 0b00111111) as u32;
    }

    value as u32
}

/// Allocate a text from a character
#[ic_mem_fn]
pub unsafe fn text_singleton<M: Memory>(mem: &mut M, char: u32) -> Value {
    let mut buf = [0u8; 4];
    let str_len = char::from_u32_unchecked(char).encode_utf8(&mut buf).len();

    let blob_ptr = alloc_text_blob(mem, Bytes(str_len));

    let blob = blob_ptr.as_blob_mut();

    for i in 0..str_len {
        blob.set(i, buf[i]);
    }

    allocation_barrier(blob_ptr)
}

/// Convert a Text value into lower case (generally a different length).
#[ic_mem_fn]
pub unsafe fn text_lowercase<M: Memory>(mem: &mut M, text: Value) -> Value {
    text_convert(mem, text, |s| s.to_lowercase())
}

/// Convert a Text value into upper case (generally a different length).
#[ic_mem_fn]
pub unsafe fn text_uppercase<M: Memory>(mem: &mut M, text: Value) -> Value {
    text_convert(mem, text, |s| s.to_uppercase())
}

/// Convert a Text value via given to_string function
unsafe fn text_convert<M: Memory, F>(mem: &mut M, text: Value, to_string: F) -> Value
where
    F: Fn(&str) -> String,
{
    let blob = blob_of_text(mem, text).as_blob_mut();
    let str = str::from_utf8_unchecked(slice::from_raw_parts(
        blob.payload_addr() as *const u8,
        blob.len().as_usize(),
    ));
    let string = to_string(&str);
    let bytes = string.as_bytes();
    let lowercase = alloc_blob(mem, TAG_BLOB_T, Bytes(bytes.len()));
    let mut i = 0;
    let target_ptr = lowercase.as_blob_mut().payload_addr();
    for b in bytes {
        *target_ptr.offset(i) = *b;
        i += 1;
    }
    allocation_barrier(lowercase)
}
