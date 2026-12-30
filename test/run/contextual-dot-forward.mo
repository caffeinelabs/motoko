import Vec "contextual-dot/Vec";

// Contextual dot in declarations whose types are fixed before the later
// declarations of their block have types.

// `F` is defined later, but `v.sum` is still the field of `v`, not `Vec.sum`
class Field(v : { x : Nat; y : Nat; sum : F }) {
  public let s = v.sum()
};
type F = () -> Nat;
assert Field({ x = 1; y = 2; sum = func() = 42 }).s == 42;

// The later `sum` is closer than `Vec.sum`; an annotation settles the type
do {
  class Local(v : Vec.Vec) {
    public let s : Text = v.sum()
  };
  func sum(self : Vec.Vec) : Text = debug_show self.x;
  assert Local({ x = 1; y = 2 }).s == "1"
};

// Inside a module, its nested modules are in scope only by themselves
module Outer {
  public module Inner {
    public let V = Vec
  };
  public class C(v : Vec.Vec) {
    public let s = do { let Vec = v; Vec.sum() }
  }
};
assert Outer.C({ x = 1; y = 2 }).s == 3
