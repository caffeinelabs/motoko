module {
  type Node = { title : Text; next : ?Node };
  public func migration(_ : {}) : {
    _a : Nat;
    var _count : Nat;
    _name : Text;
    _nodes : [Node];
    _notes : [Text]
  } {
    { _a = 1; var _count = 0; _name = ""; _nodes = []; _notes = [] }
  }
}
