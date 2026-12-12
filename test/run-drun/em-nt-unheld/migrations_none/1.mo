import NativeTable "mo:native-table/NativeTable";

// Builds a table, gives it a row and puts it in no field: only its id is kept
module {
  public func migration(_ : {}) : { lostId : Nat64 } {
    let lost = NativeTable.empty<Nat, Text>().build();
    lost.add(1, "lost");
    { lostId = lost.id }
  }
}
