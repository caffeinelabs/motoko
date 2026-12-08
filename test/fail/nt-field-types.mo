//MOC-FLAG --package native-table ../../lib/native-table
//MOC-FLAG -A=M0194
import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";
import NtParams "mixins/NtParams";

// An actor field, stable or transient, holds a native table only as the field's own type: a table,
// a view of one or a record that adds fields to them. A field whose written type holds a table
// inside another value does not compile. Function types, and objects with a function that is not
// shared, are not looked into
actor {
  type User = { name : Text; city : Text };
  type Users = NativeTable.NativeTable<Nat, User>;
  type Shelf = [Users];

  // Accepted: a table, a view, a table with more fields, a transient alias, a method's local array,
  // an object with a local function, a function
  let users : Users = NativeTable.empty<Nat, User>().build();
  var current : Users = users;
  let names : NativeTable.NativeTable<Nat, { name : Text }> = users.view();
  let tagged : Users and { tag : Text } = { users with tag = "users" };
  transient let alias = users;
  transient let service = object {
    public let table = users;
    public func size() : Nat = table.size()
  };
  transient let pick : () -> Users = func() = users;
  public func local() : async Nat { let tables = [users, current]; tables.size() };
  public func ping() : async () {};

  // Rejected, stable
  var shelf : [Users] = [];
  var spare : ?Users = null;
  let pair : (Users, Nat) = (users, 0);
  let record : { users : Users } = { users };
  let choice : { #some : Users; #none } = #none;
  var shelved : Shelf = [];
  let callable : { users : Users; ping : shared () -> async () } = { users; ping };

  // Rejected, transient
  transient var cached : [var Users] = [var];
  transient let weakly : weak Users = Prim.allocWeakRef(users);
  transient let nested : { inner : { table : ?Users } } = { inner = { table = null } };

  // A mixin's parameters: one of a table's type is accepted, one that holds tables in an array is
  // rejected
  include NtParams(users, [var users])
}
