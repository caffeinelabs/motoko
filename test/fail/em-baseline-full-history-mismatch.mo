//MOC-FLAG --enhanced-orthogonal-persistence --enhanced-migration enhanced-migration/enh-mig-full
//MOC-FLAG -A=M0194
//MOC-FLAG --stable-baseline enhanced-migration/baselines/full-history-mismatch.most

// The baseline types each migration as its transition between full stable
// states. Run from its recorded domain, m1 no longer produces the recorded
// `c`, and m2 consumes `a : Nat`, which the recorded `a : Int` can't provide.
// Both report M0268.
actor {
  let b : Nat;
  let c : Text
}
