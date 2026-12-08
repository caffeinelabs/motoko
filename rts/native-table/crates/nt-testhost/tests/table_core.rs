//! The table core over flat row types (root, hot state with running records, buffer with item tables and
//! long values, the seal, group images and group pages, get, upsert, remove, clear, keys of several parts).
//!
//! Every test runs once per fill pattern (`FILLS`) through `per_fill`, which requires identical results and
//! identical host-call logs from the two runs: a byte that differs between them was read without being
//! written. Changed-block counts come from `VecHost::end_message`.

use std::collections::BTreeMap;
use std::hash::{Hash, Hasher};

use native_table::area::{alloc_block, free_block, AreaRecord, IMAGE_AREA, SWEEP_DUE};
use native_table::consts::{AREAS, BLOCK, GROUP_SLOTS, HUGE_VALUE, LONG_VALUE, PAGE};
use native_table::fault::{corrupt, Fault};
use native_table::host::SWEEP;
use native_table::index::secondary::Start;
use native_table::mem::rd_u32;
use native_table::schema::IndexDecl;
use native_table::table::group::{self, GroupView, LeafDir, Seg};
use native_table::table::jobs::{self, Ran};
use native_table::table::layout::Ty;
use native_table::table::totals::Total;
use native_table::table::{buffer, extremes, page, read, root, Table, Upsert};
use native_table::tree::Dir;
use native_table::value::ty;
use native_table::{Corruption, ImageId, PageHost, Progress, Region, Wake};
use nt_testhost::rows::{rid_of, schema, schema_indexed, schema_versioned, t, Sink, Src, VCol, V};
use nt_testhost::{open_group, Call, TestBudget, VecHost, VecScratch, XorShift, FILLS};

/// Scratch for keys longer than a point operation's stack.
fn key_scratch() -> VecScratch {
    VecScratch::new(FILLS[0])
}

// ---------------------------------------------------------------- harness

/// A digest of host calls, folded as they are taken so long runs keep no log.
#[derive(Default)]
struct LogHash(std::collections::hash_map::DefaultHasher, u64);

impl LogHash {
    fn take(&mut self, h: &mut VecHost) {
        for c in h.take_log() {
            self.1 += 1;
            let r = |r: Region| match r {
                Region::Block(b) => (1u64, b),
                Region::Page(p) => (2u64, p),
            };
            match c {
                Call::Get(a) => (0u8, r(a), (0, 0)).hash(&mut self.0),
                Call::GetMut(a) => (1u8, r(a), (0, 0)).hash(&mut self.0),
                Call::PairMut(a, b) => (2u8, r(a), r(b)).hash(&mut self.0),
                Call::ReadWrite(a, b) => (3u8, r(a), r(b)).hash(&mut self.0),
                Call::PageAlloc(p) => (4u8, (p, 0), (0, 0)).hash(&mut self.0),
                Call::PageFree(p) => (5u8, (p, 0), (0, 0)).hash(&mut self.0),
            }
        }
    }
    fn finish(&self) -> (u64, u64) {
        (self.0.finish(), self.1)
    }
}

/// Runs `run` once per fill pattern on a fresh host; the results and the host-call logs must be equal.
fn per_fill<T: PartialEq + std::fmt::Debug>(run: impl Fn(&mut VecHost, &mut LogHash) -> T) -> T {
    let mut out: Vec<(T, (u64, u64))> = FILLS
        .iter()
        .map(|&f| {
            let mut h = VecHost::new(f);
            let mut lh = LogHash::default();
            let r = run(&mut h, &mut lh);
            lh.take(&mut h);
            (r, lh.finish())
        })
        .collect();
    let b = out.pop().unwrap();
    let a = out.pop().unwrap();
    assert_eq!(a.0, b.0, "results differ between fill patterns");
    assert_eq!(a.1, b.1, "host-call logs differ between fill patterns");
    a.0
}

fn id(col: u32) -> u32 {
    col << 16
}

fn everything() -> TestBudget {
    TestBudget::new(u64::MAX)
}

/// Runs maintenance until nothing is pending.
fn maintain_all(tb: &mut Table<'_, VecHost>) {
    assert_eq!(tb.maintain(&everything()).unwrap(), Progress::Done);
    assert_eq!(tb.wake().unwrap(), Wake::Idle);
}

/// The canonical signed LEB128 of an i128.
fn sleb(mut x: i128) -> Vec<u8> {
    let mut v = Vec::new();
    loop {
        let b = (x & 0x7F) as u8;
        x >>= 7;
        let done = (x == 0 && b & 0x40 == 0) || (x == -1 && b & 0x40 != 0);
        v.push(if done { b } else { b | 0x80 });
        if done {
            return v;
        }
    }
}

/// A big Int's canonical signed LEB128: `groups` 7-bit groups, the sign in the last.
fn big_int(r: &mut XorShift, groups: usize, negative: bool) -> Vec<u8> {
    let mut v: Vec<u8> = (0..groups).map(|_| (r.next_u64() as u8 & 0x7F) | 0x80).collect();
    let last = v.last_mut().unwrap();
    *last = if negative { 0x40 | (*last & 0x3E) } else { (*last & 0x3F) | 1 };
    if !negative && *last == 0 {
        *last = 1;
    }
    v
}

/// The value a read hands back for a value written as `v` (Nat and Int in their smallest cell).
fn read_form(v: &V, col_ty: Ty) -> V {
    match (v, col_ty) {
        (V::Int(b), Ty::Int) => {
            // A value that fits i64 comes back as I64.
            let mut x: i128 = 0;
            let mut shift = 0;
            let mut fits = b.len() <= 18;
            for &byte in b {
                if shift < 128 {
                    x |= i128::from(byte & 0x7F) << shift;
                }
                shift += 7;
            }
            if fits {
                if shift < 128 && b.last().unwrap() & 0x40 != 0 {
                    x |= -1i128 << shift;
                }
                fits = i64::try_from(x).is_ok();
            }
            if fits {
                V::I(x as i64)
            } else {
                v.clone()
            }
        }
        (V::Arg(b), _) => V::Bytes(b.clone()),
        _ => v.clone(),
    }
}

/// Reads a row by key; values handed out as long are read back through `read_large`.
fn get_row(tb: &Table<'_, VecHost>, key: &[(u32, V)]) -> Option<(u64, Vec<(u32, V)>)> {
    let mut s = Sink::default();
    if !tb.get(&mut key_scratch(), &mut Src::new(key), &mut s).unwrap() {
        return None;
    }
    let rid = s.rid.unwrap();
    Some((rid, fetch_long(tb, rid, s.cells)))
}

fn fetch_long(tb: &Table<'_, VecHost>, rid: u64, cells: Vec<(u32, V)>) -> Vec<(u32, V)> {
    cells
        .into_iter()
        .map(|(l, v)| match v {
            V::Arg(mut buf) => {
                let mut at = 0;
                while at < buf.len() {
                    let end = (at + 40_000).min(buf.len());
                    let n = tb.read_large(rid, l, at as u64, &mut buf[at..end]).unwrap();
                    assert!(n > 0);
                    at += n;
                }
                let o = tb.shape().ordinal_of(tb.host(), l).unwrap().unwrap();
                match tb.shape().leaf(tb.host(), o).unwrap().ty {
                    Ty::Nat => (l, V::Nat(buf)),
                    Ty::Int => (l, V::Int(buf)),
                    _ => (l, V::Bytes(buf)),
                }
            }
            other => (l, other),
        })
        .collect()
}

// ---------------------------------------------------------------- the model's schema

/// Columns of the flat model row: key Nat; Text; Bool; i64; ?u8; u32; Float; Principal; [u8; 4]; Int; u128;
/// Char; (); ?Text; Blob.
struct Model {
    img: Vec<u8>,
    tys: Vec<Ty>,
}

fn model_schema() -> Model {
    let cols = vec![
        t::scalar(ty::NAT),
        t::scalar(ty::TEXT),
        t::scalar(ty::BOOL),
        t::scalar(ty::I64),
        t::opt(t::scalar(ty::U8)),
        t::scalar(ty::U32),
        t::scalar(ty::F64),
        t::scalar(ty::PRINCIPAL),
        t::bytes(4),
        t::scalar(ty::INT),
        t::scalar(ty::U128),
        t::scalar(ty::CHAR),
        t::scalar(ty::UNIT),
        t::opt(t::scalar(ty::TEXT)),
        t::scalar(ty::BLOB),
    ];
    let tys = vec![
        Ty::Nat,
        Ty::Text,
        Ty::Bool,
        Ty::I(8),
        Ty::U(1),
        Ty::U(4),
        Ty::F64,
        Ty::Principal,
        Ty::Fixed(4),
        Ty::Int,
        Ty::U128,
        Ty::Char,
        Ty::Unit,
        Ty::Text,
        Ty::Blob,
    ];
    let (img, _) = schema(&cols);
    Model { img, tys }
}

fn text(r: &mut XorShift, n: usize) -> Vec<u8> {
    // ASCII with some 2-, 3- and 4-byte characters, cut at a character boundary.
    let mut s = String::new();
    while s.len() < n {
        match r.below(10) {
            0 => s.push('é'),
            1 => s.push('€'),
            2 => s.push('😀'),
            _ => s.push((b'a' + r.below(26) as u8) as char),
        }
    }
    s.into_bytes()
}

