//! The row-group image (kind 1): its header, leaf directory and segment table, the packer that lays out the
//! cell area, and the reader of a sealed row's cells.
//!
//! An image is, in order: the 128-byte header; the front metadata (the leaf directory, L × 32 bytes from 128;
//! the rank map when compacted, 640 bytes), its end H rounded up to 8; the
//! cell area from H, per leaf in ordinal order its cell segments, then its `Seq` parameters, then its
//! out-of-line directory, none of which crosses an image block; the inline data region, per
//! variable leaf one run of its inline values in slot order; the out-of-line area, per leaf its medium values
//! and 8-byte huge stubs in slot order; the segment table at an offset ≡ 0 mod 32. Its length is the segment
//! table's end.
//!
//! Positions of segments and out-of-line directories count the image's stored slots: every position of the
//! group, or only the positions live at the seal when the image is compacted.

use crate::consts::{magic, FORMAT_IMAGE, PAGE};
use crate::fault::{corrupt, Corruption, Fault, ImageId};
use crate::image::{Image, ImageReader};
use crate::mem::{rd_u16, rd_u32, rd_u64, rd_u8, sub, PageHost, Region};

use super::page;

// ---- header ----
pub const G_GROUP: u64 = 32;
pub const G_P: u64 = 40;
pub const G_N: u64 = 42;
pub const G_L: u64 = 44;
pub const G_FLAGS: u64 = 46;
pub const G_VERSION: u64 = 48;
pub const G_S: u64 = 52;
pub const G_X: u64 = 56;
pub const G_H: u64 = 60;
pub const G_RANK: u64 = 64;
pub const G_DIR: u64 = 68;
pub const G_OOL_AT: u64 = 88;
pub const G_OOL_BYTES: u64 = 96;
pub const G_V: u64 = 104;
pub const G_SEGS: u64 = 112;
pub const G_FIRST_HUGE: u64 = 120;
pub const HEADER: u64 = 128;
/// Image kind of a group.
pub const KIND_GROUP: u8 = 1;
/// Header flags.
pub const GF_COMPACTED: u16 = 1;
pub const GF_OOL: u16 = 2;
pub const GF_HUGE: u16 = 8;
/// Bytes of the rank map: the kept bitmap, then 64 u16 ranks.
pub const RANK_MAP: u64 = 640;

/// Form codes.
pub mod form {
    pub const BOOL: u8 = 1;
    pub const U8: u8 = 2;
    pub const U16: u8 = 3;
    pub const U32: u8 = 4;
    pub const U64: u8 = 5;
    pub const I8: u8 = 6;
    pub const I16: u8 = 7;
    pub const I32: u8 = 8;
    pub const I64: u8 = 9;
    pub const X16: u8 = 10;
    pub const F32: u8 = 11;
    pub const F64: u8 = 12;
    pub const FIXED: u8 = 13;
    pub const UTF8: u8 = 14;
    pub const BINARY: u8 = 15;
    pub const LEB: u8 = 16;
    pub const ENC: u8 = 19;
    pub const UNIT: u8 = 20;
    pub const SEQ: u8 = 24;
}

// ---- leaf directory entry ----
pub const LD_BYTES: u64 = 32;
/// Flags: validity present, out-of-line values.
pub const LF_VALIDITY: u8 = 1;
pub const LF_OOL: u8 = 2;

// ---- segment table entry ----
pub const SEG_BYTES: u64 = 32;
pub mod seg {
    pub const CELLS: u8 = 0;
    pub const SEQ: u8 = 2;
    pub const OOL: u8 = 3;
    pub const RUN: u8 = 4;
}

/// x rounded up to a multiple of 8.
#[inline]
pub const fn align8(x: u64) -> u64 {
    x.wrapping_add(7) & !7
}

