// A parenthetical on a callee bounded by a non-sending function type is
// misplaced, like on a callee of the bound type itself (M0210).
actor {
  func _plain<F <: () -> ()>(f : F) : async () {
    (with cycles = 1_000) f()
  };

  func _shared<F <: shared () -> async ()>(f : F) : async () {
    await (with cycles = 1_000) f() // accepted: this call sends
  };
};
