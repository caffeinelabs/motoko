actor {

   module Nat {
     public func id(self : Nat) : Nat { self };
     public func send(self : Nat, n : Nat) : async Nat { self - n };
     public func sendUnit(self : Nat, _ : ()) : async Nat { self }
   };

  public func go () : () {
     ignore (await (async 1)).id() == 1;
  };

  public func parenthetical() : async () {
     assert (await (with timeout = 5) (3).send(1)) == 2;
     assert (await (with timeout = 5) (3).sendUnit(())) == 3
  }

}

//CALL ingress parenthetical "DIDL\x00\x00"
