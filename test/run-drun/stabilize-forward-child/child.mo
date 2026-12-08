import P "mo:⛔";

// Created by the test actor, which is its controller.
actor class Child() {
  public func ping() : async () { P.debugPrint("ping ok") }
}
