import P "mo:⛔";

// Created by the test actor, which is its controller.
actor class Victim() {
  var finallyRuns = 0;

  // Awaits a call whose reply the test actor holds back.
  public func work(callee : shared () -> async ()) : async () {
    try { await callee() } finally {
      finallyRuns += 1;
      P.debugPrint("finally ran")
    }
  };

  public query func runs() : async Nat { finallyRuns }
}
