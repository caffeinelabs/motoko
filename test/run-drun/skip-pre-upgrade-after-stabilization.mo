import Prim "mo:prim";

// `__motoko_stabilize_before_upgrade` builds the stable record the same way
// `canister_pre_upgrade` does: the actor's own `preupgrade` runs first. A trapping
// `preupgrade` therefore also traps the explicit stabilization, and the state stays
// as it was. Once the hook no longer traps, explicit stabilization followed by an
// upgrade with `skip_pre_upgrade` keeps the state.
actor {
  var count = 0;
  var failPre = true;

  public func bump() : async () {
    count += 1
  };

  public func setFailPre(b : Bool) : async () {
    failPre := b
  };

  public query func check() : async () {
    Prim.debugPrint(debug_show(count))
  };

  system func preupgrade() {
    Prim.debugPrint("preupgrade");
    if failPre {
      Prim.trap("preupgrade fails")
    }
  };
};
//SKIP run
//SKIP run-ir
//SKIP run-low
//MOC-FLAG -A=M0270
//CALL ingress bump "DIDL\x00\x00"
//CALL ingress bump "DIDL\x00\x00"
//CALL ingress check "DIDL\x00\x00"
//CALL upgrade ""
//CALL ingress check "DIDL\x00\x00"
//CALL upgrade_skip_pre_upgrade
//CALL ingress check "DIDL\x00\x00"
//CALL ingress __motoko_stabilize_before_upgrade "DIDL\x00\x00"
//CALL ingress check "DIDL\x00\x00"
//CALL ingress setFailPre "DIDL\x00\x01\x7e\x00"
//CALL ingress __motoko_stabilize_before_upgrade "DIDL\x00\x00"
//CALL upgrade_skip_pre_upgrade
//CALL ingress check "DIDL\x00\x00"
//CALL ingress bump "DIDL\x00\x00"
//CALL ingress check "DIDL\x00\x00"
