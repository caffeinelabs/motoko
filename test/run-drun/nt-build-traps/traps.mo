import NativeTable "mo:native-table/NativeTable";

// A table built in a stable field's initializer, with an index on the fields the install argument
// lists
actor class Traps(index : [Text]) {
  let people = NativeTable.empty<Nat, { name : Text; codes : [Text] }>().createIndex(index).build();

  public query func size() : async Nat { people.size() }
}

//MOC-FLAG --package native-table ../../lib/native-table
