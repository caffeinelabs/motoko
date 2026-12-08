/*
The primitive definitions.

This module should contain everything that cannot be implemented in plain
Motoko. It is available via `import Prim "mo:⛔"`. Normal user code would
usually not import that module directly, but through `base`, which takes
care of providing a proper module structure, e.g. exposing `Array_tabulate`
through `Array.tabulate`.

Therefore, the prim module does not need to provide a stable interface, as its
only supported consumer is the `base` library, and that is bundled with the
compiler.

Nevertheless, it shoud be _safe_ to import prim, i.e. the definitions here
should not break type safety or other guarantees of the language.
*/

module Types = {
  public type Any = prim "Any";
  public type None = prim "None";
  public type Null = prim "Null";
  public type Bool = prim "Bool";
  public type Nat = prim "Nat";
  public type Nat8 = prim "Nat8";
  public type Nat16 = prim "Nat16";
  public type Nat32 = prim "Nat32";
  public type Nat64 = prim "Nat64";
  public type Int = prim "Int";
  public type Int8 = prim "Int8";
  public type Int16 = prim "Int16";
  public type Int32 = prim "Int32";
  public type Int64 = prim "Int64";
  public type Float = prim "Float";
  public type Float32 = prim "Float32";
  public type Char = prim "Char";
  public type Text = prim "Text";
  public type Blob = prim "Blob";
  public type Error = prim "Error";
  public type Principal = prim "Principal";
  public type Region = prim "Region";
};

func abs(x : Int) : Nat { (prim "abs" : Int -> Nat) x };
func shiftLeft(x : Nat, shift : Nat32) : Nat {
  (prim "lsh_Nat" : (Nat, Nat32) -> Nat)(x, shift);
};
func shiftRight(x : Nat, shift : Nat32) : Nat {
  (prim "rsh_Nat" : (Nat, Nat32) -> Nat)(x, shift);
};

// for testing
func idlHash(x : Text) : Nat32 { (prim "idlHash" : Text -> Nat32) x };

// Printing

func debugPrint(x : Text) { (prim "print" : Text -> ()) x };
func debugPrintNat(x : Nat) { debugPrint(@text_of_Nat x) };
func debugPrintInt(x : Int) { debugPrint(@text_of_Int x) };
func debugPrintChar(x : Char) { debugPrint(charToText x) };

// Trapping

func trap(x : Text) : None { (prim "trap" : Text -> None) x };

// RTS stats

func rts_version() : Text { (prim "rts_version" : () -> Text)() };
func rts_memory_size() : Nat { (prim "rts_memory_size" : () -> Nat)() };
func rts_heap_size() : Nat { (prim "rts_heap_size" : () -> Nat)() };
func rts_total_allocation() : Nat {
  (prim "rts_total_allocation" : () -> Nat)();
};
func rts_reclaimed() : Nat { (prim "rts_reclaimed" : () -> Nat)() };
func rts_max_live_size() : Nat { (prim "rts_max_live_size" : () -> Nat)() };
func rts_max_stack_size() : Nat { (prim "rts_max_stack_size" : () -> Nat)() };
func rts_callback_table_count() : Nat {
  (prim "rts_callback_table_count" : () -> Nat)();
};
func rts_callback_table_size() : Nat {
  (prim "rts_callback_table_size" : () -> Nat)();
};
func rts_mutator_instructions() : Nat {
  (prim "rts_mutator_instructions" : () -> Nat)();
};
func rts_collector_instructions() : Nat {
  (prim "rts_collector_instructions" : () -> Nat)();
};
func rts_lifetime_instructions() : Nat {
  (prim "rts_lifetime_instructions" : () -> Nat)();
};
func rts_upgrade_instructions() : Nat {
  (prim "rts_upgrade_instructions" : () -> Nat)();
};

func rts_stable_memory_size() : Nat {
  (prim "rts_stable_memory_size" : () -> Nat)();
};

func rts_logical_stable_memory_size() : Nat {
  (prim "rts_logical_stable_memory_size" : () -> Nat)();
};

// Native tables

// How the rows of a native table with key and row types `T = (K, R)` are laid out: the layout
// and the hash list of R. Only the compiler makes a codec, as an implicit argument where K and R
// are known, so a codec always matches its type; the type is invariant in `T`.
type NtCodec<T> = prim "NtCodec";

func @ntCodec<T>(layout : Blob, labels : Blob) : NtCodec<T> {
  (prim "nt_codec" : (Blob, Blob) -> NtCodec<T>)(layout, labels)
};

func ntCodecLayout<T>(codec : NtCodec<T>) : Blob {
  (prim "nt_codec_layout" : NtCodec<T> -> Blob)(codec)
};

// The argument of a native table's `build`. Only the compiler makes one, as an implicit argument,
// and only where a table may be built: in the initializer of a stable actor field or in an
// enhanced-migration function. A program cannot write one, take one from a variable or pass the
// type as a type argument.
type NtCreate = prim "NtCreate";

func @ntCreate() : NtCreate = (prim "cast" : () -> NtCreate)();

// Creates a table with an index on each list of fields of R, in key order, unique when its Bool
// is true, and returns its id and the id of each list's index; equal lists share one index,
// unique when one of them is. With `nulls`, its updates and upserts remove a row they leave with
// every field null
func ntCreate<K, R>(codec : NtCodec<(K, R)>, indexes : [([Text], Bool)], nulls : Bool) : (Nat64, [Nat]) {
  (prim "nt_create" : (NtCodec<(K, R)>, [([Text], Bool)], Bool) -> (Nat64, [Nat]))(codec, indexes, nulls)
};

func ntSize<K, R>(id : Nat64, codec : NtCodec<(K, R)>) : Nat {
  (prim "nt_size" : (Nat64, NtCodec<(K, R)>) -> Nat)(id, codec)
};

func ntPut<K, R>(id : Nat64, codec : NtCodec<(K, R)>, k : K, r : R) : Bool {
  (prim "nt_put" : (Nat64, NtCodec<(K, R)>, K, R) -> Bool)(id, codec, k, r)
};

// ntPut, but false, writing nothing, when a unique index has a value of r for another row; else true
func ntTryPut<K, R>(id : Nat64, codec : NtCodec<(K, R)>, k : K, r : R) : Bool {
  (prim "nt_try_put" : (Nat64, NtCodec<(K, R)>, K, R) -> Bool)(id, codec, k, r)
};

func ntGet<K, R>(id : Nat64, codec : NtCodec<(K, R)>, k : K) : ?R {
  (prim "nt_get" : (Nat64, NtCodec<(K, R)>, K) -> ?R)(id, codec, k)
};

