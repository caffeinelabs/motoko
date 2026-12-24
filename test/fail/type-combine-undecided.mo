// Joins and meets of recursive types that subtyping can't decide are errors
do {
  type M1<T> = {map : <R>(T -> R) -> M1<R>};
  type M2<T> = {map : <R>(T -> R) -> M2<R>};
  type _Lub = M1<Nat> or M2<Nat>;
};
do {
  type M1<T> = {map : <R>(T -> R) -> M1<R>; a : Nat};
  type M2<T> = {map : <R>(T -> R) -> M2<R>; b : Nat};
  type _Glb = M1<Nat> and M2<Nat>;
};
do {
  type B1<T> = {f : <U <: ?T>U -> B1<U>; a : Nat};
  type B2<T> = {f : <U <: ?T>U -> B2<U>; b : Nat};
  type _Lub = B1<Nat> or B2<Nat>;
};
