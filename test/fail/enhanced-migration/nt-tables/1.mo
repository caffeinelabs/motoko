import NativeTable "mo:native-table/NativeTable";

// Builds the tables in the migration function, also in a `do` block, and returns them in a record
module {
  public type User = { name : Text; city : Text };
  public let fee = 3;

  public func migration(_ : {}) : {
    users : NativeTable.NativeTable<Nat, User>;
    few : NativeTable.NativeTable<Nat, User>
  } {
    let few = do { NativeTable.empty<Nat, User>().build() };
    let tables = [few];
    { users = NativeTable.empty<Nat, User>().createIndex(["city"]).build(); few = tables[0] }
  }
}
