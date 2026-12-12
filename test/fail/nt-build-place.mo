//MOC-FLAG --package native-table ../../lib/native-table
//MOC-FLAG -A=M0194
import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";

// A native table can be built only in the initializer of a stable actor field, also in a `do`
// block or a record literal inside one: anywhere else the build does not compile. The argument that
// builds a table comes only from the compiler: neither written by hand, nor taken from scope, nor
// passed as a type argument

// The `(with migration = …)` function runs at every upgrade
(with migration = func(_ : {}) : {} { ignore NativeTable.empty<Nat, Text>().build(); {} })
actor {
  type User = { name : Text; city : Text };
  type Users = NativeTable.NativeTable<Nat, User>;

  // Accepted: a stable field's initializer, a `do` block and a record literal inside one
  let users = NativeTable.empty<Nat, User>().createIndex(["city"]).build();
  var current : Users = NativeTable.empty<Nat, User>().build();
  let fromBlock = do {
    let builder = NativeTable.empty<Nat, User>();
    builder.build()
  };
  let fromRecord = { table = NativeTable.empty<Nat, User>().build() }.table;

  // A transient field
  transient let cache = NativeTable.empty<Nat, User>().build();

  // A method
  public func reset() : async () { current := NativeTable.empty<Nat, User>().build() };

  // A local function
  func make() : Users = NativeTable.empty<Nat, User>().build();

  // A function inside a stable field's initializer
  let fromHelper = do {
    func helper() : Users = NativeTable.empty<Nat, User>().build();
    helper()
  };

  // A class body
  class Holder() { public let table = NativeTable.empty<Nat, User>().build() };

  // A module's top level
  module Tables { public let table = NativeTable.empty<Nat, User>().build() };

  // A hand-written argument
  func handWritten(create : Prim.NtCreate) : Users = NativeTable.empty<Nat, User>().build(create);

  // An argument in scope
  func inScope(create : (implicit : Prim.NtCreate)) : Users = NativeTable.empty<Nat, User>().build();

  // The argument's type as a type argument, even where a table can be built
  func pass<X>(x : (implicit : X)) : X = x;
  let passed = do {
    ignore pass<Prim.NtCreate>();
    0
  };

  // A function the compiler derives from `build` for an implicit argument, even where a table can
  // be built: it can be kept and called anywhere later
  transient var later : ?(NativeTable.Builder<Nat, User> -> Users) = null;
  func keep(build : (implicit : NativeTable.Builder<Nat, User> -> Users)) : Nat {
    later := ?build;
    0
  };
  let derived : Nat = keep()
}
