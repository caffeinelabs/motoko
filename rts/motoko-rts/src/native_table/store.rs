//! Store memory: the pages the native-table crate keeps its tables in.
//!
//! Store memory is made of whole 64 MiB partitions that the partitioned heap hands out; the
//! collector never scans, moves or frees them. A store partition holds 1,024 store pages of
//! 64 KiB, and a page is made of 16 blocks of 4 KiB. A reference is a byte address: block i of
//! page p is p + 4,096·i. A reference is never 0, since partition 0 holds the static space, and
//! bits 62 and 63 are never set, since memory is at most 500 GiB.
//!
//! The first `STATE_PAGES` pages of the first store partition are the state pages; they hold the
//! `State`. The persistent metadata keeps the first one's address, so the store stays in place
//! across upgrades. Nothing is kept in Rust statics. The state starts with the counts the
//! collector's schedule reads: the store partitions held, and the bytes of all the partitions ever
//! taken.
//!
//! The state keeps a record of every store partition: its pages in use, its next page never
//! handed out, and the top of its own stack of freed pages. New pages come from the current
//! partition. When it has no free page, the current partition becomes the store partition with
//! the most pages in use that still has a free page, and only when none has one, a partition the
//! heap hands out. A freed page goes onto its own partition's stack, and that partition becomes
//! the current one when it now has more pages in use. A partition left with no page in use goes
//! back to the heap at once. The first partition stays while the store exists, since the state
//! pages are in use. A root-block map page goes back once it records no table. When the pages in
//! use of a partition other than the first are all map pages, they move to free pages of other
//! store partitions as soon as all of them fit, so that the partition goes back too. No other page
//! ever moves.
//!
//! The state also names the root-block maps: pages of one bit per block of store memory, set for
//! the root block of every table the store holds. A map page covers 32 partitions; the state
//! holds one map page reference per 32 partitions, 0 while no root block in them is recorded. It
//! also holds the head of the list of the store's tables, newest first, which the root blocks link
//! on, and the count of the checks that free the tables no field holds.
//!
//! A partition's freed pages form a stack inside it. A stack block is the first block of a free
//! page: word 0 links to the block below (0 at the bottom) and words 1 to 511 hold page
//! references. Every block but the top one is full. When the top block is full, the next freed
//! page's first block becomes the new top; when a pop finds the top block empty, that block's page
//! is the page handed out. So n frees in one partition change at most 1 + ⌈n/511⌉ of its stack
//! blocks.

use ::native_table::consts::{BLOCK, PAGE};
use ::native_table::{Fault, PageHost, Region};

use crate::gc::incremental::partitioned_heap::PARTITION_SIZE;
use crate::gc::incremental::{StoreCounts, StorePartitions, get_partitioned_heap};
use crate::memory::{MAXIMUM_MEMORY_SIZE, Memory};

/// Page references a stack block holds after its link word.
const STACK_SLOTS: u64 = BLOCK / WORD - 1;

const WORD: u64 = 8;

/// Partitions of the largest memory.
const MAX_PARTITIONS: usize = MAXIMUM_MEMORY_SIZE.0 as usize / PARTITION_SIZE;

/// The state's layout follows from `MAX_PARTITIONS`, and nothing in it says which layout wrote it:
/// a runtime that read another layout's state would find no table recorded and give the whole
/// store back. So each layout has its own persistent word naming the store, and a change of
/// `MAXIMUM_MEMORY_SIZE` needs a new word, as `native_store` replaced `former_native_store_64`
/// when it went from 64 GiB to 500 GiB.
const _: () = assert!(MAX_PARTITIONS == 8_000);

/// Pages of a partition.
const PAGES: u16 = (PARTITION_SIZE as u64 / PAGE) as u16;

/// Blocks one root-block map page covers: one bit each.
const MAP_BLOCKS: u64 = PAGE * 8;

/// Partitions one root-block map page covers.
const MAP_PARTITIONS: usize = (MAP_BLOCKS * BLOCK) as usize / PARTITION_SIZE;

