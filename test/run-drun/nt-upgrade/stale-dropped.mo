import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// The stable variables of `stale.mo` but `fresh`, which the migration drops: `stale` names no
// table, so the new table is freed and a call through its id traps
(with migration = func(_ : { fresh : NativeTable.NativeTable<Text, Bool> }) : {} = {})
actor {
  type User = { name : Text; city : Text; amount : Nat };

  let users = NativeTable.empty<Nat, User>().createIndex(["city"]).build();
  let counts = NativeTable.empty<Nat, Nat>().build();
  let alias = NativeTable.empty<Text, Text>().build();
  var swapped = NativeTable.empty<Nat, Nat>().build();
  var ids : [Nat64] = [];
  let freshId : Nat64 = 0;
  let stale : NativeTable.NativeTable<Text, Bool> = { id = 0; indexes = []; codec = NativeTable.empty<Text, Bool>().codec };

  public query func freshGone() : async () {
    let t = { id = freshId; indexes = []; codec = NativeTable.empty<Text, Bool>().codec };
    Prim.debugPrint(debug_show t.size())
  };

  public query func held() : async () {
    Prim.debugPrint(debug_show (alias.size(), alias.get("Zürich"), swapped.size(), swapped.get(1), swapped.get(3)))
  }
}

//MOC-FLAG --package native-table ../../lib/native-table
