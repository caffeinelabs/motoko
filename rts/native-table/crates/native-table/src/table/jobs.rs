//! Maintenance: the jobs a table's writes leave pending, their order, and the one step a write's first call
//! runs.
//!
//! The jobs are the compaction queue (compactions and group drops) and, once it is empty, giving back the memory
//! of the structures `clear` let go of (`clear::step`), then the pages whose blocks are all free
//! (`area::sweep_step`). A step runs the next piece of one: a compaction rewrites
//! one whole group (`seal`), unless the rewrite would give back no page (`frees_a_page`); a drop frees one group.
//! The seal of a full group is no job: the write that fills the group runs it (`write::freeze`).
//!
//! **Compaction queue** `NTQB` (area 0; a new block gets its header written, each entry is written when pushed):
//! {magic u32 @0; `FORMAT_TABLE` u16 @4; kind u8 @6 (1 compaction); head u16 @8 (the next entry to pop); entries
//! written u16 @10; next block u64 @16 (towards the tail); 508 group numbers u64 from @32}. The table root names
//! the head block at 112 and the tail block at 120, and at 128 a group a write recorded for the next step to push
//! (`after_patch`). A group is queued at most once (its group page's flag bit 1).

use crate::consts::{magic, FORMAT_TABLE, PAGE, PATCH_FOLD_BLOCKS, PATCH_UNITS_PER_DIR};
use crate::fault::{rt, Corruption, Fault};
use crate::host::{wake_from_state, Wake, STATE_PENDING, SWEEP};
use crate::mem::{put_u16, put_u32, put_u64, put_u8, rd_u16, rd_u32, rd_u64, sub, PageHost, Region};

use super::buffer::{self, DESC_BIT};
use super::drain;
use super::group::{self, GroupView, GF_COMPACTED, GF_HUGE, LF_OOL, LF_VALIDITY, RANK_MAP};
use super::layout::{Shape, Ty};
use super::page;
use super::patch;
use super::root;
use super::seal;

const Q_KIND: u64 = 6;
const Q_HEAD: u64 = 8;
const Q_ENTRIES: u64 = 10;
const Q_NEXT: u64 = 16;
const Q_FIRST: u64 = 32;
const Q_PER_BLOCK: u64 = 508;

// ---------------------------------------------------------------- the compaction queue

/// Pushes group g onto the compaction queue.
fn push<H: PageHost>(h: &mut H, tbl: u64, g: u64) -> Result<(), Fault> {
    let tail = root::u64_at(&*h, tbl, root::COMPACT_TAIL)?;
    let n = if tail == 0 { Q_PER_BLOCK } else { u64::from(rd_u16(h.get(Region::Block(tail))?, Q_ENTRIES)?) };
    let tail = if n >= Q_PER_BLOCK {
        let b = crate::area::alloc_block(h, tbl, 0)?;
        {
            let s = h.get_mut(Region::Block(b))?;
            put_u32(s, 0, magic::NTQB)?;
            put_u16(s, 4, FORMAT_TABLE)?;
            put_u8(s, Q_KIND, 1)?;
            put_u16(s, Q_HEAD, 0)?;
            put_u16(s, Q_ENTRIES, 0)?;
            put_u64(s, Q_NEXT, 0)?;
        }
        if tail != 0 {
            put_u64(h.get_mut(Region::Block(tail))?, Q_NEXT, b)?;
        } else {
            root::set_u64(h, tbl, root::COMPACT_HEAD, b)?;
        }
        root::set_u64(h, tbl, root::COMPACT_TAIL, b)?;
        b
    } else {
        tail
    };
    let s = h.get_mut(Region::Block(tail))?;
    let n = u64::from(rd_u16(s, Q_ENTRIES)?);
    put_u64(s, Q_FIRST.wrapping_add(n.wrapping_mul(8)), g)?;
    put_u16(s, Q_ENTRIES, u16::try_from(n.wrapping_add(1)).map_err(|_| rt(Corruption::Count, n))?)
}

