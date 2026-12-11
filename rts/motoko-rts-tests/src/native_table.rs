//! The store host of the native-table crate: page allocation, the free-page stacks, the store
//! partitions it takes from the heap and gives back, the counts it keeps of them for the
//! collector's schedule, and the reference gate.

use crate::memory::TestMemory;

use motoko_rts::gc::incremental::partitioned_heap::PARTITION_SIZE;
use motoko_rts::gc::incremental::{
    IncrementalGC, StoreCounts, get_partitioned_heap, set_incremental_gc_state,
};
use motoko_rts::native_table::store::{STATE_PAGES, StoreHost};
use motoko_rts::types::Bytes;
use native_table::consts::{BLOCK, PAGE};
use native_table::{Fault, PageHost, Region};
use oorandom::Rand32;

use std::collections::BTreeSet;

/// Alloc/free pairs of the random run.
const PAIRS: u32 = 100_000;
/// Live pages at most in the random run: more than one store partition holds.
const MAX_LIVE: usize = 1_500;
/// Consecutive frees whose changed blocks are counted, 2,000 in all.
const FREE_RUNS: [usize; 8] = [1, 2, 509, 511, 512, 1, 1, 463];
/// References a stack block holds.
const STACK_SLOTS: usize = 511;
/// Pages of a store partition.
const PAGES: usize = PARTITION_SIZE / PAGE as usize;

struct Store {
    mem: TestMemory,
    /// The persistent word that names the first state page.
    store: usize,
    live: Vec<u64>,
    handed_out: BTreeSet<u64>,
}

impl Store {
    fn host(&mut self) -> StoreHost<'_, TestMemory> {
        StoreHost::new(&mut self.mem, &mut self.store)
    }

    /// Takes a page and writes each block's reference into the block's first word.
    fn alloc(&mut self) -> u64 {
        let page = self.host().page_alloc().unwrap();
        self.hand_out(page)
    }

    /// Takes a page near `near`, as `alloc` takes one.
    fn alloc_near(&mut self, near: u64) -> u64 {
        let page = self.host().page_alloc_near(near).unwrap();
        self.hand_out(page)
    }

    /// Writes each block's reference into the block's first word of `page`, just taken, and records it.
    fn hand_out(&mut self, page: u64) -> u64 {
        let mut host = self.host();
        let bytes = host.get_mut(Region::Page(page)).unwrap();
        for block in 0..PAGE / BLOCK {
            let at = (block * BLOCK) as usize;
            bytes[at..at + 8].copy_from_slice(&(page + block * BLOCK).to_le_bytes());
        }
        assert!(page >= self.store as u64 + STATE_PAGES as u64 * PAGE || page < self.store as u64);
        assert!(
            self.handed_out.insert(page),
            "page {page:#x} handed out twice"
        );
        self.live.push(page);
        page
    }

    /// Frees the live page at `index`, after checking that no block of it was overwritten.
    fn free(&mut self, index: usize) {
        let page = self.live.swap_remove(index);
        let mut host = self.host();
        let bytes = host.get(Region::Page(page)).unwrap();
        for block in 0..PAGE / BLOCK {
            let at = (block * BLOCK) as usize;
            let word = u64::from_le_bytes(bytes[at..at + 8].try_into().unwrap());
            assert_eq!(
                word,
                page + block * BLOCK,
                "live page {page:#x} overwritten"
            );
        }
        host.page_free(page).unwrap();
        assert!(self.handed_out.remove(&page));
    }

    /// Frees `n` live pages of the partition with index `partition`.
    fn free_in(&mut self, partition: usize, n: usize) {
        for _ in 0..n {
            let index = self
                .live
                .iter()
                .position(|&p| partition_of(p) == partition)
                .unwrap();
            self.free(index);
        }
    }

    /// The live pages of the partition with index `partition`.
    fn live_in(&self, partition: usize) -> usize {
        self.live
            .iter()
            .filter(|&&p| partition_of(p) == partition)
            .count()
    }

    /// The bytes of the two store partitions.
    unsafe fn partitions(&self) -> &[u8] {
        std::slice::from_raw_parts(self.store as *const u8, 2 * PARTITION_SIZE)
    }

    /// Whether the store holds the partition with index `partition`: its last page, never a state
    /// page, passes the reference check.
    fn holds(&mut self, partition: usize) -> bool {
        let page = ((partition + 1) * PARTITION_SIZE) as u64 - PAGE;
        self.host().get(Region::Page(page)).is_ok()
    }

    /// The store partitions held, and the partitions ever taken, by the counts the collector's
    /// schedule reads.
    fn counts(&self) -> (usize, usize) {
        let (size, taken) = unsafe { StoreCounts::of(self.store) };
        (
            size.as_usize() / PARTITION_SIZE,
            taken.0 as usize / PARTITION_SIZE,
        )
    }

    /// The heap size and the total allocation as the collector's schedule reads them: without the
    /// store partitions.
    fn without_store(&self) -> (usize, u64) {
        let heap = unsafe { get_partitioned_heap() };
        let (size, taken) = unsafe { StoreCounts::of(self.store) };
        (
            heap.occupied_size().as_usize() - size.as_usize(),
            heap.total_allocated_size().0 - taken.0,
        )
    }
}

