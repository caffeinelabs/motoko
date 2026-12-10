import P "mo:⛔";

// Object patterns on a value whose type is a type parameter bounded
// (possibly transitively) by an actor type must project actor methods,
// not load record fields from the actor reference.
actor a {
  type Ping = actor { ping : shared () -> async () };

  public func ping() : async () { P.debugPrint("ping") };

  func viaLet<A <: Ping>(x : A) : async () {
    let { ping } = x;
    await ping()
  };

  func viaParam<A <: Ping>({ ping } : A) : async () { await ping() };

  func viaFor<A <: Ping>(xs : [A]) : async () {
    for ({ ping } in xs.values()) { await ping() }
  };

  func viaTransitive<A <: Ping, B <: A>(x : B) : async () {
    let { ping } = x;
    await ping()
  };

  public func go() : async () {
    await viaLet(a);
    await viaParam(a);
    await viaFor([a, a]);
    await viaTransitive<Ping, Ping>(a)
  }
};

a.go();

// no support for top-level await, first-class shared functions anywhere yet
//SKIP comp