/// Pops the queue's first group number, freeing an emptied head block.
fn pop<H: PageHost>(h: &mut H, tbl: u64) -> Result<Option<u64>, Fault> {
    loop {
        let head = root::u64_at(&*h, tbl, root::COMPACT_HEAD)?;
        if head == 0 {
            return Ok(None);
        }
        let (i, n, next) = {
            let s = h.get(Region::Block(head))?;
            (u64::from(rd_u16(s, Q_HEAD)?), u64::from(rd_u16(s, Q_ENTRIES)?), rd_u64(s, Q_NEXT)?)
        };
        if i < n {
            let g = rd_u64(h.get(Region::Block(head))?, Q_FIRST.wrapping_add(i.wrapping_mul(8)))?;
            let i2 = i.wrapping_add(1);
            if i2 >= n {
                free_head(h, tbl, head, next)?;
            } else {
                put_u16(h.get_mut(Region::Block(head))?, Q_HEAD, u16::try_from(i2).unwrap_or(0))?;
            }
            return Ok(Some(g));
        }
        free_head(h, tbl, head, next)?;
    }
}

fn free_head<H: PageHost>(h: &mut H, tbl: u64, head: u64, next: u64) -> Result<(), Fault> {
    root::set_u64(h, tbl, root::COMPACT_HEAD, next)?;
    if next == 0 {
        root::set_u64(h, tbl, root::COMPACT_TAIL, 0)?;
    }
    crate::area::free_block(h, tbl, 0, head)
}

/// Whether the compaction queue holds a group, or the root a group to queue.
pub fn queued<H: PageHost + ?Sized>(h: &H, tbl: u64) -> Result<bool, Fault> {
    Ok(root::u64_at(h, tbl, root::COMPACT_HEAD)? != 0 || root::u64_at(h, tbl, root::GROUP_TO_QUEUE)? != 0)
}

/// A step's first piece: the root's group to queue, when it names one, pushed onto the compaction queue.
fn push_recorded<H: PageHost>(h: &mut H, tbl: u64) -> Result<(), Fault> {
    let r = root::u64_at(&*h, tbl, root::GROUP_TO_QUEUE)?;
    if r == 0 {
        return Ok(());
    }
    push(h, tbl, r.wrapping_sub(1))?;
    root::set_u64(h, tbl, root::GROUP_TO_QUEUE, 0)
}

/// Queues group g's compaction (or drop), once.
pub fn queue<H: PageHost>(h: &mut H, tbl: u64, g: u64, pg: u64) -> Result<(), Fault> {
    let flags = buffer::u16_of(&*h, pg, page::P_FLAGS)?;
    if flags & u64::from(page::PF_QUEUED) == 0 {
        put_u16(h.get_mut(Region::Block(pg))?, page::P_FLAGS, u16::try_from(flags).unwrap_or(0) | page::PF_QUEUED)?;
        push(h, tbl, g)?;
    }
    Ok(())
}

/// After a delete of a sealed row: a group with no live row, or whose countdown reached 0, is queued.
pub fn after_delete<H: PageHost>(h: &mut H, tbl: u64, g: u64, pg: u64) -> Result<(), Fault> {
    let live = buffer::u16_of(&*h, pg, page::P_LIVE)?;
    let left = buffer::u16_of(&*h, pg, page::P_COUNTDOWN)?;
    if live == 0 || left == 0 {
        queue(h, tbl, g, pg)?;
    }
    Ok(())
}

/// After a patch: a chain at `PATCH_FOLD_BLOCKS` blocks, or live patch bytes at half the image's variable
/// bytes, queue the group's compaction, as does a 255th unit. A group whose 255th unit finds it not queued passes
/// no fold trigger: it is recorded in the root's group to queue, which the write changes anyway, and the next step
/// pushes it.
pub fn after_patch<H: PageHost>(h: &mut H, tbl: u64, g: u64, pg: u64, u: &patch::Upserted) -> Result<(), Fault> {
    let var = variable_bytes(&*h, pg)?;
    if u.blocks >= PATCH_FOLD_BLOCKS || u.live_bytes.saturating_mul(2) >= var.max(1) {
        return queue(h, tbl, g, pg);
    }
    if u.units <= PATCH_UNITS_PER_DIR {
        return Ok(());
    }
    let flags = buffer::u16_of(&*h, pg, page::P_FLAGS)?;
    let recorded = root::u64_at(&*h, tbl, root::GROUP_TO_QUEUE)?;
    if flags & u64::from(page::PF_QUEUED) != 0 || recorded != 0 {
        // Queued already, or another group recorded with no step run since: the queue takes this one now.
        return queue(h, tbl, g, pg);
    }
    put_u16(h.get_mut(Region::Block(pg))?, page::P_FLAGS, u16::try_from(flags).unwrap_or(0) | page::PF_QUEUED)?;
    root::set_u64(h, tbl, root::GROUP_TO_QUEUE, g.checked_add(1).ok_or(rt(Corruption::Range, g))?)
}

