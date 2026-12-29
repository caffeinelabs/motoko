// Generic methods that return the enclosing recursive type at another instance

class Id<A>(x : A) {
  public func get() : A { x };
  public func map<B>(f : A -> B) : Id<B> { Id(f(x)) };
};
assert Id(41).map(func(n : Nat) : Nat { n + 1 }).map<Text>(func(n) { debug_show(n) }).get() == "42";

class Iter<T>(n : () -> ?T) = this {
  public let next = n;
  public func map<R>(f : T -> R) : Iter<R> {
    Iter<R>(func() { do ? { f(this.next()!) } })
  };
};
do {
  var n = 0;
  let iter = Iter<Nat>(func() { n += 1; ?n }).map<Text>(func(n) { debug_show(n) });
  assert iter.next() == ?"1";
  assert iter.next() == ?"2";
};

// Several methods, bounds, nested generics, and instances that grow with each unfolding
type Result<A, E> = {#ok : A; #err : E};
type Chain<A, E> = {
  value : Result<A, E>;
  andThen : <B>(A -> Result<B, E>) -> Chain<B, E>;
  mapErr : <F>(E -> F) -> Chain<A, F>;
  zip : <B, F>(Chain<B, F>) -> <G>(E -> G, F -> G) -> Chain<A, G>;
};
func chain<A, E>(value : Result<A, E>) : Chain<A, E> {
  {
    value;
    andThen = func<B>(f : A -> Result<B, E>) : Chain<B, E> {
      switch value { case (#ok(a)) { chain(f(a)) }; case (#err(e)) { chain(#err(e)) } }
    };
    mapErr = func<F>(f : E -> F) : Chain<A, F> {
      switch value { case (#ok(a)) { chain(#ok(a)) }; case (#err(e)) { chain(#err(f(e))) } }
    };
    zip = func<B, F>(other : Chain<B, F>) : <G>(E -> G, F -> G) -> Chain<A, G> {
      func<G>(f : E -> G, g : F -> G) : Chain<A, G> {
        switch (value, other.value) {
          case (#err(e), _) { chain(#err(f(e))) };
          case (_, #err(e)) { chain(#err(g(e))) };
          case (#ok(a), _) { chain(#ok(a)) }
        }
      }
    };
  }
};
assert (
  chain<Nat, Text>(#ok(1))
    .andThen<Text>(func(n) { if (n > 0) { #err("positive") } else { #ok("zero") } })
    .mapErr<Nat>(func(t) { t.size() }).value
) == #err(8);

do {
  type Grow<T> = {a : T; b : <U <: {n : Nat}>(T -> U) -> Grow<[U]>};
  // Bounds that mention the parameters themselves
  type Self<T> = {a : T; b : <U <: {x : U}, V <: [U]>(T, U) -> Self<V>};
  type Self1<T> = {a : T; b : <U <: {x : U}, V <: [U]>(T, U) -> Self1<V>};
  // Each bound mentions the previous parameter, without end
  type Nest<T> = {a : T; b : <U <: ?T>U -> Nest<U>};
  type Desc<T> = {#int : Int -> T; #pair : <B, C>(Desc<B>, Desc<C>, (B, C) -> T) -> T};
  type Desc1<T> = {#int : Int -> T; #pair : <B, C>(Desc1<B>, Desc<C>, (B, C) -> T) -> T};
  func grow(x : Grow<Nat>) : Grow<Int> { x };
  func self(x : Self<Nat>) : Self1<Nat> { x };
  func nest(x : Nest<Nat>) : [Nest<Nat>] { [x, x] };
  func desc(x : Desc<Nat>) : Desc1<Nat> { x };
  module M { public func first<T>(self : Nest<T>) : T { self.a } };
  func first(x : Nest<Nat>) : Nat { M.first<Nat>(x) };
  ignore (grow, self, nest, desc, first);
};

// Structurally equal and smaller types, for any argument
do {
  type I<T> = {next : () -> ?T; map : <R>(T -> R) -> I<R>; size : Nat};
  type J<T> = {next : () -> ?T; map : <R>(T -> R) -> K<R>; size : Nat};
  type K<T> = {next : () -> ?T; map : <R>(T -> R) -> J<R>; size : Nat};
  type S<T> = {next : () -> ?T; map : <R>(T -> R) -> S<R>};
  func equal<T>(x : [var I<T>]) : [var J<T>] { x };
  func sub<T>(x : K<T>) : S<T> { x };
  func covariant(x : I<Nat>) : S<Int> { x };
  ignore (equal, sub, covariant);

  func infer<T>(x : S<T>, f : T -> S<Nat>) : S<Nat> { switch (x.next()) { case null { infer(x, f) }; case (?t) { f(t) } } };
  func keep<T>(x : T, _ : T) : T { x };
  func use(x : I<Text>, y : K<Nat>) : S<Nat> { infer(x, func _ { keep(y, y) }) };
  ignore(use)
};
