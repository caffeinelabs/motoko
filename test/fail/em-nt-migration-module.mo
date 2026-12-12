//MOC-FLAG --enhanced-orthogonal-persistence --enhanced-migration enhanced-migration/nt-uses
//MOC-FLAG --package native-table ../../lib/native-table
//MOC-FLAG -A=M0194
import NativeTable "mo:native-table/NativeTable";
import M1 "enhanced-migration/nt-uses/1";

// The migration modules in `nt-uses` use migration functions besides the upgrade's call, and build
// tables outside the body of a migration function
actor {
  let users : NativeTable.NativeTable<Nat, M1.User>;
  let few : NativeTable.NativeTable<Nat, M1.User>;
  let more : NativeTable.NativeTable<Nat, M1.User>
}
