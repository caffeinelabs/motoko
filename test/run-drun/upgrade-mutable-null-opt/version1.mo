import Prim "mo:prim";

persistent actor {
  let instance : [var Null] = [var null];
  let alias : [var ?Text] = [var null];

  public func test() : async () {
    // Would break type safety if not rejected by the memory compatibility check of the upgrade:
    // `instance` would hold a pointer at type `Null`, which stores skip the GC write barrier for.
    alias[0] := ?"pointer";
    Prim.debugPrint("instance=" # debug_show (instance));
    Prim.debugPrint("alias=" # debug_show (alias))
  }
}
