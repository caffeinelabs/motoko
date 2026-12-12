//! Areas over host pages: block allocation, free stacks and image-page accounting.
//!
//! A table owns 16 areas. Area 0 holds control structures and rows (the table root, buffers, group pages and
//! every radix block), area 1 every index tree and key log, areas 2–14 are reserved and their records stay
//! zero, and area 15 is image storage: each 64 KiB image block is a whole host page. Each area has a
//! 48-byte record in the table root (at offset 160 + 48a). A page of area 0 or 1 whose blocks are all free goes
//! back to the host in the table's maintenance (`sweep_step`); its page-list entry is reused for the area's next
//! new page.
//!
//! Allocation does not zero a block in general; every structure writes its header and every byte it later
//! reads. `alloc_zeroed` serves the structures that must be zero-filled when allocated (every radix block
//! among them), so none of their unwritten words can hold the bytes of a recycled image page.

use crate::consts::{AREAS, BLOCK, BLOCKS_PER_PAGE};
use crate::fault::{corrupt, rt, Corruption, Fault, ImageId};
use crate::host::SWEEP;
use crate::mem::{fill, put_u32, put_u64, put_u8, rd_u32, rd_u64, rd_u8, PageHost, Region};
use crate::radix::{Radix, HEIGHT_MAX};
use crate::table::root;

/// Table root offset of the area records.
pub const AREA_RECORDS: u64 = 160;
/// Bytes of one area record.
pub const AREA_RECORD: u64 = 48;
/// The image-storage area.
pub const IMAGE_AREA: u32 = 15;
/// The offsets in an area record of the fields a block allocation or free changes alone.
const NEWEST: u64 = 8;
const FREE_HEAD: u64 = 16;
const BUMP: u64 = 32;

const _: () = assert!(AREA_RECORDS + AREAS * AREA_RECORD == 928);

/// One area record.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AreaRecord {
    /// @0, @33: the radix array of the area's page references, in allocation order (empty for area 15).
    pub page_list: Radix,
    /// @8: the newest page (0: none).
    pub newest: u64,
    /// @16: the top block of the area's free-block stack (0: empty).
    pub free_head: u64,
    /// @24: the page list's length (area 15: image pages allocated and not yet freed). The entry of a page a sweep
    /// gave back is odd: the next entry to reuse, as its index + 1 (0: none), shifted left by one with bit 0 set.
    pub pages: u64,
    /// @32: the next never-used block index in the newest page, 0..=16.
    pub bump: u8,
    /// @36: the pages the area holds: its page list's entries but those a sweep gave back.
    pub held: u32,
    /// @40: the first page-list entry to reuse, as its index + 1 (0: none).
    pub reuse: u64,
}

/// The table root offset of area a's record, or `Corrupt(Runtime, Range)` for a ≥ 16.
fn record_offset(a: u32) -> Result<u64, Fault> {
    if u64::from(a) >= AREAS {
        return Err(corrupt(ImageId::Runtime, Corruption::Range, u64::from(a)));
    }
    // a < 16, so the offset is at most 160 + 15 · 48 = 880.
    Ok(AREA_RECORDS.wrapping_add(u64::from(a).wrapping_mul(AREA_RECORD)))
}

/// `Corrupt(Runtime, Range)` unless a may allocate blocks: `alloc_block(a)` and `free_block(a, ·)` take a ≤ 1;
/// a reserved area or the image area is refused.
fn block_area(a: u32) -> Result<(), Fault> {
    if a > 1 {
        return Err(corrupt(ImageId::Runtime, Corruption::Range, u64::from(a)));
    }
    Ok(())
}

impl AreaRecord {
    /// Area a's record from the table root's bytes. A bump above 16 or a page-list height above the radix
    /// maximum is `Corrupt(Runtime, Header)`.
    pub fn take(root: &[u8], a: u32) -> Result<AreaRecord, Fault> {
        let off = record_offset(a)?;
        // off ≤ 880, so every field offset below is at most 920.
        let rec = AreaRecord {
            page_list: Radix { root: rd_u64(root, off)?, height: rd_u8(root, off.wrapping_add(33))? },
            newest: rd_u64(root, off.wrapping_add(8))?,
            free_head: rd_u64(root, off.wrapping_add(16))?,
            pages: rd_u64(root, off.wrapping_add(24))?,
            bump: rd_u8(root, off.wrapping_add(32))?,
            held: rd_u32(root, off.wrapping_add(36))?,
            reuse: rd_u64(root, off.wrapping_add(40))?,
        };
        if u64::from(rec.bump) > BLOCKS_PER_PAGE || rec.page_list.height > HEIGHT_MAX {
            return Err(corrupt(ImageId::Runtime, Corruption::Header, off));
        }
        Ok(rec)
    }

