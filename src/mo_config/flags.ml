(* common flags for the moc compiler *)

module M = Map.Make(String)
module S = Set.Make(String)

type compile_mode = ICMode | WASIMode

type instruction_limits = {
  upgrade: Int64.t;
  update_call: Int64.t;
}

type error_format = Plain | Human | Json

type lint_level = Allow | Warn | Error

let error_format = ref Plain
let ai_errors = ref false
let all_libs = ref false
let trace = ref false
let verbose = ref false
let print_warnings = ref true
let warnings_are_errors = ref false
let print_depth = ref 2
let release_mode = ref false
let compile_mode = ref ICMode
let debug_info = ref false
let source_map = ref false
let await_lowering = ref true
let async_lowering = ref true
let dump_parse = ref false
let dump_tc = ref false
let dump_lowering = ref false
let check_ir = ref true
let package_urls : string M.t ref = ref M.empty
let implicit_package : string option ref = ref None
let actor_aliases : (string * string, string * string option) Either.t M.t ref = ref M.empty
let actor_idl_path : string option ref = ref None
(* 100 GiB, expressed in 64KiB pages (16384 pages per GiB) *)
let max_stable_pages_default = 100 * 16384
let max_stable_pages : int ref = ref max_stable_pages_default
let max_region_blocks_default = 32 * 1024 (* = the RTS block table size *)
let max_region_blocks : int ref = ref max_region_blocks_default
let measure_rts_stack = ref false
let pre_ref : string option ref = ref None
let post_ref : string option ref = ref None
let public_metadata_names : string list ref = ref []
let omit_metadata_names : string list ref = ref []
let compiled = ref false
let error_detail = ref 2
let error_recovery = ref false (* multiple syntax errors *)
let sanity = ref false
let force_gc = ref false
let global_timer = ref true
let ocaml_js = ref false
let js_project_root : string option ref = ref None
let use_stable_regions = ref false
let explicit_enhanced_orthogonal_persistence = ref false
let enhanced_migration : string option ref = ref None
(* Last deployed .most for the resume-point boundary check *)
let stable_baseline : string option ref = ref None
let full_migration_types = ref false
let share_code = ref false
let stabilization_instruction_limit_default = {
  upgrade = 180_000_000_000L; (* 200 billion limit with 10% reserve *)
  update_call = 18_000_000_000L; (* 20 billion limit with 10% reserve *)
}
let stabilization_instruction_limit = ref stabilization_instruction_limit_default
let stable_memory_access_limit_default =
  let gigabyte = Int64.of_int (1024 * 1024 * 1024) in {
  upgrade = Int64.mul 6L gigabyte; (* 8 GB limit with 2 GB reserves *)
  update_call = Int64.mul 1L gigabyte; (* 2 GB limit with 1 GB reserve *)
}
let stable_memory_access_limit = ref stable_memory_access_limit_default
let typechecker_combine_srcs = ref false (* useful for the language server *)
let blob_import_placeholders = ref false (* when enabled, blob:file imports resolve as empty blobs *)
let implicit_derivation_depth = ref 100
(* Admits the `actor*` grammar and its local-message typing rules. There is no lowering for
   `actor*` yet (see Pipeline.desugar_unit): `--check` may accept a well-typed program that
   uses it, but compiling one fails with M0279. *)
let experimental_local_actors = ref false
(* Where the parser first accepted `actor*` (a declaration, a type or a reference). When set,
   lowering refuses the whole compilation, since nothing lowers `actor*` yet. *)
let local_actor_seen : (string * int * int) option ref = ref None

let default_warning_levels = M.empty
  |> M.add "M0223" Allow (* don't report redundant instantions *)
  |> M.add "M0235" Allow (* don't deprecate for non-caffeine *)
  |> M.add "M0237" Allow (* don't report redundant explicit arguments *)
  |> M.add "M0268" (Error : lint_level) (* diverging from the deployed migration history is a deployment hazard *)
  |> M.add "M0278" (Error : lint_level) (* a skipped file in the migration directory never runs *)
  (* each of these silently miscompiles intent or traps at runtime *)
  |> M.add "M0005" (Error : lint_level) (* import case mismatch breaks on case-sensitive filesystems *)
  |> M.add "M0128" (Error : lint_level) (* system method name without `system` is never called *)
  |> M.add "M0145" (Error : lint_level) (* non-exhaustive pattern traps at runtime *)
  |> M.add "M0210" (Error : lint_level) (* misplaced parenthetical is dropped *)
  |> M.add "M0212" (Error : lint_level) (* unrecognised parenthetical attribute is dropped *)
  |> M.add "M0215" (Error : lint_level) (* unexpected record field is dropped, e.g. a typo in `{ r with ... }` *)
  |> M.add "M0222" (Error : lint_level) (* ignored `async*` never runs *)
  |> M.add "M0242" (Error : lint_level) (* implicit oneway hides failures from callers *)
  (* an inferred join to `Any` or meet to `None` yields an unusable type *)
  |> M.add "M0074" (Error : lint_level) (* array elements joined into `Any` *)
  |> M.add "M0081" (Error : lint_level) (* `if` branches joined into `Any` *)
  |> M.add "M0101" (Error : lint_level) (* `switch` branches joined into `Any` *)
  |> M.add "M0166" (Error : lint_level) (* type intersection collapses to `None` *)
  |> M.add "M0167" (Error : lint_level) (* type union collapses to `Any` *)
  |> M.add "M0276" (Error : lint_level) (* comparison at a single-valued type is constant *)

let warning_levels = ref default_warning_levels

let set_warning_level code level =
  warning_levels := M.add code level !warning_levels

let get_warning_level code =
  match M.find_opt code !warning_levels with
  | None -> Warn
  | Some level -> level

let is_warning_disabled code = get_warning_level code = Allow
let is_warning_enabled code = not (is_warning_disabled code)
