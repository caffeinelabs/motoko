// Joins and meets of recursive types that subtyping can't decide are errors
do {
  type B1<T> = {f : <U <: ?T>U -> B1<U>; a : Nat};
  type B2<T> = {f : <U <: ?T>U -> B2<U>; b : Nat};
  type _Lub = B1<Nat> or B2<Nat>;
};
do {
  type B1<T> = {f : <U <: ?T>U -> B1<U>; a : Nat};
  type B2<T> = {f : <U <: ?T>U -> B2<U>; b : Nat};
  type _Glb = B1<Nat> and B2<Nat>;
};