/// A group image's bytes past its front metadata: its cells, inline data and out-of-line values.
fn variable_bytes<H: PageHost + ?Sized>(h: &H, pg: u64) -> Result<u64, Fault> {
    let gv = GroupView::open(h, pg)?;
    let hd = gv.reader().bytes(0, super::group::HEADER)?;
    let hh = u64::from(rd_u32(hd, super::group::G_H)?);
    Ok(gv.segs_at.saturating_sub(hh))
}

/// After a rewrite: the group it installed is queued to be dropped when it holds no live row. Its new image
/// holds no patch, and fewer than `COMPACT_DEAD` dead positions (`seal::compacted_form`).
pub fn after_rewrite<H: PageHost>(h: &mut H, tbl: u64, g: u64, pg: u64) -> Result<(), Fault> {
    if buffer::u16_of(&*h, pg, page::P_LIVE)? == 0 {
        queue(h, tbl, g, pg)?;
    }
    Ok(())
}

// ---------------------------------------------------------------- group drops

/// Drops group page `pg` of group g, which holds no live row: its directory entry is cleared, and the page is
/// freed with its image, long-value list, patches and extremes block.
fn drop_group<H: PageHost>(h: &mut H, tbl: u64, g: u64, pg: u64) -> Result<(), Fault> {
    let mut dir = root::directory(&*h, tbl)?;
    let before = dir;
    dir.clear(h, tbl, g)?;
    if dir != before {
        root::set_directory(h, tbl, dir)?;
    }
    drain::free_group_page(h, tbl, pg)
}

// ---------------------------------------------------------------- steps

/// What one step ran.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ran {
    Nothing,
    Compaction,
    Drop,
    /// A piece of the memory of the structures `clear` let go of given back, or of a sweep.
    Free,
}

/// Runs one step: the compaction queue's next piece, or else the next piece of the memory `clear` gives back, or
/// else a sweep's. Returns what ran (`Ran::Nothing` when no job is pending).
pub fn step<H: PageHost>(h: &mut H, tbl: u64, shape: &Shape) -> Result<Ran, Fault> {
    push_recorded(h, tbl)?;
    let ran = if queued(&*h, tbl)? {
        compaction(h, tbl, shape)?
    } else if root::u64_at(&*h, tbl, root::PARK_FIRST)? != 0 {
        super::clear::step(h, tbl, shape)?;
        Ran::Free
    } else if root::u8_at(&*h, tbl, root::FREEING)? & SWEEP != 0 {
        crate::area::sweep_step(h, tbl)?;
        Ran::Free
    } else {
        Ran::Nothing
    };
    settle(h, tbl)?;
    Ok(ran)
}

/// A compaction step: the queue's next group compacted whole, or dropped when it holds no live row.
fn compaction<H: PageHost>(h: &mut H, tbl: u64, shape: &Shape) -> Result<Ran, Fault> {
    let Some(g) = pop(h, tbl)? else { return Ok(Ran::Nothing) };
    let pg = root::group(&*h, tbl, g)?;
    if pg == 0 || pg & DESC_BIT != 0 {
        // The group was dropped since it was queued.
        return Ok(Ran::Compaction);
    }
    let flags = buffer::u16_of(&*h, pg, page::P_FLAGS)?;
    put_u16(h.get_mut(Region::Block(pg))?, page::P_FLAGS, u16::try_from(flags).unwrap_or(0) & !page::PF_QUEUED)?;
    let live = buffer::u16_of(&*h, pg, page::P_LIVE)?;
    if live == 0 {
        drop_group(h, tbl, g, pg)?;
        return Ok(Ran::Drop);
    }
    if !frees_a_page(&*h, shape, pg)? {
        // Skipped: the countdown starts again as the rewrite would have set it.
        let p = buffer::u16_of(&*h, pg, page::P_POSITIONS)?;
        let left = u16::try_from(seal::countdown(p, live)).map_err(|_| rt(Corruption::Range, p))?;
        return put_u16(h.get_mut(Region::Block(pg))?, page::P_COUNTDOWN, left).map(|()| Ran::Compaction);
    }
    seal::rewrite(h, tbl, shape, pg, seal::COMPACTION)?;
    Ok(Ran::Compaction)
}

