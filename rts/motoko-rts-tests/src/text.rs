//! Text and text iterator tests

use crate::memory::{initialize_test_memory, reset_test_memory};

use motoko_rts::memory::Memory;
use motoko_rts::text::{
    blob_of_text, decode_code_point, text_compare, text_concat, text_len, text_of_str,
    text_singleton, text_size,
};
use motoko_rts::text_iter::{text_iter, text_iter_done, text_iter_next};
use motoko_rts::types::{Bytes, TAG_BLOB_T, Value};

use std::convert::TryFrom;

static STR: &str = "abcdefgh";

struct TextIter<'a, M: Memory> {
    obj: Value,
    mem: &'a mut M,
}

impl<'a, M: Memory> TextIter<'a, M> {
    fn from_text(mem: &'a mut M, text: Value) -> Self {
        TextIter {
            obj: unsafe { text_iter(mem, text) },
            mem,
        }
    }
}

impl<'a, M: Memory> Iterator for TextIter<'a, M> {
    type Item = char;

    fn next(&mut self) -> Option<char> {
        unsafe {
            if text_iter_done(self.obj) == 1 {
                None
            } else {
                let next = text_iter_next(self.mem, self.obj);
                Some(char::try_from(next).unwrap())
            }
        }
    }
}

pub unsafe fn test() {
    println!("Testing text and text iterators ...");

    let mut mem = initialize_test_memory();

    println!("  Testing decode_code_point and text_singleton for ASCII");
    for i in 0..=255u32 {
        let char = char::try_from(i).unwrap();
        let mut str = String::new();
        str.push(char);
        let mut out: usize = 0;
        let char_decoded = decode_code_point(str.as_ptr(), &mut out as *mut _);
        assert_eq!(out, str.len());
        assert_eq!(char::try_from(char_decoded).unwrap(), char);

        let text = text_singleton(&mut mem, char as u32);
        assert_eq!(TextIter::from_text(&mut mem, text).collect::<String>(), str);
    }

    println!("  Testing text blob iteration");
    for i in 0..8 {
        let str = &STR[0..i + 1];
        let text = text_of_str(&mut mem, str);
        assert_eq!(text.tag(), TAG_BLOB_T);
        let iter = TextIter::from_text(&mut mem, text);
        assert_eq!(iter.collect::<String>(), str);
    }

    println!("  Testing concatenation");
    concat1(&mut mem);

    let mut long_text = String::from("");
    for i in 0..=255u32 {
        long_text.push(char::try_from(i).unwrap());
    }
    concat_test(&mut mem, vec![String::from("")]);
    concat_test(&mut mem, vec![String::from(""), String::from("")]);
    concat_test(&mut mem, vec![String::from("a"), String::from("")]);
    concat_test(&mut mem, vec![String::from(""), String::from("b")]);
    concat_test(&mut mem, vec![String::from("a"), String::from("b")]);
    concat_test(
        &mut mem,
        vec![String::from(""), String::from(""), String::from("")],
    );
    concat_test(
        &mut mem,
        vec![
            String::from("test-"),
            String::from("abc"),
            String::from("-0123"),
            String::from("_!?"),
            String::from("äöü"),
            long_text,
        ],
    );

    println!("  Testing length and comparison of random concatenation trees");
    compare_random_trees(&mut mem);

    drop(mem);

    reset_test_memory();
}

unsafe fn compare_random_trees<M: Memory>(mem: &mut M) {
    let mut rng = oorandom::Rand32::new(42);
    for i in 0..300 {
        // A long text with few pieces added on the left fills the comparison's stack of pending nodes
        let (n, left_percentages): (u32, &[u32]) = if i % 50 == 0 {
            (20_000, &[0, 10])
        } else {
            (rng.rand_range(1..300), &[0, 10, 50, 90, 100])
        };
        let text1: String = (0..n)
            .map(|_| ['a', 'b', 'ö', '€', '😀'][rng.rand_range(0..5) as usize])
            .collect();

        let mut chars: Vec<char> = text1.chars().collect();
        match rng.rand_range(0..4) {
            0 => {}
            1 => chars.truncate(rng.rand_range(0..n) as usize),
            2 => *chars.last_mut().unwrap() = 'c',
            _ => chars[rng.rand_range(0..n) as usize] = 'c',
        }
        let text2: String = chars.into_iter().collect();

        let tree1 = random_tree(mem, &mut rng, &text1, left_percentages);
        let tree2 = random_tree(mem, &mut rng, &text2, left_percentages);
        assert_eq!(text_len(tree1), text1.chars().count());
        assert_eq!(text_len(tree2), text2.chars().count());
        assert_eq!(text_compare(tree1, tree2), text1.cmp(&text2) as isize);
        assert_eq!(text_compare(tree2, tree1), text2.cmp(&text1) as isize);
    }
}

