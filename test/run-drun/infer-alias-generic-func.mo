// Calls infer `T` through an alias that contains a function with type parameters of its own, such as an async function's scope.
actor {
  type Generic<T> = (T, <X>(T, X) -> T);
  func generic<T>(p : Generic<T>) : T { p.1<Text>(p.0, "") };

  type Two<A, B> = (A, B, <X>(A, B, X) -> (B, A));
  func two<A, B>(p : Two<A, B>) : (B, A) { p.2<Bool>(p.0, p.1, true) };

  type Nested<T> = (T, <X>(X, <Y>(T, X, Y) -> T) -> { v : T });
  func nested<T>(p : Nested<T>) : T {
    p.1<Text>("a", func<Y>(t : T, _ : Text, _ : Y) : T { t }).v
  };

  type Bound<T> = (T, <X <: { v : T }>X -> T);
  func bound<T>(p : Bound<T>) : T { p.1<{ v : T }>({ v = p.0 }) };

  type Async<T> = (T, T -> async Nat);
  func call<T>(p : Async<T>) : async Nat { await p.1(p.0) };

  type Handler<T> = T -> async Nat;
  func handle<T>(x : T, f : Handler<T>) : async Nat { await f(x) };

  // The inferred `T` is itself a generic function type, with its type parameters inside a record.
  func inferred<T>(x : T, f : <X>(T, X) -> Nat) : Nat { f<Bool>(x, true) };

  public func go() : async () {
    assert generic(5, func<X>(n : Nat, _ : X) : Nat { n + 1 }) == 6;
    assert two(5, "b", func<X>(n : Nat, t : Text, _ : X) : (Text, Nat) { (t, n) }) == ("b", 5);
    assert nested(1, func<X>(x : X, g : <Y>(Nat, X, Y) -> Nat) : { v : Nat } { { v = g<Bool>(7, x, true) } }) == 7;
    assert bound(3, func<X <: { v : Nat }>(x : X) : Nat { x.v }) == 3;
    assert (await call(5, func(n : Nat) : async Nat { n + 1 })) == 6;
    assert (await handle(5, func(n) { n + 1 })) == 6;
    let sum = func<A <: Nat, B <: Nat>(r : { a : A; b : B }) : Nat { r.a + r.b };
    assert inferred(sum, func<X>(f : <A <: Nat, B <: Nat>{ a : A; b : B } -> Nat, _ : X) : Nat { f<Nat, Nat>({ a = 1; b = 2 }) }) == 3
  }
};

//CALL ingress go "DIDL\x00\x00"
