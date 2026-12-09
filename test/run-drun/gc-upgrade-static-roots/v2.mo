//MOC-FLAG --force-gc
import Prim "mo:prim";

actor {
  let keep : [var [Nat]] = Prim.Array_init<[Nat]>(1_500_000, []);
  transient var more : [var [Nat]] = [var];

  public func grow() : async () {
    more := Prim.Array_init<[Nat]>(1_000_000, []);
    var i = 0;
    while i < more.size() {
      more[i] := [i];
      i += 1
    }
  };

  public func tick() : async () {};

  public func check() : async Nat {
    var bad = 0;
    var i = 0;
    while i < keep.size() {
      if keep[i].size() != 3 or keep[i][2] != 3 * i { bad += 1 };
      i += 1
    };
    i := 0;
    while i < more.size() {
      if more[i].size() != 1 or more[i][0] != i { bad += 1 };
      i += 1
    };
    bad
  }
}
