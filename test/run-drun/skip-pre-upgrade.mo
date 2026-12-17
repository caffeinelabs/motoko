import Prim "mo:prim";

// An upgrade that keeps the Wasm memory but skips the canister's pre-upgrade step
// (`skip_pre_upgrade = opt true`) must be refused, leaving the state as it was,
// instead of starting the program from fresh actor fields.
actor {
  var count = 0;
  var trail = "";

  public func bump() : async () {
    count += 1;
    trail := trail # "x";
  };

  public query func check() : async () {
    Prim.debugPrint(debug_show ((count, trail)));
  };
};
//SKIP run
//SKIP run-ir
//SKIP run-low
//CALL ingress bump "DIDL\x00\x00"
//CALL ingress bump "DIDL\x00\x00"
//CALL ingress check "DIDL\x00\x00"
//CALL upgrade_skip_pre_upgrade
//CALL ingress check "DIDL\x00\x00"
//CALL upgrade
//CALL ingress check "DIDL\x00\x00"
//CALL upgrade_skip_pre_upgrade
//CALL ingress bump "DIDL\x00\x00"
//CALL ingress check "DIDL\x00\x00"
