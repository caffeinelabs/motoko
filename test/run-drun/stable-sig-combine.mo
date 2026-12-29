// Types computed by `or` and `and` have no name that the stable signature could use
actor {
  type A<T> = {id : Nat; val : T; a : Nat};
  type B<T> = {id : Nat; val : T; b : Nat};
  type Union<T> = A<T> or B<T>;
  type Both<T> = A<T> and {extra : T};
  let union : ?(Union<Nat>) = null;
  let both : [Both<Nat>] = [];

  public query func size() : async Nat {
    both.size() + (if (union == null) { 0 } else { 1 })
  }
}

//CALL query size "DIDL\x00\x00"
