//MOC-FLAG --force-gc
import Prim "mo:prim";

// The collection that starts at the end of `setup` takes more than one increment to mark
// `keep`, so the upgrade lands in its mark phase. The partition that `setup` ends in holds
// only garbage up to 40 MiB, so the collection evacuates it once v2's `grow` has moved
// allocation on: the array of static variables, which the upgrade allocates there, must be
// marked or it is freed with the partition.

actor {
  let keep : [var [Nat]] = Prim.Array_init<[Nat]>(1_500_000, []);

  public func setup() : async () {
    var i = 0;
    while i < keep.size() {
      keep[i] := [i, 2 * i, 3 * i];
      i += 1
    };
    let partition = 64 * 1024 * 1024;
    let target = (Prim.rts_heap_size() / partition + 1) * partition + 40 * 1024 * 1024;
    while Prim.rts_heap_size() < target {
      ignore Prim.Array_init<Nat>(1024, 0)
    }
  }
}
