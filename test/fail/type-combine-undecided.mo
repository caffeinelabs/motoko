// Joins and meets of recursive types that subtyping can't decide are errors
type B1<T> = {f : <U <: ?T>U -> B1<U>; a : Nat};
type B2<T> = {f : <U <: ?T>U -> B2<U>; b : Nat};
do {
  type _Lub = B1<Nat> or B2<Nat>;
};
do {
  type _Glb = B1<Nat> and B2<Nat>;
};
func pick<T>(x : T, _ : T) : T { x };
func _if(x : B1<Nat>, y : B2<Nat>) { let _ = if true { x } else { y } };
func _switch(x : B1<Nat>, y : B2<Nat>) { let _ = switch 0 { case 0 { x }; case _ { y } } };
func _array(x : B1<Nat>, y : B2<Nat>) { let _ = [x, y] };
func _call(x : B1<Nat>, y : B2<Nat>) { ignore(pick(x, y)) };
