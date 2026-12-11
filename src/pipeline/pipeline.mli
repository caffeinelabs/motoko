open Mo_def
open Mo_config
open Mo_types
open Mo_frontend

module ResolveImport = Resolve_import

type no_region_parse_fn = string -> (Syntax.prog * string) Diag.result
type parse_fn = Source.region -> no_region_parse_fn

val parse_file: parse_fn
val parse_file_with_recovery: parse_fn

val parse_string: string -> no_region_parse_fn
val parse_string_with_recovery: string -> no_region_parse_fn

val print_deps: string -> unit

val check_files  : ?enable_recovery:bool -> string list -> unit Diag.result

val stable_compatible : string -> string -> unit Diag.result
val stable_squash : string -> string -> (string, string) result Diag.result

val generate_idl : string -> Idllib.Syntax.prog Diag.result

val initial_stat_env : Scope.scope
val chase_imports
  :  stable_baseline_sig:Type.stab_sig option
  -> parse_fn
  -> Scope.scope
  -> Resolve_import.resolved_imports
  -> (Syntax.lib list * Scope.scope) Diag.result

val run_file            : string -> unit option
val run_stdin_from_file : string -> Mo_values.Value.value option
val interpret_ir_file   : string -> unit option
val run_file_and_stdin  : string option -> unit option

type compile_result =
  (Idllib.Syntax.prog * Wasm_exts.CustomModule.extended_module) Diag.result

val compile_file : Flags.compile_mode -> string -> compile_result

val resolve_flags : is_main:bool -> base:string -> (* package_opt *) string option -> ResolveImport.flags
val resolved_import_name : Syntax.resolved_import Source.phrase -> string

(* For use in the language server *)

type scope_cache = Scope.t Type.Env.t

(* The libraries checked by this call, each once, in dependency order; an
   entry's dependencies may be missing when an earlier entry or the incoming
   cache already checked them. Per entry point: the program, its immediate
   imports, its own scope, and the scope it was checked in extended by its own
   scope *)
type load_result_cached =
    ( Syntax.lib list
    * (Syntax.prog * string list * Scope.t * Scope.t) list
    * scope_cache )
  Diag.result

val async_cap_of_prog : Syntax.prog -> Async_cap.async_cap

val load_progs_cached
  :  ?check_actors:bool
  -> ?enable_type_recovery:bool
  -> parse_fn
  -> string list
  -> Scope.t
  -> scope_cache
  -> load_result_cached

type load_result =
  (Syntax.lib list * Syntax.prog * Scope.scope) Diag.result

val load_prog : ?check_actors:bool -> parse_fn -> string -> Scope.scope -> load_result
