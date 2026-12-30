// The function gets a `Nat`, so the identity function doesn't fit: it would return the `Nat` as a `Text`.
type P<T> = (T, <X>T -> X);
func cast<T>(p : P<T>) : Text { p.1<Text>(p.0) };
ignore cast((5, func<X>(x : X) : X { x }));
