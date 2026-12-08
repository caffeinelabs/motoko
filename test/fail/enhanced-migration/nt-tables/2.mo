import NativeTable "mo:native-table/NativeTable";
import M1 "1";

// A migration function written as a typed binding builds tables too: it gives `few` a new table
module {
  type Users = NativeTable.NativeTable<Nat, M1.User>;

  public let migration : ({ few : Users }) -> { few : Users } = func(_) {
    { few = NativeTable.empty<Nat, M1.User>().build() }
  }
}