fn model_row(r: &mut XorShift, k: u64, big: bool) -> Vec<(u32, V)> {
    let text_len = match r.below(100) {
        0 if big => (HUGE_VALUE as usize) + 1 + r.below(3_000) as usize,
        1..=3 => LONG_VALUE as usize + 1 + r.below(1_500) as usize,
        _ => r.below(60) as usize,
    };
    let int = match r.below(10) {
        0 => {
            let (g, neg) = (20 + r.below(5) as usize, r.below(2) == 0);
            V::Int(big_int(r, g, neg))
        }
        1 => V::Int(sleb(i128::from(r.next_u64()) << 40)),
        _ => V::Int(sleb(i128::from(r.next_u64() as i64 >> r.below(60)))),
    };
    let principal: Vec<u8> = (0..r.below(30)).map(|_| r.next_u64() as u8).collect();
    let fixed: Vec<u8> = (0..4).map(|_| r.next_u64() as u8).collect();
    let blob: Vec<u8> = (0..r.below(40)).map(|_| r.next_u64() as u8).collect();
    vec![
        (id(0), V::U(k)),
        (id(1), V::Bytes(text(r, text_len))),
        (id(2), V::Bool(r.below(2) == 0)),
        (id(3), V::I(r.next_u64() as i64 >> r.below(64))),
        (id(4), if r.below(4) == 0 { V::Null } else { V::U(r.below(256)) }),
        (id(5), V::U(r.below(3))),
        (id(6), V::F64((r.below(2_000) as f64 / 7.0 - 100.0).to_bits())),
        (id(7), V::Bytes(principal)),
        (id(8), V::Bytes(fixed)),
        (id(9), int),
        (id(10), V::U128(u128::from(r.next_u64()) << r.below(64))),
        (id(11), V::U(char::from_u32(0x20 + r.below(0xD000) as u32).map_or(0x41, u32::from) as u64)),
        (id(12), V::Unit),
        (
            id(13),
            if r.below(3) == 0 {
                V::Null
            } else {
                let n = r.below(20) as usize;
                V::Bytes(text(r, n))
            },
        ),
        (id(14), V::Bytes(blob)),
    ]
}

fn expected(m: &Model, row: &[(u32, V)]) -> Vec<(u32, V)> {
    row.iter().enumerate().map(|(i, (l, v))| (*l, read_form(v, m.tys[i]))).collect()
}

// ---------------------------------------------------------------- checks

// ---------------------------------------------------------------- rows_model

// ---------------------------------------------------------------- group images

/// Group g's page, once sealed.
fn group_page(tb: &Table<'_, VecHost>, g: u64) -> u64 {
    let e = root::group(tb.host(), tb.root(), g).unwrap();
    assert!(e != 0 && e & buffer::DESC_BIT == 0, "group {g} is sealed");
    e
}

/// A sealed group's image, whole.
fn image_bytes(h: &VecHost, pg: u64) -> Vec<u8> {
    let gv = GroupView::open(h, pg).unwrap();
    let r = gv.reader();
    let mut out = Vec::new();
    let mut at = 0;
    while at < r.length() {
        let n = (PAGE - at % PAGE).min(r.length() - at);
        out.extend_from_slice(r.bytes(at, n).unwrap());
        at += n;
    }
    out
}

/// The sealed groups of a table.
fn sealed_groups(tb: &Table<'_, VecHost>) -> Vec<(u64, u64)> {
    let next = root::u64_at(tb.host(), tb.root(), root::NEXT_GROUP).unwrap();
    (0..next)
        .filter_map(|g| {
            let e = root::group(tb.host(), tb.root(), g).unwrap();
            (e != 0 && e & buffer::DESC_BIT == 0).then_some((g, e))
        })
        .collect()
}

/// The byte-layout checks of one image, as plain bytes: header fields, the leaf directory and segment
/// table at 32-byte boundaries, no cell segment, `Seq` part or out-of-line directory across an
/// image block, the cell segments of each leaf covering its stored slots in order, the parts of the cell area
/// disjoint and inside it, each leaf's run inside the inline data region, and the image's length at the
/// segment table's end. Returns the number of segments checked.
fn check_layout(img: &[u8]) -> u64 {
    let u16a = |o: usize| u16::from_le_bytes(img[o..o + 2].try_into().unwrap()) as u64;
    let u32a = |o: usize| u32::from_le_bytes(img[o..o + 4].try_into().unwrap()) as u64;
    let u64a = |o: usize| u64::from_le_bytes(img[o..o + 8].try_into().unwrap());
    assert_eq!(&img[0..4], b"NTIM");
    assert_eq!(img[6], group::KIND_GROUP);
    assert_eq!(u64a(8), img.len() as u64, "the header's length is the image's");
    let (n, l, flags, s) = (u16a(42), u16a(44), u16a(46), u32a(52));
    let hh = u32a(60);
    let segs_at = u64a(112);
    assert_eq!(segs_at % 32, 0);
    assert_eq!(segs_at + 32 * s, img.len() as u64);
    assert_eq!(u32a(68), 128);
    if flags & u64::from(group::GF_COMPACTED) != 0 {
        assert_eq!(u32a(64), 128 + 32 * l);
    }
    let ool_at = u64a(88);
    let ool_bytes = u64a(96);
    assert!(ool_at + ool_bytes <= segs_at);
    let mut parts: Vec<(u64, u64)> = Vec::new();
    let mut inline_lo = u64::MAX;
    for o in 0..l {
        let d = LeafDir::read(&img[(128 + 32 * o) as usize..]).unwrap();
        assert_eq!(u64::from(d.ordinal), o);
        let mut next_slot = 0u64;
        for i in d.first_seg..d.first_seg + d.segs {
            let sg = Seg::read(&img[(segs_at + 32 * u64::from(i)) as usize..]).unwrap();
            assert!(img[(segs_at + 32 * u64::from(i) + 21) as usize..(segs_at + 32 * u64::from(i) + 32) as usize]
                .iter()
                .all(|&b| b == 0));
            let end = sg.off + u64::from(sg.bytes);
            if sg.kind == group::seg::RUN {
                inline_lo = inline_lo.min(sg.off);
                assert!(end <= ool_at, "a run lies before the out-of-line area");
                continue;
            }
            assert!(sg.off >= hh && end <= ool_at.min(segs_at));
            if sg.bytes > 0 {
                assert_eq!(sg.off / PAGE, (end - 1) / PAGE, "leaf {o} segment {i} crosses an image block");
            }
            assert_eq!(sg.off % 8, 0);
            if sg.kind == group::seg::CELLS {
                assert_eq!(u64::from(sg.first), next_slot, "cell segments in slot order");
                next_slot += u64::from(sg.positions);
            }
            parts.push((sg.off, end));
        }
        if group::has_cells(d.form, d.flags & group::LF_VALIDITY != 0) {
            assert_eq!(next_slot, n, "leaf {o}'s cell segments cover its slots");
        }
    }
    parts.sort();
    for w in parts.windows(2) {
        assert!(w[0].1 <= w[1].0, "parts of the cell area are disjoint");
    }
    if let Some(&(_, last)) = parts.last() {
        assert!(last <= inline_lo.min(ool_at));
    }
    parts.len() as u64
}

/// A small schema whose rows are about 80 bytes: key Nat, i32, Text, Bool, u8, Float.
fn small_schema() -> Vec<u8> {
    let (img, _) = schema(&[
        t::scalar(ty::NAT),
        t::scalar(ty::I32),
        t::scalar(ty::TEXT),
        t::scalar(ty::BOOL),
        t::scalar(ty::U8),
        t::scalar(ty::F64),
    ]);
    img
}

fn small_row(k: u64, text: Vec<u8>) -> Vec<(u32, V)> {
    vec![
        (id(0), V::U(k)),
        (id(1), V::I((k as i64 * 7919) % 100_000 - 50_000)),
        (id(2), V::Bytes(text)),
        (id(3), V::Bool(k % 3 == 0)),
        (id(4), V::U(k % 4)),
        (id(5), V::F64((k as f64 * 0.25 - 77.0).to_bits())),
    ]
}

/// The final text of row k in `seal_canonical`: mostly short, some medium, two huge.
fn canon_text(k: u64) -> Vec<u8> {
    match k {
        100 | 2_000 => vec![b'h' + (k % 7) as u8; HUGE_VALUE as usize + 1_000 + k as usize],
        k if k % 97 == 0 => vec![b'm'; LONG_VALUE as usize + 1 + (k % 500) as usize],
        k if k % 131 == 0 => vec![b'r'; 3_200],
        k => format!("text of {k}").into_bytes(),
    }
}

#[test]
fn seal_canonical() {
    let img = small_schema();
    per_fill(|h, _| {
        let (mut tb, _) = Table::create(h, 5, &img).unwrap();
        let n = GROUP_SLOTS;
        // Phase 1: the rows inserted as they are; the next insert seals the group.
        for k in 0..n {
            tb.upsert(&mut key_scratch(), &mut Src::new(&small_row(k, canon_text(k)))).unwrap();
        }
        for k in (0..n).filter(|k| k % 11 == 5) {
            tb.remove(&mut key_scratch(), &mut Src::new(&[(id(0), V::U(k))])).unwrap();
        }
        tb.upsert(&mut key_scratch(), &mut Src::new(&small_row(n, b"next".to_vec()))).unwrap();
        maintain_all(&mut tb);
        let a = image_bytes(tb.host(), group_page(&tb, 0));
        // Phase 2, in a later group of the same table: every row of phase 1 deleted and its group dropped, the
        // open group filled up behind the row that froze group 0, so that the same rows start a group of their
        // own, reached through updates that rewrite images in place, move them to the tail block and make long
        // row images.
        for k in (0..n).filter(|k| k % 11 != 5) {
            tb.remove(&mut key_scratch(), &mut Src::new(&[(id(0), V::U(k))])).unwrap();
        }
        maintain_all(&mut tb);
        let g1 = root::u64_at(tb.host(), tb.root(), root::OPEN_GROUP).unwrap();
        for f in 1..n {
            tb.upsert(&mut key_scratch(), &mut Src::new(&small_row(2 * n + f, b"f".to_vec()))).unwrap();
        }
        assert_eq!(root::u64_at(tb.host(), tb.root(), root::OPEN_GROUP).unwrap(), g1, "group 1 holds n rows");
        let g2 = g1 + 1;
        for k in 0..n {
            let first = if k % 5 == 0 { b"x".to_vec() } else { canon_text(k) };
            tb.upsert(&mut key_scratch(), &mut Src::new(&small_row(k, first))).unwrap();
            if k % 5 == 0 {
                // Grows: moved to the tail block, or into a long row image.
                tb.upsert(&mut key_scratch(), &mut Src::new(&small_row(k, canon_text(k)))).unwrap();
            }
        }
        for k in (0..n).filter(|k| k % 5 == 0 && k % 2 == 0) {
            // Shrinks back and grows again: in place, then moved.
            tb.upsert(&mut key_scratch(), &mut Src::new(&small_row(k, b"y".to_vec()))).unwrap();
            tb.upsert(&mut key_scratch(), &mut Src::new(&small_row(k, canon_text(k)))).unwrap();
        }
        for k in (0..n).filter(|k| k % 11 == 5) {
            tb.remove(&mut key_scratch(), &mut Src::new(&[(id(0), V::U(k))])).unwrap();
        }
        tb.upsert(&mut key_scratch(), &mut Src::new(&small_row(3 * n, b"next".to_vec()))).unwrap();
        maintain_all(&mut tb);
        let mut b = image_bytes(tb.host(), group_page(&tb, g2));
        assert_eq!(u64::from_le_bytes(b[32..40].try_into().unwrap()), g2);
        b[32..40].copy_from_slice(&0u64.to_le_bytes());
        assert_eq!(a.len(), b.len());
        assert!(a == b, "sealing the same rows twice gives the same bytes");
        check_layout(&a);
        // The rows read back from the sealed group.
        for k in (0..n).step_by(13) {
            let got = get_row(&tb, &[(id(0), V::U(k))]);
            if k % 11 == 5 {
                assert!(got.is_none());
            } else {
                let want = small_row(k, canon_text(k));
                assert_eq!(got.unwrap().1, want, "row {k}");
            }
        }
        (a.len(), nt_testhost_hash(&a))
    });
}