/// Root-block map pages of the largest memory: the slots of `State::roots`.
const MAP_SLOTS: usize = MAX_PARTITIONS / MAP_PARTITIONS;

/// Pages at the start of the first store partition that hold the `State`: its record of each
/// partition takes more than one page.
pub const STATE_PAGES: u16 = 2;

/// The allocator's state, at the start of the state pages.
#[repr(C)]
struct State {
    /// The first field, which every runtime reads at the start of the first state page.
    counts: StoreCounts,
    /// Bit i is set when partition i is a store partition. Right after `counts`, so the bits stay
    /// at a fixed place.
    partitions: StorePartitions,
    /// The root-block map page of each run of `MAP_PARTITIONS` partitions, 0 for none.
    roots: [u64; MAP_SLOTS],
    /// The partition new pages come from. 0 when none is picked: partition 0 holds the static
    /// space and is never a store partition, and its record reads full, so the next page taken
    /// picks a partition.
    current: u64,
    /// The record of each store partition, by partition index.
    records: [Record; MAX_PARTITIONS],
    /// The root block of the newest table the store holds, 0 for none.
    tables: u64,
    /// The count of the checks for the tables no field holds.
    checks: u64,
}

const _: () = assert!(core::mem::size_of::<State>() as u64 <= STATE_PAGES as u64 * PAGE);
const _: () = assert!(core::mem::offset_of!(State, counts) == 0);
const _: () =
    assert!(core::mem::offset_of!(State, partitions) == core::mem::size_of::<StoreCounts>());

/// A store partition's record: 12 bytes.
#[repr(C, packed)]
struct Record {
    /// The top of the partition's free-page stack: the address of the top block's last filled
    /// slot, or of the block itself when it holds no reference; 0 when the stack is empty.
    top: u64,
    /// The partition's pages in use: handed out and not freed, the state pages included.
    used: u16,
    /// The index of the partition's next page never handed out, up to `PAGES`.
    next: u16,
}

impl State {
    fn is_store_partition(&self, index: usize) -> bool {
        index < MAX_PARTITIONS && self.partitions[index / 64] & (1 << (index % 64)) != 0
    }

    /// Records the partition at `start`, just taken from the heap, with no page in use. Returns
    /// its index.
    fn add_store_partition(&mut self, start: usize) -> usize {
        let index = start / PARTITION_SIZE;
        self.partitions[index / 64] |= 1 << (index % 64);
        self.counts.held += 1;
        self.counts.taken += PARTITION_SIZE as u64;
        self.records[index] = Record {
            top: 0,
            used: 0,
            next: 0,
        };
        index
    }

    /// The store partition with the most pages in use that still has a free page, or 0 when every
    /// store partition is full. Reads the record of each store partition only.
    fn fullest(&self) -> usize {
        let (mut best, mut most) = (0, 0);
        for (word, &bits) in self.partitions.iter().enumerate() {
            let mut bits = bits;
            while bits != 0 {
                let index = word * 64 + bits.trailing_zeros() as usize;
                bits &= bits - 1;
                let used = self.records[index].used;
                if used < PAGES && used > most {
                    (best, most) = (index, used);
                }
            }
        }
        best
    }
}

/// The crate's `PageHost` over store pages.
pub struct StoreHost<'a, M: Memory> {
    mem: &'a mut M,
    /// The first state page's address, 0 before the first page is handed out: the persistent
    /// metadata's word in the runtime.
    store: &'a mut usize,
}

impl<'a, M: Memory> StoreHost<'a, M> {
    pub fn new(mem: &'a mut M, store: &'a mut usize) -> Self {
        StoreHost { mem, store }
    }

    fn state(&self) -> *mut State {
        *self.store as *mut State
    }

