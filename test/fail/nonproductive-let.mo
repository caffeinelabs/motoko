// A non-productive type definition is reported before an annotated `let`
// unfolds it; unfolding it would never terminate
type T = T;

let x : T = loop {};
