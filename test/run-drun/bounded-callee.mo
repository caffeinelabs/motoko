import Prim "mo:⛔";

// A callee whose type is a type parameter bounded by a shared function type
// is a message send, like a callee of the bound type itself: the call has the
// `await` effect, and a parenthetical (`cycles`, `timeout`) applies to it.
actor A {
  public func received() : async Nat {
    Prim.cyclesAccept<system>(Prim.cyclesAvailable())
  };

  var pinged = 0;
  public func ping(n : Nat) : () { pinged += n };

  func boundedOneway<G <: shared Nat -> ()>(g : G) : async () {
    g(42)
  };

  func direct(f : shared () -> async Nat) : async Nat {
    await (with cycles = 1_000) f()
  };

  func boundedPlain<F <: shared () -> async Nat>(f : F) : async Nat {
    await f()
  };

  func bounded<F <: shared () -> async Nat>(f : F) : async Nat {
    await (with cycles = 1_000) f()
  };

  public func go() : async () {
    Prim.debugPrint(debug_show { direct = await direct(A.received) });
    Prim.debugPrint(debug_show { boundedPlain = await boundedPlain(A.received) });
    await boundedOneway(A.ping);
    await async ();
    Prim.debugPrint(debug_show { pinged });
    Prim.debugPrint(debug_show { bounded = await bounded(A.received) });
  };
};

//CALL ingress go "DIDL\x00\x00"
