// Early returns that agree with the final expression keep working when the
// declaration is not annotated.
func app<T, R>(x : T, f : T -> R) : R = f(x);

let c = false;

let i = app(1, func(v) { if c { return 7 }; v });
assert i == 1;

let j = app(-1, func(v) { if c { return 7 }; v });
assert j == -1;

var k = app([1, 2], func(xs) { for x in xs.values() { if x > 5 { return ?x } }; ?0 });
k := null;
assert k == null
