exception Code of Wasm.Source.region * string

(* [regions]: whether the phrases record their regions in the binary *)
val decode :
  ?regions:bool -> string -> string -> CustomModule.extended_module
  (* raises Code *)