/// Marks in `slots`, a bit a stored slot, the slots of the positions `dead` marks in one 64-position word of a
/// compacted image's rank map: `kept` is the word's kept bitmap, which holds `dead`, and `rank` the slot of its
/// first kept position. Each run of kept positions is placed at once, not each position.
pub fn mark_slots(slots: &mut [u64; 64], kept: u64, rank: u64, dead: u64) {
    // The bits of `dead` at the kept positions, packed from bit 0 in order: each one's slot less `rank`.
    let (mut packed, mut at, mut k) = (0u64, 0u32, kept);
    while k != 0 {
        let s = k.trailing_zeros();
        let n = (k >> s).trailing_ones();
        let run = u64::MAX.checked_shr(64u32.wrapping_sub(n)).unwrap_or(0);
        // at + n ≤ 64, the kept positions in the word.
        packed |= ((dead >> s) & run).checked_shl(at).unwrap_or(0);
        at = at.wrapping_add(n);
        k &= !(run << s);
    }
    let (i, b) = (usize::try_from(rank / 64).unwrap_or(usize::MAX), u32::try_from(rank % 64).unwrap_or(0));
    if let Some(w) = slots.get_mut(i) {
        *w |= packed << b;
    }
    if let Some(w) = slots.get_mut(i.wrapping_add(1)).filter(|_| b != 0) {
        *w |= packed >> 64u32.wrapping_sub(b);
    }
}

/// Whether a form stores its values in the inline data region.
pub fn variable(f: u8) -> bool {
    matches!(f, form::UTF8 | form::BINARY | form::LEB | form::ENC)
}

/// Whether a form has cell segments (with `validity` for those whose cells are validity alone).
pub fn has_cells(f: u8, validity: bool) -> bool {
    match f {
        form::SEQ => false,
        form::UNIT => validity,
        _ => true,
    }
}

/// The cell bytes of a fixed-width form, else 0.
pub fn cell_width(f: u8, fixed_n: u64) -> u64 {
    match f {
        form::U8 | form::I8 => 1,
        form::U16 | form::I16 => 2,
        form::U32 | form::I32 | form::F32 => 4,
        form::U64 | form::I64 | form::F64 => 8,
        form::X16 => 16,
        form::FIXED => fixed_n,
        _ => 0,
    }
}

/// Bytes of a cell segment of k positions.
pub fn cell_bytes(f: u8, width: u64, validity: bool, k: u64) -> u64 {
    let words = k.div_ceil(64).wrapping_mul(8);
    let val = if validity { words } else { 0 };
    let body = match f {
        form::BOOL => words,
        form::UNIT => 0,
        f if variable(f) => align8(k.wrapping_add(1).wrapping_mul(4)),
        _ => align8(k.wrapping_mul(width)),
    };
    val.wrapping_add(body)
}

/// Bytes of an out-of-line directory over n slots with k values.
pub fn ool_dir_bytes(n: u64, k: u64) -> u64 {
    align8(
        n.div_ceil(64)
            .wrapping_mul(8)
            .wrapping_add(n.div_ceil(4_096).wrapping_mul(4))
            .wrapping_add(k.wrapping_add(1).wrapping_mul(4)),
    )
}

/// The offset a part of `bytes` bytes that must not cross an image block takes from `at`.
pub fn place(at: u64, bytes: u64) -> u64 {
    let o = at % PAGE;
    if o.wrapping_add(bytes) > PAGE && o != 0 {
        at.wrapping_add(PAGE.wrapping_sub(o))
    } else {
        at
    }
}

/// A leaf directory entry.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LeafDir {
    pub id: u32,
    pub ordinal: u16,
    pub form: u8,
    pub flags: u8,
    pub positions: u32,
    pub width: u16,
    pub first_seg: u32,
    pub segs: u32,
    pub ool: u32,
}

impl LeafDir {
    pub fn read(b: &[u8]) -> Result<LeafDir, Fault> {
        Ok(LeafDir {
            id: rd_u32(b, 0)?,
            ordinal: rd_u16(b, 4)?,
            form: rd_u8(b, 6)?,
            flags: rd_u8(b, 7)?,
            positions: rd_u32(b, 8)?,
            width: rd_u16(b, 12)?,
            first_seg: rd_u32(b, 16)?,
            segs: rd_u32(b, 20)?,
            ool: rd_u32(b, 24)?,
        })
    }

