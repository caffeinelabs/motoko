//MOC-NO-FORCE-GC
// The canister asks the IC for its Wasm memory limit when a GC run starts.
import Prim "mo:⛔";
import Cycles "cycles/cycles";
import Holder "gc-reserve/holder";

actor {
  let ic00 = actor "aaaaa-aa" : actor {
    update_settings : shared {
      canister_id : Principal;
      settings : { controllers : ?[Principal] }
    } -> async ();
    stop_canister : shared { canister_id : Principal } -> async ();
    start_canister : shared { canister_id : Principal } -> async ()
  };

  func install() : async Holder.Holder {
    Cycles.add<system>(20_000_000_000_000);
    await Holder.Holder(1000)
  };

  func upgrade(step : Text, holder : Holder.Holder) : async () {
    try {
      ignore await (system Holder.Holder)(#upgrade holder)(1000);
      Prim.debugPrint(step # ": ok")
    } catch e {
      Prim.debugPrint(step # ": " # Prim.errorMessage(e))
    }
  };

  public func upgradeDuringCall() : async () {
    let holder = await install();
    let id = Prim.principalOfActor(holder);
    // The call is on its way when the reply of this update arrives.
    let update = holder.allocate(10);
    let early = upgrade("upgrade during the call", holder);
    await update;
    await early;
    await upgrade("upgrade after the call", holder);
    let next = holder.allocate(10);
    await ic00.stop_canister({ canister_id = id });
    await next;
    await upgrade("upgrade after stopping", holder);
    await ic00.start_canister({ canister_id = id });
    await holder.allocate(10);
    Prim.debugPrint("allocation after restart: ok")
  };

  // The canister does not have to be its own controller.
  public func noController() : async () {
    let holder = await install();
    await ic00.update_settings({
      canister_id = Prim.principalOfActor(holder);
      settings = { controllers = ?[] }
    });
    var i = 0;
    while i < 5 {
      await holder.allocate(10);
      i += 1
    };
    Prim.debugPrint("no controller: ok")
  }
}

//SKIP run
//SKIP run-low
//SKIP run-ir
//CALL ingress upgradeDuringCall "DIDL\x00\x00"
//CALL ingress noController "DIDL\x00\x00"
