//MOC-FLAG --enhanced-orthogonal-persistence --enhanced-migration em-nt-unheld/migrations_1 --package native-table ../../lib/native-table

import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// Version 1: the table of `kept`, and the id of the table the install's migration put in no field
actor {
  let kept : NativeTable.NativeTable<Nat, Text>;
  let lostId : Nat64;

  public func put() : async () {
    kept.add(1, "kept")
  };

  // The rows of `kept`, and whether the heap is smaller than one 64 MiB block of table memory
  public query func check() : async () {
    Prim.debugPrint(debug_show (kept.size(), kept.get(1), Prim.rts_heap_size() < 67_108_864))
  };

  public query func lost() : async () {
    let t = { id = lostId; indexes = []; codec = NativeTable.empty<Nat, Text>().codec };
    Prim.debugPrint(debug_show t.size())
  }
}