    pub fn write(&self, b: &mut [u8]) -> Result<(), Fault> {
        use crate::mem::{fill, put_u16, put_u32, put_u8};
        fill(b, 0, LD_BYTES, 0)?;
        put_u32(b, 0, self.id)?;
        put_u16(b, 4, self.ordinal)?;
        put_u8(b, 6, self.form)?;
        put_u8(b, 7, self.flags)?;
        put_u32(b, 8, self.positions)?;
        put_u16(b, 12, self.width)?;
        put_u32(b, 16, self.first_seg)?;
        put_u32(b, 20, self.segs)?;
        put_u32(b, 24, self.ool)
    }

    /// Cell segments: the leaf's segments less its `Seq` part, directory and run.
    pub fn cell_segs(&self) -> u64 {
        let mut s = u64::from(self.segs);
        if self.form == form::SEQ {
            s = s.saturating_sub(1);
        }
        if self.flags & LF_OOL != 0 {
            s = s.saturating_sub(1);
        }
        if variable(self.form) {
            s = s.saturating_sub(1);
        }
        s
    }
}

/// A segment table entry.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Seg {
    pub off: u64,
    pub first: u32,
    pub positions: u32,
    pub bytes: u32,
    pub kind: u8,
}

impl Seg {
    pub fn read(b: &[u8]) -> Result<Seg, Fault> {
        Ok(Seg {
            off: rd_u64(b, 0)?,
            first: rd_u32(b, 8)?,
            positions: rd_u32(b, 12)?,
            bytes: rd_u32(b, 16)?,
            kind: rd_u8(b, 20)?,
        })
    }

    pub fn bytes32(&self) -> Result<[u8; 32], Fault> {
        use crate::mem::{put_u32, put_u64, put_u8};
        let mut b = [0u8; 32];
        put_u64(&mut b, 0, self.off)?;
        put_u32(&mut b, 8, self.first)?;
        put_u32(&mut b, 12, self.positions)?;
        put_u32(&mut b, 16, self.bytes)?;
        put_u8(&mut b, 20, self.kind)?;
        Ok(b)
    }
}

/// A value read from a sealed group's image.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GCell {
    Null,
    Bool(bool),
    U(u64),
    I(i64),
    X16([u8; 16]),
    F32(u32),
    F64(u64),
    Unit,
    /// `len` bytes at image offset `off`: a fixed cell, an inline value or a medium value.
    Bytes {
        off: u64,
        len: u64,
    },
    /// A huge value: entry `index` of the group's long-value list.
    Huge {
        img: Image,
        len: u64,
        index: u64,
    },
}

/// What a `GroupView` reads from a group page and its image's header, kept by callers that reopen the view
/// across host borrows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GroupMeta {
    pub g: u64,
    pub page: u64,
    pub img: Image,
    pub p: u64,
    pub n: u64,
    pub l: u64,
    pub flags: u16,
    pub s: u64,
    pub rank_at: u64,
    pub ool_at: u64,
    pub segs_at: u64,
    pub version: u32,
}

/// A leaf's segments as `GroupView::cell_at` last found them: its cell segment holding slots [first, first + n)
/// (its bytes, at image offset `off`), or the 16 bytes of its `Seq` part; and its run. `Cur::default()` holds
/// none.
#[derive(Clone, Copy, Debug, Default)]
pub struct Cur<'h> {
    cells: &'h [u8],
    off: u64,
    first: u64,
    n: u64,
    run: Seg,
}

/// A group's leaf directory and segment table, each read in one piece (`GroupView::tables`) unless it does not lie
/// in one image block: a read of many leaves of one row finds their entries and segments in them with no further
/// image read. `Tables::default()` holds neither.
#[derive(Clone, Copy, Debug, Default)]
pub struct Tables<'h> {
    pub(crate) dir: &'h [u8],
    pub(crate) segs: &'h [u8],
}

/// Entry `i` of `n` bytes of a table `t` read in one piece, when `t` holds it.
fn entry(t: &[u8], i: u64, n: u64) -> Option<&[u8]> {
    t.get(usize::try_from(i.wrapping_mul(n)).ok()?..).filter(|b| !b.is_empty())
}

/// A sealed group, read through its group page and the checked image reader.
pub struct GroupView<'h, H: PageHost + ?Sized> {
    pub h: &'h H,
    pub g: u64,
    pub page: u64,
    pub img: Image,
    pub p: u64,
    pub n: u64,
    pub l: u64,
    pub flags: u16,
    pub s: u64,
    pub rank_at: u64,
    pub ool_at: u64,
    pub segs_at: u64,
    pub version: u32,
}