func ntRemove<K, R>(id : Nat64, codec : NtCodec<(K, R)>, k : K) : Bool {
  (prim "nt_remove" : (Nat64, NtCodec<(K, R)>, K) -> Bool)(id, codec, k)
};

// Up to `limit` rows (at most 64) from row id `next` on, every row, or with `filter` = ?(field, f)
// the rows whose field `field` meets `f`; and the row id to go on from, or null when no row is left
func ntScanEntries<K, R>(id : Nat64, codec : NtCodec<(K, R)>, filter : ?(Text, NtFilter), next : Nat64, limit : Nat64) : ([(K, R)], ?Nat64) {
  (prim "nt_scan" : (Nat64, NtCodec<(K, R)>, Nat64, ?(Text, NtFilter), Nat64, Nat64) -> ([(K, R)], ?Nat64))(id, codec, 0, filter, next, limit)
};

func ntScanKeys<K, R>(id : Nat64, codec : NtCodec<(K, R)>, next : Nat64, limit : Nat64) : ([K], ?Nat64) {
  (prim "nt_scan" : (Nat64, NtCodec<(K, R)>, Nat64, ?(Text, NtFilter), Nat64, Nat64) -> ([K], ?Nat64))(id, codec, 1, null, next, limit)
};

func ntScanValues<K, R>(id : Nat64, codec : NtCodec<(K, R)>, next : Nat64, limit : Nat64) : ([R], ?Nat64) {
  (prim "nt_scan" : (Nat64, NtCodec<(K, R)>, Nat64, ?(Text, NtFilter), Nat64, Nat64) -> ([R], ?Nat64))(id, codec, 2, null, next, limit)
};

// Every row newest first: up to `limit` rows (at most 64) below row id `before`; and the row id
// to go on from, or null when no row is left
func ntScanBack<K, R>(id : Nat64, codec : NtCodec<(K, R)>, before : Nat64, limit : Nat64) : ([(K, R)], ?Nat64) {
  (prim "nt_scan" : (Nat64, NtCodec<(K, R)>, Nat64, ?(Text, NtFilter), Nat64, Nat64) -> ([(K, R)], ?Nat64))(id, codec, 4, null, before, limit)
};

// The value of one field of an index key
type NtCell = {
  #null_;
  #bool : Bool;
  #nat : Nat;
  #int : Int;
  #float : Float;
  #text : Text;
  #blob : Blob;
  #principal : Principal
};