    /// The address and length of a region of a store page other than a state page, or `BadRef`.
    fn check(&self, region: Region) -> Result<(usize, usize), Fault> {
        let (address, size) = match region {
            Region::Block(block) => (block, BLOCK),
            Region::Page(page) => (page, PAGE),
        };
        let page = address - address % PAGE;
        let state = *self.store as u64;
        if state == 0
            || address % size != 0
            || (state..state + STATE_PAGES as u64 * PAGE).contains(&page)
        {
            return Err(Fault::BadRef);
        }
        let partition = (address / PARTITION_SIZE as u64) as usize;
        if !unsafe { (*self.state()).is_store_partition(partition) } {
            return Err(Fault::BadRef);
        }
        Ok((address as usize, size as usize))
    }

    /// Two checked regions that do not overlap. Inlined into each of its two callers.
    #[inline(always)]
    fn check_pair(&self, a: Region, b: Region) -> Result<((usize, usize), (usize, usize)), Fault> {
        let (a, b) = (self.check(a)?, self.check(b)?);
        if a.0 < b.0 + b.1 && b.0 < a.0 + a.1 {
            return Err(Fault::BadRef);
        }
        Ok((a, b))
    }

    /// Takes a partition from the heap as a store partition with no page in use. Returns its
    /// index.
    unsafe fn take_partition(&mut self) -> usize {
        let start = get_partitioned_heap().take_store_partition(self.mem);
        (*self.state()).add_store_partition(start)
    }

    /// Gives the store partition `index`, which has no page in use, back to the heap. Its stack
    /// lies in its own free pages, so nothing else refers to them.
    unsafe fn free_partition(&mut self, index: usize) {
        let state = self.state();
        (*state).partitions[index / 64] &= !(1 << (index % 64));
        (*state).counts.held -= 1;
        if (*state).current == index as u64 {
            (*state).current = 0;
        }
        get_partitioned_heap().free_store_partition(index * PARTITION_SIZE);
    }

    /// Moves the root-block map pages out of every store partition, other than the first, whose
    /// pages in use are all map pages, into free pages of other store partitions, so that those
    /// partitions go back to the heap. A partition's map pages move only when all of them fit.
    unsafe fn move_maps(&mut self) -> Result<(), Fault> {
        let state = self.state();
        let first = *self.store / PARTITION_SIZE;
        // No root block, and so no map page slot in use, lies past the memory.
        let bytes = core::arch::wasm64::memory_size(0) as u64 * PAGE;
        let slots = MAP_SLOTS.min(bytes.div_ceil(MAP_BLOCKS * BLOCK) as usize);
        let maps_in = move |index: usize| {
            let roots = unsafe { &(&(*state).roots)[..slots] };
            roots
                .iter()
                .filter(|&&map| map != 0 && map as usize / PARTITION_SIZE == index)
                .count()
        };
        let maps_only = move |map: u64| {
            let index = map as usize / PARTITION_SIZE;
            let used = unsafe { (*state).records[index].used } as usize;
            map != 0 && index != first && used <= slots && used == maps_in(index)
        };
        if !(&(*state).roots)[..slots].iter().any(|&map| maps_only(map)) {
            return Ok(());
        }
        // Such a partition reads full while map pages move, so that none moves into one.
        let mut sources = [0u16; MAP_SLOTS];
        let mut count = 0;
        for slot in 0..slots {
            let map = (*state).roots[slot];
            if maps_only(map) {
                let index = map as usize / PARTITION_SIZE;
                sources[count] = index as u16;
                count += 1;
                (*state).records[index].used = PAGES;
            }
        }
        let mut free = 0;
        for (word, &bits) in (*state).partitions.iter().enumerate() {
            let mut bits = bits;
            while bits != 0 {
                let index = word * 64 + bits.trailing_zeros() as usize;
                free += (PAGES - (*state).records[index].used) as usize;
                bits &= bits - 1;
            }
        }
        for &index in &sources[..count] {
            let index = index as usize;
            let maps = maps_in(index);
            if maps > free {
                (*state).records[index].used = maps as u16;
                continue;
            }
            for slot in 0..slots {
                let old = (*state).roots[slot];
                if old != 0 && old as usize / PARTITION_SIZE == index {
                    let new = self.page_alloc()?;
                    core::ptr::copy_nonoverlapping(old as *const u8, new as *mut u8, PAGE as usize);
                    (*state).roots[slot] = new;
                }
            }
            free -= maps;
            self.free_partition(index);
        }
        Ok(())
    }