fn partition_of(page: u64) -> usize {
    page as usize / PARTITION_SIZE
}

pub unsafe fn test() {
    println!("Testing native-table store ...");

    // The partition the test memory starts in, and room for three store partitions after it.
    let mem = TestMemory::new(Bytes(4 * PARTITION_SIZE).to_words());
    set_incremental_gc_state(Some(IncrementalGC::<TestMemory>::initial_gc_state(
        mem.heap_base(),
    )));
    let mut store = Store {
        mem,
        store: 0,
        live: vec![],
        handed_out: BTreeSet::new(),
    };

    // No reference passes before the store exists.
    let page = store.mem.heap_base() as u64 / PAGE * PAGE + PAGE;
    assert_eq!(
        store.host().get(Region::Page(page)).err(),
        Some(Fault::BadRef)
    );
    // Store partitions taken and given back change neither the heap size nor the total allocation
    // that the collector's schedule reads.
    let without_store = store.without_store();
    assert_eq!(store.counts(), (0, 0));
    test_random_pairs(&mut store);
    assert_eq!(store.without_store(), without_store);
    test_free_blocks(&mut store);
    assert_eq!(store.without_store(), without_store);
    test_partitions(&mut store);
    assert_eq!(store.without_store(), without_store);
    test_gate(&mut store);
    assert_eq!(store.without_store(), without_store);
    test_root_map(&mut store);
    assert_eq!(store.without_store(), without_store);
    test_map_moves(&mut store);
    assert_eq!(store.without_store(), without_store);
    test_maps_wait_for_room(&mut store);
    assert_eq!(store.without_store(), without_store);
    test_alloc_near(&mut store);
    assert_eq!(store.without_store(), without_store);

    set_incremental_gc_state(None);
}

/// No page is handed out twice, and no live page is written by the allocator.
fn test_random_pairs(store: &mut Store) {
    println!("  Testing {PAIRS} random alloc/free pairs ...");
    let mut random = Rand32::new(4711);
    let (mut allocs, mut frees, mut growing, mut peak) = (0, 0, true, 0);
    while allocs < PAIRS || !store.live.is_empty() {
        if store.live.len() >= MAX_LIVE {
            growing = false;
        }
        if store.live.is_empty() {
            growing = true;
        }
        let odds = if growing { 3 } else { 1 };
        if allocs < PAIRS && (store.live.is_empty() || random.rand_range(0..4) < odds) {
            store.alloc();
            allocs += 1;
            peak = peak.max(store.live.len());
        } else {
            let index = random.rand_range(0..store.live.len() as u32) as usize;
            store.free(index);
            frees += 1;
        }
    }
    assert_eq!(frees, PAIRS);
    assert!(peak >= MAX_LIVE);
    // The run took a second partition, which went back once its last page was freed.
    let second = partition_of(store.store as u64) + 1;
    assert!(!store.holds(second));
    assert!(
        unsafe { get_partitioned_heap() }
            .get_partition(second)
            .is_completely_free()
    );
}

