import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// A version with the stable variables of `plain.mo` and a table, so it links the runtime with
// native tables. The table is built when its field first appears; `kept` keeps its id.
actor {
  type User = { name : Text; city : Text; amount : Nat };

  var users : [(Nat, User)] = [];
  var kept : ?{ id : Nat64; indexes : [([Text], Nat)] } = null;
  let made = NativeTable.empty<Nat, User>().createIndex(["city"]).build();

  public func fill() : async () {
    kept := ?made;
    var i = 0;
    while i < 1_000 {
      made.add(i, { name = "user " # debug_show i; city = if i % 2 == 0 { "Basel" } else { "Bern" }; amount = i });
      i += 1
    }
  };

  public func write() : async () {
    made.add(1_000, { name = "Ed"; city = "Ems"; amount = 2 ** 100 })
  };

  // A call through the id `kept` holds
  public query func stale() : async () {
    switch kept {
      case ?k { Prim.debugPrint(debug_show { k with codec = made.codec }.size()) }
      case null {}
    }
  };

  // Whether `kept` names the root block of `made`, and whether the heap holds a partition of table
  // memory
  public query func check() : async () {
    let root = switch kept { case ?k { k.id % 2 ** 36 == made.id % 2 ** 36 } case null { false } };
    Prim.debugPrint(debug_show (users, made.size(), made.get(1), made.get(1_000), made.count(["city"], [#text "Basel"]), root, Prim.rts_heap_size() >= 64 * 1024 * 1024))
  }
}

//MOC-FLAG --package native-table ../../lib/native-table
