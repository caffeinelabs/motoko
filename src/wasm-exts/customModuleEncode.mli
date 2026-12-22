(* Returns the source map (JSON) and the binary module. The source map is
   only built when [source_map] is set; otherwise it is empty. *)
val encode : ?source_map:bool -> CustomModule.extended_module -> string * string
