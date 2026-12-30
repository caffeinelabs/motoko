
actor Composites {

   func ok() {};

   // local async
   func f() : async () {
   };

   // local async*
   func s() : async* () {
   };

   // update
   public func m() : async() {
   };

   // oneway
   public func o() : () {
   };

   public composite query func cq() : async () {
     ok(); // allow local, non-async call
   };

   public query func q() : async () {
     ignore cq(); // reject composite call
   };

   public composite query func cqm() : async () {
     ignore m(); // reject update call
   };

   public composite query func cqo() : async () {
     o(); // reject oneway call
   };

   public composite query func cqf() : async () {
     ignore f(); // reject local async call
   };

   public composite query func cqs() : async () {
     ignore s(); // reject local async* call
   };

   public composite query func cqa() : async () {
     ignore async (); // reject anonymous async
   };

   public composite query func cqas() : async () {
     //ignore async* (); // odd syntax error!
     ignore async* {};
   };

   // bad update
   public func n() : async() {
      ignore cq(); // reject
   };

   // bad oneway
   public func p() : () {
      ignore cq(); // reject
      ignore async { cq() }; // reject
   };

   // bad query
   public query func r() : async () {
      ignore cq(); // reject
   };

   public query func rf() : async () {
      ignore f(); // reject local async call
   };

   public query func rs() : async () {
      ignore s(); // reject local async* call
   };

   // generic callees, with inferred type arguments
   module M {
     public func a<T>(self : T) : async () { ignore self };
     public func s<T>(self : T) : async* () { ignore self };
     public func sys<system, T>(self : T) { ignore self }
   };

   public composite query func cqga() : async () {
     ignore M.a(1) // reject local async call
   };

   public composite query func cqgs() : async () {
     ignore M.s(1) // reject local async* call
   };

   public composite query func cqgsys() : async () {
     M.sys(1) // reject call that needs `system`
   };

   public composite query func cqgd() : async () {
     ignore (1 : Nat).a() // reject contextual dot call
   };

   public query func qga() : async () {
     ignore M.a(1) // reject local async call
   };

   public func ga() : async () {
     await M.a(1); // allow
     await* M.s(1); // allow
     M.sys(1); // allow
     await (1 : Nat).a() // allow
   }

}
