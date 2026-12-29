// Recursive types with generic methods that aren't subtypes
type Box<T> = {get : () -> T; map : <R>(T -> R) -> Box<R>};
func _instance(x : Box<Nat>) : Box<Text> { x };
func _contravariant(x : Box<Int>) : Box<Nat> { x };
func _parameter<T, U>(x : Box<T>) : Box<U> { x };

do {
  // They differ only in the instance that `map` returns
  type Const<T> = {get : () -> T; map : <R>(T -> R) -> Const<T>};
  func _outer<T>(x : Box<T>) : Const<T> { x };

  type First<T> = {get : () -> T; two : <A>A -> <B>B -> First<A>};
  type Second<T> = {get : () -> T; two : <A>A -> <B>B -> Second<B>};
  func _nested<T>(x : First<T>) : Second<T> { x };

  // `V` is a subtype of the outer `U`, not of the one that `get` introduces
  type Below<T> = {two : <U>() -> <V <: U>() -> {get : <U>() -> V}};
  type Bound<T> = {two : <U>() -> <V <: U>() -> {get : <U>() -> U}};
  func _bound(x : Below<Nat>) : Bound<Nat> { x };

  // They differ only after two calls
  type Late<T> = {get : () -> T; map : <R>(T -> R) -> Late1<R>};
  type Late1<T> = {get : () -> T; map : <R>(T -> R) -> Const<T>};
  func _late(x : Box<Nat>) : Late<Nat> { x };
};

// The type of a message must be shared, however it unfolds
do {
  type Parser<T> = {left : <R>(Parser<R>) -> Parser<T>; parse : Text -> ?T};
  shared func _send(_ : Parser<Nat>) : async () {};
  func _call(x : Parser<Nat>) : async () { await _send(x) };
};

do {
  // Each bound mentions the previous parameter, so there is no end to the instances
  type Nest<T> = {a : T; b : <U <: ?T>U -> Nest<U>};
  type Nest1<T> = {a : T; b : <U <: ?T>U -> Nest1<U>};
  func _undecided(x : Nest<Nat>) : Nest1<Nat> { x };

  module M {
    public func first<T>(self : Nest<T>) : T { self.a };
    public func show(_ : Nest1<Nat>) : Text { "" }
  };
  func _dot(x : Nest<Nat>) : Nat { x.first() };
  func show<T>(x : T, show : (implicit : T -> Text)) : Text { show(x) };
  func _implicit(x : Nest<Nat>) : Text { show(x) };
};
