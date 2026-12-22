actor {
  func f() : async* Nat {
    await* g(); // reject
  };

  func g() : async Nat {
   await f(); // reject
  };

  func anon1() : async () {
    await async* {}; // reject
    await? async* {}; // reject
  };

  func anon2() : async () {
    await* async {}; // reject
  };

  func anon3() : async () {
    ignore ((async {}) : async* ()); // reject
  };

  func anon4() : async () {
    ignore ((async* {}) : async ()); // reject
  };

  type Id<T> = T;
  func anon5(x : Id<async* ()>) : async () {
    ignore x // reject, the alias must not hide `async*`
  }

}
