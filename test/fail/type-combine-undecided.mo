// Joins and meets of recursive types that subtyping can't decide are errors
do {
  type M1<T> = {map : <R>(T -> R) -> M1<R>};
  type M2<T> = {map : <R>(T -> R) -> M2<R>};
  type _Lub = M1<Nat> or M2<Nat>;
};
do {
  type M1<T> = {map : <R>(T -> R) -> M1<R>};
  type M2<T> = {map : <R>(T -> R) -> M2<R>};
  type _Glb = M1<Nat> and M2<Nat>;
};
do {
  type B1<T> = {f : <U <: ?T>U -> B1<U>; a : Nat};
  type B2<T> = {f : <U <: ?T>U -> B2<U>; b : Nat};
  type _Lub = B1<Nat> or B2<Nat>;
};
// Each type is accepted, but `T` occurs at alternating levels, so subtyping can't relate them
do {
  type M1<T> = {b : <U>(Any, U) -> (Any, N1<U>)};
  type N1<T> = {b : <U>(Any, U) -> (T, M1<U>)};
  type M2<T> = {b : <U>(T, U) -> (Any, N2<U>)};
  type N2<T> = {b : <U>(Any, U) -> (Any, M2<U>)};
  func pick<T>(x : T, _ : T) : T { x };
  func _if(x : M1<Nat>, y : M2<Nat>) { let _ = if true { x } else { y } };
  func _pick(x : M1<Nat>, y : M2<Nat>) { ignore(pick(x, y)) };
};
// The fields that differ let the join end, but nothing can check that it's a bound
do {
  type M1<T> = {a : Nat; b : <U>(Any, U) -> (Any, N1<U>)};
  type N1<T> = {a : Nat; b : <U>(Any, U) -> (T, M1<U>)};
  type M2<T> = {b : <U>(T, U) -> (Any, N2<U>); c : Nat};
  type N2<T> = {b : <U>(Any, U) -> (Any, M2<U>); c : Nat};
  func _array(x : M1<Nat>, y : M2<Nat>) { let _ = [x, y] };
  func _switch(x : M1<Nat>, y : M2<Nat>) { let _ = switch 0 { case 0 { x }; case _ { y } } };
};
