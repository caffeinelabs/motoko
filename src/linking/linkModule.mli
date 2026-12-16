(* The arguments are:
   - optionally, a renumbering of the functions called in the base module's
     function bodies, which are linked as if renumbered by it first (its other
     references to functions are not renumbered)
   - the base module
   - the name of the library to link
   - the module containing that library
*)
exception LinkError of string
exception TooLargeDataSegments of string

val link : ?renumber_calls:(int32 -> int32) -> Wasm_exts.CustomModule.extended_module -> string -> Wasm_exts.CustomModule.extended_module -> Wasm_exts.CustomModule.extended_module
