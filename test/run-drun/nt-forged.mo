import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// A handle that pairs a table's id with the codec of other key and row types traps on every
// write and read, and writes nothing; so does a handle whose id is not a table's, also one whose
// id names a table's root block but not that table
actor {
  type User = { name : Text; city : Text; amount : Nat };

  let users = NativeTable.empty<Nat, User>().build();

  // Tables with a row of a scalar type
  let nat32s = NativeTable.empty<Nat, Nat32>().build();
  let nat64s = NativeTable.empty<Nat, Nat64>().build();
  let texts = NativeTable.empty<Nat, Text>().build();

  // A handle on table t with key type K and row type R, holding the codec the compiler makes for them
  func retype<K, R, K0, R0>(t : NativeTable.NativeTable<K0, R0>, codec : (implicit : Prim.NtCodec<(K, R)>)) : NativeTable.NativeTable<K, R> {
    { id = t.id; codec; indexes = t.indexes }
  };

  // A row of a scalar type, a key of another type, a field of another type, a field fewer, and
  // fields of other names
  public func textRow() : async () { retype<Nat, Text, Nat, User>(users).add(1, "Ana") };
  public func textKey() : async () {
    retype<Text, User, Nat, User>(users).add("1", { name = "Ana"; city = "Basel"; amount = 40 })
  };
  public func intField() : async () {
    retype<Nat, { name : Text; city : Text; amount : Int }, Nat, User>(users).add(1, { name = "Ana"; city = "Basel"; amount = -1 })
  };
  public func missingField() : async () {
    retype<Nat, { name : Text; amount : Nat }, Nat, User>(users).add(1, { name = "Ana"; amount = 40 })
  };
  public query func otherLabels() : async () {
    Prim.debugPrint(debug_show retype<Nat, { title : Text; city : Text; amount : Nat }, Nat, User>(users).get(1))
  };

  // A row of another scalar type of the same size
  public func otherScalar(i : Nat) : async () {
    switch i {
      case 0 { retype<Nat, Char, Nat, Nat32>(nat32s).add(1, 'a') }
      case 1 { retype<Nat, Int64, Nat, Nat64>(nat64s).add(1, -1 : Int64) }
      case _ { retype<Nat, Blob, Nat, Text>(texts).add(1, "a" : Blob) }
    }
  };

  public func put() : async () {
    users.add(1, { name = "Ana"; city = "Basel"; amount = 40 })
  };

  public query func check() : async () {
    Prim.debugPrint(debug_show (users.get(1), users.size(), nat32s.size(), nat64s.size(), texts.size()))
  };

  // Long Blobs in rows, whose bytes repeat the word a table's root block holds at byte 3,968: the
  // codec hash of `users`. The Blobs start the repetition at each of 16 bytes, so one of them puts
  // the word at that byte of every block its stored bytes fill, wherever its bytes start.
  let longs = NativeTable.empty<Nat, Blob>().build();

  public func putForgery() : async () {
    let layout = Prim.blobToArray(Prim.ntCodecLayout(users.codec));
    let words = Prim.Array_tabulate<Nat8>(16, func i = layout[8 + i % 8]);
    var k = 0;
    while k < 16 {
      longs.add(k, Prim.arrayToBlob(Prim.Array_tabulate<Nat8>(65_536, func i = words[(i + k) % 16])));
      k += 1
    }
  };

  public func sizeAt(id : Nat64) : async Nat {
    { users with id }.size()
  };

  // Whether t contains p
  func contains(t : Text, p : Text) : Bool {
    let a = Prim.blobToArray(Prim.encodeUtf8(t));
    let b = Prim.blobToArray(Prim.encodeUtf8(p));
    var i = 0;
    while i + b.size() <= a.size() {
      var j = 0;
      while j < b.size() and a[i + j] == b[j] { j += 1 };
      if j == b.size() { return true };
      i += 1
    };
    false
  };

  // A handle at each of the 1,024 blocks after the root block of the table that holds the long
  // Blobs traps as not a table
  public func forgedAtBytes() : async () {
    var notTable = 0;
    var other = 0;
    var i : Nat64 = 1;
    while i <= 1_024 {
      try {
        ignore await sizeAt(longs.id + i * 4_096);
        other += 1
      } catch e {
        if contains(Prim.errorMessage(e), "native table: not a table of this key and row type") { notTable += 1 } else {
          if other == 0 { Prim.debugPrint(debug_show (i, Prim.errorMessage(e))) };
          other += 1
        }
      };
      i += 1
    };
    Prim.debugPrint(debug_show { notTable; other })
  };

  // A call through `id` with the codec of `users`, or of `texts` when `op` is 4
  public func callAt(id : Nat64, op : Nat) : async () {
    let t = { users with id };
    let u = { texts with id };
    switch op {
      case 0 { ignore t.size() }
      case 1 { ignore t.get(1) }
      case 2 { t.add(2, { name = "Bo"; city = "Bern"; amount = 1 }) }
      case 3 { t.remove(1) }
      case _ { ignore u.size() }
    }
  };

  // A table's id holds the count of tables made before it above the address of its root block;
  // the count starts at a value taken from the time. Ids of a table's root block with another count,
  // which name a table that had the block before or will have it, trap on every call as not a
  // table, and write nothing
  public func staleIds() : async () {
    let calls = [
      (users.id ^ (1 << 36), [0, 1, 2, 3]),
      (users.id | (0xFF_FFFF << 36), [0, 1, 2, 3]),
      (texts.id & 0xF_FFFF_FFFF, [4]),
      (texts.id ^ (1 << 40), [4])
    ];
    var notTable = 0;
    var other = 0;
    for (id, ops) in calls.values() {
      for op in ops.values() {
        try {
          await callAt(id, op);
          other += 1
        } catch e {
          if contains(Prim.errorMessage(e), "native table: not a table of this key and row type") { notTable += 1 } else {
            other += 1
          }
        }
      }
    };
    let start = users.id >> 36;
    Prim.debugPrint(debug_show { counts = ((texts.id >> 36) - start, (longs.id >> 36) - start); notTable; other })
  }
}

// native tables need compiled code
//SKIP run
//SKIP run-ir
//SKIP run-low
//MOC-FLAG --package native-table ../../lib/native-table
//CALL ingress textRow "DIDL\x00\x00"
//CALL ingress textKey "DIDL\x00\x00"
//CALL ingress intField "DIDL\x00\x00"
//CALL ingress missingField "DIDL\x00\x00"
//CALL ingress otherScalar "DIDL\x00\x01\x7d\x00"
//CALL ingress otherScalar "DIDL\x00\x01\x7d\x01"
//CALL ingress otherScalar "DIDL\x00\x01\x7d\x02"
//CALL ingress check "DIDL\x00\x00"
//CALL ingress put "DIDL\x00\x00"
//CALL ingress otherLabels "DIDL\x00\x00"
//CALL ingress putForgery "DIDL\x00\x00"
//CALL ingress forgedAtBytes "DIDL\x00\x00"
//CALL ingress staleIds "DIDL\x00\x00"
//CALL ingress check "DIDL\x00\x00"
