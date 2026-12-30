//MOC-FLAG --enhanced-orthogonal-persistence --enhanced-migration enhanced-migration/enh-mig-hash-collision

// Between m2 and m3, the state has both `foo` and `nxnnbkddcv`, which have the same hash

actor {
  var foo : Nat;
  var bar : Nat;
  public query func sum() : async Nat { foo + bar }
}
