//MOC-FLAG -A=M0194
import P "mo:⛔";
import Cycles = "cycles/cycles";
import Victim "stabilize-outstanding-callback/victim";

// `__motoko_stabilize_before_upgrade` must not start while a call of the
// canister is outstanding: the reply would arrive with the heap already
// stabilized, and its cleanup callback ran the `finally` of the abandoned
// `await` against it.
actor a {
  type Stabilize = actor { __motoko_stabilize_before_upgrade : () -> async () };

  var holding = false;
  var released = false;

  // The victim's outstanding call: replies only once released.
  public func hold() : async () {
    holding := true;
    while not released { await async () }
  };

  public func run() : async () {
    if Cycles.balance() == 0 {
      await Cycles.provisional_top_up_actor(a, 100_000_000_000_000)
    };
    Cycles.add<system>(2_000_000_000_000);
    let v = await Victim.Victim();
    let s = actor (debug_show(P.principalOfActor(v))) : Stabilize;

    let w = v.work(hold);
    while not holding { await async () };
    try {
      await s.__motoko_stabilize_before_upgrade();
      P.debugPrint("stabilization started")
    } catch e { P.debugPrint(debug_show("stabilize", P.errorMessage(e))) };

    released := true;
    try { await w; P.debugPrint("work done") } catch e {
      P.debugPrint(debug_show("work", P.errorMessage(e)))
    };

    // Once nothing is outstanding, stabilization may start.
    try {
      await s.__motoko_stabilize_before_upgrade();
      P.debugPrint("stabilization started")
    } catch e { P.debugPrint(debug_show("stabilize", P.errorMessage(e))) };
    ignore await (system Victim.Victim)(#upgrade(v))();
    P.debugPrint(debug_show("finally runs", await v.runs()))
  }
}

//CALL ingress run "DIDL\x00\x00"

//SKIP run
//SKIP run-ir
//SKIP run-low