/// Concatenates two trees, each made of pieces of up to 4 characters added mostly on one side
unsafe fn random_tree<M: Memory>(
    mem: &mut M,
    rng: &mut oorandom::Rand32,
    str: &str,
    left_percentages: &[u32],
) -> Value {
    let chars: Vec<char> = str.chars().collect();
    let (chars1, chars2) = chars.split_at(chars.len() / 2);
    let mut spine = |chars| {
        let i = rng.rand_range(0..left_percentages.len() as u32);
        random_spine(mem, rng, chars, left_percentages[i as usize])
    };
    let (tree1, tree2) = (spine(chars1), spine(chars2));
    text_concat(mem, tree1, tree2)
}

unsafe fn random_spine<M: Memory>(
    mem: &mut M,
    rng: &mut oorandom::Rand32,
    chars: &[char],
    left_percentage: u32,
) -> Value {
    let (mut from, mut to) = (0, chars.len());
    let mut pieces = Vec::new();
    while from < to {
        let len = (rng.rand_range(1..5) as usize).min(to - from);
        let left = rng.rand_range(0..100) < left_percentage;
        let piece = if left {
            from += len;
            &chars[from - len..from]
        } else {
            to -= len;
            &chars[to..to + len]
        };
        pieces.push((left, piece.iter().collect::<String>()));
    }

    let mut tree = text_of_str(mem, "");
    for (left, piece) in pieces.iter().rev() {
        let piece = text_of_str(mem, piece);
        tree = if *left {
            text_concat(mem, piece, tree)
        } else {
            text_concat(mem, tree, piece)
        };
    }
    tree
}

unsafe fn concat1<M: Memory>(mem: &mut M) {
    // A simple test extracted from a QuickCheck generated test case
    let strs = ["a", "öabcdef", "y"];

    let mut obj = text_of_str(mem, "");
    for str in &strs {
        let str_obj = text_of_str(mem, str);
        obj = text_concat(mem, obj, str_obj);
    }

    let expected = strs.concat();

    // Check number of characters
    assert_eq!(text_len(obj), expected.chars().count());

    // Check text size in bytes
    assert_eq!(text_size(obj), Bytes(expected.len()));

    // Generate blob
    let text_blob = blob_of_text(mem, obj);

    // Check number of characters in blob
    assert_eq!(text_len(text_blob), expected.chars().count());

    // Check blob size in bytes
    assert_eq!(text_size(text_blob), Bytes(expected.len()));

    // Check blob iteration
    let blob = blob_of_text(mem, obj);
    assert_eq!(TextIter::from_text(mem, blob).collect::<String>(), expected);

    // Check blob-concat comparison
    assert_eq!(text_compare(text_blob, obj), 0);

    // Check concat iteration
    assert_eq!(TextIter::from_text(mem, obj).collect::<String>(), expected);
}

fn concat_test<M: Memory>(mem: &mut M, strs: Vec<String>) {
    unsafe {
        let mut obj = text_of_str(mem, "");
        for str in &strs {
            let str_obj = text_of_str(mem, str);
            obj = text_concat(mem, obj, str_obj);
        }

        let expected = strs.concat();

        // Check number of characters
        assert_eq!(text_len(obj), expected.chars().count());

        // Check text size in bytes
        assert_eq!(text_size(obj), Bytes(expected.len()));

        // Generate blob
        let text_blob = blob_of_text(mem, obj);

        // Check number of characters in blob
        assert_eq!(text_len(text_blob), expected.chars().count());

        // Check blob size in bytes
        assert_eq!(text_size(text_blob), Bytes(expected.len()));

        // Check blob iteration
        let blob = blob_of_text(mem, obj);
        assert_eq!(TextIter::from_text(mem, blob).collect::<String>(), expected);

        // Check blob-concat comparison
        assert_eq!(text_compare(text_blob, obj), 0);

        // Check concat iteration
        assert_eq!(TextIter::from_text(mem, obj).collect::<String>(), expected);
    }
}