impl<'h, H: PageHost + ?Sized> GroupView<'h, H> {
    pub fn open(h: &'h H, page: u64) -> Result<Self, Fault> {
        let pb = h.get(Region::Block(page))?;
        if rd_u32(pb, 0)? != magic::NTGP {
            return Err(corrupt(ImageId::Runtime, Corruption::Header, page));
        }
        let g = rd_u64(pb, page::P_GROUP)?;
        let img = Image::read_record(pb, page::P_IMAGE)?;
        let r = ImageReader::new(h, ImageId::Group(g), &img);
        let hd = r.bytes(0, HEADER)?;
        let id = ImageId::Group(g);
        if rd_u32(hd, 0)? != magic::NTIM || rd_u16(hd, 4)? > FORMAT_IMAGE || rd_u8(hd, 6)? != KIND_GROUP {
            return Err(corrupt(id, Corruption::Header, 0));
        }
        Ok(GroupView {
            h,
            g,
            page,
            img,
            p: u64::from(rd_u16(hd, G_P)?),
            n: u64::from(rd_u16(hd, G_N)?),
            l: u64::from(rd_u16(hd, G_L)?),
            flags: rd_u16(hd, G_FLAGS)?,
            s: u64::from(rd_u32(hd, G_S)?),
            rank_at: u64::from(rd_u32(hd, G_RANK)?),
            ool_at: rd_u64(hd, G_OOL_AT)?,
            segs_at: rd_u64(hd, G_SEGS)?,
            version: rd_u32(hd, G_VERSION)?,
        })
    }

    pub fn meta(&self) -> GroupMeta {
        GroupMeta {
            g: self.g,
            page: self.page,
            img: self.img,
            p: self.p,
            n: self.n,
            l: self.l,
            flags: self.flags,
            s: self.s,
            rank_at: self.rank_at,
            ool_at: self.ool_at,
            segs_at: self.segs_at,
            version: self.version,
        }
    }

    pub fn from_meta(h: &'h H, m: &GroupMeta) -> Self {
        GroupView {
            h,
            g: m.g,
            page: m.page,
            img: m.img,
            p: m.p,
            n: m.n,
            l: m.l,
            flags: m.flags,
            s: m.s,
            rank_at: m.rank_at,
            ool_at: m.ool_at,
            segs_at: m.segs_at,
            version: m.version,
        }
    }

