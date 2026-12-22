import { cyclesAvailable } = "mo:⛔";

actor {

   module Nat {
     public func id(self : Nat) : Nat { self };
     public func send(self : Nat, n : Nat) : async (Nat, Nat) { (self - n, cyclesAvailable()) };
     public func sendUnit(self : Nat, _ : ()) : async (Nat, Nat) { (self, cyclesAvailable()) };
     type SendUnit = (self : Nat, x : ()) -> async (Nat, Nat);
     public let sendAlias : SendUnit = sendUnit
   };

  public func go () : () {
     ignore (await (async 1)).id() == 1;
  };

  // The attribute must reach the callee
  public func parenthetical() : async () {
     assert (await (with cycles = 7) (3).send(1)) == (2, 7);
     assert (await (with cycles = 7) (3).sendUnit(())) == (3, 7);
     assert (await (with cycles = 7) (3).sendAlias(())) == (3, 7)
  };

  type Direct = shared (self : Nat, x : ()) -> async (Nat, Nat);
  public func direct(self : Nat, _x : ()) : async (Nat, Nat) { (self, cyclesAvailable()) };

  public func sharedAlias() : async () {
     let alias : Direct = direct;
     assert (await (3).alias(())) == (3, 0);
     assert (await (with cycles = 7) (3).alias(())) == (3, 7)
  }

}

//CALL ingress parenthetical "DIDL\x00\x00"
//CALL ingress sharedAlias "DIDL\x00\x00"
