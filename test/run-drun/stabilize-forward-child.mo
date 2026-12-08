//MOC-FLAG -A=M0194
import P "mo:⛔";
import Cycles = "cycles/cycles";
import Child "stabilize-forward-child/child";

// A canister controls the children it creates, and a child's
// `__motoko_stabilize_before_upgrade` accepts calls from its controllers.
// A canister that calls a function reference or method name supplied by its
// caller (a callback, a notify hook, a relay) could therefore be made to
// stabilize its child, which then blocked all messages until a controller
// upgraded it. Whether the callee is controlled cannot be known at the send,
// so such calls must not reach the internal methods of any canister.
actor a {
  type Stabilize = actor { __motoko_stabilize_before_upgrade : () -> async () };
  type StabilizeOneway = actor { __motoko_stabilize_before_upgrade : () -> () };

  // The deputies: each calls whatever its caller hands it.
  public func notify(cb : shared () -> async ()) : async () { await cb() };
  public func notifyOneway(cb : shared () -> ()) : async () { cb() };
  public func relay(p : Principal, m : Text) : async () {
    ignore await P.call_raw(p, m, to_candid(()))
  };

  func stabilizer(id : Principal) : async Stabilize { actor (debug_show(id)) };

  func check(c : Child.Child, what : Text) : async () {
    try { await c.ping() } catch e { P.debugPrint(debug_show(what, P.errorMessage(e))) };
    ignore await (system Child.Child)(#upgrade(c))()
  };

  public func run() : async () {
    if Cycles.balance() == 0 {
      await Cycles.provisional_top_up_actor(a, 100_000_000_000_000)
    };
    Cycles.add<system>(2_000_000_000_000);
    let c = await Child.Child();
    let id = P.principalOfActor(c);
    let s = actor (debug_show(id)) : Stabilize;
    let o = actor (debug_show(id)) : StabilizeOneway;
    await c.ping();

    try { await notify(s.__motoko_stabilize_before_upgrade) } catch e {
      P.debugPrint(debug_show("notify", P.errorMessage(e)))
    };
    await check(c, "after notify");

    try { await notifyOneway(o.__motoko_stabilize_before_upgrade) } catch e {
      P.debugPrint(debug_show("notifyOneway", P.errorMessage(e)))
    };
    await check(c, "after notifyOneway");

    try { await relay(id, "__motoko_stabilize_before_upgrade") } catch e {
      P.debugPrint(debug_show("relay", P.errorMessage(e)))
    };
    await check(c, "after relay");

    // Naming the method in the source is deliberate and still works.
    await s.__motoko_stabilize_before_upgrade();
    await check(c, "after deliberate stabilize");
    // Also with a parenthetical, and on an awaited actor expression.
    await (with cycles = 0) s.__motoko_stabilize_before_upgrade();
    await check(c, "after deliberate stabilize with parenthetical");
    await (await stabilizer(id)).__motoko_stabilize_before_upgrade();
    await check(c, "after deliberate stabilize on awaited actor");
    await c.ping()
  }
}

//CALL ingress run "DIDL\x00\x00"

//SKIP run
//SKIP run-ir
//SKIP run-low
