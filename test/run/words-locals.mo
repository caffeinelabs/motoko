import Prim "mo:⛔";

// Small words as function parameters, results and locals. `Nat32` and `Int32`
// live in i32 locals: parameters are unpacked once at function entry, results
// are tagged at the return. This exercises the paths in and out of those
// locals: unused and forwarded parameters, mixed parameter lists, tuples,
// generic and higher-order functions, recursion (including the tail-call
// rewrite, which assigns to the parameters), loops, closures capturing
// parameters and `var`s, objects and classes.

func show32(w : Nat32) : Text = debug_show(w);

// unused, forwarded and shadowed parameters
func unused(_a : Nat32, b : Int32, _c : Nat32) : Int32 = b;
func pass(a : Nat32) : Nat32 = a;
func forward(a : Nat32) : Nat32 = pass(a);
func shadow(a : Nat32) : Nat32 {
  let b = a <>> 8;
  do {
    let a = b ^ 0xff;
    a
  }
};

// mixed parameter lists: each 32-bit parameter is unpacked from its own slot
func mixed(t : Text, a : Nat32, n : Nat, b : Int32, h : Nat16, c : Nat32, w : Nat64, d : Int32) : Text {
  t # " " # debug_show(a +% c, n, b -% d, h, w, Prim.nat32ToNat64(a) +% w, Prim.int32ToInt(b) + n)
};

// tuples in and out
func swapRot(p : (Nat32, Int32)) : (Int32, Nat32) = (p.1 >> 3, p.0 <>> 3);
func pair(a : Nat32, b : Int32) : (Nat32, Int32) = (a ^ 0x8000_0001, -b);

// generic and higher-order
func id<T>(x : T) : T = x;
func twice<T>(f : T -> T, x : T) : T = f(f(x));
func apply32(f : (Nat32, Nat32) -> Nat32, a : Nat32, b : Nat32) : Nat32 = f(a, b);

// recursion: the tail call is rewritten into a loop over the parameters
func fold(n : Nat32, acc : Nat32, salt : Int32) : Nat32 {
  if n == 0 { return acc };
  fold(n - 1, (acc <<> 5) ^ n ^ Prim.int32ToNat32(salt), salt >> 1)
};
func depth(n : Int32) : Int32 {
  if n <= 0 { 0 } else { 1 + depth(n / 2) }
};

// loops over var locals
func checksum(bytes : [Nat8]) : Nat32 {
  var h : Nat32 = 0x811c_9dc5;
  for (b in bytes.values()) {
    h := (h ^ Prim.nat16ToNat32(Prim.nat8ToNat16(b))) *% 0x0100_0193
  };
  h
};
func firstAbove(xs : [Int32], limit : Int32) : ?Int32 {
  var i = 0;
  while i < xs.size() {
    let x = xs[i];
    if x > limit { return ?x };
    i += 1
  };
  null
};
// a 32-bit word leaving a labelled block by `break`
func firstSetBit(w : Nat32) : Nat32 {
  label found : Nat32 {
    var i : Nat32 = 0;
    while i < 32 {
      if Prim.btstNat32(w, i) { break found(i) };
      i += 1
    };
    32
  }
};
func countDown(start : Nat32) : Nat32 {
  var n = start;
  var steps : Nat32 = 0;
  while n > 1 {
    n := if (n & 1) == 0 { n >> 1 } else { 3 *% n +% 1 };
    steps += 1
  };
  steps
};

// closures capture parameters, locals and vars
func counter(start : Nat32, step : Int32) : (() -> Nat32, () -> Int32) {
  var cur = start;
  var total : Int32 = 0;
  let bump = func() : Nat32 {
    cur := cur +% Prim.int32ToNat32(step);
    total += step;
    cur
  };
  let sum = func() : Int32 = total + Prim.nat32ToInt32(start >> 1);
  (bump, sum)
};
func adder(a : Nat32) : Nat32 -> Nat32 {
  let k = a <>> 1;
  func(b : Nat32) : Nat32 = (b +% a) ^ k
};