/// A Text that is not UTF-8 is refused with nothing written: by an insert, and by a replace and an update of a
/// packed row and of a row in the write buffer.
#[test]
fn text_not_utf8_refused() {
    let mut h = VecHost::new(FILLS[0]);
    let (mut tb, _) = Table::create(&mut h, 5, &small_schema()).unwrap();
    let n = GROUP_SLOTS + 1;
    let good = |k: u64| small_row(k, format!("text of {k}").into_bytes());
    for k in 0..n {
        tb.upsert(&mut key_scratch(), &mut Src::new(&good(k))).unwrap();
    }
    maintain_all(&mut tb);
    let bad = b"text \xFF".to_vec();
    let refused = Err(Fault::BadValue { leaf: id(2) });
    assert_eq!(tb.upsert(&mut key_scratch(), &mut Src::new(&small_row(n, bad.clone()))).map(|_| ()), refused);
    // Row 0 is packed in group 0, row n - 1 is in the write buffer.
    group_page(&tb, 0);
    for k in [0, n - 1] {
        assert_eq!(tb.upsert(&mut key_scratch(), &mut Src::new(&small_row(k, bad.clone()))).map(|_| ()), refused);
        let (key, cell) = ([(id(0), V::U(k))], [(id(2), V::Bytes(bad.clone()))]);
        let r = tb.update(&mut key_scratch(), &mut Src::new(&key), &[id(2)], &mut Src::new(&cell), false);
        assert_eq!(r.map(|_| ()), refused);
        assert_eq!(get_row(&tb, &key).unwrap().1, good(k));
    }
    assert!(get_row(&tb, &[(id(0), V::U(n))]).is_none());
    assert_eq!(tb.len().unwrap(), n);
}

fn nt_testhost_hash(b: &[u8]) -> u64 {
    native_table::hash::nt_hash64(b)
}

// ---------------------------------------------------------------- long values

/// The pages of an image, through its block entries.
fn image_pages(h: &VecHost, img: &native_table::image::Image) -> Vec<u64> {
    (0..img.block_count()).map(|k| img.entry(h, k).unwrap()).collect()
}

/// Ownership of the table's images: every image page belongs to exactly one image (the schema image,
/// a sealed group's image, a long value named once by a buffered row or a group's long-value list), and
/// area 15's count is their number. Returns the long values found.
fn check_ownership(tb: &Table<'_, VecHost>) -> usize {
    let h = tb.host();
    let tbl = tb.root();
    let shape = *tb.shape();
    let mut pages = std::collections::BTreeSet::new();
    let mut add = |img: &native_table::image::Image| {
        for p in image_pages(h, img) {
            assert!(pages.insert(p), "page {p} belongs to two images");
        }
    };
    let schema = root::u64_at(h, tbl, root::SCHEMA_PAGE).unwrap();
    add(&native_table::image::Image {
        length: 1,
        blocks: native_table::image::Blocks::Direct { count: 1, entries: [schema, 0, 0, 0, 0, 0, 0, 0] },
        believed: false,
    });
    let mut longs = 0;
    for (_, pg) in sealed_groups(tb) {
        let gv = GroupView::open(h, pg).unwrap();
        add(&gv.img);
        let n = u64::from(rd_u32(h.get(Region::Block(pg)).unwrap(), page::P_LV_COUNT).unwrap());
        for i in 0..n {
            if let Some(img) = page::lv_get(h, pg, i).unwrap() {
                add(&img);
                longs += 1;
            }
        }
    }
    // The open group's rows.
    {
        let d = buffer::open_group(h, tbl).unwrap().1;
        buffer::for_each_slot(h, d, |_, b, s| {
            let Some(loc) = buffer::slot_row(h, b, s)? else { return Ok(()) };
            if let buffer::RowLoc::Long(img) = loc {
                add(&img);
                longs += 1;
            }
            let row = native_table::table::row::RowRef::new(h, loc)?;
            for vi in 0..shape.head.vars {
                if let native_table::table::row::Item::Long { img, .. } = row.item(&shape, vi)? {
                    add(&img);
                    longs += 1;
                }
            }
            Ok(())
        })
        .unwrap();
    }
    let rec15 = AreaRecord::read(h, tbl, IMAGE_AREA).unwrap();
    assert_eq!(rec15.pages, pages.len() as u64, "area 15 counts exactly the pages its images hold");
    longs
}

/// Text of `len` bytes: ASCII filler with a `width`-byte character starting one byte before each content
/// offset in `edges`, so that it straddles the image block edge there.
fn straddling_text(len: usize, edges: &[usize], width: usize) -> Vec<u8> {
    let ch = match width {
        2 => "é",
        3 => "€",
        _ => "😀",
    }
    .as_bytes();
    let mut v = vec![b'a'; len];
    for &e in edges {
        let at = e - 1;
        v[at..at + width].copy_from_slice(ch);
    }
    assert!(std::str::from_utf8(&v).is_ok());
    v
}

#[test]
fn long_values() {
    let (img, _) = schema(&[t::scalar(ty::NAT), t::scalar(ty::TEXT), t::scalar(ty::BLOB)]);
    // Content offsets that are image block edges of a long value: its content starts at image offset 64.
    let e1 = (PAGE - 64) as usize;
    let e2 = (2 * PAGE - 64) as usize;
    per_fill(|h, _| {
        let (mut tb, _) = Table::create(h, 3, &img).unwrap();
        let mut log = Vec::new();
        let lens = [2_049usize, 65_536, 65_537, 150_000, 1 << 20];
        let blob = |n: usize, seed: u64| -> Vec<u8> {
            let mut r = XorShift(seed | 1);
            (0..n).map(|_| r.next_u64() as u8).collect()
        };
        // Inserts from the heap and from the argument.
        let mut rows: BTreeMap<u64, Vec<(u32, V)>> = BTreeMap::new();
        for (i, &n) in lens.iter().enumerate() {
            for arg in [false, true] {
                let k = (i * 2 + usize::from(arg)) as u64;
                let b = blob(n, k);
                let cell = if arg { V::Arg(b.clone()) } else { V::Bytes(b.clone()) };
                let row = vec![(id(0), V::U(k)), (id(1), V::text("t")), (id(2), cell)];
                let mut src = Src::new(&row);
                tb.upsert(&mut key_scratch(), &mut src).unwrap();
                // One copy per byte, by the host, for a value in the argument; none from the heap.
                assert_eq!(src.filled, if arg { n as u64 } else { 0 });
                assert!(src.fills <= (n as u64).div_ceil(BLOCK) + 2);
                log.push((k, src.filled, src.fills));
                rows.insert(k, vec![(id(0), V::U(k)), (id(1), V::text("t")), (id(2), V::Bytes(b))]);
            }
        }
        // Text whose characters straddle image block edges of its long value, from the argument and the heap.
        for (j, width) in [2usize, 3, 4].into_iter().enumerate() {
            for arg in [false, true] {
                let k = 100 + (j * 2 + usize::from(arg)) as u64;
                let t = straddling_text(200_000, &[e1, e2], width);
                let cell = if arg { V::Arg(t.clone()) } else { V::Bytes(t.clone()) };
                let row = vec![(id(0), V::U(k)), (id(1), cell), (id(2), V::Bytes(vec![1, 2, 3]))];
                let mut src = Src::new(&row);
                tb.upsert(&mut key_scratch(), &mut src).unwrap();
                if arg {
                    assert_eq!(src.filled, 200_000);
                }
                rows.insert(k, vec![(id(0), V::U(k)), (id(1), V::Bytes(t)), (id(2), V::Bytes(vec![1, 2, 3]))]);
            }
        }
        let check_all = |tb: &Table<'_, VecHost>, rows: &BTreeMap<u64, Vec<(u32, V)>>| {
            for (k, row) in rows {
                let (_, got) = get_row(tb, &[(id(0), V::U(*k))]).expect("present");
                assert!(&got == row, "row {k} reads back byte for byte");
            }
            assert_eq!(tb.len().unwrap(), rows.len() as u64);
            check_ownership(tb)
        };
        let longs_buffered = check_all(&tb, &rows);
        // The seal adopts every huge value: the list names the same pages, and the image holds 8 bytes per
        // huge value.
        let before: std::collections::BTreeSet<u64> = {
            let h = tb.host();
            let mut s = std::collections::BTreeSet::new();
            let (_, d, _) = buffer::open_group(h, tb.root()).unwrap();
            buffer::for_each_slot(h, d, |_, b, sl| {
                let loc = buffer::slot_row(h, b, sl)?.unwrap();
                let row = native_table::table::row::RowRef::new(h, loc)?;
                for vi in 0..tb.shape().head.vars {
                    if let native_table::table::row::Item::Long { img, .. } = row.item(tb.shape(), vi)? {
                        s.extend(image_pages(h, &img));
                    }
                }
                Ok(())
            })
            .unwrap();
            s
        };
        let mut k = 1_000u64;
        let g0 = open_group(tb.host(), tb.root());
        while open_group(tb.host(), tb.root()) == g0 {
            tb.upsert(
                &mut key_scratch(),
                &mut Src::new(&[(id(0), V::U(k)), (id(1), V::text("f")), (id(2), V::Bytes(vec![]))]),
            )
            .unwrap();
            rows.insert(k, vec![(id(0), V::U(k)), (id(1), V::text("f")), (id(2), V::Bytes(vec![]))]);
            k += 1;
        }
        maintain_all(&mut tb);
        let (_, pg) = sealed_groups(&tb)[0];
        let gimg = GroupView::open(tb.host(), pg).unwrap().img;
        let huge_total: u64 =
            lens.iter().filter(|&&n| n as u64 > HUGE_VALUE).map(|&n| 2 * n as u64).sum::<u64>() + 6 * 200_000;
        assert!(gimg.length < huge_total / 4, "huge values are adopted, not copied: image of {} bytes", gimg.length);
        let after: std::collections::BTreeSet<u64> = {
            let h = tb.host();
            let n = u64::from(rd_u32(h.get(Region::Block(pg)).unwrap(), page::P_LV_COUNT).unwrap());
            (0..n).flat_map(|i| image_pages(h, &page::lv_get(h, pg, i).unwrap().unwrap())).collect()
        };
        assert!(after.is_subset(&before), "the list's values are the rows' own long values");
        let longs_sealed = check_all(&tb, &rows);
        // Updates of buffered rows: a huge value replaced, then the row deleted.
        let k1 = 1_000_000u64;
        let v1 = blob(300_000, 9);
        let v2 = blob(70_000, 10);
        tb.upsert(&mut key_scratch(), &mut Src::new(&[(id(0), V::U(k1)), (id(1), V::text("u")), (id(2), V::Arg(v1))]))
            .unwrap();
        tb.upsert(
            &mut key_scratch(),
            &mut Src::new(&[(id(0), V::U(k1)), (id(1), V::text("u2")), (id(2), V::Bytes(v2.clone()))]),
        )
        .unwrap();
        // The same huge value written again: the new image takes the old image's long value over, and the
        // drain leaves it alone.
        tb.upsert(
            &mut key_scratch(),
            &mut Src::new(&[(id(0), V::U(k1)), (id(1), V::text("u3")), (id(2), V::Bytes(v2.clone()))]),
        )
        .unwrap();
        rows.insert(k1, vec![(id(0), V::U(k1)), (id(1), V::text("u3")), (id(2), V::Bytes(v2))]);
        maintain_all(&mut tb);
        check_all(&tb, &rows);
        // Deletes, sealed and buffered: every long value goes to the drain and its pages back to the host.
        let keys: Vec<u64> = rows.keys().copied().collect();
        for k in keys {
            if k < 1_000 || k == k1 || k % 3 == 0 {
                tb.remove(&mut key_scratch(), &mut Src::new(&[(id(0), V::U(k))])).unwrap();
                rows.remove(&k);
            }
        }
        maintain_all(&mut tb);
        let longs_end = check_all(&tb, &rows);
        assert_eq!(longs_end, 0);
        // An argument value that is not UTF-8 faults while it is copied (the host traps on it).
        let mut bad = straddling_text(100_000, &[e1], 3);
        bad.truncate(e1);
        let r = tb.upsert(
            &mut key_scratch(),
            &mut Src::new(&[(id(0), V::U(9_999)), (id(1), V::Arg(bad)), (id(2), V::Bytes(vec![]))]),
        );
        assert!(matches!(r, Err(Fault::BadValue { .. })), "{r:?}");
        (log, longs_buffered, longs_sealed, longs_end)
    });
}

