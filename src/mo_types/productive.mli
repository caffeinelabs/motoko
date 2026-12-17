(* the subset of non-productive types in cs; with [~partial:true], for type
   definitions still being checked, constructors without a definition yet
   count as productive *)
val non_productive : ?partial:bool -> Type.ConSet.t -> Type.ConSet.t
