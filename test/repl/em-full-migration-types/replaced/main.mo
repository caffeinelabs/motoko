actor {
  var count : Nat;
  let name : Text;
  let total : Int;
  public func bump() : async Text { count += 1; debug_show (count, name, total) }
}