    /// Writes area a's record, all 48 bytes, into the table root's bytes.
    pub fn put(&self, root: &mut [u8], a: u32) -> Result<(), Fault> {
        let off = record_offset(a)?;
        // off ≤ 880, so every field offset below is at most 920.
        fill(root, off, AREA_RECORD, 0)?;
        put_u64(root, off, self.page_list.root)?;
        put_u64(root, off.wrapping_add(8), self.newest)?;
        put_u64(root, off.wrapping_add(16), self.free_head)?;
        put_u64(root, off.wrapping_add(24), self.pages)?;
        put_u8(root, off.wrapping_add(32), self.bump)?;
        put_u8(root, off.wrapping_add(33), self.page_list.height)?;
        put_u32(root, off.wrapping_add(36), self.held)?;
        put_u64(root, off.wrapping_add(40), self.reuse)
    }

    /// Area a's record in the table whose root block is `tbl`.
    pub fn read<H: PageHost>(h: &H, tbl: u64, a: u32) -> Result<AreaRecord, Fault> {
        AreaRecord::take(h.get(Region::Block(tbl))?, a)
    }

    /// Writes area a's record in the table whose root block is `tbl`.
    pub fn write<H: PageHost>(&self, h: &mut H, tbl: u64, a: u32) -> Result<(), Fault> {
        self.put(h.get_mut(Region::Block(tbl))?, a)
    }
}

/// The root block of a new table: block 0 of area 0's first page, the first block area 0 allocates.
/// Writes the 16 area records (768 bytes from offset 160) and nothing else of the root; area 0 then owns
/// that page, which is its newest with bump 1 and its page list of height 0.
pub fn new_root<H: PageHost>(h: &mut H) -> Result<u64, Fault> {
    let p = h.page_alloc()?;
    let tbl = h.block_of(p, 0);
    let b = h.get_mut(Region::Block(tbl))?;
    fill(b, AREA_RECORDS, AREAS.wrapping_mul(AREA_RECORD), 0)?;
    let rec = AreaRecord {
        page_list: Radix { root: p, height: 0 },
        newest: p,
        pages: 1,
        bump: 1,
        held: 1,
        ..AreaRecord::default()
    };
    rec.put(b, 0)?;
    Ok(tbl)
}

/// alloc_block(a), a ≤ 1: the top of the free stack; else the next never-used block of the newest
/// page; else block 0 of a new page, put in the first page-list entry a sweep gave back, or else appended to the
/// area's page list. The block's contents are unspecified, except in test mode, where a block taken from the
/// free stack has its stale link overwritten with the host's fill pattern.
pub fn alloc_block<H: PageHost>(h: &mut H, tbl: u64, a: u32) -> Result<u64, Fault> {
    block_area(a)?;
    // The free stack's top or the newest page's bump changes alone, in place; a new page rewrites the record.
    // off ≤ 880, so every field offset below is at most 912.
    let off = record_offset(a)?;
    let r = h.get(Region::Block(tbl))?;
    let b = rd_u64(r, off.wrapping_add(FREE_HEAD))?;
    if b != 0 {
        let next = rd_u64(h.get(Region::Block(b))?, 0)?;
        put_u64(h.get_mut(Region::Block(tbl))?, off.wrapping_add(FREE_HEAD), next)?;
        if let Some(p) = h.test_fill() {
            fill(h.get_mut(Region::Block(b))?, 0, 8, p)?;
        }
        return Ok(b);
    }
    let (newest, bump) = (rd_u64(r, off.wrapping_add(NEWEST))?, rd_u8(r, off.wrapping_add(BUMP))?);
    if newest != 0 && u64::from(bump) < BLOCKS_PER_PAGE {
        // bump < 16.
        put_u8(h.get_mut(Region::Block(tbl))?, off.wrapping_add(BUMP), bump.wrapping_add(1))?;
        return Ok(h.block_of(newest, u32::from(bump)));
    }
    let mut rec = AreaRecord::read(h, tbl, a)?;
    let p = h.page_alloc_near(tbl)?;
    let index = match rec.reuse.checked_sub(1) {
        Some(i) => {
            // A given-back entry names the next one to reuse; writing it takes no radix block.
            let e = rec.page_list.get(&*h, i)?;
            if e & 1 == 0 {
                return Err(corrupt(ImageId::Runtime, Corruption::Link, i));
            }
            rec.reuse = e >> 1;
            i
        }
        None => {
            let i = rec.pages;
            rec.pages = i.checked_add(1).ok_or(corrupt(ImageId::Runtime, Corruption::Count, tbl))?;
            i
        }
    };
    rec.held = rec.held.checked_add(1).ok_or(corrupt(ImageId::Runtime, Corruption::Count, tbl))?;
    // The page is the newest, with its block 0 taken, before the page-list append, so the radix blocks the
    // append takes for area 0's own list come from this page.
    rec.newest = p;
    rec.bump = 1;
    rec.write(h, tbl, a)?;
    let mut list = rec.page_list;
    list.set(h, tbl, index, p)?;
    let mut rec = AreaRecord::read(h, tbl, a)?;
    rec.page_list = list;
    rec.write(h, tbl, a)?;
    Ok(h.block_of(p, 0))
}