// One end of a filter's range: a cell, included or excluded
type NtBound = { #incl : NtCell; #excl : NtCell };

// What a filter asks of the value of a field: to equal the cell, null for `#null_`, or to lie
// within the range, an end that is null open
type NtFilter = { #eq : NtCell; #range : { low : ?NtBound; high : ?NtBound } };

// The index on `fields` is the one `indexes`, field lists with their index ids, pairs with the
// list `fields` itself, or else with a list of the same names in the same order; the calls that
// name an index trap when there is none. A list taken from `indexes` is found without comparing
// names

// The number of rows with the index key `key` in the index on `fields`, one cell per field of
// the index
func ntCount<K, R>(id : Nat64, codec : NtCodec<(K, R)>, indexes : [([Text], Nat)], fields : [Text], key : [NtCell]) : Nat {
  (prim "nt_count" : (Nat64, NtCodec<(K, R)>, [([Text], Nat)], [Text], [NtCell]) -> Nat)(
    id,
    codec,
    indexes,
    fields,
    key,
  )
};

// Up to `limit` rows (1 to 64) in the order of the index on `fields`, backward when `reverse`,
// and the token to go on from, empty when no row is left. A walk goes on after the row its token
// names; with an empty token, it starts at the index's first key (`start` 0), at its first key
// whose first field is not null (1), or at the key `from` (2), at its n-th row, 0 the first, when
// `start` also holds four times n. It stops before the first key past `to`
func ntWalk<K, R>(id : Nat64, codec : NtCodec<(K, R)>, indexes : [([Text], Nat)], fields : [Text], reverse : Bool, start : Nat64, from : [NtCell], to : ?[NtCell], token : Blob, limit : Nat64) : ([(K, R)], Blob) {
  (prim "nt_walk" : (Nat64, NtCodec<(K, R)>, [([Text], Nat)], [Text], Bool, Nat64, [NtCell], ?[NtCell], Blob, Nat64) -> ([(K, R)], Blob))(
    id,
    codec,
    indexes,
    fields,
    reverse,
    start,
    from,
    to,
    token,
    limit,
  )
};

// Removes the rows the walk of the index on `fields` gives from the key `from`, or from its first
// key when null, to the key `to`, or to its last when null; how many
func ntRemoveRange<K, R>(id : Nat64, codec : NtCodec<(K, R)>, indexes : [([Text], Nat)], fields : [Text], from : ?[NtCell], to : ?[NtCell]) : Nat {
  (prim "nt_remove_range" : (Nat64, NtCodec<(K, R)>, [([Text], Nat)], [Text], ?[NtCell], ?[NtCell]) -> Nat)(id, codec, indexes, fields, from, to)
};

// The sum and the number of the non-null values of the field `column` of R over every row, or
// with `filter` = ?(field, f) over the rows whose field `field` meets `f`; null when `column` is
// not of an integer type
func ntSum<K, R>(id : Nat64, codec : NtCodec<(K, R)>, column : Text, filter : ?(Text, NtFilter)) : ?(Int, Nat) {
  (prim "nt_sum" : (Nat64, NtCodec<(K, R)>, Text, ?(Text, NtFilter)) -> ?(Int, Nat))(id, codec, column, filter)
};

// The smallest non-null value of the field `column` of R over every row, or the largest when
// `largest`; null when no row holds one, or when the field is not of an integer type
func ntExtreme<K, R>(id : Nat64, codec : NtCodec<(K, R)>, column : Text, largest : Bool) : ?Int {
  (prim "nt_extreme" : (Nat64, NtCodec<(K, R)>, Text, Bool) -> ?Int)(id, codec, column, largest)
};

// Up to `limit` rows (at most 64) from row id `next` on, every row, or with `filter` = ?(field, f)
// the rows whose field `field` meets `f`; each as the cells of its key when `key`, then of the
// fields `fields` names, in the order named; and the row id to go on from, or null when no row is
// left
func ntScanCells<K, R>(id : Nat64, codec : NtCodec<(K, R)>, key : Bool, fields : [Text], filter : ?(Text, NtFilter), next : Nat64, limit : Nat64) : ([[NtCell]], ?Nat64) {
  (prim "nt_scan_cells" : (Nat64, NtCodec<(K, R)>, Bool, [Text], ?(Text, NtFilter), Nat64, Nat64) -> ([[NtCell]], ?Nat64))(
    id,
    codec,
    key,
    fields,
    filter,
    next,
    limit,
  )
};

// The number of rows whose field `field` meets `filter`
func ntCountWhere<K, R>(id : Nat64, codec : NtCodec<(K, R)>, field : Text, filter : NtFilter) : Nat {
  (prim "nt_count_where" : (Nat64, NtCodec<(K, R)>, Text, NtFilter) -> Nat)(id, codec, field, filter)
};

// Up to `limit` keys (1 to 64) of the index on `fields` in its order, each with the number of
// rows that have it, from its first key when `after` is empty, else from the first key past
// `after`; and the key to go on after, empty when no key is left
func ntGroupCounts<K, R>(id : Nat64, codec : NtCodec<(K, R)>, indexes : [([Text], Nat)], fields : [Text], after : Blob, limit : Nat64) : ([([NtCell], Nat)], Blob) {
  (prim "nt_group_counts" : (Nat64, NtCodec<(K, R)>, [([Text], Nat)], [Text], Blob, Nat64) -> ([([NtCell], Nat)], Blob))(
    id,
    codec,
    indexes,
    fields,
    after,
    limit,
  )
};

// Runs steps of the table's maintenance, starting each only while the instructions this call has
// used are fewer than `budget`; true when work is still pending
func ntMaintain<K, R>(id : Nat64, codec : NtCodec<(K, R)>, budget : Nat64) : Bool {
  (prim "nt_maintain" : (Nat64, NtCodec<(K, R)>, Nat64) -> Bool)(id, codec, budget)
};

// Removes every row of the table; true when work is then pending
func ntClear<K, R>(id : Nat64, codec : NtCodec<(K, R)>) : Bool {
  (prim "nt_clear" : (Nat64, NtCodec<(K, R)>) -> Bool)(id, codec)
};

// Changes the table's row type from the one of `codec` to the one of `next`; true when the row
// type changed
func ntEvolve<K, R1, R2>(id : Nat64, codec : NtCodec<(K, R1)>, next : NtCodec<(K, R2)>) : Bool {
  (prim "nt_evolve" : (Nat64, NtCodec<(K, R1)>, NtCodec<(K, R2)>) -> Bool)(id, codec, next)
};

// The codec of a view of the table of `codec` with the row type P of `viewed`, whose fields are
// fields of R of the same names and types (the compiler gives a codec `viewed` only when they are,
// each field's place in R's row recorded): a read with it reads only those fields
func ntView<K, R, P>(codec : NtCodec<(K, R)>, viewed : NtCodec<(K, P, R, ())>) : NtCodec<(K, P)> {
  (prim "nt_view" : (NtCodec<(K, R)>, NtCodec<(K, P, R, ())>) -> NtCodec<(K, P)>)(codec, viewed)
};

// Sets the fields of `fields`, a value of the row type of `named`, in the row `k` has: each field
// of P is a field of R of the same name and type, or a Nat (an option of one) for an Int (an option
// of one). False, writing nothing, when `k` has no row
func ntUpdate<K, R, P>(id : Nat64, codec : NtCodec<(K, R)>, named : NtCodec<(K, P)>, k : K, fields : P) : Bool {
  (prim "nt_update" : (Nat64, NtCodec<(K, R)>, NtCodec<(K, P)>, K, P) -> Bool)(id, codec, named, k, fields)
};

// Sets the fields of `fields` in the row `k` has, as `ntUpdate`; when `k` has no row, inserts one
// from them, null in the row's other fields (the compiler gives a codec `named` only when each of
// those is an option, and each field of P is one of R, its place in R's row recorded). True when
// `k` is new
func ntUpsert<K, R, P>(id : Nat64, codec : NtCodec<(K, R)>, named : NtCodec<(K, P, R)>, k : K, fields : P) : Bool {
  (prim "nt_upsert" : (Nat64, NtCodec<(K, R)>, NtCodec<(K, P, R)>, K, P) -> Bool)(id, codec, named, k, fields)
};

// Adds the elements of each array of `fields`, a value of the row type of `named`, at the end of
// that array field of the row `k` has, as `ntUpdate` sets fields; a null array in the row counts
// as empty, a null in `fields` adds nothing. False, writing nothing, when `k` has no row
func ntAppend<K, R, P>(id : Nat64, codec : NtCodec<(K, R)>, named : NtCodec<(K, P)>, k : K, fields : P) : Bool {
  (prim "nt_append" : (Nat64, NtCodec<(K, R)>, NtCodec<(K, P)>, K, P) -> Bool)(id, codec, named, k, fields)
};

//TODO: just call this `weak`?
func allocWeakRef<T>(obj : T) : weak T {
  (prim "alloc_weak_ref" : T -> weak T)(obj);
};

func weakGet<T>(w : weak T) : ?T {
  (prim "weak_get" : weak T -> ?T)(w);
};

func isLive(weak_ref : weak Any) : Bool {
  (prim "weak_ref_is_live" : weak Any -> Bool)(weak_ref);
};

func envVarNames() : [Text] {
  (prim "env_var_names" : () -> [Text])();
};

func envVar(name : Text) : ?Text {
  (prim "env_var" : Text -> ?Text)(name);
};

func callerInfoSigner() : Blob {
  (prim "caller_info_signer" : () -> Blob)();
};

func callerInfoData() : Blob {
  (prim "caller_info_data" : () -> Blob)();
};

/// EXPERIMENTAL SECTION AND API. DO NOT USE IN PRODUCTION CODE!
///
type __WeakRef = {
  ref : weak Blob;
};
type __List = {
  var next : ?__List;
  value : ?__WeakRef;
  originalBlob : Blob;
  index : Nat;
};
func __getDedupTable() : ?[var __List] {
  // Empty prim to signal all consumers of this function (e.g., through caffeine blob storage)
  // that blob deduplication functionality is required.
  (prim "require_blob_dedup" : () -> ())();
  (prim "get_dedup_table" : () -> ?[var __List])();
};

class BlobIterator(hash : [var __List]) {
  let HASH_ARRAY_SIZE = 16_384;
  var currentIndex : Nat = 0;
  var currentList : ?__List = null;
  let hashArray = hash;

  // Counts the number of dead blobs.
  public func size() : Nat {
    var len = 0;
    var i = 0;
    while i < HASH_ARRAY_SIZE {
      var list = hashArray[i];
      label countLoop loop {
        let weakRef = list.value;
        switch weakRef {
          case ?weakRef {
            let deref = weakGet(weakRef.ref);
            switch deref {
              case ?_ {}
              case null { len += 1 }
            };
          }
          case null {}
        };
        let next = list.next;
        switch next {
          case ?next { list := next }
          case null { break countLoop }
        };
      };
      i += 1;
    };
    len;
  };

  func getDeadBlobFromListNode(list : ?__List) : ?Blob {
    switch list {
      case ?myList {
        let weakRef = myList.value;
        switch weakRef {
          case ?weakRef {
            let deref = weakGet(weakRef.ref);
            switch deref {
              case ?deref { return null }
              case null { return ?myList.originalBlob }
            };
          }
          case null { return null }
        };
      }
      case null { return null }
    };
  };

  func advanceListNode(list : ?__List) : ?__List {
    switch list {
      case ?list { list.next }
      case null { null }
    };
  };

  public func nextDeadBlob() : Blob {
    // Start at the current index and list.
    loop {
      // Get the blob from the current list node.
      let blob = getDeadBlobFromListNode(currentList);
      switch blob {
        // If we found a blob, return it.
        case ?blob {
          // Advance to the next list node.
          // So that next time we call nextDeadBlob(), we get the next blob.
          currentList := advanceListNode(currentList);
          return blob;
        }
        case null {
          // If we didn't find a blob, advance to the next list node.
          currentList := advanceListNode(currentList);

          switch currentList {
            case ?_ {}
            // If we reached the end of the list, advance to the next index.
            case null {
              currentIndex += 1;
              // If we reached the end of the hash array, return null.
              if currentIndex >= HASH_ARRAY_SIZE {
                return "";
              };
              // Get the new list node.
              currentList := ?hashArray[currentIndex];
            }
          };

        }
      };
    };
    "";
  };

  func computeIndex(b : Blob) : Nat {
    // Append the magic bytes to compute the hash.
    let magicBytes : [Nat8] = [0x21, 0x63, 0x61, 0x66, 0x21];
    let originalBlob : [Nat8] = blobToArray(b);
    let concat = Array_tabulate(magicBytes.size() + originalBlob.size(), func(i : Nat) : Nat8 = if i < magicBytes.size() { magicBytes[i] } else { originalBlob[i - magicBytes.size()] });
    let bWithMagic = arrayToBlob(concat);
    // Get hash bucket.
    let hashValue = hashBlob(bWithMagic);
    nat32ToNat(hashValue) % HASH_ARRAY_SIZE;
  };

  public func isBlobLive(b : Blob) : Bool {
    let index = computeIndex(b);
    var list = hashArray[index];
    // Walk the list and check if the blob is live.
    loop {
      if blobCompare(list.originalBlob, b) == 0 {
        let weakRef = list.value;
        switch weakRef {
          case ?weakRef { return isLive(weakRef.ref) }
          // The weak ref should not be null, but just in case.
          case null { return false }
        };
      } else {
        // Advance to the next list node.
        let next = list.next;
        switch next {
          case ?next { list := next }
          // If we reached the end of the list, return false.
          case null { return false }
        };
      };
    };
  };

  func pruneFirstElement(list : __List, b : Blob, index : Nat) : Bool {
    let deadBlob = getDeadBlobFromListNode(?list);
    switch deadBlob {
      case ?deadBlob {
        if blobCompare(deadBlob, b) == 0 {
          let nextElem = list.next;
          switch nextElem {
            case ?next { hashArray[index] := next; return true }
            case null {
              // Do nothing. This case should not happen as the array is initialized
              // with a sentinel (empty) value that is non-null.};
            }
          };
        };
      }
      // No dead blob in this list node.
      case null {}
    };
    false;
  };

  public func pruneDeadBlobs(confirmedDeadBlobs : [Blob]) {
    // For each element in the confirmedDeadBlobs array, we check if it is in the hash array.
    // If it is, and if the corresponding WeakRef is null, we remove the whole list node
    // from the hash array.
    var i = 0;
    while i < confirmedDeadBlobs.size() {
      let b = confirmedDeadBlobs[i];
      // Get hash bucket.
      let index = computeIndex(b);
      // Get the list of the hash bucket and walk it until we find the blob b.
      let list = hashArray[index];
      // Special case for the first list node.
      let pruned = pruneFirstElement(list, b, index);
      if not pruned {
        // If we're here, we know that the blob is not the first list node.
        // So we can advance to the next list node.
        var prev = ?list;
        var crntNode = advanceListNode(?list);
        label findLoop loop {
          let crntBlob = getDeadBlobFromListNode(crntNode);
          switch crntBlob {
            case ?crntBlob {
              if blobCompare(crntBlob, b) == 0 {
                // We found the blob and we know for sure it's dead.
                // We just need to prune the current list node.
                switch (prev, crntNode) {
                  case (?prev, ?crntNode) {
                    prev.next := crntNode.next;
                    // Break the loop, we found the blob and pruned.
                    break findLoop;
                  }
                  case _ {}
                };
              };
            }
            case null {
              // No dead blob in this list node.
              // We can advance pointers.
              prev := crntNode;
              crntNode := advanceListNode(crntNode);
            }
          };
          switch crntNode {
            case ?crntNode {}
            // We reached the end, break.
            case null { break findLoop }
          };
        };
      };
      // Continue loop.
      i += 1;
    };

  };

};

func getDeadBlobs() : ?[Blob] {
  let dedupTableOption = __getDedupTable();
  switch dedupTableOption {
    case ?dedupTable {
      let dedupTableIter = BlobIterator(dedupTable);
      let numDeadBlobs = dedupTableIter.size();
      let deadBlobs = Array_tabulate<Blob>(numDeadBlobs, func(i : Nat) : Blob { dedupTableIter.nextDeadBlob() });
      return ?deadBlobs;
    }
    case null { return null }
  };

};

func pruneConfirmedDeadBlobs(confirmedDeadBlobs : [Blob]) {
  let dedupTableOption = __getDedupTable();
  switch dedupTableOption {
    case ?dedupTable {
      let dedupTableIter = BlobIterator(dedupTable);
      dedupTableIter.pruneDeadBlobs(confirmedDeadBlobs);
    }
  };
};

func isStorageBlobLive(b : Blob) : Bool {
  let dedupTableOption = __getDedupTable();
  switch dedupTableOption {
    case ?dedupTable {
      let iter = BlobIterator(dedupTable);
      iter.isBlobLive(b);
    }
    case null { false }
  };
};
///
/// END EXPERIMENTAL SECTION.

// Total conversions (fixed to big)

let int64ToInt = @int64ToInt;
let int32ToInt = @int32ToInt;
let int16ToInt = @int16ToInt;
let int8ToInt = @int8ToInt;
let nat64ToNat = @nat64ToNat;
let nat32ToNat = @nat32ToNat;
let nat16ToNat = @nat16ToNat;
let nat8ToNat = @nat8ToNat;

// Trapping conversions (big to fixed)

func intToInt64(n : Int) : Int64 = (prim "num_conv_Int_Int64" : Int -> Int64) n;
func intToInt32(n : Int) : Int32 = (prim "num_conv_Int_Int32" : Int -> Int32) n;
func intToInt16(n : Int) : Int16 = (prim "num_conv_Int_Int16" : Int -> Int16) n;
func intToInt8(n : Int) : Int8 = (prim "num_conv_Int_Int8" : Int -> Int8) n;

func natToNat64(n : Nat) : Nat64 = (prim "num_conv_Nat_Nat64" : Nat -> Nat64) n;
func natToNat32(n : Nat) : Nat32 = (prim "num_conv_Nat_Nat32" : Nat -> Nat32) n;
func natToNat16(n : Nat) : Nat16 = (prim "num_conv_Nat_Nat16" : Nat -> Nat16) n;
func natToNat8(n : Nat) : Nat8 = (prim "num_conv_Nat_Nat8" : Nat -> Nat8) n;

// Wrapping conversions (big to fixed, and within fixed)

func intToInt64Wrap(n : Int) : Int64 = (prim "num_wrap_Int_Int64" : Int -> Int64) n;
func intToInt32Wrap(n : Int) : Int32 = (prim "num_wrap_Int_Int32" : Int -> Int32) n;
func intToInt16Wrap(n : Int) : Int16 = (prim "num_wrap_Int_Int16" : Int -> Int16) n;
func intToInt8Wrap(n : Int) : Int8 = (prim "num_wrap_Int_Int8" : Int -> Int8) n;

func intToNat64Wrap(n : Int) : Nat64 = (prim "num_wrap_Int_Nat64" : Int -> Nat64) n;
func intToNat32Wrap(n : Int) : Nat32 = (prim "num_wrap_Int_Nat32" : Int -> Nat32) n;
func intToNat16Wrap(n : Int) : Nat16 = (prim "num_wrap_Int_Nat16" : Int -> Nat16) n;
func intToNat8Wrap(n : Int) : Nat8 = (prim "num_wrap_Int_Nat8" : Int -> Nat8) n;

// Across same width
func int64ToNat64(n : Int64) : Nat64 = (prim "num_wrap_Int64_Nat64" : Int64 -> Nat64) n;
func nat64ToInt64(n : Nat64) : Int64 = (prim "num_wrap_Nat64_Int64" : Nat64 -> Int64) n;
func int32ToNat32(n : Int32) : Nat32 = (prim "num_wrap_Int32_Nat32" : Int32 -> Nat32) n;
func nat32ToInt32(n : Nat32) : Int32 = (prim "num_wrap_Nat32_Int32" : Nat32 -> Int32) n;
func int16ToNat16(n : Int16) : Nat16 = (prim "num_wrap_Int16_Nat16" : Int16 -> Nat16) n;
func nat16ToInt16(n : Nat16) : Int16 = (prim "num_wrap_Nat16_Int16" : Nat16 -> Int16) n;
func int8ToNat8(n : Int8) : Nat8 = (prim "num_wrap_Int8_Nat8" : Int8 -> Nat8) n;
func nat8ToInt8(n : Nat8) : Int8 = (prim "num_wrap_Nat8_Int8" : Nat8 -> Int8) n;

// Between adjacent widths
func nat8ToNat16(n : Nat8) : Nat16 = (prim "num_conv_Nat8_Nat16" : Nat8 -> Nat16) n;
func nat16ToNat32(n : Nat16) : Nat32 = (prim "num_conv_Nat16_Nat32" : Nat16 -> Nat32) n;
func nat32ToNat64(n : Nat32) : Nat64 = (prim "num_conv_Nat32_Nat64" : Nat32 -> Nat64) n;

func nat64ToNat32(n : Nat64) : Nat32 = (prim "num_conv_Nat64_Nat32" : Nat64 -> Nat32) n;
func nat32ToNat16(n : Nat32) : Nat16 = (prim "num_conv_Nat32_Nat16" : Nat32 -> Nat16) n;
func nat16ToNat8(n : Nat16) : Nat8 = (prim "num_conv_Nat16_Nat8" : Nat16 -> Nat8) n;

func int8ToInt16(n : Int8) : Int16 = (prim "num_conv_Int8_Int16" : Int8 -> Int16) n;
func int16ToInt32(n : Int16) : Int32 = (prim "num_conv_Int16_Int32" : Int16 -> Int32) n;
func int32ToInt64(n : Int32) : Int64 = (prim "num_conv_Int32_Int64" : Int32 -> Int64) n;

func int64ToInt32(n : Int64) : Int32 = (prim "num_conv_Int64_Int32" : Int64 -> Int32) n;
func int32ToInt16(n : Int32) : Int16 = (prim "num_conv_Int32_Int16" : Int32 -> Int16) n;
func int16ToInt8(n : Int16) : Int8 = (prim "num_conv_Int16_Int8" : Int16 -> Int8) n;

// Exploding to bytes
func explodeNat16(n : Nat16) : (msb : Nat8, lsb : Nat8) = (prim "explode_Nat16" : Nat16 -> (Nat8, Nat8)) n;
func explodeInt16(n : Int16) : (msb : Nat8, lsb : Nat8) = (prim "explode_Int16" : Int16 -> (Nat8, Nat8)) n;
func explodeNat32(n : Nat32) : (msb : Nat8, Nat8, Nat8, lsb : Nat8) = (prim "explode_Nat32" : Nat32 -> (Nat8, Nat8, Nat8, Nat8)) n;
func explodeInt32(n : Int32) : (msb : Nat8, Nat8, Nat8, lsb : Nat8) = (prim "explode_Int32" : Int32 -> (Nat8, Nat8, Nat8, Nat8)) n;
func explodeNat64(n : Nat64) : (msb : Nat8, Nat8, Nat8, Nat8, Nat8, Nat8, Nat8, lsb : Nat8) = (prim "explode_Nat64" : Nat64 -> (Nat8, Nat8, Nat8, Nat8, Nat8, Nat8, Nat8, Nat8)) n;
func explodeInt64(n : Int64) : (msb : Nat8, Nat8, Nat8, Nat8, Nat8, Nat8, Nat8, lsb : Nat8) = (prim "explode_Int64" : Int64 -> (Nat8, Nat8, Nat8, Nat8, Nat8, Nat8, Nat8, Nat8)) n;

// Char conversion and properties

func charToNat32(c : Char) : Nat32 = (prim "num_wrap_Char_Nat32" : Char -> Nat32) c;
func nat32ToChar(w : Nat32) : Char = (prim "num_conv_Nat32_Char" : Nat32 -> Char) w;

func charToText(c : Char) : Text = (prim "conv_Char_Text" : Char -> Text) c;

func charToUpper(c : Char) : Char = (prim "char_to_upper" : Char -> Char) c;
func charToLower(c : Char) : Char = (prim "char_to_lower" : Char -> Char) c;
func charIsWhitespace(c : Char) : Bool = (prim "char_is_whitespace" : Char -> Bool) c;
func charIsLowercase(c : Char) : Bool = (prim "char_is_lowercase" : Char -> Bool) c;
func charIsUppercase(c : Char) : Bool = (prim "char_is_uppercase" : Char -> Bool) c;
func charIsAlphabetic(c : Char) : Bool = (prim "char_is_alphabetic" : Char -> Bool) c;

// Blob functions

func blobCompare(b1 : Blob, b2 : Blob) : Int8 = (prim "blob_compare" : (Blob, Blob) -> Int8)(b1, b2);
func hashBlob(b : Blob) : Nat32 { (prim "crc32Hash" : Blob -> Nat32) b };

// Text conversion
func decodeUtf8(b : Blob) : ?Text = (prim "decodeUtf8" : Blob -> ?Text) b;
func encodeUtf8(t : Text) : Blob = (prim "encodeUtf8" : Text -> Blob) t;

// Text comparison
func textCompare(t1 : Text, t2 : Text) : Int8 = (prim "text_compare" : (Text, Text) -> Int8)(t1, t2);

// Text lowercase
func textLowercase(t : Text) : Text = (prim "text_lowercase" : (Text) -> Text)(t);
// Text uppercase
func textUppercase(t : Text) : Text = (prim "text_uppercase" : (Text) -> Text)(t);

// Exotic bitwise operations
func popcntNat8(w : Nat8) : Nat8 = (prim "popcnt8" : Nat8 -> Nat8) w;
func clzNat8(w : Nat8) : Nat8 = (prim "clz8" : Nat8 -> Nat8) w;
func ctzNat8(w : Nat8) : Nat8 = (prim "ctz8" : Nat8 -> Nat8) w;
func btstNat8(w : Nat8, amount : Nat8) : Bool = (prim "btst8" : (Nat8, Nat8) -> Nat8)(w, amount) != (0 : Nat8);

func popcntNat16(w : Nat16) : Nat16 = (prim "popcnt16" : Nat16 -> Nat16) w;
func clzNat16(w : Nat16) : Nat16 = (prim "clz16" : Nat16 -> Nat16) w;
func ctzNat16(w : Nat16) : Nat16 = (prim "ctz16" : Nat16 -> Nat16) w;
func btstNat16(w : Nat16, amount : Nat16) : Bool = (prim "btst16" : (Nat16, Nat16) -> Nat16)(w, amount) != (0 : Nat16);

func popcntNat32(w : Nat32) : Nat32 = (prim "popcnt32" : Nat32 -> Nat32) w;
func clzNat32(w : Nat32) : Nat32 = (prim "clz32" : Nat32 -> Nat32) w;
func ctzNat32(w : Nat32) : Nat32 = (prim "ctz32" : Nat32 -> Nat32) w;
func btstNat32(w : Nat32, amount : Nat32) : Bool = (prim "btst32" : (Nat32, Nat32) -> Nat32)(w, amount) != (0 : Nat32);

func popcntNat64(w : Nat64) : Nat64 = (prim "popcnt64" : Nat64 -> Nat64) w;
func clzNat64(w : Nat64) : Nat64 = (prim "clz64" : Nat64 -> Nat64) w;
func ctzNat64(w : Nat64) : Nat64 = (prim "ctz64" : Nat64 -> Nat64) w;
func btstNat64(w : Nat64, amount : Nat64) : Bool = (prim "btst64" : (Nat64, Nat64) -> Nat64)(w, amount) != (0 : Nat64);

func popcntInt8(w : Int8) : Int8 = (prim "popcntInt8" : Int8 -> Int8) w;
func clzInt8(w : Int8) : Int8 = (prim "clzInt8" : Int8 -> Int8) w;
func ctzInt8(w : Int8) : Int8 = (prim "ctzInt8" : Int8 -> Int8) w;
func btstInt8(w : Int8, amount : Int8) : Bool = (prim "btstInt8" : (Int8, Int8) -> Int8)(w, amount) != (0 : Int8);

func popcntInt16(w : Int16) : Int16 = (prim "popcntInt16" : Int16 -> Int16) w;
func clzInt16(w : Int16) : Int16 = (prim "clzInt16" : Int16 -> Int16) w;
func ctzInt16(w : Int16) : Int16 = (prim "ctzInt16" : Int16 -> Int16) w;
func btstInt16(w : Int16, amount : Int16) : Bool = (prim "btstInt16" : (Int16, Int16) -> Int16)(w, amount) != (0 : Int16);

func popcntInt32(w : Int32) : Int32 = (prim "popcntInt32" : Int32 -> Int32) w;
func clzInt32(w : Int32) : Int32 = (prim "clzInt32" : Int32 -> Int32) w;
func ctzInt32(w : Int32) : Int32 = (prim "ctzInt32" : Int32 -> Int32) w;
func btstInt32(w : Int32, amount : Int32) : Bool = (prim "btstInt32" : (Int32, Int32) -> Int32)(w, amount) != (0 : Int32);

func popcntInt64(w : Int64) : Int64 = (prim "popcntInt64" : Int64 -> Int64) w;
func clzInt64(w : Int64) : Int64 = (prim "clzInt64" : Int64 -> Int64) w;
func ctzInt64(w : Int64) : Int64 = (prim "ctzInt64" : Int64 -> Int64) w;
func btstInt64(w : Int64, amount : Int64) : Bool = (prim "btstInt64" : (Int64, Int64) -> Int64)(w, amount) != (0 : Int64);

// Float32 conversions

func floatToFloat32(f : Float) : Float32 = (prim "num_conv_Float_Float32" : Float -> Float32) f;
func float32ToFloat(f : Float32) : Float = (prim "num_conv_Float32_Float" : Float32 -> Float) f;

// Checked Float -> Float32 conversion: returns ?Float32 if round-trip stays within epsilon, null otherwise
func safeFloatToFloat32(f : Float, epsilon : Float) : ?Float32 {
  let f32 = floatToFloat32 f;
  if floatAbs(float32ToFloat f32 - f) <= epsilon { ?f32 } else { null }
};

// Float operations

func floatAbs(f : Float) : Float = (prim "fabs" : Float -> Float) f;
func floatSqrt(f : Float) : Float = (prim "fsqrt" : Float -> Float) f;
func floatCeil(f : Float) : Float = (prim "fceil" : Float -> Float) f;
func floatFloor(f : Float) : Float = (prim "ffloor" : Float -> Float) f;
func floatTrunc(f : Float) : Float = (prim "ftrunc" : Float -> Float) f;
func floatNearest(f : Float) : Float = (prim "fnearest" : Float -> Float) f;
func floatMin(f : Float, g : Float) : Float = (prim "fmin" : (Float, Float) -> Float)(f, g);
func floatMax(f : Float, g : Float) : Float = (prim "fmax" : (Float, Float) -> Float)(f, g);
func floatCopySign(f : Float, g : Float) : Float = (prim "fcopysign" : (Float, Float) -> Float)(f, g);
func floatToInt(f : Float) : Int = (prim "num_conv_Float_Int" : Float -> Int)(f);
func intToFloat(n : Int) : Float = (prim "num_conv_Int_Float" : Int -> Float)(n);
func floatToInt64(f : Float) : Int64 = (prim "num_conv_Float_Int64" : Float -> Int64)(f);
func int64ToFloat(n : Int64) : Float = (prim "num_conv_Int64_Float" : Int64 -> Float)(n);

let floatToText = @text_of_Float;

// Configurable Float formatter
// mode:
//  0) fixed format "%.*f"
//  1) exponent format "%.*e"
//  2) generic format "%.*g"
//  3) hexadecimal format "%.*h"
//  _) invalid (traps)
func floatToFormattedText(f : Float, prec : Nat8, mode : Nat8) : Text = (prim "fmtFloat->Text" : (Float, Nat8, Nat8) -> Text)(f, prec, mode);

// Trigonometric and transcendental functions

func sin(f : Float) : Float = (prim "fsin" : Float -> Float) f;
func cos(f : Float) : Float = (prim "fcos" : Float -> Float) f;
func tan(f : Float) : Float = (prim "ftan" : Float -> Float) f;
func arcsin(f : Float) : Float = (prim "fasin" : Float -> Float) f;
func arccos(f : Float) : Float = (prim "facos" : Float -> Float) f;
func arctan(f : Float) : Float = (prim "fatan" : Float -> Float) f;
func arctan2(y : Float, x : Float) : Float = (prim "fatan2" : (Float, Float) -> Float)(y, x);

func exp(f : Float) : Float = (prim "fexp" : Float -> Float) f;
func log(f : Float) : Float = (prim "flog" : Float -> Float) f;

// Array utilities

func Array_init<T>(len : Nat, x : T) : [var T] {
  (prim "Array.init" : <T>(Nat, T) -> [var T]) <T>(len, x);
};

func Array_tabulate<T>(len : Nat, gen : Nat -> T) : [T] {
  (prim "Array.tabulate" : <T>(Nat, Nat -> T) -> [T]) <T>(len, gen);
};

func Array_tabulateVar<T>(len : Nat, gen : Nat -> T) : [var T] {
  (prim "Array.tabulateVar" : <T>(Nat, Nat -> T) -> [var T]) <T>(len, gen);
};

func blobToArray(b : Blob) : [Nat8] = (prim "blobToArray" : (Blob) -> [Nat8]) b;
func blobToArrayMut(b : Blob) : [var Nat8] = (prim "blobToArrayMut" : (Blob) -> [var Nat8]) b;
func arrayToBlob(a : [Nat8]) : Blob = (prim "arrayToBlob" : [Nat8] -> Blob) a;
func arrayMutToBlob(a : [var Nat8]) : Blob = (prim "arrayMutToBlob" : [var Nat8] -> Blob) a;

// Error codes, as laid out by `Type.catchErrorCodes` (type.ml). Equal to `@ErrorCode`
// (internals.mo), as test/run/prim-error-code.mo checks; aliasing it here would show up in signatures
type ErrorCode = {
  #system_fatal;
  #system_transient;
  #destination_invalid;
  #canister_reject;
  #canister_error;
  #system_unknown;
  #future : Nat32;
  #call_error : { err_code : Nat32 };
};

// creation and inspection of abstract error
func error(message : Text) : Error {
  let e = (#canister_reject, message);
  (prim "cast" : (ErrorCode, Text) -> Error) e;
};
func errorCode(e : Error) : ErrorCode = ((prim "cast" : Error -> (ErrorCode, Text)) e).0;
func errorMessage(e : Error) : Text = ((prim "cast" : Error -> (ErrorCode, Text)) e).1;

// Message deadline (best-effort messaging)

func replyDeadline() : Nat64 = (prim "deadline" : () -> Nat64)();

// Time

func time() : Nat64 = (prim "time" : () -> Nat64)();

// Principal

func blobOfPrincipal(id : Principal) : Blob = (prim "blobOfPrincipal" : Principal -> Blob) id;
func principalOfBlob(act : Blob) : Principal {
  // TODO: better: check size in prim "principalOfBlob" instead
  if act.size() > 29 {
    trap("blob too long for principal");
  };
  (prim "principalOfBlob" : Blob -> Principal) act;
};

func principalOfActor(act : actor {}) : Principal = (prim "principalOfActor" : (actor {}) -> Principal) act;
func actorOfPrincipal<A <: actor {}>(p : Principal) : A = (prim "actorOfPrincipal" : Principal -> A) p;
func isController(p : Principal) : Bool = (prim "is_controller" : Principal -> Bool) p;
func isReplicatedExecution() : Bool = (prim "replicated_execution" : () -> Bool)();
func canisterVersion() : Nat64 = (prim "canister_version" : () -> Nat64)();
func subnetSelfNodeCount() : Nat32 = (prim "subnetSelfNodeCount" : () -> Nat32)();
func canisterSubnet() : Principal = (prim "canister_subnet" : () -> Principal)();
func rootKey() : Blob = (prim "root_key" : () -> Blob)();
func getSelfPrincipal() : Principal = (prim "canister_self" : () -> Principal)();

func cyclesBalance() : Nat = (prim "cyclesBalance" : () -> Nat)();
func cyclesAvailable() : Nat = (prim "cyclesAvailable" : () -> Nat)();
func cyclesRefunded() : Nat = @refund;
func cyclesAccept<system>(amount : Nat) : Nat = (prim "cyclesAccept" : Nat -> Nat) amount;

func cyclesAdd<system>(amount : Nat) : () {
  if amount == 0 { return };
  @cycles += amount;
  // trap if @cycles would exceed 2^128
  if @cycles > 0xFFFFFFFF_FFFFFFFF_FFFFFFFF_FFFFFFFF {
    trap("cannot add more than 2^128 cycles");
  };
};

func cyclesBurn<system>(amount : Nat) : Nat = (prim "cyclesBurn" : Nat -> Nat) amount;

func costCall(methodNameSize : Nat64, payloadSize : Nat64) : Nat = (prim "costCall" : (Nat64, Nat64) -> Nat)(methodNameSize, payloadSize);

func costCreateCanister() : Nat = (prim "costCreateCanister" : () -> Nat)();

func costHttpRequest(requestSize : Nat64, maxResBytes : Nat64) : Nat = (prim "costHttpRequest" : (Nat64, Nat64) -> Nat)(requestSize, maxResBytes);
func costHttpRequestV2(params : Blob) : Nat = (prim "costHttpRequestV2" : Blob -> Nat)(params);

func costSignWithEcdsa(keyName : Text, curveEncoding : Nat32) : (resultCode : Nat32, costOrUndefined : Nat) = (prim "costSignWithEcdsa" : (Text, Nat32) -> (Nat32, Nat))(keyName, curveEncoding);

func costSignWithSchnorr(keyName : Text, algorithmEncoding : Nat32) : (resultCode : Nat32, costOrUndefined : Nat) = (prim "costSignWithSchnorr" : (Text, Nat32) -> (Nat32, Nat))(keyName, algorithmEncoding);

func costVetkdDeriveKey(keyName : Text, curveEncoding : Nat32) : (resultCode : Nat32, costOrUndefined : Nat) = (prim "costVetkdDeriveKey" : (Text, Nat32) -> (Nat32, Nat))(keyName, curveEncoding);

// certified data
func setCertifiedData(data : Blob) = (prim "setCertifiedData" : Blob -> ()) data;
func getCertificate() : ?Blob = (prim "getCertificate" : () -> ?Blob)();

// stable regions

func regionNew() : Region = (prim "regionNew" : () -> Region)();

func regionId(r : Region) : Nat = (prim "regionId" : Region -> Nat) r;

func regionSize(r : Region) : Nat64 = (prim "regionSize" : Region -> Nat64) r;

func regionGrow(r : Region, pages : Nat64) : Nat64 = (prim "regionGrow" : (Region, Nat64) -> Nat64)(r, pages);

func regionLoadNat32(r : Region, offset : Nat64) : Nat32 = (prim "regionLoadNat32" : (Region, Nat64) -> Nat32)(r, offset);

func regionStoreNat32(r : Region, offset : Nat64, val : Nat32) : () = (prim "regionStoreNat32" : (Region, Nat64, Nat32) -> ())(r, offset, val);

func regionLoadNat8(r : Region, offset : Nat64) : Nat8 = (prim "regionLoadNat8" : (Region, Nat64) -> Nat8)(r, offset);

func regionStoreNat8(r : Region, offset : Nat64, val : Nat8) : () = (prim "regionStoreNat8" : (Region, Nat64, Nat8) -> ())(r, offset, val);

func regionLoadNat16(r : Region, offset : Nat64) : Nat16 = (prim "regionLoadNat16" : (Region, Nat64) -> Nat16)(r, offset);

func regionStoreNat16(r : Region, offset : Nat64, val : Nat16) : () = (prim "regionStoreNat16" : (Region, Nat64, Nat16) -> ())(r, offset, val);

func regionLoadNat64(r : Region, offset : Nat64) : Nat64 = (prim "regionLoadNat64" : (Region, Nat64) -> Nat64)(r, offset);

func regionStoreNat64(r : Region, offset : Nat64, val : Nat64) : () = (prim "regionStoreNat64" : (Region, Nat64, Nat64) -> ())(r, offset, val);

func regionLoadInt32(r : Region, offset : Nat64) : Int32 = (prim "regionLoadInt32" : (Region, Nat64) -> Int32)(r, offset);

func regionStoreInt32(r : Region, offset : Nat64, val : Int32) : () = (prim "regionStoreInt32" : (Region, Nat64, Int32) -> ())(r, offset, val);

func regionLoadInt8(r : Region, offset : Nat64) : Int8 = (prim "regionLoadInt8" : (Region, Nat64) -> Int8)(r, offset);

func regionStoreInt8(r : Region, offset : Nat64, val : Int8) : () = (prim "regionStoreInt8" : (Region, Nat64, Int8) -> ())(r, offset, val);

func regionLoadInt16(r : Region, offset : Nat64) : Int16 = (prim "regionLoadInt16" : (Region, Nat64) -> Int16)(r, offset);

func regionStoreInt16(r : Region, offset : Nat64, val : Int16) : () = (prim "regionStoreInt16" : (Region, Nat64, Int16) -> ())(r, offset, val);

func regionLoadInt64(r : Region, offset : Nat64) : Int64 = (prim "regionLoadInt64" : (Region, Nat64) -> Int64)(r, offset);

func regionStoreInt64(r : Region, offset : Nat64, val : Int64) : () = (prim "regionStoreInt64" : (Region, Nat64, Int64) -> ())(r, offset, val);

func regionLoadFloat(r : Region, offset : Nat64) : Float = (prim "regionLoadFloat" : (Region, Nat64) -> Float)(r, offset);

func regionStoreFloat(r : Region, offset : Nat64, val : Float) : () = (prim "regionStoreFloat" : (Region, Nat64, Float) -> ())(r, offset, val);

func regionLoadBlob(r : Region, offset : Nat64, size : Nat) : Blob = (prim "regionLoadBlob" : (Region, Nat64, Nat) -> Blob)(r, offset, size);

func regionStoreBlob(r : Region, offset : Nat64, val : Blob) : () = (prim "regionStoreBlob" : (Region, Nat64, Blob) -> ())(r, offset, val);

let call_raw = @call_raw;

func performanceCounter(counter : Nat32) : Nat64 = (prim "performanceCounter" : (Nat32) -> Nat64) counter;

// Candid configuration
func setCandidLimits<system>({
  numerator : Nat32;
  denominator : Nat32;
  bias : Nat32;
}) {
  (prim "setCandidLimits" : (Nat32, Nat32, Nat32) -> ())(numerator, denominator, bias);
};

func getCandidLimits() : {
  numerator : Nat32;
  denominator : Nat32;
  bias : Nat32;
} {
  let (numerator, denominator, bias) = (prim "getCandidLimits" : () -> (Nat32, Nat32, Nat32))();
  {
    numerator;
    denominator;
    bias;
  };
};

func setCandidTypeLimits<system>({
  scalar : Nat32;
  bias : Nat32;
}) {
  (prim "setCandidTypeLimits" : (Nat32, Nat32) -> ())(scalar, bias);
};

func getCandidTypeLimits() : {
  scalar : Nat32;
  bias : Nat32;
} {
  let (scalar, bias) = (prim "getCandidTypeLimits" : () -> (Nat32, Nat32))();
  {
    scalar;
    bias;
  };
};
