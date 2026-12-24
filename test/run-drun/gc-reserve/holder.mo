import Prim "mo:⛔";

actor class Holder(slots : Nat) {
  type List = ?(Nat, List);

  let blocks = Prim.Array_init<?[var Nat]>(slots, null);
  var next = 0;
  var list : List = null;

  func allocateBlock() {
    blocks[next] := ?Prim.Array_init<Nat>(1024 * 1024, next); // 8 MB
    next := (next + 1) % slots
  };

  public func allocate(count : Nat) : async () {
    var i = 0;
    while i < count {
      allocateBlock();
      i += 1
    }
  };

  public func allocateSmallObjects(count : Nat) : async () {
    var i = 0;
    while i < count {
      list := ?(i, list);
      i += 1
    }
  };

  // One of 1,000 objects stays alive.
  public func allocateSmallGarbage(count : Nat) : async () {
    var i = 0;
    while i < count {
      let entry = ?(i, null);
      if i % 1000 == 0 { list := ?(i, list) };
      ignore entry;
      i += 1
    }
  };

  public func allocateInCallback() : async () {
    await async {};
    allocateBlock()
  };

  public func clearBlocks() : async () {
    var i = 0;
    while i < slots {
      blocks[i] := null;
      i += 1
    }
  };

  public func clear() : async () {
    await clearBlocks();
    list := null
  };

  public func check() : async () {
    var i = 0;
    while i < slots {
      let ?block = blocks[i] else Prim.trap("missing block");
      assert block[0] == i and block[block.size() - 1] == i;
      i += 1
    };
    var current = list;
    var previous = 0;
    label iterate loop {
      let ?(value, rest) = current else break iterate;
      assert previous == 0 or value + 1 == previous;
      previous := value;
      current := rest
    }
  };

  public func ping() : async () {}
}
