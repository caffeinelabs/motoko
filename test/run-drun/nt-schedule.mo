//MOC-NO-FORCE-GC
import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// The collector decides when to run on the heap without table memory. The program keeps a blob of
// 80 MiB alive, so that heap is above the 64 MiB below which no run starts, and lets the run its
// allocation starts finish. Then it only adds rows to a table, whose store takes partitions of
// 64 MiB while the rows leave little garbage: no run starts. Then it drops arrays of 300 MB, more
// than 65% of the heap without the table but less than 65% of the heap with it: a run starts. Then
// the table grows past half of memory, and arrays of less than 65% but more than 35% of the heap
// without it are dropped: no run starts, since memory is more than half full only with it. Each
// message reports whether the collector ran at the end of the message before it, which costs far
// more instructions than deciding not to run.
actor {
  type Row = { data : Blob; n : Nat };

  let rows = NativeTable.empty<Nat, Row>().build();

  // 20 bytes doubled `times` times
  func text(times : Nat) : Text {
    var t = "0123456789abcdefghij";
    var i = 0;
    while i < times {
      t #= t;
      i += 1
    };
    t
  };

  // 80 MiB
  let kept = Prim.encodeUtf8(text(22));

  // 2,560 bytes, every row's data
  let data = Prim.encodeUtf8(text(7));

  let batch = 30_000;
  var added = 0;

  // the store partitions the table takes while rows are added, each of which adds 64 MiB to the
  // heap size at once
  var partitions = 0;

  func ran() : Bool = Prim.rts_collector_instructions() > 100_000;

  public func settle() : async () {
    Prim.debugPrint(debug_show { ran = ran(); kept = kept.size() })
  };

  public func add() : async () {
    let before = ran();
    let stop = added + batch;
    while added < stop {
      let heap = Prim.rts_heap_size();
      rows.add(added, { data; n = added });
      if Prim.rts_heap_size() >= heap + 64 * 1024 * 1024 { partitions += 1 };
      added += 1
    };
    Prim.debugPrint(debug_show { ran = before; added; partitions })
  };

  public func drop() : async () {
    let before = ran();
    let dropped = Prim.Array_init<Nat>(37_500_000, 0).size();
    Prim.debugPrint(debug_show { ran = before; dropped })
  };

  public func check() : async () {
    Prim.debugPrint(debug_show { ran = ran(); size = rows.size() })
  };

  // 81,920 bytes, the data of every row `fill` adds
  let large = Prim.encodeUtf8(text(12));

  let gib = 1024 * 1024 * 1024;

  // Adds rows until the heap with the table passes 2 GiB, half the memory the collector assumes it
  // has, while the heap without the table stays near 100 MiB.
  public func fill() : async () {
    let before = ran();
    var n = 0;
    while n < 3_000 and Prim.rts_heap_size() < 2 * gib {
      let heap = Prim.rts_heap_size();
      rows.add(added, { data = large; n = added });
      if Prim.rts_heap_size() >= heap + 64 * 1024 * 1024 { partitions += 1 };
      added += 1;
      n += 1
    };
    Prim.debugPrint(debug_show { ran = before; past = Prim.rts_heap_size() >= 2 * gib })
  };

  // Drops arrays of about three quarters of the heap without the table (which may still count the
  // partition `build` took), so that this heap grows by 43% to 57%: past 35%, the share once memory
  // is more than half full, but below 65%. Only the table makes memory more than half full, so no
  // run starts.
  public func churn() : async () {
    let before = ran();
    let without : Int = Prim.rts_heap_size() - partitions * 64 * 1024 * 1024;
    ignore Prim.Array_init<Nat>(Prim.abs(without * 3 / 32), 0);
    Prim.debugPrint(debug_show { ran = before })
  }
}

// native tables need compiled code
//SKIP run
//SKIP run-ir
//SKIP run-low
//MOC-FLAG --package native-table ../../lib/native-table
//CALL ingress settle "DIDL\x00\x00"
//CALL ingress settle "DIDL\x00\x00"
//CALL ingress add "DIDL\x00\x00"
//CALL ingress add "DIDL\x00\x00"
//CALL ingress add "DIDL\x00\x00"
//CALL ingress add "DIDL\x00\x00"
//CALL ingress add "DIDL\x00\x00"
//CALL ingress add "DIDL\x00\x00"
//CALL ingress drop "DIDL\x00\x00"
//CALL ingress check "DIDL\x00\x00"
//CALL ingress fill "DIDL\x00\x00"
//CALL ingress fill "DIDL\x00\x00"
//CALL ingress fill "DIDL\x00\x00"
//CALL ingress fill "DIDL\x00\x00"
//CALL ingress fill "DIDL\x00\x00"
//CALL ingress fill "DIDL\x00\x00"
//CALL ingress fill "DIDL\x00\x00"
//CALL ingress fill "DIDL\x00\x00"
//CALL ingress churn "DIDL\x00\x00"
//CALL ingress check "DIDL\x00\x00"
