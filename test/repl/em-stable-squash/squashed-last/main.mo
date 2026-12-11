actor {
  type Node = { title : Text; next : ?Node };
  var _count : Nat;
  let _a : Int;
  let _notes : [Text];
  let _name : Text;
  let _nodes : [Node];
  let _currency : Text;
  public func bump() : async () { _count += 1 }
}
