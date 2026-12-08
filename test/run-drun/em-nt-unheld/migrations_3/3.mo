import NativeTable "mo:native-table/NativeTable";

// Builds a new table with one row, after the graph copy
module {
  public func migration(_ : {}) : { after : NativeTable.NativeTable<Nat, Text> } {
    let after = NativeTable.empty<Nat, Text>().build();
    after.add(1, "after");
    { after }
  }
}