// ---------------------------------------------------------------- changed blocks per write

/// The primary index's node count.
fn m_nodes(tb: &Table<'_, VecHost>) -> u64 {
    native_table::table::primary::Primary::read(tb.host(), tb.root()).unwrap().map_or(0, |p| p.nodes)
}

fn area0_pages(tb: &Table<'_, VecHost>) -> u64 {
    AreaRecord::read(tb.host(), tb.root(), 0).unwrap().pages
        + (AreaRecord::read(tb.host(), tb.root(), 1).unwrap().pages << 32)
}

/// Ends a simulated message: the blocks it changed besides the groups' extremes blocks, of which a write
/// changes at most one, its row's group's, when a value it writes or removes moves the group's extremes.
fn end_apart(tb: &mut Table<'_, VecHost>, ext_changes: &mut u64) -> u64 {
    let h = tb.host();
    let open = root::u64_at(h, tb.root(), root::OPEN_GROUP).unwrap();
    let mut ext = std::collections::BTreeSet::new();
    for g in 0..=open {
        let e = root::group(h, tb.root(), g).unwrap();
        if e == 0 {
            continue;
        }
        let blk = if e & buffer::DESC_BIT != 0 {
            extremes::of_desc(h, e & !buffer::DESC_BIT).unwrap()
        } else {
            extremes::of_page(h, e).unwrap()
        };
        ext.insert(blk);
    }
    let e = h.changed_set().into_iter().filter(|b| ext.contains(b)).count() as u64;
    assert!(e <= 1, "{e} extremes blocks changed");
    *ext_changes += e;
    tb.host_mut().end_message() - e
}

#[test]
fn changed_blocks() {
    let img = small_schema();
    per_fill(|h, _| {
        let (mut tb, _) = Table::create(h, 6, &img).unwrap();
        let mut seen: BTreeMap<&'static str, Vec<u64>> = BTreeMap::new();
        let mut k = 0u64;
        let row = |k: u64| small_row(k, format!("v{k}").into_bytes());
        // A group's extremes block, when a write moves the group's extremes, is counted apart (`end_apart`).
        let mut ext_changes = 0u64;
        // Inserts, sorted by what they did: a row into the tail block (2: the tail block, M's leaf), one that
        // opens a tail block (4: + the new block, the descriptor, the root). An insert that fills its group seals
        // it, a rewrite of the whole group, and is not counted here. Inserts that also took a new area page or
        // split M's leaf are counted apart.
        while open_group(tb.host(), tb.root()) < 2 {
            let tail = root::u64_at(tb.host(), tb.root(), root::TAIL).unwrap();
            let g0 = open_group(tb.host(), tb.root());
            let (pages, nodes) = (area0_pages(&tb), m_nodes(&tb));
            tb.host_mut().end_message();
            tb.upsert(&mut key_scratch(), &mut Src::new(&row(k))).unwrap();
            k += 1;
            if open_group(tb.host(), tb.root()) != g0 {
                tb.host_mut().end_message();
                continue;
            }
            let c = end_apart(&mut tb, &mut ext_changes);
            if k < 10 {
                continue;
            }
            let split = m_nodes(&tb) != nodes;
            let page = area0_pages(&tb) != pages;
            let new_tail = root::u64_at(tb.host(), tb.root(), root::TAIL).unwrap() != tail;
            let what = match (new_tail, split, page) {
                (true, false, false) => "new tail block",
                (false, false, false) => "insert",
                (false, true, false) => "insert splitting M's leaf",
                _ => "other",
            };
            seen.entry(what).or_default().push(c);
        }
        let only = |v: &[u64], want: u64, what: &str| {
            assert!(!v.is_empty(), "{what}: measured");
            assert!(v.iter().all(|&c| c == want), "{what}: {v:?}");
        };
        only(&seen["insert"], 2, "lone insert");
        only(&seen["new tail block"], 4, "insert that opens a tail block");
        // A split of M's leaf: the tail block, the leaf, its new sibling, the parent, the root (area 1's
        // record) and the index directory block (M's node count).
        only(&seen["insert splitting M's leaf"], 6, "insert that splits M's leaf");
        maintain_all(&mut tb);
        // Deletes: a sealed row (3: M's leaf, the group page, the tail block); a buffered row outside the tail
        // block (3: M's leaf, its block, the tail block) and in it (2). A removal that rebalances M (keys
        // inserted in order leave M's leaves half full) changes more of M; those are counted apart.
        let area1 = |tb: &Table<'_, VecHost>| -> std::collections::BTreeSet<u64> {
            let list = AreaRecord::read(tb.host(), tb.root(), 1).unwrap().page_list;
            (0..list.capacity().min(1 << 20)).map(|i| list.get(tb.host(), i).unwrap()).filter(|&p| p != 0).collect()
        };
        let mut rebalanced = 0;
        let mut del = |tb: &mut Table<'_, VecHost>, key: u64| -> u64 {
            tb.host_mut().end_message();
            tb.remove(&mut key_scratch(), &mut Src::new(&[(id(0), V::U(key))])).unwrap();
            let pages = area1(tb);
            let m = tb.host().changed_set().into_iter().filter(|b| pages.contains(&(b - b % PAGE))).count();
            let c = end_apart(tb, &mut ext_changes);
            if m == 1 {
                c
            } else {
                rebalanced += 1;
                0
            }
        };
        let sealed: Vec<u64> = (100..140).map(|x| del(&mut tb, x)).filter(|&c| c != 0).collect();
        for _ in 0..300 {
            tb.upsert(&mut key_scratch(), &mut Src::new(&row(k))).unwrap();
            k += 1;
        }
        let tail = root::u64_at(tb.host(), tb.root(), root::TAIL).unwrap();
        let in_tail = |tb: &Table<'_, VecHost>, key: u64| {
            let rid = rid_of(tb, &[(id(0), V::U(key))]).unwrap();
            let f = read::find(tb.host(), tb.root(), rid).unwrap();
            matches!(f, Some(read::Row::Buffered(at)) if at.block == tail)
        };
        let buffered_keys: Vec<u64> = (k - 300..k - 9).collect();
        let (mut out_tail, mut at_tail) = (Vec::new(), Vec::new());
        let tail_keys: Vec<u64> = (k - 8..k).rev().collect();
        for key in buffered_keys.iter().step_by(17).chain(tail_keys.iter()) {
            let t = in_tail(&tb, *key);
            let c = del(&mut tb, *key);
            if c == 0 {
                continue;
            }
            if t {
                at_tail.push(c);
            } else {
                out_tail.push(c);
            }
        }
        only(&sealed, 3, "delete of a sealed row");
        only(&out_tail, 3, "delete of a buffered row outside the tail block");
        only(&at_tail, 2, "delete of a buffered row in the tail block");
        // Updates of buffered rows: in place, a counted leaf (2: its block, the tail block's running record);
        // growing, into the tail block (2: the old block's stub, the tail block).
        let mut upd = |tb: &mut Table<'_, VecHost>, r: Vec<(u32, V)>| -> u64 {
            tb.host_mut().end_message();
            let (u, _) = tb.upsert(&mut key_scratch(), &mut Src::new(&r)).unwrap();
            assert!(matches!(u, Upsert::Replaced(_)));
            end_apart(tb, &mut ext_changes)
        };
        let mut in_place = Vec::new();
        let mut growing = Vec::new();
        for key in buffered_keys.iter().skip(3).step_by(29) {
            if rid_of(&tb, &[(id(0), V::U(*key))]).is_none() || in_tail(&tb, *key) {
                continue;
            }
            let mut r = row(*key);
            r[1].1 = V::I(1);
            in_place.push(upd(&mut tb, r.clone()));
            r[2].1 = V::Bytes(vec![b'g'; 60]);
            growing.push(upd(&mut tb, r));
        }
        only(&in_place, 2, "update in place of a counted leaf");
        only(&growing, 2, "growing update into the tail block");
        assert!(ext_changes > 0, "writes moved extremes");
        (seen, sealed, out_tail, at_tail, in_place, growing, ext_changes)
    });
}

