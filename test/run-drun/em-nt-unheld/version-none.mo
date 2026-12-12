//MOC-FLAG --enhanced-orthogonal-persistence --enhanced-migration ./em-nt-unheld/migrations_none/ --package native-table ../../lib/native-table

import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// No field holds a table; the install's migration built one, whose id is kept
actor {
  let lostId : Nat64;

  // Whether the heap is smaller than one 64 MiB block of table memory
  public query func check() : async () {
    Prim.debugPrint(debug_show (Prim.rts_heap_size() < 67_108_864))
  };

  public query func lost() : async () {
    let t = { id = lostId; indexes = []; codec = NativeTable.empty<Nat, Text>().codec };
    Prim.debugPrint(debug_show t.size())
  }
}
