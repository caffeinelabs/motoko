import { debugPrint; errorMessage; call_raw; principalOfActor; arrayToBlob; natToNat8; performanceCounter; Array_init; Array_tabulate } "mo:⛔";

// A wire variant with many alternatives, and a vector whose elements all select the last one.
// Finding the selected alternative must not cost time proportional to its index,
// whether the vector is skipped (surplus argument) or decoded (expected variant type).

actor this {

  // number of null-typed alternatives before `#omega`, and number of vector elements
  transient let alternatives = 300;
  transient let elements = 10_000;

  func leb(n : Nat, out : [var Nat8], at : Nat) : Nat {
    var v = n;
    var i = at;
    loop {
      let low = v % 128;
      v /= 128;
      if v == 0 { out[i] := natToNat8(low); return i + 1 };
      out[i] := natToNat8(low + 128);
      i += 1
    }
  };

  // DIDL, two types: t0 = variant { 0 .. alternatives-1 : null; omega : null }, t1 = vec t0;
  // one argument of type t1 holding `elements` copies of the last alternative
  func payload() : Blob {
    let buf = Array_init<Nat8>(4 + 16 + 3 * alternatives + 8 + 4 * elements, 0);
    var i = 0;
    for b in [0x44, 0x49, 0x44, 0x4c].values() { buf[i] := natToNat8(b); i += 1 };
    i := leb(2, buf, i);
    i := leb(0x6b, buf, i);
    i := leb(alternatives + 1, buf, i);
    var tag = 0;
    while tag < alternatives { i := leb(tag, buf, i); buf[i] := 0x7f; i += 1; tag += 1 };
    i := leb(835_953_505, buf, i); // hash of `omega`
    buf[i] := 0x7f; i += 1;
    buf[i] := 0x6d; i += 1;
    buf[i] := 0x00; i += 1;
    i := leb(1, buf, i);
    i := leb(1, buf, i);
    i := leb(elements, buf, i);
    var e = 0;
    while e < elements { i := leb(alternatives, buf, i); e += 1 };
    arrayToBlob(Array_tabulate<Nat8>(i, func j = buf[j]))
  };

  func report(what : Text) {
    let cost = performanceCounter(0);
    // linear decoding needs about 8M (skipped) and 13M (decoded) instructions here; walking the
    // alternatives per element needs about 200M and 300M
    debugPrint(what # (if cost < 50_000_000 { ": decoded at low cost" } else { ": decoded at HIGH cost" }))
  };

  public func skipped() : async () { report("skipped") };

  public func decoded(_ : [{ #alpha; #omega }]) : async () { report("decoded") };

  public func go() : async () {
    let p = payload();
    for m in ["skipped", "decoded"].values() {
      try { ignore await call_raw(principalOfActor(this), m, p) } catch e { debugPrint(m # ": " # errorMessage(e)) }
    }
  }
}

//SKIP run
//SKIP run-ir
//SKIP run-low
//CALL ingress go "DIDL\x00\x00"
