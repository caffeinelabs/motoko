//MOC-FLAG -A=M0194
// A type parameter renamed to avoid a type name in scope gets a name that no
// sibling parameter spells either, so the emitted signature parses back.
actor {
  type T = { a : ?T };
  type P<T, T_1> = { x : T; y : T_1; n : ?P<T, T_1> };
  let t : T = { a = null };
  let p : P<Nat, Text> = { x = 1; y = ""; n = null }
}
