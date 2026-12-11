module {
  type Node = { title : Text; next : ?Node };
  public func migration(_ : {}) : { _name : Text; _nodes : [Node] } {
    { _name = ""; _nodes = [] }
  }
}
