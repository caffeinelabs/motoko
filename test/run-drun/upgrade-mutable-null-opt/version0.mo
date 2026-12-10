import Prim "mo:prim";

persistent actor {
  let instance : [var Null] = [var null];
  let alias = instance;

  public func test() : async () {
    Prim.debugPrint("instance=" # debug_show (instance));
    Prim.debugPrint("alias=" # debug_show (alias))
  }
}
