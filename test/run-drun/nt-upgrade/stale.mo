import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// The stable variables of `dropped.mo`, a new table, which takes the root block of the table of
// `none` that the upgrade to `dropped.mo` freed, and a field that holds a handle built from that
// freed table's id
actor {
  type User = { name : Text; city : Text; amount : Nat };

  let users = NativeTable.empty<Nat, User>().createIndex(["city"]).build();
  let counts = NativeTable.empty<Nat, Nat>().build();
  let alias = NativeTable.empty<Text, Text>().build();
  var swapped = NativeTable.empty<Nat, Nat>().build();
  var ids : [Nat64] = [];
  let fresh = NativeTable.empty<Text, Bool>().build();
  let freshId = fresh.id;
  let stale : NativeTable.NativeTable<Text, Bool> = { id = ids[1]; indexes = []; codec = NativeTable.empty<Text, Bool>().codec };

  // Whether the new table took the freed table's root block: an id's low 36 bits name it
  public func addFresh() : async () {
    fresh.add("Zug", true);
    Prim.debugPrint(debug_show (fresh.size(), Prim.nat64ToNat(freshId) % 2 ** 36 == Prim.nat64ToNat(ids[1]) % 2 ** 36))
  }
}

//MOC-FLAG --package native-table ../../lib/native-table
