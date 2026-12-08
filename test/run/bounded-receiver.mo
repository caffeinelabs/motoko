import Prim "mo:⛔";

// Receivers whose type is a type parameter bounded by `Blob`, `Text` or an
// array type: lowering must pick the same primitive as for the bound itself,
// like the type checker does. Indexing a `B <: Blob` used to be lowered to
// array indexing (reading words at offset 8*i), the rest crashed `moc`.

type Bytes = Blob;

func blobAt<B <: Blob>(b : B, i : Nat) : Nat8 { b[i] };
func bytesAt<B <: Bytes>(b : B, i : Nat) : Nat8 { b[i] };
func blobSize<B <: Blob>(b : B) : Nat { b.size() };
func blobSum<B <: Blob>(b : B) : Nat {
  var n = 0;
  for x in b.values() { n += Prim.nat8ToNat(x) };
  n
};
func textSize<T <: Text>(t : T) : Nat { t.size() };
func textCount<T <: Text>(t : T) : Nat {
  var n = 0;
  for _ in t.chars() { n += 1 };
  n
};
func arraySize<A <: [Nat]>(a : A) : Nat { a.size() };
func arraySum<A <: [Nat]>(a : A) : Nat {
  var n = 0;
  for x in a.values() { n += x };
  n
};
func arrayAt<A <: [Nat]>(a : A, i : Nat) : Nat { a[i] };
func arraySet<A <: [var Nat]>(a : A, i : Nat, x : Nat) { a[i] := x };
func viaBound<B <: Blob, C <: B>(c : C, i : Nat) : Nat8 { c[i] };

let b : Blob = "\01\02\03\04\05\06\07\08\09\0a\0b\0c\0d\0e\0f\10";
Prim.debugPrint(debug_show(blobAt<Blob>(b, 0), blobAt<Blob>(b, 1), blobAt<Blob>(b, 15)));
Prim.debugPrint(debug_show(bytesAt<Blob>(b, 1)));
Prim.debugPrint(debug_show(blobSize<Blob>(b), blobSum<Blob>(b)));
Prim.debugPrint(debug_show(textSize<Text>("abc"), textCount<Text>("abc")));
Prim.debugPrint(debug_show(arraySize<[Nat]>([1, 2, 3]), arraySum<[Nat]>([1, 2, 3]), arrayAt<[Nat]>([1, 2, 3], 2)));
let m : [var Nat] = [var 1, 2, 3];
arraySet<[var Nat]>(m, 1, 42);
Prim.debugPrint(debug_show(m[1], viaBound<Blob, Blob>(b, 15)))
