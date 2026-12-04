//MOC-FLAG -A=M0194
import P "mo:⛔";

// A canister that is its own controller passes the controller check of
// `__motoko_stabilize_before_upgrade` with a self-call. A forwarded call
// (here: a caller-supplied function reference) must still be refused at the
// send, and the canister must keep accepting messages.
actor self {

  // The deputy: calls a caller-supplied function.
  public func execute(f : shared () -> async ()) : async () {
    try {
      await f();
      P.debugPrint("forwarded replied");
    } catch e {
      P.debugPrint(debug_show ("forward refused", P.errorMessage(e)));
    };
  };

  public func freeze() : async () {
    P.debugPrint(debug_show ("self-controlled", P.isController(P.principalOfActor(self))));
    let target = actor (debug_show (P.principalOfActor(self))) : actor {
      __motoko_stabilize_before_upgrade : shared () -> async ()
    };
    await execute(target.__motoko_stabilize_before_upgrade);
  };

  public func ping() : async () {
    P.debugPrint("ping ok");
  };
};

//CALL ingress freeze "DIDL\x00\x00"
//CALL ingress ping "DIDL\x00\x00"

//SKIP run
//SKIP run-ir
//SKIP run-low
