import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// The stable variables of `tables.mo` but `places` and `none`, which the migration drops: the
// table of `places` stays, since `alias` holds it, and the table of `none` is freed
(with migration = func(_ : { places : NativeTable.NativeTable<Text, Text>; none : NativeTable.NativeTable<Text, Bool> }) : {} = {})
actor {
  type User = { name : Text; city : Text; amount : Nat };

  let users = NativeTable.empty<Nat, User>().createIndex(["city"]).build();
  let counts = NativeTable.empty<Nat, Nat>().build();
  let alias = NativeTable.empty<Text, Text>().build();
  var swapped = NativeTable.empty<Nat, Nat>().build();
  var ids : [Nat64] = [];

  public query func held() : async () {
    Prim.debugPrint(debug_show (alias.size(), alias.get("Zürich"), swapped.size(), swapped.get(1), swapped.get(3)))
  };

  public query func staleNone() : async () {
    let t = { id = ids[1]; indexes = []; codec = NativeTable.empty<Text, Bool>().codec };
    Prim.debugPrint(debug_show t.size())
  };

  public query func check() : async () {
    Prim.debugPrint(debug_show (users.size(), users.get(1), counts.get(1), counts.get(2)))
  }
}

//MOC-FLAG --package native-table ../../lib/native-table