#[test]
fn changed_blocks_of_a_total_in_the_totals_space() {
    // 80 integer leaves: the hot state holds the running records of the first ones, the totals space the
    // totals of the others, leaf 71's among them. An update in place of a buffered row outside the tail block,
    // inside its block's bounds, of a leaf whose total lies in the totals space changes that block and the
    // totals block alone.
    let n = 80;
    let img = wide_schema(n);
    per_fill(|h, _| {
        let (mut tb, _) = Table::create(h, 12, &img).unwrap();
        {
            let (h, shape) = (tb.host(), tb.shape());
            let tail = root::u64_at(h, tb.root(), root::TAIL).unwrap();
            let l = shape.leaf(h, 71).unwrap();
            let at = native_table::table::hot::place_of(h, shape, tail, &l).unwrap();
            assert!(matches!(at, native_table::table::totals::At::Space(_)), "{at:?}");
        }
        let vals = |k: u64| -> Vec<i64> { (1..n).map(|c| (k as i64 * 31 + c as i64) % 1_000).collect() };
        for k in 0..60u64 {
            tb.upsert(&mut key_scratch(), &mut Src::new(&wide_row(n, k, &vals(k), 4))).unwrap();
        }
        let tail = root::u64_at(tb.host(), tb.root(), root::TAIL).unwrap();
        let mut counts = Vec::new();
        for k in 0..20u64 {
            let rid = rid_of(&tb, &[(id(0), V::U(k))]).unwrap();
            let Some(read::Row::Buffered(at)) = read::find(tb.host(), tb.root(), rid).unwrap() else { panic!() };
            if at.block == tail {
                continue;
            }
            // A leaf whose total lies in the totals space, and one whose total the hot state holds set to the
            // value it holds.
            let mut v = vals(k);
            v[70] += 1;
            v[3] = vals(k)[3];
            tb.host_mut().end_message();
            tb.upsert(&mut key_scratch(), &mut Src::new(&wide_row(n, k, &v, 4))).unwrap();
            counts.push(tb.host_mut().end_message());
        }
        assert!(!counts.is_empty() && counts.iter().all(|&c| c == 2), "{counts:?}");
        counts
    });
}

// ---------------------------------------------------------------- wide rows

/// A schema of a Nat key, `n − 1` i64 leaves and a Text: n integer leaves.
fn wide_schema(n: usize) -> Vec<u8> {
    let mut cols = vec![t::scalar(ty::NAT)];
    cols.extend((1..n).map(|_| t::scalar(ty::I64)));
    cols.push(t::scalar(ty::TEXT));
    schema(&cols).0
}

fn wide_row(n: usize, k: u64, vals: &[i64], text: usize) -> Vec<(u32, V)> {
    let mut r = vec![(id(0), V::U(k))];
    r.extend((1..n).map(|c| (id(c as u32), V::I(vals[c - 1]))));
    r.push((id(n as u32), V::Bytes(vec![b't'; text])));
    r
}

// ---------------------------------------------------------------- golden groups

