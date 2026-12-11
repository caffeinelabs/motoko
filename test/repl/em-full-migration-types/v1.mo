actor {
  var count : Int;
  let name : Text;
  let total : Nat;
  public func bump() : async Text { count += 1; debug_show (count, name, total) }
}
