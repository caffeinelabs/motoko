let o = {a = 1; b = 2};

switch o {
  case {a = x; b; a} {}
};

switch o {
  case {a; b = a} {}
};

ignore func({ x = (_ : Nat); x = (_ : Text) }) {};

ignore func({ foo = (_ : Nat); nxnnbkddcv = (_ : Text) }) {};

ignore func((_ : Nat, #t({ y = { x = (_ : Nat); x = (_ : Text) } }))) {};

ignore func({ x = (_ : Nat); y = { x = (_ : Text) } }) {};

do {
  class C({ x = (_ : Nat); x = (_ : Text) }) {}
};

actor {
  public func f({ x = (_ : ?Nat); x = (_ : ?Text) }) : async () {}
}