/// Compares an image with `golden/groups/<name>.bin`, or writes it when `NT_GOLDEN_WRITE` is set.
fn golden(name: &str, img: &[u8]) {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../golden/groups");
    let path = dir.join(format!("{name}.bin"));
    if std::env::var_os("NT_GOLDEN_WRITE").is_some() {
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(&path, img).unwrap();
        return;
    }
    let want = std::fs::read(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    assert_eq!(want.len(), img.len(), "{name}: length");
    if let Some(i) = want.iter().zip(img).position(|(a, b)| a != b) {
        panic!("{name}: first differing byte at {i}");
    }
}

/// Fills the open group of `tb` (whose schema image is `img`) with the rows `row` makes, deleting the keys `kill`
/// says before the insert that fills the group and seals it (that row goes to the next group); returns the
/// sealed group's page and the live rows. The rows that fit the group are found first on a table of their own.
fn one_group(
    tb: &mut Table<'_, VecHost>,
    img: &[u8],
    mut row: impl FnMut(u64) -> Vec<(u32, V)>,
    kill: impl Fn(u64) -> bool,
) -> (u64, BTreeMap<u64, Vec<(u32, V)>>) {
    let all: Vec<Vec<(u32, V)>> = {
        let mut h2 = VecHost::new(FILLS[0]);
        let (mut t2, _) = Table::create(&mut h2, 1, img).unwrap();
        let mut all = Vec::new();
        while open_group(t2.host(), t2.root()) == 0 {
            all.push(row(all.len() as u64));
            t2.upsert(&mut key_scratch(), &mut Src::new(all.last().unwrap())).unwrap();
        }
        all
    };
    let g = root::u64_at(tb.host(), tb.root(), root::OPEN_GROUP).unwrap();
    let mut rows = BTreeMap::new();
    let p = all.len() - 1;
    for (k, r) in all.iter().enumerate().take(p) {
        tb.upsert(&mut key_scratch(), &mut Src::new(r)).unwrap();
        rows.insert(k as u64, r.clone());
    }
    for key in rows.keys().copied().filter(|&x| kill(x)).collect::<Vec<_>>() {
        tb.remove(&mut key_scratch(), &mut Src::new(&[(id(0), rows[&key][0].1.clone())])).unwrap();
        rows.remove(&key);
    }
    tb.upsert(&mut key_scratch(), &mut Src::new(&all[p])).unwrap();
    assert_eq!(
        root::u64_at(tb.host(), tb.root(), root::OPEN_GROUP).unwrap(),
        g + 1,
        "the last insert sealed the group"
    );
    maintain_all(tb);
    (group_page(tb, g), rows)
}

/// Every row of `rows` reads back from the table as written.
fn reads_back(tb: &Table<'_, VecHost>, m: Option<&Model>, rows: &BTreeMap<u64, Vec<(u32, V)>>) {
    for row in rows.values() {
        let (_, got) = get_row(tb, &row[..1]).expect("present");
        let want = match m {
            Some(m) => expected(m, row),
            None => row.clone(),
        };
        assert_eq!(got, want);
    }
}

/// Text of `len` bytes: `pre` ASCII bytes, then `ch` repeated while it fits, then ASCII.
fn fixed_text(len: usize, pre: usize, ch: &str) -> Vec<u8> {
    let mut v = vec![b'x'; pre];
    while v.len() + ch.len() <= len {
        v.extend_from_slice(ch.as_bytes());
    }
    v.resize(len, b'y');
    v
}

/// The live value of a Text leaf holding image offset `b`, given the leaf's value places in the image: its
/// key and the offset of `b` in it.
fn value_at(tb: &Table<'_, VecHost>, pg: u64, o: u64, rows: &BTreeMap<u64, Vec<(u32, V)>>, b: u64) -> (u64, u64) {
    let gv = GroupView::open(tb.host(), pg).unwrap();
    let ld = gv.leaf(o).unwrap();
    for (key, _) in rows {
        let rid = rid_of(tb, &[(id(0), V::U(*key))]).unwrap();
        let pos = rid % GROUP_SLOTS;
        let slot = gv.slot(pos).unwrap().unwrap();
        if let group::GCell::Bytes { off, len } = gv.cell(&ld, slot, pos).unwrap() {
            if off <= b && b < off + len {
                return (*key, b - off);
            }
        }
    }
    panic!("no value holds image offset {b}");
}

/// Builds a group whose Text leaf (ordinal 1) has characters of the given widths straddling image offsets
/// 65,536 and 131,072: values of fixed length, so the places do not move; a first build finds the values
/// holding the two offsets, a second gives them the characters.
fn straddling_group(h: &mut VecHost, len: usize, live: u64, widths: [usize; 2]) -> Vec<u8> {
    let (img, _) = schema(&[t::scalar(ty::NAT), t::scalar(ty::TEXT)]);
    let ch = |w: usize| match w {
        2 => "é",
        3 => "€",
        _ => "😀",
    };
    let mut plan: BTreeMap<u64, (usize, &str)> = BTreeMap::new();
    for round in 0..2 {
        let (mut tb, _) = Table::create(&mut *h, 1, &img).unwrap();
        let (pg, rows) = one_group(
            &mut tb,
            &img,
            |k| {
                let (pre, c) = plan.get(&k).copied().unwrap_or((0, "a"));
                vec![(id(0), V::U(k)), (id(1), V::Bytes(fixed_text(len, pre, c)))]
            },
            |k| k >= live,
        );
        if round == 0 {
            for (i, edge) in [PAGE, 2 * PAGE].into_iter().enumerate() {
                let (key, o) = value_at(&tb, pg, 1, &rows, edge);
                let w = widths[i];
                assert!(o >= 1 && o as usize + w < len, "an edge inside a value");
                // A character starts one byte before the edge, so it straddles it.
                let pre = (o as usize - 1) % w;
                plan.insert(key, (pre, ch(w)));
            }
            continue;
        }
        let bytes = image_bytes(tb.host(), pg);
        for edge in [PAGE, 2 * PAGE] {
            assert_eq!(bytes[edge as usize] & 0xC0, 0x80, "a character straddles image offset {edge}");
            assert!(bytes[edge as usize - 1] >= 0xC0, "it starts one byte before");
        }
        reads_back(&tb, None, &rows);
        return bytes;
    }
    unreachable!()
}

#[test]
fn golden_groups() {
    let m = model_schema();
    per_fill(|h, _| {
        let mut out = Vec::new();
        // Every flat kind, nulls, medium and huge values and big integers, compacted: 4,000 of 4,096 rows
        // deleted.
        {
            let (mut tb, _) = Table::create(&mut *h, 21, &m.img).unwrap();
            let mut r = XorShift(2_024);
            let (pg, rows) = one_group(
                &mut tb,
                &m.img,
                |k| {
                    let mut row = model_row(&mut r, 10 + 3 * k, k % 1_000 == 7);
                    if k % 1_000 == 7 {
                        row[1].1 = V::Bytes(vec![b'h'; HUGE_VALUE as usize + 1 + k as usize]);
                    }
                    row
                },
                |k| k % 43 != 0,
            );
            let img = image_bytes(tb.host(), pg);
            assert_ne!(u16::from_le_bytes(img[46..48].try_into().unwrap()) & group::GF_COMPACTED, 0);
            check_layout(&img);
            reads_back(&tb, Some(&m), &rows);
            golden("flat_kinds", &img);
            out.push(("flat_kinds", img.len(), nt_testhost_hash(&img)));
        }
        // Narrow leaves over every position, 300 dead positions stored as nulls; the key a `Seq`.
        {
            let (img, _) = schema(&[
                t::scalar(ty::NAT),
                t::scalar(ty::I32),
                t::scalar(ty::BOOL),
                t::scalar(ty::U8),
                t::opt(t::scalar(ty::U16)),
                t::scalar(ty::I64),
            ]);
            let (mut tb, _) = Table::create(&mut *h, 22, &img).unwrap();
            let (pg, rows) = one_group(
                &mut tb,
                &img,
                |k| {
                    vec![
                        (id(0), V::U(1_000 + 2 * k)),
                        (id(1), V::I(k as i64 % 300 - 150)),
                        (id(2), V::Bool(k % 5 == 0)),
                        (id(3), V::U(k % 3)),
                        (id(4), if k % 7 == 0 { V::Null } else { V::U(k % 60_000) }),
                        (id(5), V::I(-7)),
                    ]
                },
                |k| k % 13 == 4,
            );
            let img = image_bytes(tb.host(), pg);
            assert_eq!(u16::from_le_bytes(img[46..48].try_into().unwrap()) & group::GF_COMPACTED, 0);
            let gv = GroupView::open(tb.host(), pg).unwrap();
            assert_eq!(gv.leaf(0).unwrap().form, group::form::SEQ, "keys 1,000 + 2·position");
            assert_eq!(gv.leaf(5).unwrap().form, group::form::SEQ, "a constant");
            assert_eq!(gv.leaf(1).unwrap().form, group::form::I16);
            check_layout(&img);
            reads_back(&tb, None, &rows);
            golden("flat_plain", &img);
            out.push(("flat_plain", img.len(), nt_testhost_hash(&img)));
        }
        // Text across image blocks: 2- and 3-byte characters in the inline data region; 4- and 2-byte ones
        // in the out-of-line area.
        let img = straddling_group(h, 1_000, 150, [2, 3]);
        check_layout(&img);
        golden("flat_inline", &img);
        out.push(("flat_inline", img.len(), nt_testhost_hash(&img)));
        let img = straddling_group(h, 2_500, 60, [4, 2]);
        check_layout(&img);
        assert!(u64::from_le_bytes(img[88..96].try_into().unwrap()) < PAGE, "the out-of-line area holds the edges");
        golden("flat_ool", &img);
        out.push(("flat_ool", img.len(), nt_testhost_hash(&img)));
        out
    });
}

// ---------------------------------------------------------------- a group's ranges

/// A sealed group stores no slot for a position past its positions, and refuses a segment past its segment
/// table as `Corrupt(Range)`.
#[test]
fn group_refuses_positions_and_segments_past_its_end() {
    let (img, _) = schema(&[t::scalar(ty::NAT), t::scalar(ty::TEXT)]);
    let mut h = VecHost::new(FILLS[0]);
    let (mut tb, _) = Table::create(&mut h, 1, &img).unwrap();
    let mut k = 0;
    while sealed_groups(&tb).is_empty() {
        tb.upsert(&mut key_scratch(), &mut Src::new(&[(id(0), V::U(k)), (id(1), V::text("x"))])).unwrap();
        maintain_all(&mut tb);
        k += 1;
    }
    let (_, pg) = sealed_groups(&tb)[0];
    let gv = GroupView::open(tb.host(), pg).unwrap();
    assert_eq!(gv.slot(gv.p).unwrap(), None);
    assert_eq!(gv.slot(u64::MAX).unwrap(), None);
    assert_eq!(gv.seg(gv.s).err(), Some(corrupt(ImageId::Group(gv.g), Corruption::Range, gv.s)));
}

// ---------------------------------------------------------------- keys of several parts

/// Row k's key: a Text of k mod 7, a Nat of k / 7 and an Int of −k, parts 0 to 2 of column 0.
fn tuple_key(k: u64) -> Vec<(u32, V)> {
    vec![(0, V::text(&format!("part {}", k % 7))), (1, V::U(k / 7)), (2, V::I(-(k as i64)))]
}

/// Row k: its key, a Nat of 2k + `v` and a Text.
fn tuple_row(k: u64, v: u64) -> Vec<(u32, V)> {
    let mut r = tuple_key(k);
    r.extend([(1 << 16, V::U(2 * k + v)), (2 << 16, V::text(&format!("row {k}")))]);
    r
}

/// The schema image of version 1: the key, a Nat with an index, a Text; version 2 adds an optional Nat.
fn tuple_schema(version: u32) -> Vec<u8> {
    let col = |ty: Vec<u8>, added: u32| VCol { ty, added, dropped: 0, default: None };
    let mut cols = vec![
        col(vec![ty::TUPLE, 3, 0, ty::TEXT, ty::NAT, ty::INT], 1),
        col(t::scalar(ty::NAT), 1),
        col(t::scalar(ty::TEXT), 1),
    ];
    if version == 2 {
        cols.push(col(t::opt(t::scalar(ty::NAT)), 2));
    }
    let mut part = [(0, false); 7];
    part[0] = (1 << 16, false);
    schema_versioned(version, &cols, &[IndexDecl { id: 1, flags: 0, w: 16, parts: 1, part }]).0
}

/// Every live row as a scan hands it out, and as the index walk on the Nat does.
fn scans(tb: &Table<'_, VecHost>) -> (Vec<(u32, V)>, Vec<(u32, V)>) {
    let mut s = Sink::default();
    assert_eq!(tb.scan_where(None, 0, u64::MAX, &mut s).unwrap(), None);
    let mut rids = Vec::new();
    tb.walk(1, Dir::Fwd, Start::End, u64::MAX, &mut [0; 256], |_, rid| Ok(rids.push(rid))).unwrap();
    let mut w = Sink::default();
    for rid in rids {
        assert!(tb.get_rid(rid, &mut w).unwrap());
    }
    (s.cells, w.cells)
}

/// A key of several parts: a table whose key is a tuple of a Text, a Nat and an Int has a key leaf per part,
/// the ids of column 0. Rows are inserted, replaced, removed and read back by their keys, and a key that differs
/// from a row's in one part finds no row; a scan and an index walk hand each row out with its key parts first; a
/// compaction and a change of the row type keep every row under its key; rows removed by a range of the index
/// are found by the keys read from them.
#[test]
fn tuple_keys() {
    let mut h = VecHost::new(FILLS[0]);
    let (mut tb, _) = Table::create(&mut h, 1, &tuple_schema(1)).unwrap();
    let n = GROUP_SLOTS + 500;
    for k in 0..n {
        assert!(matches!(
            tb.upsert(&mut key_scratch(), &mut Src::new(&tuple_row(k, 0))).unwrap().0,
            Upsert::Inserted(_)
        ));
    }
    for k in (0..n).step_by(5) {
        assert!(matches!(
            tb.upsert(&mut key_scratch(), &mut Src::new(&tuple_row(k, 1))).unwrap().0,
            Upsert::Replaced(_)
        ));
    }
    // A third of the packed group removed: a compaction is queued.
    for k in (0..n).step_by(3) {
        assert!(tb.remove(&mut key_scratch(), &mut Src::new(&tuple_key(k))).unwrap().0.is_some());
    }
    assert_ne!(tb.wake().unwrap(), Wake::Idle);
    let live: Vec<u64> = (0..n).filter(|k| k % 3 != 0).collect();
    let want = |k: u64, extra: &[(u32, V)]| [tuple_row(k, u64::from(k % 5 == 0)), extra.to_vec()].concat();
    for added in [false, true] {
        let extra = if added { vec![(3 << 16, V::Null)] } else { vec![] };
        for k in 0..n {
            assert_eq!(get_row(&tb, &tuple_key(k)).map(|r| r.1), (k % 3 != 0).then(|| want(k, &extra)), "row {k}");
            for p in 0..3 {
                let mut other = tuple_key(k);
                other[p].1 = match &other[p].1 {
                    V::U(x) => V::U(x + 1),
                    V::I(x) => V::I(x - 1),
                    _ => V::text("part 7"),
                };
                assert_eq!(get_row(&tb, &other).map(|r| r.1), None, "row {k}, part {p} changed");
            }
        }
        let (scanned, walked) = scans(&tb);
        let rows: Vec<(u32, V)> = live.iter().flat_map(|&k| want(k, &extra)).collect();
        assert_eq!((scanned, walked), (rows.clone(), rows));
        if !added {
            maintain_all(&mut tb);
            tb.evolve(&tuple_schema(2)).unwrap();
        }
    }
    let enc = |tb: &Table<'_, VecHost>, x: u64| {
        let mut b = [0u8; 32];
        let n = tb.index_key(1, &mut Src::new(&[(1 << 16, V::U(x))]), &mut b).unwrap();
        b[..n].to_vec()
    };
    let (from, to) = (enc(&tb, 1_000), enc(&tb, 3_000));
    let gone = |k: u64| k % 3 != 0 && (1_000..=3_000).contains(&(2 * k + u64::from(k % 5 == 0)));
    let (removed, _) = tb.remove_range(&mut key_scratch(), 1, Some(&from), Some(&to)).unwrap();
    assert_eq!(removed, (0..n).filter(|&k| gone(k)).count() as u64);
    for k in 0..n {
        let extra = [(3 << 16, V::Null)];
        assert_eq!(
            get_row(&tb, &tuple_key(k)).map(|r| r.1),
            (k % 3 != 0 && !gone(k)).then(|| want(k, &extra)),
            "row {k} after the range"
        );
    }
}

