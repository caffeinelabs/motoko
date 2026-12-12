//MOC-FLAG --enhanced-orthogonal-persistence --enhanced-migration $(pwd)/enhanced-migration/nt-tables
//MOC-FLAG --package native-table ../../lib/native-table
//MOC-FLAG -A=M0194
import NativeTable "mo:native-table/NativeTable";
import M1 "enhanced-migration/nt-tables/1";
import { migration } "enhanced-migration/nt-tables/1";

// Only the upgrade calls a migration module's `migration` function, which builds the tables. A
// program imports the module by its path for its types and other fields, but cannot call the
// function, use it or the module as a value, or bind it in an import. The migration directory is
// given by its absolute path and imported by a relative one: both name the same modules
actor {
  let users : NativeTable.NativeTable<Nat, M1.User>;
  let few : NativeTable.NativeTable<Nat, M1.User>;
  transient let fee = M1.fee;

  public func again() : async () { ignore M1.migration({}) };
  transient let step = M1.migration;
  transient let whole = M1
}
