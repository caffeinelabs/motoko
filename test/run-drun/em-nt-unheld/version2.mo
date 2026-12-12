//MOC-FLAG --enhanced-orthogonal-persistence --enhanced-migration em-nt-unheld/migrations_2 --package native-table ../../lib/native-table

import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// Version 2: no field holds a table; the ids of both tables are kept
actor {
  let lostId : Nat64;
  let keptId : Nat64;

  // Whether the heap is smaller than one 64 MiB block of table memory
  public query func check() : async () {
    Prim.debugPrint(debug_show (Prim.rts_heap_size() < 67_108_864))
  };

  public query func kept() : async () {
    let t = { id = keptId; indexes = []; codec = NativeTable.empty<Nat, Text>().codec };
    Prim.debugPrint(debug_show t.size())
  }
}
