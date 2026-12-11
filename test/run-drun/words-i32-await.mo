import Prim "mo:⛔";

// `Nat32` and `Int32` locals that live across `await` (the async lowering moves
// them into closures), and 32-bit words passed through Candid as arguments and
// results of shared functions.
actor a {
  public func mix(x : Nat32, y : Int32, h : Nat16, w : Int64) : async (Nat32, Int32, Int64) {
    ((x <>> 5) ^ Prim.nat16ToNat32(h), y >> 3, w *% Prim.int32ToInt64(y))
  };

  public func step() : async () {};

  func rot(x : Nat32) : async Nat32 { x <<> 9 };

  public func go() : async () {
    var acc : Nat32 = 0x0123_4567;
    let s : Int32 = -42;
    let (x, y, z) = await mix(acc, s, 0xbeef, -1);
    Prim.debugPrint(debug_show(x, y, z));

    var i : Nat32 = 0;
    while i < 3 {
      await step();
      acc := (acc <>> 3) ^ i;
      i += 1
    };
    let r = await rot(acc);
    Prim.debugPrint(debug_show(acc, r, s, i));

    try {
      await async { throw Prim.error("boom") }
    } catch _ {
      Prim.debugPrint(debug_show(acc +% 1, s - 1, r >> 30))
    }
  }
};

a.go(); //OR-CALL ingress go "DIDL\x00\x00"
