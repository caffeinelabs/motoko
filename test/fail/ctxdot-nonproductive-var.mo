// A contextual dot call must not hang on a `var` in scope whose type is
// defined only as itself; it reports an error instead
type T = T;

class C() {
  var v : T = loop {};
  let n = (5).foo()
}