    /// The leaf directory and the segment table, each read in one piece when it lies in one image block.
    pub fn tables(&self) -> Tables<'h> {
        let r = self.reader();
        Tables {
            dir: r.bytes(HEADER, self.l.wrapping_mul(LD_BYTES)).unwrap_or(&[]),
            segs: r.bytes(self.segs_at, self.s.wrapping_mul(SEG_BYTES)).unwrap_or(&[]),
        }
    }

    pub fn reader(&self) -> ImageReader<'h, '_, H> {
        ImageReader::new(self.h, ImageId::Group(self.g), &self.img)
    }

    fn bad(&self, kind: Corruption, at: u64) -> Fault {
        corrupt(ImageId::Group(self.g), kind, at)
    }

    /// The stored slot of position p: p itself, or through the rank map of a compacted image; `None` for a
    /// position the image does not store.
    pub fn slot(&self, p: u64) -> Result<Option<u64>, Fault> {
        if p >= self.p {
            return Ok(None);
        }
        if self.flags & GF_COMPACTED == 0 {
            return Ok(Some(p));
        }
        let r = self.reader();
        let word = r.u64_at(self.rank_at.wrapping_add((p / 64).wrapping_mul(8)))?;
        if word >> (p % 64) & 1 == 0 {
            return Ok(None);
        }
        let rank =
            u64::from(rd_u16(r.bytes(self.rank_at.wrapping_add(512).wrapping_add((p / 64).wrapping_mul(2)), 2)?, 0)?);
        let below = (word & ((1u64 << (p % 64)).wrapping_sub(1))).count_ones();
        Ok(Some(rank.wrapping_add(u64::from(below))))
    }

    /// The leaf directory entry of leaf `o`: the image holds every leaf the table had when it was packed, in
    /// ordinal order. A leaf added later lies past the directory's end and gets an entry without cells, whose
    /// every value reads as null (an added leaf is always nullable and never of type `()`).
    pub fn leaf(&self, o: u64) -> Result<LeafDir, Fault> {
        if o >= self.l {
            return self.added(o);
        }
        LeafDir::read(self.reader().bytes(HEADER.wrapping_add(o.wrapping_mul(LD_BYTES)), LD_BYTES)?)
    }

    /// `leaf`, from `t` when it holds the entry.
    pub fn leaf_in(&self, t: &Tables<'h>, o: u64) -> Result<LeafDir, Fault> {
        if o < self.l {
            if let Some(b) = entry(t.dir, o, LD_BYTES) {
                return LeafDir::read(b);
            }
        }
        self.leaf(o)
    }

    /// The entry of leaf `o`, added after the image was packed: no cells. Kept out of line; a lookup of the
    /// image's own leaves still pays its bound check, about 2 instructions per field read from a packed group.
    #[cold]
    #[inline(never)]
    fn added(&self, o: u64) -> Result<LeafDir, Fault> {
        let ordinal = u16::try_from(o).map_err(|_| self.bad(Corruption::Leaf, o))?;
        Ok(LeafDir { ordinal, form: form::UNIT, ..LeafDir::default() })
    }

    pub fn seg(&self, i: u64) -> Result<Seg, Fault> {
        if i >= self.s {
            return Err(self.bad(Corruption::Range, i));
        }
        Seg::read(self.reader().bytes(self.segs_at.wrapping_add(i.wrapping_mul(SEG_BYTES)), SEG_BYTES)?)
    }

    /// `seg`, from `t` when `T` and `t` holds the entry.
    #[inline(always)]
    fn seg_in<const T: bool>(&self, t: &Tables<'h>, i: u64) -> Result<Seg, Fault> {
        if T && i < self.s {
            if let Some(b) = entry(t.segs, i, SEG_BYTES) {
                return Seg::read(b);
            }
        }
        self.seg(i)
    }

    /// The leaf's segment of `kind` after its cells (`Seq` part, directory or run), from `t` as `seg_in` reads.
    pub(crate) fn tail_seg<const T: bool>(&self, t: &Tables<'h>, ld: &LeafDir, kind: u8) -> Result<Seg, Fault> {
        let first = u64::from(ld.first_seg).wrapping_add(ld.cell_segs());
        for i in first..u64::from(ld.first_seg).wrapping_add(u64::from(ld.segs)) {
            let s = self.seg_in::<T>(t, i)?;
            if s.kind == kind {
                return Ok(s);
            }
        }
        Err(self.bad(Corruption::Link, u64::from(ld.ordinal)))
    }

    /// The cell segment holding slot s, and s's index in it, from `t` as `seg_in` reads.
    #[inline(always)]
    pub(crate) fn cell_seg<const T: bool>(&self, t: &Tables<'h>, ld: &LeafDir, s: u64) -> Result<(Seg, u64), Fault> {
        let (mut lo, mut hi) = (0u64, ld.cell_segs());
        if hi == 0 {
            return Err(self.bad(Corruption::Link, u64::from(ld.ordinal)));
        }
        while hi.wrapping_sub(lo) > 1 {
            let mid = lo.wrapping_add(hi.wrapping_sub(lo) / 2);
            if u64::from(self.seg_in::<T>(t, u64::from(ld.first_seg).wrapping_add(mid))?.first) <= s {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        let sg = self.seg_in::<T>(t, u64::from(ld.first_seg).wrapping_add(lo))?;
        let i = s.checked_sub(u64::from(sg.first)).ok_or(self.bad(Corruption::Range, s))?;
        if i >= u64::from(sg.positions) {
            return Err(self.bad(Corruption::Range, s));
        }
        Ok((sg, i))
    }

    /// The value of leaf `ld` at stored slot s, position p.
    pub fn cell(&self, ld: &LeafDir, s: u64, p: u64) -> Result<GCell, Fault> {
        self.cell_at(ld, &mut Cur::default(), s, p)
    }

    /// `cell`, reading the leaf's segments through `c`: they are found when `c` does not hold slot s, then kept
    /// in it, so a reader of many positions of the group finds each segment once.
    #[inline(always)]
    pub fn cell_at(&self, ld: &LeafDir, c: &mut Cur<'h>, s: u64, p: u64) -> Result<GCell, Fault> {
        self.cell_in::<false>(&Tables::default(), ld, c, s, p)
    }

    /// `cell_at`, finding the leaf's segments in `t` when `T`.
    #[inline(always)]
    pub fn cell_in<const T: bool>(
        &self,
        t: &Tables<'h>,
        ld: &LeafDir,
        c: &mut Cur<'h>,
        s: u64,
        p: u64,
    ) -> Result<GCell, Fault> {
        let r = self.reader();
        if ld.form == form::SEQ {
            if c.cells.is_empty() {
                c.cells = r.bytes(self.tail_seg::<T>(t, ld, seg::SEQ)?.off, 16)?;
            }
            // base + step · p in the leaf's 64-bit range, as the seal checked.
            return Ok(GCell::U(rd_u64(c.cells, 0)?.wrapping_add(rd_u64(c.cells, 8)?.wrapping_mul(p))));
        }
        let validity = ld.flags & LF_VALIDITY != 0;
        if !has_cells(ld.form, validity) {
            return Ok(GCell::Unit);
        }
        let mut i = s.wrapping_sub(c.first);
        if i >= c.n {
            let (sg, j) = self.cell_seg::<T>(t, ld, s)?;
            let cells = r.bytes(sg.off, u64::from(sg.bytes))?;
            *c = Cur { cells, off: sg.off, first: u64::from(sg.first), n: u64::from(sg.positions), ..*c };
            i = j;
        }
        let b = c.cells;
        let mut body = 0u64;
        if validity {
            if rd_u64(b, (i / 64).wrapping_mul(8))? >> (i % 64) & 1 == 0 {
                return Ok(GCell::Null);
            }
            body = c.n.div_ceil(64).wrapping_mul(8);
        }
        let width = u64::from(ld.width);
        let at = body.wrapping_add(i.wrapping_mul(width));
        let le = |len: u64| -> Result<u64, Fault> {
            let mut a = [0u8; 8];
            crate::mem::copy_bytes(&mut a, sub(b, at, len)?);
            Ok(u64::from_le_bytes(a))
        };
        Ok(match ld.form {
            form::UNIT => GCell::Unit,
            form::BOOL => GCell::Bool(rd_u64(b, body.wrapping_add((i / 64).wrapping_mul(8)))? >> (i % 64) & 1 != 0),
            form::U8 | form::U16 | form::U32 | form::U64 => GCell::U(le(width)?),
            form::I8 | form::I16 | form::I32 | form::I64 => {
                let raw = le(width)?;
                let bits = width.wrapping_mul(8);
                let shift = 64u64.saturating_sub(bits);
                // shift < 64.
                #[allow(clippy::cast_possible_truncation)]
                let x = ((raw << shift as u32) as i64) >> shift as u32;
                GCell::I(x)
            }
            form::F32 => GCell::F32(u32::try_from(le(4)?).unwrap_or(0)),
            form::F64 => GCell::F64(le(8)?),
            form::X16 => GCell::X16(crate::mem::rd_array::<16>(b, at)?),
            form::FIXED => GCell::Bytes { off: c.off.wrapping_add(at), len: width },
            f if variable(f) => {
                if ld.flags & LF_OOL != 0 {
                    if let Some(x) = self.ool_cell(ld, s)? {
                        return Ok(x);
                    }
                }
                let o = body.wrapping_add(i.wrapping_mul(4));
                let (a, e) = (u64::from(rd_u32(b, o)?), u64::from(rd_u32(b, o.wrapping_add(4))?));
                if c.run.kind != seg::RUN {
                    c.run = self.tail_seg::<T>(t, ld, seg::RUN)?;
                }
                let o = c.off.wrapping_add(o);
                let len = e.checked_sub(a).ok_or(self.bad(Corruption::Order, o))?;
                if e > u64::from(c.run.bytes) {
                    return Err(self.bad(Corruption::Bounds, o));
                }
                GCell::Bytes { off: c.run.off.wrapping_add(a), len }
            }
            _ => return Err(self.bad(Corruption::Leaf, u64::from(ld.ordinal))),
        })
    }

    /// The out-of-line value at slot s, when the leaf's directory marks it.
    fn ool_cell(&self, ld: &LeafDir, s: u64) -> Result<Option<GCell>, Fault> {
        let Some((off, len)) = self.ool_entry(ld, s)? else { return Ok(None) };
        if len == 8 {
            let i = self.huge_at(off)?;
            let img = page::lv_get(self.h, self.page, i)?.ok_or(self.bad(Corruption::Link, i))?;
            let len = super::long::content_len(self.h, img)?;
            return Ok(Some(GCell::Huge { img, len, index: i }));
        }
        Ok(Some(GCell::Bytes { off, len }))
    }

    /// A huge value's index at image offset `off`: out-of-line values are packed by bytes, so it may cross an
    /// image block.
    fn huge_at(&self, off: u64) -> Result<u64, Fault> {
        let mut ib = [0u8; 8];
        super::long::read_image(&self.reader(), off, &mut ib)?;
        Ok(u64::from_le_bytes(ib))
    }

    /// The bytes leaf `ld`'s values take at the stored slots `slots` marks, a bit a slot: a variable-length leaf's
    /// inline values and out-of-line values (a huge value's 8-byte stub); 0 for a leaf of another form.
    pub fn bytes_at(&self, ld: &LeafDir, slots: &[u64; 64]) -> Result<u64, Fault> {
        if !variable(ld.form) {
            return Ok(0);
        }
        let r = self.reader();
        let word = |w: u64| usize::try_from(w).ok().and_then(|i| slots.get(i)).copied().unwrap_or(0);
        let len = |b: &[u8], at: u64| -> Result<u64, Fault> {
            let (a, e) = (rd_u32(b, at)?, rd_u32(b, at.wrapping_add(4))?);
            e.checked_sub(a).map(u64::from).ok_or(self.bad(Corruption::Order, at))
        };
        let mut sum = 0u64;
        // The inline values: a slot's value lies between its offset and the next slot's in its cell segment, so a
        // run of marked slots takes the bytes between the offsets of its first slot and of the slot after it.
        for j in 0..ld.cell_segs() {
            let sg = self.seg(u64::from(ld.first_seg).wrapping_add(j))?;
            let (first, k) = (u64::from(sg.first), u64::from(sg.positions));
            let b = r.bytes(sg.off, u64::from(sg.bytes))?;
            let body = if ld.flags & LF_VALIDITY != 0 { k.div_ceil(64).wrapping_mul(8) } else { 0 };
            let end = first.saturating_add(k);
            for w in first / 64..end.div_ceil(64) {
                let lo = if w == first / 64 { u64::MAX << (first % 64) } else { u64::MAX };
                let hi = if w.wrapping_add(1).wrapping_mul(64) > end { !(u64::MAX << (end % 64)) } else { u64::MAX };
                let mut d = word(w) & lo & hi;
                while d != 0 {
                    let s = d.trailing_zeros();
                    let n = (d >> s).trailing_ones();
                    let i = w.wrapping_mul(64).wrapping_add(u64::from(s)).wrapping_sub(first);
                    let a = body.wrapping_add(i.wrapping_mul(4));
                    let e = a.wrapping_add(u64::from(n).wrapping_mul(4));
                    let bytes = rd_u32(b, e)?.checked_sub(rd_u32(b, a)?).ok_or(self.bad(Corruption::Order, a))?;
                    sum = sum.saturating_add(u64::from(bytes));
                    // The run's bits and those below it cleared; s + n ≤ 64.
                    d &= u64::MAX.checked_shl(s.wrapping_add(n)).unwrap_or(0);
                }
            }
        }
        // The out-of-line values: the directory's bitmap gives each one's index among the leaf's.
        if ld.flags & LF_OOL != 0 {
            let dir = self.tail_seg::<false>(&Tables::default(), ld, seg::OOL)?;
            let n = u64::from(dir.positions);
            let b = r.bytes(dir.off, u64::from(dir.bytes))?;
            let offs = n.div_ceil(64).wrapping_mul(8).wrapping_add(n.div_ceil(4_096).wrapping_mul(4));
            let mut idx = 0u64;
            for w in 0..n.div_ceil(64) {
                let ool = rd_u64(b, w.wrapping_mul(8))?;
                let mut d = ool & word(w);
                while d != 0 {
                    let below = ool & (d & d.wrapping_neg()).wrapping_sub(1);
                    let i = idx.wrapping_add(u64::from(below.count_ones()));
                    sum = sum.saturating_add(len(b, offs.wrapping_add(i.wrapping_mul(4)))?);
                    d &= d.wrapping_sub(1);
                }
                idx = idx.wrapping_add(u64::from(ool.count_ones()));
            }
        }
        Ok(sum)
    }

    /// Every byte leaf `ld` takes in the image: its segments (cells, `Seq` part, out-of-line directory, inline
    /// values) and its out-of-line values.
    pub fn leaf_bytes(&self, ld: &LeafDir) -> Result<u64, Fault> {
        let mut sum = 0u64;
        for i in 0..u64::from(ld.segs) {
            let sg = self.seg(u64::from(ld.first_seg).wrapping_add(i))?;
            sum = sum.saturating_add(u64::from(sg.bytes));
            if sg.kind == seg::OOL {
                // The first and the last of the directory's offsets bound the leaf's out-of-line values.
                let n = u64::from(sg.positions);
                let b = self.reader().bytes(sg.off, u64::from(sg.bytes))?;
                let offs = n.div_ceil(64).wrapping_mul(8).wrapping_add(n.div_ceil(4_096).wrapping_mul(4));
                let (a, e) = (rd_u32(b, offs)?, rd_u32(b, offs.wrapping_add(u64::from(ld.ool).wrapping_mul(4)))?);
                sum = sum.saturating_add(u64::from(e.saturating_sub(a)));
            }
        }
        Ok(sum)
    }

    /// The image offset and length of slot s's out-of-line entry, when the leaf's directory marks it.
    fn ool_entry(&self, ld: &LeafDir, s: u64) -> Result<Option<(u64, u64)>, Fault> {
        let r = self.reader();
        let dir = self.tail_seg::<false>(&Tables::default(), ld, seg::OOL)?;
        let n = u64::from(dir.positions);
        let word = r.u64_at(dir.off.wrapping_add((s / 64).wrapping_mul(8)))?;
        if word >> (s % 64) & 1 == 0 {
            return Ok(None);
        }
        let rank_at = dir.off.wrapping_add(n.div_ceil(64).wrapping_mul(8));
        let mut idx = u64::from(rd_u32(r.bytes(rank_at.wrapping_add((s / 4_096).wrapping_mul(4)), 4)?, 0)?);
        let from = (s / 4_096).wrapping_mul(64);
        // The words before s's: read in one piece when they lie in one image block, else a word at a time.
        let start = dir.off.wrapping_add(from.wrapping_mul(8));
        let len = (s / 64).wrapping_sub(from).wrapping_mul(8);
        if (start % PAGE).saturating_add(len) <= PAGE {
            for w in r.bytes(start, len)?.chunks_exact(8) {
                idx = idx
                    .wrapping_add(u64::from(w.first_chunk::<8>().map_or(0, |c| u64::from_le_bytes(*c)).count_ones()));
            }
        } else {
            for w in from..s / 64 {
                idx = idx.wrapping_add(u64::from(r.u64_at(dir.off.wrapping_add(w.wrapping_mul(8)))?.count_ones()));
            }
        }
        idx = idx.wrapping_add(u64::from((word & ((1u64 << (s % 64)).wrapping_sub(1))).count_ones()));
        let offs = rank_at.wrapping_add(n.div_ceil(4_096).wrapping_mul(4));
        let a = u64::from(rd_u32(r.bytes(offs.wrapping_add(idx.wrapping_mul(4)), 4)?, 0)?);
        let b = u64::from(rd_u32(r.bytes(offs.wrapping_add(idx.wrapping_add(1).wrapping_mul(4)), 4)?, 0)?);
        let len = b.checked_sub(a).ok_or(self.bad(Corruption::Order, offs))?;
        Ok(Some((self.ool_at.wrapping_add(a), len)))
    }
}
