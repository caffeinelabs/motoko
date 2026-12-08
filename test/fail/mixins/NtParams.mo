import NativeTable "mo:native-table/NativeTable";

// The parameters of a mixin become transient fields of the actor that includes it
mixin (users : NativeTable.NativeTable<Nat, { name : Text; city : Text }>, slot : [var NativeTable.NativeTable<Nat, { name : Text; city : Text }>]) {
  public func slots() : async Nat { users.size() + slot.size() }
}