/// n consecutive frees in a partition change at most 1 + ⌈n/511⌉ of its blocks outside the state
/// page. Every live page is filled with a pattern first, so any block the allocator writes differs
/// afterwards.
fn test_free_blocks(store: &mut Store) {
    println!("  Testing changed blocks of consecutive frees ...");
    let total: usize = FREE_RUNS.iter().sum();
    for _ in 0..total {
        store.alloc();
    }
    for index in 0..store.live.len() {
        let page = store.live[index];
        let mut host = store.host();
        let bytes = host.get_mut(Region::Page(page)).unwrap();
        for block in 0..PAGE / BLOCK {
            let at = (block * BLOCK) as usize;
            bytes[at + 8..at + BLOCK as usize].fill(0xA5);
        }
    }
    // Both store partitions are in use.
    let first = partition_of(store.store as u64);
    assert!(store.holds(first + 1));

    let mut random = Rand32::new(42);
    let mut before = vec![0u8; 2 * PARTITION_SIZE];
    for n in FREE_RUNS {
        before.copy_from_slice(unsafe { store.partitions() });
        let mut frees = [0usize; 2];
        for _ in 0..n {
            let index = random.rand_range(0..store.live.len() as u32) as usize;
            frees[partition_of(store.live[index]) - first] += 1;
            store.free(index);
        }
        let held = [store.holds(first), store.holds(first + 1)];
        let after = unsafe { store.partitions() };
        let block = BLOCK as usize;
        for (k, &n) in frees.iter().enumerate() {
            if !held[k] {
                continue;
            }
            // The first partition's state pages are left out.
            let skip = if k == 0 {
                (STATE_PAGES as u64 * PAGE / BLOCK) as usize
            } else {
                0
            };
            let blocks = k * PARTITION_SIZE / block + skip..(k + 1) * PARTITION_SIZE / block;
            let changed = blocks
                .filter(|b| before[b * block..(b + 1) * block] != after[b * block..(b + 1) * block])
                .count();
            let bound = if n == 0 {
                0
            } else {
                1 + n.div_ceil(STACK_SLOTS)
            };
            println!("    {n} frees in partition {k} changed {changed} blocks (at most {bound})");
            assert!(changed <= bound);
            assert_eq!(changed == 0, n == 0);
        }
    }
    assert!(store.live.is_empty());
    assert!(!store.holds(first + 1));
}

/// New pages come from the current partition, which a free switches to a partition with more pages
/// in use; when the current one is full, from the partition with the most pages in use that still
/// has a free page; and only then from a partition the heap hands out. A partition left with no
/// page in use goes back to the heap at once; the first one, which holds the state pages, stays.
fn test_partitions(store: &mut Store) {
    println!("  Testing store partitions ...");
    let heap = unsafe { get_partitioned_heap() };
    let (a, b, c) = {
        let a = partition_of(store.store as u64);
        (a, a + 1, a + 2)
    };
    // The first partition holds the state pages and nothing else.
    let (held, taken) = store.counts();
    assert_eq!(held, 1);
    let state = STATE_PAGES as usize;
    for _ in 0..2 * PAGES - state + 10 {
        store.alloc();
    }
    assert_eq!(
        (store.live_in(a), store.live_in(b), store.live_in(c)),
        (PAGES - state, PAGES, 10)
    );
    assert_eq!(store.counts(), (3, taken + 2));

    // Frees switch the current partition to one with more pages in use.
    store.free_in(b, 500);
    assert_eq!(partition_of(store.alloc()), b);
    store.free_in(a, 5);
    for _ in 0..5 {
        assert_eq!(partition_of(store.alloc()), a);
    }
    // The first partition is full again: the fullest partition with a free page is next.
    assert_eq!(partition_of(store.alloc()), b);

    // A partition whose last page is freed goes back to the heap at once.
    let (size, total) = (heap.occupied_size(), heap.total_allocated_size());
    store.free_in(c, 10);
    assert!(!store.holds(c));
    let partition = heap.get_partition(c);
    assert!(partition.is_free() && partition.is_completely_free());
    assert_eq!(
        heap.occupied_size().as_usize(),
        size.as_usize() - PARTITION_SIZE
    );
    assert_eq!(heap.total_allocated_size(), total);
    assert_eq!(store.counts(), (2, taken + 2));

    // The current partition goes back too; the next page then comes from a partition taken anew.
    let n = store.live_in(b);
    store.free_in(b, n);
    assert!(!store.holds(b));
    assert_eq!(store.counts(), (1, taken + 2));
    let page = store.alloc();
    assert_eq!(page, (b * PARTITION_SIZE) as u64);
    assert_eq!(
        heap.occupied_size().as_usize(),
        size.as_usize() - PARTITION_SIZE
    );
    assert_eq!(store.counts(), (2, taken + 3));

    // The first partition stays while its state pages are in use.
    while !store.live.is_empty() {
        store.free(0);
    }
    assert!(store.holds(a));
    assert!(!store.holds(b));
    assert_eq!(store.counts(), (1, taken + 3));
}