/// alloc_block(a) followed by writing all 4,096 bytes zero: for the structures that are zero-filled when they
/// are allocated (every radix block, long-value list blocks, queue and totals blocks).
pub fn alloc_zeroed<H: PageHost>(h: &mut H, tbl: u64, a: u32) -> Result<u64, Fault> {
    let b = alloc_block(h, tbl, a)?;
    fill(h.get_mut(Region::Block(b))?, 0, BLOCK, 0)?;
    Ok(b)
}

/// free_block(a, b), a ≤ 1: `push_free(a, b)`, counting the block toward the next sweep, as every block a removal
/// lets go of is (a seal's and a radix array's are not); the block that brings the root's count to `SWEEP_DUE`
/// sets the root's sweep bit.
pub fn free_block<H: PageHost>(h: &mut H, tbl: u64, a: u32, b: u64) -> Result<(), Fault> {
    push_free(h, tbl, a, b)?;
    let r = h.get_mut(Region::Block(tbl))?;
    let n = rd_u32(r, root::FREED)?.wrapping_add(1);
    put_u32(r, root::FREED, n)?;
    if n == SWEEP_DUE {
        put_u8(r, root::FREEING, rd_u8(r, root::FREEING)? | SWEEP)?;
    }
    Ok(())
}

/// Blocks to free at once, linked through their bytes 0..8 from `first`, the block linked last, to `last`.
#[derive(Default)]
pub struct Chain {
    first: u64,
    last: u64,
    n: u32,
}

impl Chain {
    /// Links block b in front of the chain.
    #[inline(always)]
    pub fn link<H: PageHost>(&mut self, h: &mut H, b: u64) -> Result<(), Fault> {
        put_u64(h.get_mut(Region::Block(b))?, 0, self.first)?;
        self.last = if self.first == 0 { b } else { self.last };
        (self.first, self.n) = (b, self.n.wrapping_add(1));
        Ok(())
    }

    /// `free_block(a, b)` for each block of the chain: the chain goes onto the free stack at once, in the order
    /// the blocks would have been pushed one by one, last first. Inlined into each of its callers.
    #[inline(always)]
    pub fn free<H: PageHost>(self, h: &mut H, tbl: u64, a: u32) -> Result<(), Fault> {
        let Chain { first, last, n } = self;
        if first == 0 {
            return Ok(());
        }
        block_area(a)?;
        // off ≤ 880.
        let off = record_offset(a)?.wrapping_add(FREE_HEAD);
        let head = rd_u64(h.get(Region::Block(tbl))?, off)?;
        put_u64(h.get_mut(Region::Block(last))?, 0, head)?;
        let r = h.get_mut(Region::Block(tbl))?;
        put_u64(r, off, first)?;
        let was = rd_u32(r, root::FREED)?;
        put_u32(r, root::FREED, was.wrapping_add(n))?;
        // One of the n blocks brings the count to SWEEP_DUE.
        if SWEEP_DUE.wrapping_sub(was).wrapping_sub(1) < n {
            put_u8(r, root::FREEING, rd_u8(r, root::FREEING)? | SWEEP)?;
        }
        Ok(())
    }
}

/// push_free(a, b), a ≤ 1: writes the free head into b's bytes 0..8 and makes b the head, in place.
pub fn push_free<H: PageHost>(h: &mut H, tbl: u64, a: u32, b: u64) -> Result<(), Fault> {
    block_area(a)?;
    // off ≤ 880.
    let off = record_offset(a)?.wrapping_add(FREE_HEAD);
    let head = rd_u64(h.get(Region::Block(tbl))?, off)?;
    put_u64(h.get_mut(Region::Block(b))?, 0, head)?;
    put_u64(h.get_mut(Region::Block(tbl))?, off, b)
}

