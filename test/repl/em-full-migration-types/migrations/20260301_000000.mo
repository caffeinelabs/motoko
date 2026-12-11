module {
  public func migration(old : { total : Nat }) : { total : Int } {
    { total = old.total }
  }
}
