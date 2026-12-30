import Prim "mo:⛔";

actor {
  let pieces = 200_000;

  func digit(i : Nat) : Text {
    ["0", "1", "2", "3", "4", "5", "6", "ä", "8", "9"][i % 10]
  };

  func leftDeep(last : Text) : Text {
    var t = "";
    var i = 0;
    while i < pieces {
      t #= digit(i);
      i += 1
    };
    t # last
  };

  func rightDeep(last : Text) : Text {
    var t = last;
    var i = pieces;
    while i > 0 {
      i -= 1;
      t := digit(i) # t
    };
    t
  };

  // Grows at both ends, so the path to the innermost leaf turns at every node.
  func zigzag(last : Text) : Text {
    var t = "";
    var i = pieces / 2;
    var j = i;
    while i > 0 {
      i -= 1;
      t := digit(i) # t # digit(j);
      j += 1
    };
    t # last
  };

  func balanced(from : Nat, to : Nat) : Text {
    if from + 1 == to { return digit(from) };
    let mid = (from + to) / 2;
    balanced(from, mid) # balanced(mid, to)
  };

  func shapes(last : Text) : [Text] {
    let left = leftDeep(last);
    [left, rightDeep(last), zigzag(last), balanced(0, pieces) # last, flat(left)]
  };

  func flat(t : Text) : Text {
    let ?f = Prim.decodeUtf8(Prim.encodeUtf8(t)) else Prim.trap("flat");
    f
  };

  var smaller : [Text] = [];
  var larger : [Text] = [];

  public func build() : async () {
    smaller := shapes("a");
    larger := shapes("b")
  };

  public func size() : async () {
    for t in smaller.values() {
      assert t.size() == pieces + 1
    };
    Prim.debugPrint("size ok")
  };

  func cost(s : Text, t : Text) : Nat64 {
    let start = Prim.performanceCounter(0);
    assert s == t;
    Prim.performanceCounter(0) - start
  };

  // One message per pair of shapes, to stay within the instruction limit.
  public func compare() : async () {
    for s in smaller.values() {
      for i in smaller.keys() {
        await async {
          assert s == smaller[i];
          assert Prim.textCompare(s # "x", smaller[i]) == 1;
          assert Prim.textCompare(s, larger[i]) == -1;
          assert Prim.textCompare(larger[i], s) == 1
        }
      };
      assert s != "";
      assert s > "0";
      assert s < "1"
    };
    // The cost of a comparison doesn't depend much on the shapes.
    await async {
      let (left, right, zig) = (smaller[0], smaller[1], smaller[2]);
      assert cost(left, zig) < 5 * cost(right, right)
    };
    Prim.debugPrint("compare ok")
  }
};
