import Prim "mo:⛔";

// `foo` and `nxnnbkddcv` have the same hash, so types that would have both combine to `Any` or `None`

type FooTag = { #foo : Nat };
type NxnTag = { #nxnnbkddcv : Text };

let fooTag : FooTag = #foo(1);
let nxnTag : NxnTag = #nxnnbkddcv("x");

func first<T>(x : T, _ : T) : T { x };
ignore first(fooTag, nxnTag);

let records = [{ id = 1; tag = fooTag }, { id = 2; tag = nxnTag }];
for r in records.values() { Prim.debugPrint(debug_show (r.id)) };

let funcs = [func(_ : { foo : Nat }) {}, func(_ : { nxnnbkddcv : Text }) {}];
assert funcs.size() == 2;

// each on its own is fine

type FooList = ?{ #foo : FooList };
type NxnList = ?{ #nxnnbkddcv : NxnList };
let foos : FooList = ?#foo(?#foo(null));
let nxns : NxnList = ?#nxnnbkddcv(null);
assert [foos, nxns].size() == 2;
Prim.debugPrint(debug_show (fooTag, nxnTag))