    /// Creates the store when none exists: the first store partition, whose first pages become
    /// the state pages.
    unsafe fn init(&mut self) {
        if *self.store != 0 {
            return;
        }
        let start = get_partitioned_heap().take_store_partition(self.mem);
        let state = start as *mut State;
        core::ptr::write_bytes(state, 0, 1);
        // Partition 0 is never a store partition: its record reads full (see `current`).
        (*state).records[0].used = PAGES;
        let index = (*state).add_store_partition(start);
        // The state pages are in use while the store exists.
        (*state).records[index].used = STATE_PAGES;
        (*state).records[index].next = STATE_PAGES;
        (*state).current = index as u64;
        *self.store = start;
    }

    /// The slot in `roots` of the map page that covers the block at `address`, and the block's
    /// bit in that page; `None` before the store exists or past the largest memory.
    fn map_bit(&self, address: u64) -> Option<(usize, u64)> {
        let slot = (address / BLOCK / MAP_BLOCKS) as usize;
        if *self.store == 0 || slot >= MAP_SLOTS {
            return None;
        }
        Some((slot, address / BLOCK % MAP_BLOCKS))
    }

    /// Records `block`, the root block of a table the store has just created.
    pub fn add_root(&mut self, block: u64) -> Result<(), Fault> {
        let (slot, bit) = self.map_bit(block).ok_or(Fault::BadRef)?;
        unsafe {
            let mut map = (*self.state()).roots[slot];
            if map == 0 {
                map = self.page_alloc()?;
                core::ptr::write_bytes(map as *mut u8, 0, PAGE as usize);
                (*self.state()).roots[slot] = map;
            }
            *((map + bit / 8) as *mut u8) |= 1u8 << (bit % 8);
        }
        Ok(())
    }

    /// Forgets `block`, the root block of a table the store recorded, which is being freed. A map
    /// page left with no bit set goes back, so that it keeps no partition taken.
    pub fn remove_root(&mut self, block: u64) -> Result<(), Fault> {
        if let Some((slot, bit)) = self.map_bit(block) {
            let map = unsafe { (*self.state()).roots[slot] };
            if map != 0 {
                unsafe { *((map + bit / 8) as *mut u8) &= !(1u8 << (bit % 8)) };
                let words = unsafe {
                    core::slice::from_raw_parts(map as *const u64, (PAGE / WORD) as usize)
                };
                if words.iter().all(|&word| word == 0) {
                    unsafe { (*self.state()).roots[slot] = 0 };
                    return self.page_free(map);
                }
            }
        }
        Ok(())
    }

    /// The head of the list of the store's tables: the root block of the newest, 0 for none. Only
    /// while the store exists.
    pub fn tables(&mut self) -> &mut u64 {
        unsafe { &mut (*self.state()).tables }
    }

    /// The count of the checks for the tables no field holds. Only while the store exists.
    pub fn checks(&mut self) -> &mut u64 {
        unsafe { &mut (*self.state()).checks }
    }

    /// The block at `block`, the root block of a table the store holds, or `None` when it is
    /// not one. The store records only blocks of its own pages, so the block is not checked again.
    pub fn root(&self, block: u64) -> Option<&[u8]> {
        if block % BLOCK != 0 {
            return None;
        }
        let (slot, bit) = self.map_bit(block)?;
        let map = unsafe { (*self.state()).roots[slot] };
        let set = map != 0 && (unsafe { *((map + bit / 8) as *const u8) } >> (bit % 8)) & 1 == 1;
        set.then(|| unsafe { core::slice::from_raw_parts(block as *const u8, BLOCK as usize) })
    }
}