/// References outside store pages, into the state pages, misaligned or overlapping get BadRef.
fn test_gate(store: &mut Store) {
    println!("  Testing the reference gate ...");
    let page = store.alloc();
    let state = store.store as u64;
    let partition = PARTITION_SIZE as u64;
    let bad = [
        Region::Page(0),
        Region::Block(0),
        // The last page before the first store partition.
        Region::Page(state - PAGE),
        Region::Block(state - BLOCK),
        // The first page after the store partition, which the store gave back.
        Region::Page(state + partition),
        Region::Page(1 << 62),
        Region::Block(u64::MAX - BLOCK + 1),
        // The state pages.
        Region::Page(state),
        Region::Block(state),
        Region::Block(state + BLOCK),
        Region::Page(state + PAGE),
        Region::Block(state + STATE_PAGES as u64 * PAGE - BLOCK),
        // Misaligned.
        Region::Page(page + BLOCK),
        Region::Block(page + 8),
    ];
    let mut host = store.host();
    assert!(host.get(Region::Page(page)).is_ok());
    for r in bad {
        assert_eq!(host.get(r).err(), Some(Fault::BadRef));
        assert_eq!(host.get_mut(r).err(), Some(Fault::BadRef));
        assert_eq!(
            host.pair_mut(r, Region::Page(page)).err(),
            Some(Fault::BadRef)
        );
        assert_eq!(
            host.pair_mut(Region::Page(page), r).err(),
            Some(Fault::BadRef)
        );
        assert_eq!(
            host.read_write(r, Region::Page(page)).err(),
            Some(Fault::BadRef)
        );
        assert_eq!(
            host.read_write(Region::Page(page), r).err(),
            Some(Fault::BadRef)
        );
        if let Region::Page(p) = r {
            assert_eq!(host.page_free(p), Err(Fault::BadRef));
        }
    }
    // Overlapping pairs.
    let (p, b) = (Region::Page(page), Region::Block(page + BLOCK));
    assert_eq!(host.pair_mut(p, b).err(), Some(Fault::BadRef));
    assert_eq!(host.pair_mut(b, b).err(), Some(Fault::BadRef));
    assert_eq!(host.read_write(b, p).err(), Some(Fault::BadRef));
    assert!(host.pair_mut(Region::Block(page), b).is_ok());
    store.free(0);
}

/// A root-block map page goes back once it records no root block, so it keeps no partition taken:
/// with the first partition full, recording a root block takes a map page from a new partition,
/// which forgetting the block gives back.
fn test_root_map(store: &mut Store) {
    println!("  Testing root-block map pages ...");
    let a = partition_of(store.store as u64);
    while store.live_in(a) < PAGES - STATE_PAGES as usize {
        store.alloc();
    }
    let block = store.live[0];
    let (held, taken) = store.counts();
    store.host().add_root(block).unwrap();
    assert!(store.host().root(block).is_some());
    assert_eq!(store.counts(), (held + 1, taken + 1));
    store.host().remove_root(block).unwrap();
    assert!(store.host().root(block).is_none());
    assert_eq!(store.counts(), (held, taken + 1));
    while !store.live.is_empty() {
        store.free(0);
    }
}

