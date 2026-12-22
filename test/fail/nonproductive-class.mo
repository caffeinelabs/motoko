// A non-productive type definition is reported before a class, whose
// parameters and fields would unfold it forever
type T = T;

class C(x : T) {
  let y : T = x
}
