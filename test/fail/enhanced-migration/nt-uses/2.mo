import NativeTable "mo:native-table/NativeTable";
import M1 "1";

// Uses of migration functions besides the chain's own call, from another migration module and
// from inside the module itself, and tables built outside the body of the migration function
module {
  type Users = NativeTable.NativeTable<Nat, M1.User>;

  public func migration(old : { users : Users }) : { users : Users; more : Users } {
    ignore M1.migration({});
    func nested() : Users = NativeTable.empty<Nat, M1.User>().build();
    { users = old.users; more = NativeTable.empty<Nat, M1.User>().build() }
  };

  public func again(users : Users) : { users : Users; more : Users } = migration({ users });

  public let step = migration;

  public func helper() : Users = NativeTable.empty<Nat, M1.User>().build()
}