/// A page for image storage: `page_alloc()`, counted in area 15's record.
pub fn image_page_alloc<H: PageHost>(h: &mut H, tbl: u64) -> Result<u64, Fault> {
    let mut rec = AreaRecord::read(h, tbl, IMAGE_AREA)?;
    let p = h.page_alloc()?;
    rec.pages = rec.pages.checked_add(1).ok_or(corrupt(ImageId::Runtime, Corruption::Count, tbl))?;
    rec.write(h, tbl, IMAGE_AREA)?;
    Ok(p)
}

/// The blocks of a page, as the root's count of blocks freed counts them.
const PAGE_BLOCKS: u32 = 16;
const _: () = assert!(PAGE_BLOCKS as u64 == BLOCKS_PER_PAGE);

/// Returns an image page to the host at once, and takes it off area 15's count. It counts toward the next sweep
/// as its 16 blocks freed would: a table that gives back most of its memory as image pages, emptied for example,
/// still gets its areas 0 and 1 swept once it has freed about a sixteenth of its memory.
pub fn image_page_free<H: PageHost>(h: &mut H, tbl: u64, p: u64) -> Result<(), Fault> {
    let mut rec = AreaRecord::read(h, tbl, IMAGE_AREA)?;
    rec.pages = rec.pages.checked_sub(1).ok_or(corrupt(ImageId::Runtime, Corruption::Count, tbl))?;
    h.page_free(p)?;
    rec.write(h, tbl, IMAGE_AREA)?;
    let r = h.get_mut(Region::Block(tbl))?;
    let was = rd_u32(r, root::FREED)?;
    put_u32(r, root::FREED, was.wrapping_add(PAGE_BLOCKS))?;
    // One of the page's blocks brings the count to SWEEP_DUE.
    if SWEEP_DUE.wrapping_sub(was).wrapping_sub(1) < PAGE_BLOCKS {
        put_u8(r, root::FREEING, rd_u8(r, root::FREEING)? | SWEEP)?;
    }
    Ok(())
}

// ---------------------------------------------------------------- giving back wholly free pages

/// The root's count of blocks freed at which the next sweep is due. A sweep starts the count as many blocks below
/// it as the larger of the pages the table holds and its page lists' entries ÷ 16: a sweep tests every entry and
/// reads at most 16 blocks a page, so its work per block freed is bounded. A new or cleared table's count starts
/// at 0.
pub const SWEEP_DUE: u32 = 16;
/// Blocks a sweep step takes or puts back, and pages it tests.
const SWEEP_BLOCKS: u64 = 256;
const SWEEP_PAGES: u64 = 16;
/// A sweep's array entry for a block of a page given back.
const GONE: u64 = 1 << 63;