// objects and classes
class Mixer(seed : Nat32, shift : Int32) {
  var state : Nat32 = seed;
  public let initial = seed;
  public func next() : Nat32 {
    state := (state <>> 7) ^ (state << 3) ^ Prim.int32ToNat32(shift);
    state
  };
  public func signedState() : Int32 = Prim.nat32ToInt32(state) >> shift
};

do {
  let a : Nat32 = 0xdead_beef;
  let b : Int32 = -1_234_567_890;

  assert unused(a, b, a) == b;
  assert forward(a) == a;
  Prim.debugPrint(show32(shadow(a)));

  Prim.debugPrint(mixed("mixed", a, 12_345_678_901_234_567_890, b, 0xffff, 0x2152_4111, 0xffff_ffff_ffff_0000, -2_147_483_648));

  Prim.debugPrint(debug_show(swapRot((a, b))));
  Prim.debugPrint(debug_show(swapRot(pair(a, b))));
  let (p, q) = pair(a, b);
  assert p == 0x5ead_beee;
  assert q == 1_234_567_890;

  assert id<Nat32>(a) == a;
  assert id(b) == b;
  Prim.debugPrint(show32(twice<Nat32>(func(x : Nat32) : Nat32 = x <>> 4, a)));
  Prim.debugPrint(debug_show(twice(func(x : Int32) : Int32 = x / -3, b)));
  Prim.debugPrint(show32(apply32(func(x : Nat32, y : Nat32) : Nat32 = (x ^ y) <<> 11, a, 0x1234_5678)));

  Prim.debugPrint(show32(fold(100_000, 0, b)));
  assert depth(2_147_483_647) == 31;

  Prim.debugPrint(show32(checksum([0x61, 0x62, 0x63])));
  assert checksum([]) == 0x811c_9dc5;
  assert firstAbove([-5, 3, 2_000_000_000, 7], 1_000_000) == ?2_000_000_000;
  assert firstAbove([-5, 3], 1_000_000) == null;
  assert countDown(27) == 111;
  assert firstSetBit(0x0010_0000) == 20;
  assert firstSetBit(0) == 32;

  let (bump, sum) = counter(0xffff_fffe, -3);
  Prim.debugPrint(show32(bump()));
  Prim.debugPrint(show32(bump()));
  Prim.debugPrint(debug_show(sum()));

  let add = adder(a);
  Prim.debugPrint(show32(add(1)));
  Prim.debugPrint(show32(add(add(0x8000_0000))));

  let m = Mixer(a, 5);
  assert m.initial == a;
  Prim.debugPrint(show32(m.next()));
  Prim.debugPrint(show32(m.next()));
  Prim.debugPrint(debug_show(m.signedState()));

  // a parameter compared and matched without being used otherwise
  func classify(x : Int32, y : Nat32) : Text {
    switch (x < 0, y) {
      case (true, 0) { "negative, zero" };
      case (true, _) { "negative" };
      case (false, 0xffff_ffff) { "max" };
      case _ { "other" }
    }
  };
  Prim.debugPrint(classify(b, 0) # ", " # classify(b, 1) # ", " # classify(0, 0xffff_ffff) # ", " # classify(1, 1));

  // option and let-else over 32-bit words
  func half(x : ?Nat32) : Nat32 {
    let ?v = x else { return 0xffff_ffff };
    v >> 1
  };
  assert half(?a) == 0x6f56_df77;
  assert half(null) == 0xffff_ffff;

  // the other small widths take the same paths
  func narrow(x : Nat64, y : Int64, z : Nat16, u : Int8) : (Nat32, Int32, Nat8, Int16) {
    (Prim.nat64ToNat32(x >> 32), Prim.int64ToInt32(y / 4_294_967_296), Prim.nat16ToNat8(z >> 8), Prim.int8ToInt16(u) * 300)
  };
  Prim.debugPrint(debug_show(narrow(0xffff_ffff_0000_0000, -9_223_372_036_854_775_808, 0xab00, -100)))
}