/// A root-block map page that is the last page in use of its partition moves to another store
/// partition with a free page, so the partition goes back: table A's root takes the map page from a
/// new partition, which A's rows then fill, and table B's root lies in a third partition; freeing A
/// gives its partition back while B stays recorded.
fn test_map_moves(store: &mut Store) {
    println!("  Testing a map page left alone in its partition ...");
    let a = partition_of(store.store as u64);
    while store.live_in(a) < PAGES - STATE_PAGES as usize {
        store.alloc();
    }
    let a_root = store.alloc();
    let b = partition_of(a_root);
    store.host().add_root(a_root).unwrap();
    while store.live_in(b) < PAGES - 1 {
        store.alloc();
    }
    let b_root = store.alloc();
    assert!(a != b && b != partition_of(b_root));
    store.host().add_root(b_root).unwrap();
    store.host().remove_root(a_root).unwrap();
    let n = store.live_in(b);
    store.free_in(b, n);
    assert!(!store.holds(b));
    assert!(store.host().root(b_root).is_some());
    store.host().remove_root(b_root).unwrap();
    while !store.live.is_empty() {
        store.free(0);
    }
    assert_eq!(store.counts().0, 1);
}

/// Map pages that are the only pages in use of their partition move once all of them fit in free
/// pages of other store partitions: here two map pages, of the root blocks below and past 2 GiB,
/// share a partition whose last other page is freed while the first partition has one free page,
/// and they move when a second page there is freed.
fn test_maps_wait_for_room(store: &mut Store) {
    println!("  Testing map pages that wait for room ...");
    // The root block past 2 GiB is never read, but the memory reaches it, as a table's would.
    let past = 2 << 30;
    let pages = |bytes: u64| bytes.div_ceil(PAGE) as usize;
    let have = core::arch::wasm64::memory_size(0);
    if have < pages(past + PAGE) {
        assert_ne!(
            core::arch::wasm64::memory_grow(0, pages(past + PAGE) - have),
            usize::MAX
        );
    }
    let a = partition_of(store.store as u64);
    while store.live_in(a) < PAGES - STATE_PAGES as usize {
        store.alloc();
    }
    let data = store.alloc();
    let b = partition_of(data);
    let below = *store
        .live
        .iter()
        .rev()
        .find(|&&p| partition_of(p) == a)
        .unwrap();
    store.host().add_root(below).unwrap();
    store.host().add_root(past).unwrap();
    store.free_in(a, 1);
    store.free(store.live.iter().position(|&p| p == data).unwrap());
    assert!(store.holds(b));
    store.free_in(a, 1);
    assert!(!store.holds(b));
    assert!(store.host().root(below).is_some());
    store.host().remove_root(below).unwrap();
    store.host().remove_root(past).unwrap();
    while !store.live.is_empty() {
        store.free(0);
    }
    assert_eq!(store.counts().0, 1);
}

/// A page taken near another comes from that page's store partition while it has a free page, and from where
/// any page would come once it is full; the partition other pages come from stays as it was.
fn test_alloc_near(store: &mut Store) {
    println!("  Testing pages taken near another ...");
    let a = partition_of(store.store as u64);
    while store.live_in(a) < PAGES - STATE_PAGES as usize {
        store.alloc();
    }
    let near = store.alloc();
    let b = partition_of(near);
    assert_ne!(a, b);
    // A page freed in the first partition makes it the one other pages come from.
    store.free_in(a, 1);
    assert_eq!(partition_of(store.alloc_near(near)), b);
    assert_eq!(partition_of(store.alloc()), a);
    while store.live_in(b) < PAGES {
        assert_eq!(partition_of(store.alloc_near(near)), b);
    }
    let c = partition_of(store.alloc_near(near));
    assert!(c != a && c != b);
    while !store.live.is_empty() {
        store.free(0);
    }
    assert_eq!(store.counts().0, 1);
}
