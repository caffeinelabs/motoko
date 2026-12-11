module {
  public func migration(old : { _a : Nat }) : { _a : Int; _currency : Text } {
    { _a = old._a; _currency = "USD" }
  }
}
