import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// The version after `tables.mo`, whose migration drops the table's field: no stable field holds a
// table, so the upgrade frees the table with the whole store. `kept` still holds the table's id.
(with migration = func(_ : { made : NativeTable.NativeTable<Nat, { name : Text; city : Text; amount : Nat }> }) : {} = {})
actor {
  type User = { name : Text; city : Text; amount : Nat };

  var users : [(Nat, User)] = [];
  var kept : ?{ id : Nat64; indexes : [([Text], Nat)] } = null;

  // A call through the id `kept` holds
  public query func stale() : async () {
    switch kept {
      case ?k { Prim.debugPrint(debug_show { k with codec = NativeTable.empty<Nat, User>().codec }.size()) }
      case null {}
    }
  };

  // Whether the heap holds a partition of table memory
  public query func check() : async () {
    Prim.debugPrint(debug_show (users, kept != null, Prim.rts_heap_size() >= 64 * 1024 * 1024))
  }
}

//MOC-FLAG --package native-table ../../lib/native-table
