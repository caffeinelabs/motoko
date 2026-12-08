import NativeTable "mo:native-table/NativeTable";

// Builds two tables: `kept` goes into a stable field; `lost` gets a row and goes into none, and
// only its id is kept
module {
  public func migration(_ : {}) : { kept : NativeTable.NativeTable<Nat, Text>; lostId : Nat64 } {
    let lost = NativeTable.empty<Nat, Text>().build();
    lost.add(1, "lost");
    { kept = NativeTable.empty<Nat, Text>().build(); lostId = lost.id }
  }
}
