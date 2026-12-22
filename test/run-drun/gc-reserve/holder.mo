import Prim "mo:⛔";

actor class Holder(slots : Nat) {
  let blocks = Prim.Array_init<?[var Nat]>(slots, null);
  var next = 0;

  func allocateBlock() {
    blocks[next] := ?Prim.Array_init<Nat>(1024 * 1024, next); // 8 MB
    next := (next + 1) % slots;
  };

  public func allocate(count : Nat) : async () {
    var i = 0;
    while i < count {
      allocateBlock();
      i += 1
    }
  };

  public func allocateInCallback() : async () {
    await async {};
    allocateBlock()
  };

  public func clear() : async () {
    var i = 0;
    while i < slots {
      blocks[i] := null;
      i += 1
    }
  };

  public func ping() : async () {}
}
