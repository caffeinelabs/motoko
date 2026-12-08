import Prim "mo:⛔";

// `?null : ?Null` is a heap-allocated `Some` box (only plain `null` is the
// sentinel), so storing a `?Null` value is a pointer write and must go
// through the write barrier, like any other potential pointer.

// a captured `var`, living in a MutBox
func boxed(x : ?Null) : ?Null {
  var v : ?Null = null;
  func get() : ?Null { v };
  v := x;
  get()
};

// an element of a mutable array
func elem(a : [var ?Null], x : ?Null) {
  a[0] := x
};

// a mutable object field
func field(o : { var f : ?Null }, x : ?Null) {
  o.f := x
};

// a top-level `var`
var g : ?Null = null;
func global(x : ?Null) {
  g := x
};

// an or-pattern binding `v` at `Null` and `?Null`, captured before its
// definition, so it lives in a MutBox at type `?Null`
func orpat(x : { #a : Null; #b : ?Null }) : ?Null {
  func get() : ?Null { v };
  let #a(v) or #b(v) = x;
  get()
};

// controls: `?Bool` values and plain `null` are never heap objects, the raw
// store stays
func flag(a : [var ?Bool], x : ?Bool) {
  a[0] := x
};

func plain(a : [var Null], x : Null) {
  a[0] := x
};

assert boxed(?null) == ?null;
assert boxed(null) == null;

let a : [var ?Null] = [var null];
elem(a, ?null);
assert a[0] == ?null;

let o = { var f : ?Null = null };
field(o, ?null);
assert o.f == ?null;

global(?null);
assert g == ?null;

assert orpat(#a(null)) == null;
assert orpat(#b(?null)) == ?null;

let b : [var ?Bool] = [var null];
flag(b, ?true);
assert b[0] == ?true;

let n : [var Null] = [var null];
plain(n, null);
assert n[0] == null;

Prim.debugPrint("ok")

// CHECK-LABEL: (func $plain
// CHECK-NOT: call $write_with_barrier
// CHECK-LABEL: (func $flag
// CHECK-NOT: call $write_with_barrier
// CHECK-LABEL: (func $orpat
// CHECK: call $write_with_barrier
// CHECK: call $write_with_barrier
// CHECK-LABEL: (func $global
// CHECK: call $write_with_barrier
// CHECK-LABEL: (func $field
// CHECK: call $write_with_barrier
// CHECK-LABEL: (func $elem
// CHECK: call $write_with_barrier
// CHECK-LABEL: (func $boxed
// CHECK: call $write_with_barrier
// CHECK-LABEL: (func $get
