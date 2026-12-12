//MOC-FLAG --enhanced-orthogonal-persistence --enhanced-migration em-nt-unheld/migrations_3 --package native-table ../../lib/native-table

import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// Version 3: a table built after the graph copy, and the ids of the tables of version 1
actor {
  let lostId : Nat64;
  let keptId : Nat64;
  let after : NativeTable.NativeTable<Nat, Text>;

  public query func check() : async () {
    Prim.debugPrint(debug_show (after.size(), after.get(1), after.get(2)))
  };

  public query func lost() : async () {
    let t = { id = lostId; indexes = []; codec = NativeTable.empty<Nat, Text>().codec };
    Prim.debugPrint(debug_show t.get(1))
  };

  public func lostWrite() : async () {
    let t = { id = lostId; indexes = []; codec = NativeTable.empty<Nat, Text>().codec };
    t.add(2, "written through the id of a freed table")
  }
}
