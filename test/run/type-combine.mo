//MOC-FLAG -A=M0194 -W=M0166,M0167
func bot() : None { bot() };

// Any
let _ : [var () -> Any] = do { let x =  // use block to force inference mode
  [ func() : Int { bot() },
    func() : Any { bot() },
  ]; [var x[0]]  // use var array to force invariance
};
let _ : [var Nat -> ()] = do { let x =
  [ func(_ : Any) {},
    func(_ : Nat) {},
  ]; [var x[0]]
};

// None
let _ : [var () -> Int] = do { let x =
  [ func() : Int { bot() },
    func() : None { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : None) {},
    func(_ : Nat) {},
  ]; [var x[0]]
};

// Primitives
let _ : [var () -> Int] = do { let x =
  [ func() : Int { bot() },
    func() : Nat { bot() },
  ]; [var x[0]]
};
let _ : [var Nat -> ()] = do { let x =
  [ func(_ : Int) {},
    func(_ : Nat) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : Int { bot() },
    func() : Bool { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : Text) {},
    func(_ : Nat) {},
  ]; [var x[0]]
};

// Options
let _ : [var () -> ?Int] = do { let x =
  [ func() : ?Int { bot() },
    func() : ?Nat { bot() },
  ]; [var x[0]]
};
let _ : [var ?Nat -> ()] = do { let x =
  [ func(_ : ?Int) {},
    func(_ : ?Nat) {},
  ]; [var x[0]]
};
let _ : [var () -> ?Nat] = do { let x =
  [ func() : Null { bot() },
    func() : ?Nat { bot() },
  ]; [var x[0]]
};
let _ : [var Null -> ()] = do { let x =
  [ func(_ : ?Nat) {},
    func(_ : Null) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : Nat { bot() },
    func() : ?Nat { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : ?Nat) {},
    func(_ : Nat) {},
  ]; [var x[0]]
};

// Arrays
let _ : [var () -> [Int]] = do { let x =
  [ func() : [Int] { bot() },
    func() : [Nat] { bot() },
  ]; [var x[0]]
};
let _ : [var [Nat] -> ()] = do { let x =
  [ func(_ : [Int]) {},
    func(_ : [Nat]) {},
  ]; [var x[0]]
};
let _ : [var () -> [var Nat]] = do { let x =
  [ func() : [var Nat] { bot() },
    func() : [var Nat] { bot() },
  ]; [var x[0]]
};
let _ : [var [var Nat] -> ()] = do { let x =
  [ func(_ : [var Nat]) {},
    func(_ : [var Nat]) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : [var Nat] { bot() },
    func() : [var Int] { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : [var Nat]) {},
    func(_ : [var Int]) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : [Nat] { bot() },
    func() : [var Nat] { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : [Nat]) {},
    func(_ : [var Nat]) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : Nat { bot() },
    func() : [Nat] { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : Nat) {},
    func(_ : [Nat]) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : Nat { bot() },
    func() : [var Nat] { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : Nat) {},
    func(_ : [var Nat]) {},
  ]; [var x[0]]
};

// Tuples
let _ : [var () -> (Int, Int)] = do { let x =
  [ func() : (Nat, Int) { bot() },
    func() : (Int, Nat) { bot() },
  ]; [var x[0]]
};
let _ : [var ((Nat, Nat)) -> ()] = do { let x =
  [ func(_ : (Nat, Int)) {},
    func(_ : (Int, Nat)) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : Nat { bot() },
    func() : ((Nat, Nat)) { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : Nat) {},
    func(_ : (Nat, Nat)) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : ((Nat, Nat)) { bot() },
    func() : ((Nat, Nat, Nat)) { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : (Nat, Nat)) {},
    func(_ : (Nat, Nat, Nat)) {},
  ]; [var x[0]]
};

// Objects
let _ : [var () -> {a : Int}] = do { let x =
  [ func() : {a : Nat; b : Nat} { bot() },
    func() : {a : Int; var c : Nat} { bot() },
  ]; [var x[0]]
};
let _ : [var {a : Nat; b : Nat; var c : Nat} -> ()] = do { let x =
  [ func(_ : {a : Nat; b : Nat}) {},
    func(_ : {a : Int; var c : Nat}) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : {a : Nat; b : Nat} { bot() },
    func() : {a : Nat; var b : Nat} { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : {a : Nat; b : Nat}) {},
    func(_ : {a : Nat; var b : Nat}) {},
  ]; [var x[0]]
};