// ---------------------------------------------------------------- emptying a table, and pages given back

/// Key, an indexed Nat, an indexed Text and a Text that is long now and then.
fn clear_schema() -> Vec<u8> {
    let ix = |id: u8, leaf: u32| {
        let mut part = [(0, false); 7];
        part[0] = (leaf, false);
        IndexDecl { id, flags: 0, w: 16, parts: 1, part }
    };
    let cols = [t::scalar(ty::NAT), t::scalar(ty::NAT), t::scalar(ty::TEXT), t::scalar(ty::TEXT)];
    schema_indexed(&cols, &[ix(1, 1 << 16), ix(2, 2 << 16)]).0
}

fn clear_row(k: u64, v: u64) -> Vec<(u32, V)> {
    let long = if k % 97 == 0 { "x".repeat(70_000) } else { format!("note {k}") };
    vec![(0, V::U(k)), (1 << 16, V::U(v)), (2 << 16, V::text(&format!("t{}", k % 13))), (3 << 16, V::text(&long))]
}

fn put(tb: &mut Table<'_, VecHost>, k: u64, v: u64) -> Upsert {
    tb.write_step().unwrap();
    tb.upsert(&mut key_scratch(), &mut Src::new(&clear_row(k, v))).unwrap().0
}

/// Every row a scan hands out, with the walks of both indexes and the sum of the Nat.
fn rows(tb: &Table<'_, VecHost>) -> (Vec<(u32, V)>, usize, u64) {
    let mut s = Sink::default();
    assert_eq!(tb.scan_where(None, 0, u64::MAX, &mut s).unwrap(), None);
    let mut walked = 0;
    for ix in [1, 2] {
        tb.walk(ix, Dir::Fwd, Start::End, u64::MAX, &mut [0; 256], |_, _| Ok(walked += 1)).unwrap();
    }
    let (total, n) = tb.sum(1 << 16, &mut [0; 64]).unwrap();
    let want: u64 = s
        .cells
        .iter()
        .filter_map(|(l, v)| if let (true, V::U(x)) = (*l == 1 << 16, v) { Some(*x) } else { None })
        .sum();
    assert_eq!(total, Total::Small(i128::from(want)), "the sum of the Nat");
    (s.cells, walked, n)
}

/// Pages the table's areas hold.
fn held_pages(h: &VecHost, tbl: u64) -> u64 {
    (0..AREAS as u32).map(|a| nt_testhost::held_pages(h, tbl, a)).sum()
}

/// Runs maintenance steps until none is pending; each step gives back at most 16 pages, but for those that give
/// back a group's images, one a group. Returns the steps.
fn reclaim(tb: &mut Table<'_, VecHost>) -> u64 {
    let (mut steps, mut groups) = (0, 0);
    while tb.wake().unwrap() != Wake::Idle {
        tb.host_mut().take_log();
        let ran = tb.step().unwrap();
        let freed = tb.host_mut().take_log().iter().filter(|c| matches!(c, Call::PageFree(_))).count();
        groups += u64::from(ran == Ran::Free && freed > 16);
        steps += 1;
    }
    assert!(groups <= 4, "{groups} steps gave back more than 16 pages");
    steps
}

/// Clears the table and runs maintenance to the end: the host then lends exactly the pages the table's areas hold,
/// area 15 holds the schema page alone, and the blocks in use are an empty table's and one radix block.
fn cleared(tb: &mut Table<'_, VecHost>, fill: u8) {
    tb.clear().unwrap();
    reclaim(tb);
    let mut fresh = VecHost::new(fill);
    let (_, ftbl) = Table::create(&mut fresh, 7, &clear_schema()).unwrap();
    let (h, tbl) = (tb.host(), tb.root());
    assert_eq!(h.live_pages() as u64, held_pages(h, tbl), "the host's pages are the table's");
    assert_eq!(AreaRecord::read(h, tbl, 15).unwrap().pages, 1, "the schema page alone");
    let used0 = |h: &VecHost, tbl| nt_testhost::used_blocks(h, tbl, 0);
    assert_eq!(used0(h, tbl), used0(&fresh, ftbl) + 1, "an empty table's blocks and a radix block");
}

/// A table filled with `n` rows: replaced, removed and long rows among them, a compaction queued once a group is
/// packed.
fn filled(h: &mut VecHost, n: u64) -> u64 {
    let (mut tb, tbl) = Table::create(h, 7, &clear_schema()).unwrap();
    for k in 0..n {
        assert!(matches!(put(&mut tb, k, k), Upsert::Inserted(_)));
    }
    for k in (0..n).step_by(3) {
        assert!(matches!(put(&mut tb, k, k + 1), Upsert::Replaced(_)));
    }
    for k in (0..n).step_by(4) {
        tb.remove(&mut key_scratch(), &mut Src::new(&[(0, V::U(k))])).unwrap();
    }
    tbl
}

/// Emptying a table with `clear`: tables of buffered rows only, of packed groups with patches, long values, two indexes
/// and a queued compaction, and an empty one. After the clear every read finds no row and the compaction queue is
/// empty; rows written after it read back. Its cost does not grow with the table. Maintenance then gives back every
/// page the old rows used except the root block's, a few pages a step: the host lends exactly the pages the table's
/// areas hold, area 15 holds the schema page alone, and the blocks in use are an empty table's and one radix block. The
/// host refuses any access to a page it took back, so no block of one is still read.
#[test]
fn clear_tables() {
    for fill in FILLS {
        for n in [0, 300, GROUP_SLOTS + 700, 3 * GROUP_SLOTS] {
            let mut h = VecHost::new(fill);
            h.set_logging(false);
            let tbl = filled(&mut h, n);
            h.set_logging(true);
            let mut tb = Table::open(&mut h, tbl).unwrap();
            assert_eq!(tb.clear().unwrap(), Wake::Later);
            assert!(!jobs::queued(tb.host(), tbl).unwrap(), "no compaction queued");
            assert_eq!(tb.len().unwrap(), 0);
            assert_eq!(rows(&tb), (vec![], 0, 0));
            for k in [0, 1, 97, n.saturating_sub(1)] {
                assert!(!tb.get(&mut key_scratch(), &mut Src::new(&[(0, V::U(k))]), &mut Sink::default()).unwrap());
            }
            assert_eq!(tb.count(&mut key_scratch(), 1, &mut Src::new(&[(1 << 16, V::U(1))])).unwrap(), 0);
            // Rows written after the clear read back, while and after its memory goes back.
            for k in 0..200 {
                assert!(matches!(put(&mut tb, k, 2 * k), Upsert::Inserted(_)));
            }
            let steps = reclaim(&mut tb);
            let (cells, walked, count) = rows(&tb);
            assert_eq!((cells.len(), walked, count), (800, 400, 200), "{n} rows: {steps} steps");
            cleared(&mut tb, fill);
        }
    }
}

/// Area 0 and area 1 of more than 512 pages: area 0's page list has a radix block of each height.
#[test]
fn clear_large_areas() {
    let mut h = VecHost::new(FILLS[0]);
    h.set_logging(false);
    let (_, tbl) = Table::create(&mut h, 7, &clear_schema()).unwrap();
    for _ in 0..16 * 1_100 {
        native_table::area::alloc_block(&mut h, tbl, 0).unwrap();
    }
    for _ in 0..16 * 600 {
        native_table::area::alloc_block(&mut h, tbl, 1).unwrap();
    }
    assert_eq!(AreaRecord::read(&h, tbl, 0).unwrap().page_list.height, 2);
    let mut tb = Table::open(&mut h, tbl).unwrap();
    tb.clear().unwrap();
    let steps = reclaim(&mut tb);
    assert!(steps >= (1_100 + 600) / 16, "{steps} steps");
    let h = tb.host();
    assert_eq!(h.live_pages() as u64, held_pages(h, tbl));
}

/// A second and a third clear before the first one's memory is all back are reclaimed in order.
#[test]
fn clear_while_reclaiming() {
    let mut h = VecHost::new(FILLS[1]);
    h.set_logging(false);
    let tbl = filled(&mut h, 2 * GROUP_SLOTS + 100);
    let mut tb = Table::open(&mut h, tbl).unwrap();
    tb.clear().unwrap();
    for k in 0..GROUP_SLOTS + 50 {
        put(&mut tb, k, k);
    }
    // Part of the first clear's memory is back; a second clear parks the rows written since, and a third, in the
    // middle of the second's pages, parks the rows written since that.
    tb.clear().unwrap();
    for k in 0..300 {
        put(&mut tb, k, k);
    }
    for _ in 0..40 {
        tb.step().unwrap();
    }
    tb.clear().unwrap();
    for k in 0..100 {
        put(&mut tb, k, 1);
    }
    reclaim(&mut tb);
    assert_eq!(tb.len().unwrap(), 100);
    assert_eq!(rows(&tb).2, 100);
    cleared(&mut tb, FILLS[1]);
}

