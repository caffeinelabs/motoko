// `==` and `!=` against a constructor form are decided by pattern matching:
// the form is not built, and no equality function is called.

type Color = { #red; #green; #blue };
type Shape = { #circle : Nat; #rect : (Nat, Nat); #dot };

func isNull(x : ?Nat) : Bool { x == null };

func notNull(x : ?Nat) : Bool { null != x };

func isRed(c : Color) : Bool { c == #red };

func isSome(x : ?Nat, n : Nat) : Bool { x == ?n };

func isRect(s : Shape, n : Nat) : Bool { s == #rect(n + 1, 2) };

func isPair(x : ?Nat, c : Color) : Bool { (x, c) == (null, #blue) };

func general(x : ?Nat, y : ?Nat) : Bool { x == y };

// Functions are emitted in reverse order.

// Without a form, the equality function is still called
// CHECK-LABEL: (func $general
// CHECK: call $@eq

// CHECK-LABEL: (func $isPair
// CHECK-NOT: call $@eq
// CHECK-NOT: call $alloc_words

// CHECK-LABEL: (func $isRect
// CHECK-NOT: call $@eq
// CHECK-NOT: call $alloc_words
// CHECK: call $B_eq
// CHECK: call $B_eq

// CHECK-LABEL: (func $isSome
// CHECK-NOT: call $@eq
// CHECK: call $B_eq

// CHECK-LABEL: (func $isRed
// CHECK-NOT: call $@eq
// CHECK-NOT: call $get_static_variable

// CHECK-LABEL: (func $notNull
// CHECK-NOT: call $@eq

// CHECK-LABEL: (func $isNull
// CHECK-NOT: call $@eq

// CHECK-LABEL: (func $@eq

assert isNull(null) and not isNull(?1);
assert notNull(?1) and not notNull(null);
assert isRed(#red) and not isRed(#blue);
assert isSome(?3, 3) and not isSome(?3, 4) and not isSome(null, 4);
assert isRect(#rect(8, 2), 7) and not isRect(#rect(8, 3), 7) and not isRect(#dot, 7);
assert isPair(null, #blue) and not isPair(?1, #blue) and not isPair(null, #red);
assert general(?1, ?1) and not general(?1, null);

// The leaves of a form are all evaluated, in order, and on their side of the
// other operand, whether the match succeeds or not.
var trace = "";
func t<A>(s : Text, a : A) : A { trace #= s; a };

assert (t("a", ?1) == ?t("b", 1));
assert trace == "ab";
trace := "";
assert (?t("a", 1) == t("b", ?1));
assert trace == "ab";
trace := "";
assert (t("a", null) != ?t("b", 1));
assert trace == "ab";
trace := "";
assert (t<Shape>("a", #dot) != #rect(t("b", 1), t("c", 2)));
assert trace == "abc";
trace := "";
assert (#rect(t("a", 1), t("b", 2)) == t<Shape>("c", #rect(1, 2)));
assert trace == "abc";

// A mutable leaf is read when the form is evaluated
var m = 1;
assert (?m != do { m := 2; ?2 });
assert (do { m := 3; ?3 } == ?m);
assert ((m, ?m) == do { m := 4; (3, ?3) });

// Nesting, singleton and float leaves
assert (?(?(null : ?Nat)) != ?null);
assert (?((), null) == ?((), null : ?Nat));
assert (?(0.0 / 0.0) != ?(0.0 / 0.0));
assert (?(1, "x") == ?(1, "x"));
assert ([?1] == [?1]);
