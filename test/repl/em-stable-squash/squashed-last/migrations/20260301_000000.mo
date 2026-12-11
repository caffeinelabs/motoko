module {
  type Node = { title : Text; next : ?Node };
  public func migration(_ : {}) : {
    _a : Int;
    var _count : Nat;
    _currency : Text;
    _name : Text;
    _nodes : [Node];
    _notes : [Text]
  } {
    { _a = 1; var _count = 0; _currency = "USD"; _name = ""; _nodes = []; _notes = [] }
  }
}
