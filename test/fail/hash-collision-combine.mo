// `foo` and `nxnnbkddcv` have the same hash, so no type can have both

type Foo = { foo : Nat };
type Nxn = { nxnnbkddcv : Text };
type FooTag = { #foo : Nat };
type NxnTag = { #nxnnbkddcv : Text };

func both(_ : Foo and Nxn) {};
func either(_ : FooTag or NxnTag) {};

let foo : Foo = { foo = 1 };
let nxn : Nxn = { nxnnbkddcv = "x" };
let fooTag : FooTag = #foo(1);
let nxnTag : NxnTag = #nxnnbkddcv("x");

ignore ({ foo and nxn });
ignore ({ foo with nxnnbkddcv = "x" });
ignore ({ foo with nxnnbkddcv = "x" } : Foo);

do { let _ = if true { fooTag } else { nxnTag } };
do { let _ = switch 1 { case 1 { fooTag }; case _ { nxnTag } } };
ignore ([fooTag, nxnTag]);

// accepted: each type has only one of the names

ignore ([fooTag, nxnTag] : [Any]);
ignore ([foo, foo]);
ignore ({ foo with foo = 2 });
ignore ({ foo with bar = 2 });
ignore ((if true { foo } else { nxn }) : {})
