// Joins and meets of recursive types must not confuse instantiations
import Prim "mo:⛔";

type L1<T> = {head : T; next : ?L1<T>; one : Nat};
type L2<T> = {head : T; next : ?L2<T>; two : Nat};

do {
  func f1<T>(x : T, _ : ?L1<T>) : ?L1<T> {
    ?{head = x; next = ?{head = x; next = null; one = 1}; one = 1}
  };
  func f2<T>(x : T, _ : ?L2<T>) : ?L2<T> {
    ?{head = x; next = ?{head = x; next = null; two = 2}; two = 2}
  };
  let f = if true { f1 } else { f2 };
  let ?{next = ?texts} = f<Text>("text", null) else Prim.trap("");
  let next = {head = texts.head; next = null; one = 1; two = 2};
  ignore f<Nat>(0, ?{head = 0; next = ?next; one = 1; two = 2});
};

do {
  func f<T>(x : T, _ : ?(L1<T> or L2<T>)) : ?(L1<T> or L2<T>) {
    ?{head = x; next = ?{head = x; next = null}}
  };
  let ?{next} = f<Text>("text", null) else Prim.trap("");
  ignore f<Nat>(0, ?{head = 0; next});
};