impl<'a, M: Memory> PageHost for StoreHost<'a, M> {
    fn block_of(&self, page: u64, i: u32) -> u64 {
        page + i as u64 * BLOCK
    }

    fn get(&self, r: Region) -> Result<&[u8], Fault> {
        let (address, size) = self.check(r)?;
        Ok(unsafe { core::slice::from_raw_parts(address as *const u8, size) })
    }

    fn get_mut(&mut self, r: Region) -> Result<&mut [u8], Fault> {
        let (address, size) = self.check(r)?;
        Ok(unsafe { core::slice::from_raw_parts_mut(address as *mut u8, size) })
    }

    fn pair_mut(&mut self, a: Region, b: Region) -> Result<(&mut [u8], &mut [u8]), Fault> {
        let (a, b) = self.check_pair(a, b)?;
        Ok(unsafe {
            (
                core::slice::from_raw_parts_mut(a.0 as *mut u8, a.1),
                core::slice::from_raw_parts_mut(b.0 as *mut u8, b.1),
            )
        })
    }

    fn read_write(&mut self, r: Region, wr: Region) -> Result<(&[u8], &mut [u8]), Fault> {
        let (r, wr) = self.check_pair(r, wr)?;
        Ok(unsafe {
            (
                core::slice::from_raw_parts(r.0 as *const u8, r.1),
                core::slice::from_raw_parts_mut(wr.0 as *mut u8, wr.1),
            )
        })
    }

    fn page_alloc(&mut self) -> Result<u64, Fault> {
        unsafe {
            self.init();
            let state = self.state();
            let mut index = (*state).current as usize;
            if (*state).records[index].used == PAGES {
                index = (*state).fullest();
                if index == 0 {
                    index = self.take_partition();
                }
                (*state).current = index as u64;
            }
            let record = &mut (*state).records[index];
            record.used += 1;
            let top = record.top;
            if top != 0 {
                let slot = top % BLOCK;
                if slot != 0 {
                    record.top = top - WORD;
                    return Ok(*(top as *const u64));
                }
                // The top block is empty: hand out its page. The block below is full.
                let below = *(top as *const u64);
                record.top = if below == 0 {
                    0
                } else {
                    below + STACK_SLOTS * WORD
                };
                return Ok(top);
            }
            let page = (index * PARTITION_SIZE) as u64 + record.next as u64 * PAGE;
            record.next += 1;
            Ok(page)
        }
    }

    /// A page from the store partition of `near` when it has a free page; the current partition stays as it was.
    fn page_alloc_near(&mut self, near: u64) -> Result<u64, Fault> {
        unsafe {
            self.init();
            let state = self.state();
            let index = (near / PARTITION_SIZE as u64) as usize;
            if !(*state).is_store_partition(index) || (*state).records[index].used == PAGES {
                return self.page_alloc();
            }
            let current = (*state).current;
            (*state).current = index as u64;
            let page = self.page_alloc();
            (*state).current = current;
            page
        }
    }

    fn page_free(&mut self, p: u64) -> Result<(), Fault> {
        self.check(Region::Page(p))?;
        unsafe {
            let state = self.state();
            let index = (p / PARTITION_SIZE as u64) as usize;
            let record = &mut (*state).records[index];
            record.used -= 1;
            let used = record.used;
            if used == 0 {
                self.free_partition(index);
                return Ok(());
            }
            let top = record.top;
            if top != 0 && top % BLOCK < STACK_SLOTS * WORD {
                record.top = top + WORD;
                *((top + WORD) as *mut u64) = p;
            } else {
                // The stack is empty or its top block is full: p's first block becomes the top.
                *(p as *mut u64) = top - top % BLOCK;
                record.top = p;
            }
            if used > (*state).records[(*state).current as usize].used {
                (*state).current = index as u64;
            }
            self.move_maps()
        }
    }
}
