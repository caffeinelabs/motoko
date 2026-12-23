//MOC-NO-FORCE-GC
// The GC must be able to run when a canister reaches its Wasm memory limit.
import Prim "mo:⛔";
import Cycles "cycles/cycles";
import Holder "gc-reserve/holder";

actor {
  let MB = 1024 * 1024;

  let ic00 = actor "aaaaa-aa" : actor {
    update_settings : shared {
      canister_id : Principal;
      settings : { wasm_memory_limit : ?Nat }
    } -> async ()
  };

  func setLimit(holder : Holder.Holder, limit : Nat) : async () {
    await ic00.update_settings({
      canister_id = Prim.principalOfActor(holder);
      settings = { wasm_memory_limit = ?limit }
    })
  };

  func installWithLimit(slots : Nat, limit : Nat) : async Holder.Holder {
    Cycles.add<system>(20_000_000_000_000);
    let holder = await Holder.Holder(slots);
    await setLimit(holder, limit);
    holder
  };

  func succeeds(step : Text, call : () -> async ()) : async () {
    try {
      await call();
      Prim.debugPrint(step # ": ok")
    } catch e {
      Prim.debugPrint(step # ": " # Prim.errorMessage(e))
    }
  };

  func collect(holder : Holder.Holder) : async () {
    var i = 0;
    while i < 30 {
      ignore await Prim.call_raw(
        Prim.principalOfActor(holder),
        "__motoko_gc_trigger",
        "DIDL\00\00"
      );
      i += 1
    }
  };

  func fill(holder : Holder.Holder) : async () {
    try { while true { await holder.allocate(1) } } catch _ {}
  };

  // Updates that don't need new memory start and advance the GC.
  func retry(holder : Holder.Holder, count : Nat, attempts : Nat) : async () {
    var i = 0;
    while i < attempts {
      try { return await holder.allocate(count) } catch _ {};
      await holder.ping();
      i += 1
    };
    assert false
  };

  public func fillToLimit() : async () {
    let holder = await installWithLimit(1000, 512 * MB);
    // From 64 MB, the canister asks the IC for its limit. The IC answers in call order.
    await holder.allocate(10);
    await setLimit(holder, 512 * MB);
    await fill(holder);
    await succeeds("update at limit", func() : async () { await holder.ping() });
    await succeeds("callback at limit", func() : async () { await holder.allocateInCallback() });
    await succeeds("update after callback", func() : async () { await holder.ping() });
    await succeeds("GC at limit", func() : async () { await collect(holder) });
    await succeeds("upgrade at limit", func() : async () {
      ignore await (system Holder.Holder)(#upgrade holder)(1000)
    });
    await holder.clear();
    await succeeds("allocation after clear", func() : async () { await retry(holder, 20, 2000) });
    await fill(holder);
    // The new limit applies right away, although the canister has not asked for it yet.
    await setLimit(holder, 1024 * MB);
    await succeeds("allocation after raising the limit", func() : async () { await holder.allocate(10) })
  };

  // Allocates 512 MB of live data and then replaces it. No other message advances the GC.
  public func collectBeforeLimit() : async () {
    let slots = 64;
    let holder = await installWithLimit(slots, 1024 * MB);
    var allocated = 0;
    while allocated < 3 * slots {
      await holder.allocate(2);
      allocated += 2
    };
    Prim.debugPrint("replaced live data: ok")
  };

  // Replaces a single live block. The reserve must not keep the GC from starting.
  public func collectAtLowLimit() : async () {
    let holder = await installWithLimit(1, 256 * MB);
    var i = 0;
    while i < 50 {
      await holder.allocate(1);
      if i % 8 == 0 { await setLimit(holder, 256 * MB) };
      i += 1
    };
    Prim.debugPrint("replaced a block at a low limit: ok")
  }
}

//SKIP run
//SKIP run-low
//SKIP run-ir
//CALL ingress fillToLimit "DIDL\x00\x00"
//CALL ingress collectBeforeLimit "DIDL\x00\x00"
//CALL ingress collectAtLowLimit "DIDL\x00\x00"
