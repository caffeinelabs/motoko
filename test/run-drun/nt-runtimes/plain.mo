import Prim "mo:⛔";

// A version that makes no table and keeps no codec, so it links the runtime without native tables.
// It keeps the id of a table another version made, without its codec.
actor {
  type User = { name : Text; city : Text; amount : Nat };

  var users : [(Nat, User)] = [];
  var kept : ?{ id : Nat64; indexes : [([Text], Nat)] } = null;

  public func put() : async () {
    users := [(7, { name = "Ana"; city = "Basel"; amount = 40 })]
  };

  // Whether the heap holds a partition of table memory
  public query func check() : async () {
    Prim.debugPrint(debug_show (users, kept != null, Prim.rts_heap_size() >= 64 * 1024 * 1024))
  }
}
