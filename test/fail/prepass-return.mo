// The pre-pass skips non-final statements and loop bodies, so a `return` there
// used to be missed when the declaration's type was first inferred; the
// binding then had a narrower type than its value.
func app<T, R>(x : T, f : T -> R) : R = f(x);

let c = true;

let r = app(1, func(v) { if c { return -5 }; v }); // reject
let n : Nat = r;

var w = app(1, func(v) { if c { return -5 }; v }); // reject

let l = app([1, 2], func(xs) { for x in xs.values() { if x > 1 { return ?x } }; null }); // reject

let (a, _) = app(1, func(v) { if c { return (-5, 0) }; (v, v) }); // reject

let t = app(1, func(v) { if c { return "five" }; v }) // reject