/// Whether a compaction of the sealed group whose page is `pg` gives back a page: always for a group with patches,
/// whose rewrite folds them back, and for one whose image holds huge values (pages of their own) of a leaf a
/// schema change dropped; else when its image, less the bytes the rewrite leaves out, takes fewer pages. Read from
/// the image's leaf directory and its variable-length leaves' offsets, the bytes left out are: those leaves'
/// values at the deleted rows' slots, every byte of a dropped leaf, and the cells of the slots a compacted form
/// leaves out, less the rank map it adds. Its other parts are taken as they are.
fn frees_a_page<H: PageHost + ?Sized>(h: &H, shape: &Shape, pg: u64) -> Result<bool, Fault> {
    let (live, bits) = {
        let b = h.get(Region::Block(pg))?;
        if rd_u16(b, page::P_FLAGS)? & page::PF_PATCHES != 0 {
            return Ok(true);
        }
        let mut bits = [0u64; 64];
        for (i, w) in (0u64..).zip(bits.iter_mut()) {
            *w = rd_u64(b, page::P_BITMAP.wrapping_add(i.wrapping_mul(8)))?;
        }
        (u64::from(rd_u16(b, page::P_LIVE)?), bits)
    };
    let gv = GroupView::open(h, pg)?;
    let r = gv.reader();
    let compacted = gv.flags & GF_COMPACTED != 0;
    // A compacted image's rank map, in one read when it lies in one image block, as it does unless the leaf
    // directory before it is long.
    let one_block = (gv.rank_at % PAGE).wrapping_add(RANK_MAP) <= PAGE;
    let map = if compacted && one_block { Some(r.bytes(gv.rank_at, RANK_MAP)?) } else { None };
    let rank_map = |at: u64, len: u64| match map {
        Some(m) => sub(m, at, len),
        None => r.bytes(gv.rank_at.wrapping_add(at), len),
    };
    // The deleted rows' slots, a bit a slot: the positions stored and no longer live.
    let mut gone = [0u64; 64];
    for (w, &lv) in (0u64..gv.p.div_ceil(64)).zip(bits.iter()) {
        if !compacted {
            // Every position is stored, at its own slot.
            let end = gv.p.saturating_sub(w.wrapping_mul(64));
            let stored = if end >= 64 { u64::MAX } else { !(u64::MAX << end) };
            if let Some(x) = usize::try_from(w).ok().and_then(|i| gone.get_mut(i)) {
                *x = stored & !lv;
            }
            continue;
        }
        // A word whose positions all live holds no deleted row; its rank map is not read.
        if lv == u64::MAX {
            continue;
        }
        let kept = rd_u64(rank_map(w.wrapping_mul(8), 8)?, 0)?;
        let d = kept & !lv;
        if d == 0 {
            continue;
        }
        let rank = u64::from(rd_u16(rank_map(w.wrapping_mul(2).wrapping_add(512), 2)?, 0)?);
        group::mark_slots(&mut gone, kept, rank, d);
    }
    // The slots the rewrite stores: every position, or the live ones in the compacted form.
    let after = if seal::compacted_form(gv.p, live) { live } else { gv.p };
    let mut out = 0u64;
    let added = if after < gv.n && !compacted { RANK_MAP } else { 0 };
    let t = gv.tables();
    for o in 0..gv.l {
        let ld = gv.leaf_in(&t, o)?;
        if o < shape.leaves && matches!(shape.leaf(h, o)?.ty, Ty::Dropped) {
            if ld.flags & LF_OOL != 0 && gv.flags & GF_HUGE != 0 {
                return Ok(true);
            }
            out = out.saturating_add(gv.leaf_bytes(&ld)?);
            continue;
        }
        out = out.saturating_add(gv.bytes_at(&ld, &gone)?);
        if after < gv.n {
            let (w, v) = (u64::from(ld.width), ld.flags & LF_VALIDITY != 0);
            let cells = |k| if group::has_cells(ld.form, v) { group::cell_bytes(ld.form, w, v, k) } else { 0 };
            out = out.saturating_add(cells(gv.n).saturating_sub(cells(after)));
        }
    }
    let len = gv.img.length.saturating_sub(out).saturating_add(added);
    Ok(len.div_ceil(PAGE) < gv.img.block_count())
}

/// The maintenance state: pending while a compaction waits; the root's state byte is written only when it
/// changes. Its `Wake` leaves out the freeing byte, which `clear` and its last step set.
pub fn settle<H: PageHost>(h: &mut H, tbl: u64) -> Result<Wake, Fault> {
    let s = if queued(&*h, tbl)? { STATE_PENDING } else { 0 };
    let old = root::u8_at(&*h, tbl, root::STATE)?;
    if s != old {
        root::set_u8(h, tbl, root::STATE, s)?;
    }
    Ok(wake_from_state(u16::from(s)))
}
