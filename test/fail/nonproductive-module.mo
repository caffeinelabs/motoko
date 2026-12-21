// A non-productive type definition in a nested module is reported before
// the module's own declarations unfold it
module M {
  public type T = T;
  public let x : T = loop {}
}