/// One step of the sweep that gives back the pages of area 1, then of area 0, whose 16 blocks are all free, in
/// three stages an area (the root's `SWEEP_STAGE`: 1–3 area 1, 4–6 area 0):
/// 1. up to `SWEEP_BLOCKS` blocks are taken off the free stack, each named in the sweep's radix array at its
///    ordinal, which its bytes 0–8 then hold. A block is one taken exactly when the array names it at the ordinal
///    its bytes 0–8 hold, whatever a block in use holds there;
/// 2. up to `SWEEP_PAGES` entries of the page list are tested, those of pages given back passed over: a page whose
///    16 blocks were all taken goes back to the host, its entry joins the entries to reuse and its blocks'
///    entries in the array become `GONE`;
/// 3. up to `SWEEP_BLOCKS` of the blocks taken, from the last, go back onto the free stack, but those `GONE`.
///
/// The free stack's blocks are taken first so no write allocates one while it is tested.
pub fn sweep_step<H: PageHost>(h: &mut H, tbl: u64) -> Result<(), Fault> {
    let r = h.get(Region::Block(tbl))?;
    let mut arr = Radix { root: rd_u64(r, root::SWEPT)?, height: rd_u8(r, root::SWEPT_H)? };
    let (mut n, mut at) = (rd_u64(r, root::SWEPT_N)?, u64::from(rd_u32(r, root::SWEEP_AT)?));
    let mut stage = rd_u8(r, root::SWEEP_STAGE)?;
    if stage == 0 {
        // The next sweep is due after as many blocks freed from now on as the larger of the pages the table holds
        // (areas 0 and 1, and its image pages) and its two page lists' entries ÷ 16. The root's page keeps it
        // above 0.
        let (r0, r1) = (AreaRecord::read(h, tbl, 0)?, AreaRecord::read(h, tbl, 1)?);
        let held = u64::from(r0.held)
            .saturating_add(u64::from(r1.held))
            .saturating_add(AreaRecord::read(h, tbl, IMAGE_AREA)?.pages);
        let due = held.max(r0.pages.saturating_add(r1.pages) >> 4);
        root::set_u32(h, tbl, root::FREED, SWEEP_DUE.wrapping_sub(u32::try_from(due).unwrap_or(u32::MAX)))?;
        stage = 1;
    }
    let a = u32::from(stage <= 3);
    match stage {
        1 | 4 => {
            // The stack's first blocks, cut off it, then taken one by one.
            let mut rec = AreaRecord::read(h, tbl, a)?;
            let (mut b, mut k) = (rec.free_head, 0);
            while rec.free_head != 0 && k < SWEEP_BLOCKS {
                rec.free_head = rd_u64(h.get(Region::Block(rec.free_head))?, 0)?;
                k = k.wrapping_add(1);
            }
            rec.write(h, tbl, a)?;
            if rec.free_head == 0 {
                stage = stage.wrapping_add(1);
                at = 0;
            }
            for _ in 0..k {
                let next = rd_u64(h.get(Region::Block(b))?, 0)?;
                put_u64(h.get_mut(Region::Block(b))?, 0, n)?;
                arr.set(h, tbl, n, b)?;
                n = n.checked_add(1).ok_or(rt(Corruption::Count, n))?;
                b = next;
            }
        }
        2 | 5 => {
            for _ in 0..SWEEP_PAGES {
                let rec = AreaRecord::read(h, tbl, a)?;
                if at >= rec.pages {
                    stage = stage.wrapping_add(1);
                    break;
                }
                let p = rec.page_list.get(&*h, at)?;
                let mut ord = [0u64; 16];
                // An odd entry is a page given back.
                let mut taken = p & 1 == 0;
                for (i, o) in (0u32..).zip(ord.iter_mut()) {
                    if !taken {
                        break;
                    }
                    let x = h.block_of(p, i);
                    *o = rd_u64(h.get(Region::Block(x))?, 0)?;
                    taken = arr.get(&*h, *o)? == x;
                }
                if taken {
                    for &o in &ord {
                        arr.set(h, tbl, o, GONE)?;
                    }
                    h.page_free(p)?;
                    // The entry is written, not cleared, so the list keeps every block and takes none.
                    let mut rec = AreaRecord::read(h, tbl, a)?;
                    let mut list = rec.page_list;
                    list.set(h, tbl, at, (rec.reuse << 1) | 1)?;
                    rec.page_list = list;
                    // at < pages.
                    rec.reuse = at.wrapping_add(1);
                    rec.held = rec.held.checked_sub(1).ok_or(rt(Corruption::Count, tbl))?;
                    rec.write(h, tbl, a)?;
                }
                // at < pages.
                at = at.wrapping_add(1);
            }
        }
        3 | 6 => {
            // The blocks kept, linked, then put on the stack at once.
            let (mut first, mut last) = (0, 0);
            for _ in 0..SWEEP_BLOCKS.min(n) {
                // n > 0.
                n = n.wrapping_sub(1);
                let b = arr.get(&*h, n)?;
                if b != GONE {
                    put_u64(h.get_mut(Region::Block(b))?, 0, first)?;
                    last = if first == 0 { b } else { last };
                    first = b;
                }
                arr.clear(h, tbl, n)?;
            }
            if first != 0 {
                let mut rec = AreaRecord::read(h, tbl, a)?;
                put_u64(h.get_mut(Region::Block(last))?, 0, rec.free_head)?;
                rec.free_head = first;
                rec.write(h, tbl, a)?;
            }
            if n == 0 {
                stage = stage.wrapping_add(1);
            }
        }
        _ => return Err(corrupt(ImageId::Runtime, Corruption::Header, tbl)),
    }
    let r = h.get_mut(Region::Block(tbl))?;
    if stage == 7 {
        // Done; again at once when the next one became due meanwhile.
        if rd_u32(r, root::FREED)?.wrapping_sub(SWEEP_DUE) >= 1 << 31 {
            put_u8(r, root::FREEING, rd_u8(r, root::FREEING)? & !SWEEP)?;
        }
        stage = 0;
    }
    put_u64(r, root::SWEPT, arr.root)?;
    put_u64(r, root::SWEPT_N, n)?;
    put_u8(r, root::SWEPT_H, arr.height)?;
    put_u8(r, root::SWEEP_STAGE, stage)?;
    put_u32(r, root::SWEEP_AT, u32::try_from(at).map_err(|_| rt(Corruption::Range, at))?)
}