// Variants
let _ : [var () -> {#a : Int; #b : Nat; #c : Nat}] = do { let x =
  [ func() : {#a : Nat; #b : Nat} { bot() },
    func() : {#a : Int; #c : Nat} { bot() },
  ]; [var x[0]]
};
let _ : [var {#a : Nat} -> ()] = do { let x =
  [ func(_ : {#a : Nat; #b : Nat}) {},
    func(_ : {#a : Int; #c : Nat}) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : {a : Nat} { bot() },
    func() : {#a : Nat} { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : {a : Nat}) {},
    func(_ : {#a : Nat}) {},
  ]; [var x[0]]
};

// Functions
let _ : [var () -> (<A, B <: A>(Nat, B) -> (Int, A))] = do { let x =
  [ func() : <A, B <: A>(Nat, A) -> (Int, A) { bot() },
    func() : <A, B <: A>(Int, B) -> (Nat, B) { bot() },
  ]; [var x[0]]
};
let _ : [var (<A, B <: A>(Int, A) -> (Nat, B)) -> ()] = do { let x =
  [ func(_ : <A, B <: A>(Nat, A) -> (Int, A)) {},
    func(_ : <A, B <: A>(Int, B) -> (Nat, B)) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : <A <: Nat>() -> () { bot() },
    func() : <A <: Int>() -> () { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : <A <: Int>() -> ()) {},
    func(_ : <A <: Nat>() -> ()) {},
  ]; [var x[0]]
};
let _ : [var () -> Any] = do { let x =
  [ func() : <A>() -> () { bot() },
    func() : <A, B>() -> () { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : <A>() -> ()) {},
    func(_ : <A, B>() -> ()) {},
  ]; [var x[0]]
};

// Abstract types
func f<A <: {a : Nat}, B <: {a : Int; b : Nat}, C <: A>() {
  let _ : [var () -> {a : Int}] = do { let x =
    [ func() : A { bot() },
      func() : B { bot() },
    ]; [var x[0]]
  };
  let _ : [var None -> ()] = do { let x =
    [ func(_ : A) {},
      func(_ : B) {},
    ]; [var x[0]]
  };

  let _ : [var () -> A] = do { let x =
    [ func() : A { bot() },
      func() : C { bot() },
    ]; [var x[0]]
  };
  let _ : [var C -> ()] = do { let x =
    [ func(_ : A) {},
      func(_ : C) {},
    ]; [var x[0]]
  };

  let _ : [var () -> {a : Int}] = do { let x =
    [ func() : B { bot() },
      func() : C { bot() },
    ]; [var x[0]]
  };
  let _ : [var None -> ()] = do { let x =
    [ func(_ : B) {},
      func(_ : C) {},
    ]; [var x[0]]
  };

  let _ : [var () -> {}] = do { let x =
    [ func() : A { bot() },
      func() : {b : Nat} { bot() },
    ]; [var x[0]]
  };
  let _ : [var None -> ()] = do { let x =
    [ func(_ : A) {},
      func(_ : {b : Nat}) {},
    ]; [var x[0]]
  };
  let _ : [var () -> Any] = do { let x =
    [ func() : A { bot() },
      func() : Nat { bot() },
    ]; [var x[0]]
  };
  let _ : [var None -> ()] = do { let x =
    [ func(_ : A) {},
      func(_ : Nat) {},
    ]; [var x[0]]
  };
};

// Recursive types
type A = {b : B};
type B = {a : A};
type C = {b : {a : C; c : C}};

let _ : [var () -> A] = do { let x =
  [ func() : A { bot() },
    func() : C { bot() },
  ]; [var x[0]]
};
let _ : [var C -> ()] = do { let x =
  [ func(_ : A) {},
    func(_ : C) {},
  ]; [var x[0]]
};

type D = {x : {x : D; y : Int}};
type E = {x : {x : {x : E}; y : Nat}; z : Int};
type lubDE =
  { x :
    { x :
      { x :
        { x :
          { x :
            { x : lubDE;
            };
          };
        };
      };
      y : Int;
    };
  };
type glbDE =
  { x :
    { x :
      { x :
        { x :
          { x :
            { x : glbDE;
              y : Int;
            };
            y : Nat;
          };
          y : Int;
          z : Int;
        };
      };
      y : Nat;
    };
    z : Int;
  };

let _ : [var () -> lubDE] = do { let x =
  [ func() : D { bot() },
    func() : E { bot() },
  ]; [var x[0]]
};
let _ : [var glbDE -> ()] = do { let x =
  [ func(_ : D) {},
    func(_ : E) {},
  ]; [var x[0]]
};

// Type members
class T() {
  public type T = Nat;
};
class U() {
  public type T = Int;
};

let _ : [var () -> T] = do { let x =
  [ func() : T { bot() },
    func() : T { bot() },
  ]; [var x[0]]
};
let _ : [var U -> ()] = do { let x =
  [ func(_ : U) {},
    func(_ : U) {},
  ]; [var x[0]]
};
let _ : [var () -> {}] = do { let x =
  [ func() : T { bot() },
    func() : U { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : T) {},
    func(_ : U) {},
  ]; [var x[0]]
};
let _ : [var () -> {}] = do { let x =
  [ func() : T { bot() },
    func() : {T : Nat} { bot() },
  ]; [var x[0]]
};
let _ : [var None -> ()] = do { let x =
  [ func(_ : T) {},
    func(_ : {T : Nat}) {},
  ]; [var x[0]]
};


// Intersection
do {
  let _ : [var Int and Nat] = [var] : [var Nat];
  let _ : [var {} and {a : Nat}] = [var] : [var {a : Nat}];
  let _ : [var {a : Nat} and {a : Int}] = [var] : [var {a : Nat}];
  let _ : [var {a : Nat} and {b : Nat}] = [var] : [var {a : Nat; b : Nat}];
  let _ : [var {#} and {#a : Int}] = [var] : [var {#}];
  let _ : [var {#a : Nat} and {#a : Int}] = [var] : [var {#a : Nat}];
  let _ : [var {#a : Nat} and {#b : Nat}] = [var] : [var {#}];
  let _ : [var [Nat] and [Int]] = [var] : [var [Nat]];
  let _ : [var [var Nat] and [var Int]] = [var] : [var None];
  let _ : [var [var Nat] and [Nat]] = [var] : [var None];
  let _ : [var ?Nat and ?Int] = [var] : [var ?Nat];
  let _ : [var () and {}] = [var] : [var None];
  let _ : [var (Nat, Int) and (Int, Nat)] = [var] : [var (Nat, Nat)];
  let _ : <A>[var A and A] -> () = func<A>(x : [var A]) {};
  let _ : <A, B>[var A and B] -> () = func<A, B>(x : [var None]) {};
  let _ : <A, B<:A>[var A and B] -> () = func<A, B<:A>(x : [var B]) {};
  let _ : <A, B<:A, C<:B>[var A and C] -> () = func<A, B<:A, C<:B>(x : [var C]) {};
  let _ : <A<:Nat, B<:Int>[var A and B] -> () = func<A<:Nat, B<:Int>(x : [var None]) {};
  let _ : [var <A, B<:A>(Nat, Int, A, B) -> (Nat, Int, A, B) and <A, B<:A>(Int, Nat, B, A) -> (Int, Nat, B, A)] = [var] : [var <A, B<:A>(Int, Int, A, A) -> (Nat, Nat, B, B)];
  let _ : [var <A<:Nat>() -> () and <A<:Int>() -> ()] = [var] : [var None];
  let _ : [var Nat and Any] = [var] : [var Nat];
  let _ : [var Nat and None] = [var] : [var None];
};

// Union
do {
  let _ : [var Int or Nat] = [var] : [var Int];
  let _ : [var {} or {a : Nat}] = [var] : [var {}];
  let _ : [var {a : Nat} or {a : Int}] = [var] : [var {a : Int}];
  let _ : [var {a : Nat} or {b : Nat}] = [var] : [var {}];
  let _ : [var {#} or {#a : Nat}] = [var] : [var {#a : Nat}];
  let _ : [var {#a : Nat} or {#a : Int}] = [var] : [var {#a : Int}];
  let _ : [var {#a : Nat} or {#b : Nat}] = [var] : [var {#a : Nat; #b : Nat}];
  let _ : [var [Nat] or [Int]] = [var] : [var [Int]];
  let _ : [var [var Nat] or [var Int]] = [var] : [var Any];
  let _ : [var [var Nat] or [Nat]] = [var] : [var Any];
  let _ : [var ?Nat and ?Int] = [var] : [var ?Nat];
  let _ : [var () or {}] = [var] : [var Any];
  let _ : [var (Nat, Int) or (Int, Nat)] = [var] : [var (Int, Int)];
  let _ : <A>[var A or A] -> () = func<A>(x : [var A]) {};
  let _ : <A, B>[var A or B] -> () = func<A, B>(x : [var Any]) {};
  let _ : <A, B<:A>[var A or B] -> () = func<A, B<:A>(x : [var A]) {};
  let _ : <A, B<:A, C<:B>[var A or C] -> () = func<A, B<:A, C<:B>(x : [var A]) {};
  let _ : <A<:Nat, B<:Int>[var A or B] -> () = func<A<:Nat, B<:Int>(x : [var Int]) {};
  let _ : [var <A, B<:A>(Nat, Int, A, B) -> (Nat, Int, A, B) or <A, B<:A>(Int, Nat, B, A) -> (Int, Nat, B, A)] = [var] : [var <A, B<:A>(Nat, Nat, B, B) -> (Int, Int, A, A)];
  let _ : [var <A<:Nat>() -> () or <A<:Int>() -> ()] = [var] : [var Any];
  let _ : [var Nat or Any] = [var] : [var Any];
  let _ : [var Nat or None] = [var] : [var Nat];
};

// Unrelated recursive types that mention type parameters
do {
  type L1<T> = {a : T; b : ?L1<T>; c : Nat};
  type L2<T> = {a : T; b : ?L2<T>; d : Nat};
  type Lub<T> = {a : T; b : ?Lub<T>};
  type Glb<T> = {a : T; b : ?Glb<T>; c : Nat; d : Nat};

  let _ : [var <T>L1<T> -> L1<T>] = do { let x =
    [ func<T>(_ : L1<T>) : L1<T> { bot() },
      func<T>(_ : L1<T>) : L1<T> { bot() },
    ]; [var x[0]]
  };
  let _ : [var <T>Glb<T> -> Lub<T>] = do { let x =
    [ func<T>(_ : L1<T>) : L1<T> { bot() },
      func<T>(_ : L2<T>) : L2<T> { bot() },
    ]; [var x[0]]
  };
  let _ : [var <T>L1<T> -> L1<T> and <T>L2<T> -> L2<T>] = [var] : [var <T>Lub<T> -> Glb<T>];
  let _ : [var <A, B>(A, B) -> <C>C -> Lub<(A, B, C)>] = [var] : [var <A, B>(A, B) -> <C>C -> L1<(A, B, C)> or <A, B>(A, B) -> <C>C -> L2<(A, B, C)>];

  func f<T>(x : L1<T> and L2<T>) : L1<T> or L2<T> { x };
  let _ : [var <T>Glb<T> -> Lub<T>] = [var f];

  type U<A, B> = L1<A> or L2<B>;
  let _ : [var U<Nat, Text>] = [var] : [var {a : Any; b : ?U<Nat, Text>}];

  // `A` occurs only in the bounds of `B` and `C`
  func g<A, B <: L1<A>, C <: L2<A>>(x : B or C) : Lub<A> { x };
  let _ : [var <A, B <: L1<A>, C <: L2<A>>Lub<A> -> Lub<A>] = [var g];
  func h<A, B <: L1<A> and L2<A>>(x : B) : Glb<A> { x };
  let _ : [var <A, B <: Glb<A>>B -> Glb<A>] = [var h];
};

// Constructors with bounded parameters, and types used before their definition
do {
  type N<T <: {a : Nat}> = {n : T};
  type L1<T <: {a : Nat}> = {a : N<T>; b : ?L1<T>; c : Nat};
  type L2<T <: {a : Nat}> = {a : N<T>; b : ?L2<T>; d : Nat};
  type U = L1<Later> or L2<Later>;
  type Later = {a : Nat; b : Text};
  func f(x : U) : N<Later> { x.a };
  func g<A <: {a : Nat}, B <: L1<A> or L2<A>>(x : B) : N<A> { x.a };
  ignore (f, g);

  class C(x : R<Nat>, y : R<Text>) { let xs = [x, y]; public func f() : Nat { xs.size() } };
  type R<T> = {a : T};
  ignore C;
};

// Recursive types with generic methods
do {
  type L1<T> = {a : T; b : <U>U -> L1<U>; c : Nat};
  type L2<T> = {a : T; b : <U>U -> L2<U>; d : Nat};
  type Lub<T> = {a : T; b : <U>U -> Lub<U>};
  type Glb<T> = {a : T; b : <U>U -> Glb<U>; c : Nat; d : Nat};

  let _ : [var Lub<Nat>] = [var] : [var L1<Nat> or L2<Nat>];
  let _ : [var Glb<Nat>] = [var] : [var L1<Nat> and L2<Nat>];
  func f(x : L1<Nat>, y : L2<Nat>) : [var Lub<Nat>] { let z = if true { x } else { y }; [var z] };
  let _ : [var <T>Glb<T> -> Lub<T>] = [var] : [var <T>L1<T> -> L1<T> or <T>L2<T> -> L2<T>];
  ignore(f);
};
do {
  // The inner `U` of `N1<U>` must not be confused with the outer one
  type M1<T> = {a : T; b : <U>U -> N1<U>; c : Nat};
  type N1<T> = {b : <U>(T, U) -> M1<U>; c : Nat};
  type M2<T> = {a : T; b : <U>U -> N2<U>; d : Nat};
  type N2<T> = {b : <U>(T, U) -> M2<U>; d : Nat};
  type MLub<T> = {a : T; b : <U>U -> NLub<U>};
  type NLub<T> = {b : <U>(T, U) -> MLub<U>};
  type MGlb<T> = {a : T; b : <U>U -> NGlb<U>; c : Nat; d : Nat};
  type NGlb<T> = {b : <U>(T, U) -> MGlb<U>; c : Nat; d : Nat};

  let _ : [var MLub<Nat>] = [var] : [var M1<Nat> or M2<Nat>];
  let _ : [var MGlb<Nat>] = [var] : [var M1<Nat> and M2<Nat>];
};
do {
  type L1<T> = {a : T; b : <U <: L1<Nat>, V>(L1<U>, V) -> <W>W -> L1<(U, V, W)>; c : Nat};
  type L2<T> = {a : T; b : <U <: L1<Nat>, V>(L2<U>, V) -> <W>W -> L2<(U, V, W)>; d : Nat};
  type Lub<T> = {a : T; b : <U <: L1<Nat>, V>(Glb<U>, V) -> <W>W -> Lub<(U, V, W)>};
  type Glb<T> = {a : T; b : <U <: L1<Nat>, V>(Lub<U>, V) -> <W>W -> Glb<(U, V, W)>; c : Nat; d : Nat};

  let _ : [var Lub<Nat>] = [var] : [var L1<Nat> or L2<Nat>];
  let _ : [var Glb<Nat>] = [var] : [var L1<Nat> and L2<Nat>];
};
do {
  type L1<T> = {b : <U>(T -> U) -> L1<U>; c : Nat};
  type L2<T> = {b : <U>(T -> U) -> L2<U>; d : Nat};
  type Lub<T> = {b : <U>(T -> U) -> Lub<U>};
  type Glb<T> = {b : <U>(T -> U) -> Glb<U>; c : Nat; d : Nat};

  let _ : [var Lub<Nat>] = [var] : [var L1<Nat> or L2<Nat>];
  let _ : [var Glb<Nat>] = [var] : [var L1<Nat> and L2<Nat>];
  func f<T>(x : L1<T>, y : L2<T>) : [var Lub<T>] { let z = switch 0 { case 0 { x }; case _ { y } }; [var z] };
  func pick<T>(x : T, _ : T) : T { x };
  func g(x : L1<Nat>, y : L2<Int>) : Lub<Int> { pick(x, y) };
  ignore (f, g)
};
do {
  // `T` occurs at alternating levels
  type M1<T> = {b : <U>(Any, U) -> (Any, N1<U>)};
  type N1<T> = {b : <U>(Any, U) -> (T, M1<U>)};
  type M2<T> = {b : <U>(T, U) -> (Any, N2<U>)};
  type N2<T> = {b : <U>(Any, U) -> (Any, M2<U>)};
  type MLub<T> = {b : <U>(T, U) -> (Any, NLub<U>)};
  type NLub<T> = {b : <U>(Any, U) -> (Any, MLub<U>)};

  let _ : [var MLub<Nat>] = [var] : [var M1<Nat> or M2<Nat>];
  func f(x : M1<Nat>, y : M2<Nat>) : [var MLub<Nat>] { let z = [x, y]; [var z[0]] };
  ignore(f)
};
