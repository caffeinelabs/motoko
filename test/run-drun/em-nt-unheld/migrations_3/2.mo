import NativeTable "mo:native-table/NativeTable";

// Drops `kept`, the last field that holds a table, and keeps only its id
module {
  public func migration(old : { kept : NativeTable.NativeTable<Nat, Text> }) : { keptId : Nat64 } {
    { keptId = old.kept.id }
  }
}