/// Rows removed one at a time give back, through the sweeps of maintenance, the pages whose blocks are all free, while
/// rows written during a sweep read back; a clear in the middle of a sweep gives back the rest.
#[test]
fn removals_give_back_pages() {
    for fill in FILLS {
        let n = 3 * GROUP_SLOTS;
        let mut h = VecHost::new(fill);
        h.set_logging(false);
        let tbl = filled(&mut h, n);
        let mut tb = Table::open(&mut h, tbl).unwrap();
        reclaim(&mut tb);
        let own01 = |h: &VecHost| nt_testhost::held_pages(h, tbl, 0) + nt_testhost::held_pages(h, tbl, 1);
        let full = own01(tb.host());
        let (mut kept, mut swept) = (0u64, 0u64);
        for k in 0..n {
            tb.write_step().unwrap();
            swept += u64::from(root::u8_at(tb.host(), tbl, root::SWEEP_STAGE).unwrap() != 0);
            tb.remove(&mut key_scratch(), &mut Src::new(&[(0, V::U(k))])).unwrap();
            if k % 512 == 0 {
                put(&mut tb, n + k, k);
                kept += k;
            }
        }
        reclaim(&mut tb);
        // The pages emptied since the last sweep wait for the next one, due once as many blocks are freed as the
        // table held pages when the last one began; it is run now.
        let freed = root::u32_at(tb.host(), tbl, root::FREED).unwrap();
        assert!(freed.wrapping_sub(SWEEP_DUE) >= 1 << 31, "no sweep is due");
        let freeing = root::u8_at(tb.host(), tbl, root::FREEING).unwrap();
        root::set_u8(tb.host_mut(), tbl, root::FREEING, freeing | SWEEP).unwrap();
        reclaim(&mut tb);
        let h = tb.host();
        let (live, own) = (h.live_pages() as u64, held_pages(h, tbl));
        assert_eq!(live, own, "the host's pages are the table's");
        assert!(swept > 0 && 4 * own01(h) < full, "{swept} steps in a sweep: {full} pages, then {}", own01(h));
        let (cells, walked, count) = rows(&tb);
        assert_eq!((cells.len() as u64, walked as u64, count), (4 * n / 512, 2 * n / 512, n / 512));
        let (total, _) = tb.sum(1 << 16, &mut [0; 64]).unwrap();
        assert_eq!(total, Total::Small(i128::from(kept)));
        // A clear while a sweep has blocks taken.
        for k in 0..n {
            put(&mut tb, k, k);
        }
        for k in 0..n {
            tb.remove(&mut key_scratch(), &mut Src::new(&[(0, V::U(k))])).unwrap();
        }
        while root::u64_at(tb.host(), tbl, root::SWEPT_N).unwrap() == 0 {
            assert_ne!(tb.step().unwrap(), Ran::Nothing, "a sweep takes blocks");
        }
        cleared(&mut tb, fill);
    }
}

/// Freeing a table gives back every page it holds, at once: a table of buffered rows only, of packed groups with
/// patches, long values, two indexes and a queued compaction, an empty one, one whose two clears are partly
/// reclaimed, and one whose sweep has blocks taken. Another table on the same host keeps its rows, and the host then
/// lends exactly that table's pages; it refuses any access to a page it took back, so no page is read once freed.
#[test]
fn free_whole_tables() {
    for fill in FILLS {
        for (n, how) in
            [(0, 0), (300, 0), (GROUP_SLOTS + 700, 0), (3 * GROUP_SLOTS, 0), (2 * GROUP_SLOTS, 1), (3 * GROUP_SLOTS, 2)]
        {
            let mut h = VecHost::new(fill);
            h.set_logging(false);
            let keep = filled(&mut h, 500);
            let before = rows(&Table::open(&mut h, keep).unwrap());
            let tbl = filled(&mut h, n);
            let mut tb = Table::open(&mut h, tbl).unwrap();
            if how == 1 {
                tb.clear().unwrap();
                for k in 0..5 {
                    put(&mut tb, k, k);
                }
                tb.clear().unwrap();
                let first = root::u64_at(tb.host(), tbl, root::PARK_FIRST).unwrap();
                assert_ne!(first, root::u64_at(tb.host(), tbl, root::PARK_LAST).unwrap(), "two clears pending");
                for k in 0..5 {
                    put(&mut tb, k, k);
                }
            } else if how == 2 {
                for k in 0..n {
                    tb.write_step().unwrap();
                    tb.remove(&mut key_scratch(), &mut Src::new(&[(0, V::U(k))])).unwrap();
                }
                while root::u64_at(tb.host(), tbl, root::SWEPT_N).unwrap() == 0 {
                    assert_ne!(tb.step().unwrap(), Ran::Nothing, "a sweep takes blocks");
                }
            }
            tb.free().unwrap();
            assert_eq!(h.live_pages() as u64, held_pages(&h, keep), "{n} rows: the host's pages are the other table's");
            assert_eq!(rows(&Table::open(&mut h, keep).unwrap()), before, "{n} rows: the other table's rows");
        }
    }
}

// ---------------------------------------------------------------- keys of any length

// ---------------------------------------------------------------- deletes, and the sweep's pace

/// Rows of a 1,900-byte Text with an indexed Nat, 240 to a group.
fn wide_index_schema() -> Vec<u8> {
    let mut part = [(0, false); 7];
    part[0] = (1 << 16, false);
    let ix = IndexDecl { id: 1, flags: 0, w: 16, parts: 1, part };
    schema_indexed(&[t::scalar(ty::NAT), t::scalar(ty::NAT), t::scalar(ty::TEXT)], &[ix]).0
}

fn wide_index_row(k: u64) -> Vec<(u32, V)> {
    vec![(0, V::U(k)), (1 << 16, V::U(k * 3)), (2 << 16, V::Bytes(vec![b'a' + (k % 26) as u8; 1_900]))]
}

/// Every row of a table of wide rows deleted one at a time, each delete after the step a write runs: the groups'
/// images go back as their rows go, each group is dropped with its last row, and the sweeps give back the pages of
/// 4 KiB blocks, so the table ends holding a few pages more than a fresh one. The open group holds one row.
#[test]
fn every_row_deleted_one_by_one() {
    for fill in FILLS {
        let mut h = VecHost::new(fill);
        h.set_logging(false);
        let (mut tb, tbl) = Table::create(&mut h, 9, &wide_index_schema()).unwrap();
        let n = 2_401;
        for k in 0..n {
            tb.write_step().unwrap();
            tb.upsert(&mut key_scratch(), &mut Src::new(&wide_index_row(k))).unwrap();
        }
        let full = held_pages(tb.host(), tbl);
        let mut most_images = 0;
        for k in 0..n {
            tb.write_step().unwrap();
            tb.remove(&mut key_scratch(), &mut Src::new(&[(0, V::U(k))])).unwrap();
            most_images = most_images.max(AreaRecord::read(tb.host(), tbl, IMAGE_AREA).unwrap().pages);
        }
        reclaim(&mut tb);
        let h = tb.host();
        let mut fresh = VecHost::new(fill);
        let (_, ftbl) = Table::create(&mut fresh, 9, &wide_index_schema()).unwrap();
        let (own, new) = (held_pages(h, tbl), held_pages(&fresh, ftbl));
        assert_eq!(h.live_pages() as u64, own, "the host's pages are the table's");
        assert!(sealed_groups(&tb).is_empty(), "every group dropped");
        assert_eq!(AreaRecord::read(h, tbl, IMAGE_AREA).unwrap().pages, 1, "the schema page alone");
        assert!(most_images > 60 && full > 90, "{most_images} image pages, {full} pages in all");
        assert!(own <= new + 6, "{own} pages held after the deletes, {new} by a fresh table");
    }
}

/// When the next sweep falls due: after as many freed blocks as the larger of the pages the table holds (areas 0
/// and 1, and its image pages) and its two page lists' entries ÷ 16.
fn sweep_due(h: &VecHost, tbl: u64) -> u32 {
    let r = |a| AreaRecord::read(h, tbl, a).unwrap();
    let held = u64::from(r(0).held) + u64::from(r(1).held) + r(IMAGE_AREA).pages;
    held.max((r(0).pages + r(1).pages) / 16) as u32
}

/// Runs the step that starts a sweep: the root's count then starts as many blocks below `SWEEP_DUE` as are due.
fn start_sweep(tb: &mut Table<'_, VecHost>) -> u32 {
    let tbl = tb.root();
    assert_eq!(root::u8_at(tb.host(), tbl, root::SWEEP_STAGE).unwrap(), 0);
    let due = sweep_due(tb.host(), tbl);
    assert_eq!(tb.step().unwrap(), Ran::Free);
    assert_eq!(root::u32_at(tb.host(), tbl, root::FREED).unwrap(), SWEEP_DUE.wrapping_sub(due));
    due
}

/// A sweep gives back area 1's 600 wholly free pages: each page-list entry becomes odd, naming the entry given
/// back before it, the area's record counts no page held, and new pages take the entries given back, last first,
/// the list's length unchanged. The first sweep is due after as many freed blocks as the pages the table holds;
/// the next one, with the lists far longer than the pages held, after the lists' entries ÷ 16.
#[test]
fn sweeps_reuse_page_list_entries() {
    let mut h = VecHost::new(FILLS[0]);
    h.set_logging(false);
    let (_, tbl) = Table::create(&mut h, 7, &clear_schema()).unwrap();
    let blocks: Vec<u64> = (0..16 * 600).map(|_| alloc_block(&mut h, tbl, 1).unwrap()).collect();
    for &b in &blocks {
        free_block(&mut h, tbl, 1, b).unwrap();
    }
    let mut tb = Table::open(&mut h, tbl).unwrap();
    let due = start_sweep(&mut tb);
    assert!(due > 600, "the pages held: {due}");
    reclaim(&mut tb);
    let r1 = AreaRecord::read(tb.host(), tbl, 1).unwrap();
    assert_eq!((r1.pages, r1.held, r1.reuse), (600, 0, 600));
    for i in 0..600 {
        assert_eq!(r1.page_list.get(tb.host(), i).unwrap(), (i << 1) | 1, "entry {i}");
    }
    assert_eq!(tb.host().live_pages() as u64, held_pages(tb.host(), tbl), "the host's pages are the table's");
    // A sweep with nothing to give back, run now: due after the lists' entries ÷ 16.
    let freeing = root::u8_at(tb.host(), tbl, root::FREEING).unwrap();
    root::set_u8(tb.host_mut(), tbl, root::FREEING, freeing | SWEEP).unwrap();
    let r0 = AreaRecord::read(tb.host(), tbl, 0).unwrap();
    assert_eq!(start_sweep(&mut tb) as u64, (r0.pages + 600) / 16);
    reclaim(&mut tb);
    // New pages take the entries given back, the last one first.
    let h = tb.host_mut();
    for (n, i) in (1..=3).zip([599, 598, 597]) {
        let b: Vec<u64> = (0..16).map(|_| alloc_block(&mut *h, tbl, 1).unwrap()).collect();
        let r1 = AreaRecord::read(&*h, tbl, 1).unwrap();
        assert_eq!((r1.pages, r1.held, r1.reuse), (600, n, i));
        assert_eq!(r1.page_list.get(&*h, i).unwrap(), b[0], "entry {i}");
    }
    assert_eq!(h.live_pages() as u64, held_pages(h, tbl));
}
