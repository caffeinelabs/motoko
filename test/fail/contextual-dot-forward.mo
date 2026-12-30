import Pair "contextual-dot/Pair";
import _Vec "contextual-dot/Vec";

// `swap` below is closer than `Pair.swap`, but it has no type yet when the
// types of the declarations before it are fixed. A declaration whose type
// depends on which of the two is called needs an annotation.
let p : Pair.Pair = (1, "one");

let a = p.swap(); // reject
var b = p.swap(); // reject
b := a;

class C(p : Pair.Pair) {
  public let c = p.swap(); // reject
  public var d = p.swap(); // reject
  public let (e, _) = (p.swap(), 1); // reject
  public let f : Nat = p.swap() // accept
};

object O {
  public let g = p.swap(); // reject
  // Annotating the nested object is not enough
  public object N : { h : Nat } {
    public let h = p.swap() // reject
  }
};

// `sum` is not known to be a function before `F` is defined
class D(v : { x : Nat; y : Nat; sum : F }) {
  public let i = v.sum() // reject
};

func swap(self : Pair.Pair) : Nat = self.0;
type F = () -> Text;

ignore (C(p), D)
