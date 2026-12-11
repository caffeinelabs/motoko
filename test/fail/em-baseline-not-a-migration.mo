//MOC-FLAG --enhanced-orthogonal-persistence --enhanced-migration enhanced-migration/enh-mig-not-a-migration
//MOC-FLAG -A=M0194
//MOC-FLAG --stable-baseline enhanced-migration/baselines/not-a-migration.most

// A deployed migration whose file no longer defines a migration function
// reports M0202 and no longer matches the recorded history (M0268).
actor {
  let a : Nat
}
