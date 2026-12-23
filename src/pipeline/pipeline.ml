open Mo_def
open Mo_frontend
open Mo_types
open Mo_values
open Mo_interpreter
open Ir_def
open Ir_interpreter
open Ir_passes
open Mo_config
open Source

open Printf

module ResolveImport = Resolve_import

type stat_env = Scope.t
type dyn_env = Interpret.scope
type env = stat_env * dyn_env


(* Diagnostics *)

let phase heading name =
  if !Flags.verbose then printf "-- %s %s:\n%!" heading name

let print_ce =
  Type.ConSet.iter (fun c ->
    let eq, params, typ = Type.pps_of_kind (Cons.kind c) in
    Format.printf "@[<hv 2>type %s%a %s@ %a@]@."
      (Type.string_of_con c)
      params ()
      eq
      typ ()
  )

let print_stat_ve =
  Type.Env.iter (fun x (t, _, _) ->
    let t' = Type.as_immut t in
    Format.printf "@[<hv 2>%s %s :@ %a@]@."
      (if t == t' then "let" else "var") x
      Type.pp_typ t'
  )

let print_dyn_ve scope =
  Value.Env.iter (fun x d ->
    let open Type in
    let (t, _, _) = Env.find x scope.Scope.val_env in
    let t' = as_immut t in
    match normalize t' with
    | Obj (Module, fs, _) ->
      Format.printf "@[<hv 2>%s %s : module {...}@]@."
        (if t == t' then "let" else "var") x
    | _ ->
      Format.printf "@[<hv 2>%s %s :@ %a =@ %a@]@."
        (if t == t' then "let" else "var") x
        Type.pp_typ t'
        (Value.pp_def !Flags.print_depth) (t', d)
  )

let print_scope senv scope dve =
  print_ce scope.Scope.con_env;
  print_dyn_ve senv dve

let print_val _senv t v =
  Format.printf "@[<hv 2>%a :@ %a@]@."
    (Value.pp_val !Flags.print_depth) (t, v)
    Type.pp_typ t


(* Dumping *)

let dump_prog flag prog =
    if !flag then
      Wasm.Sexpr.print 80 (Arrange.prog prog)

let dump_ir flag prog_ir =
    if !flag then
      Wasm.Sexpr.print 80 (Arrange_ir.prog prog_ir)


(* Parsing *)

type rel_path = string

type parse_result = (Syntax.prog * rel_path) Diag.result

type no_region_parse_fn = string -> parse_result
type parse_fn = region -> no_region_parse_fn

let generic_parse_with ?(recovery=false) mode lexer parser name : _ Diag.result =
  phase "Parsing" name;
  let open Diag.Syntax in
  lexer.Lexing.lex_curr_p <-
    {lexer.Lexing.lex_curr_p with Lexing.pos_fname = name};
  (* a back door to enable the `prim` syntax, for our test suite *)
  let tokenizer, triv_table = Lexer.tokenizer mode lexer in
  let* mk_syntax =
    try
      Parser_lib.triv_table := triv_table;
      Parsing.parse ~recovery mode (!Flags.error_detail) (parser lexer.Lexing.lex_curr_p) tokenizer lexer
    with Lexer.Error (at, msg) -> Diag.error at"M0002" "syntax" msg
  in
  let phrase = mk_syntax name in
  Diag.return phrase

let parse_with ?(recovery=false) mode lexer parser name : Syntax.prog Diag.result =
  let open Diag.Syntax in
  let* prog = generic_parse_with ~recovery mode lexer parser name in
  dump_prog Flags.dump_parse prog;
  Diag.return prog

let parse_string' ?(recovery=false) mode name s : parse_result =
  let open Diag.Syntax in
  let lexer = Lexing.from_string s in
  let parse = Parser.Incremental.parse_prog in
  let* prog = parse_with ~recovery mode lexer parse name in
  Diag.return (prog, name)

let parse_string = parse_string' Lexer.mode
let parse_string_with_recovery = parse_string' ~recovery:true Lexer.mode

let parse_file' ?(recovery=false) mode at filename : (Syntax.prog * rel_path) Diag.result =
  let ic, messages = Lib.FilePath.open_in filename in
  Diag.finally (fun () -> close_in ic) (
    let open Diag.Syntax in
    let* _ =
      Diag.traverse_
        (Diag.warn at "M0005" "import")
        messages in
    let lexer = Lexing.from_channel ic in
    let parse = Parser.Incremental.parse_prog in
    let* prog = parse_with ~recovery mode lexer parse filename in
    Diag.return (prog, filename)
  )

let parse_file = parse_file' Lexer.mode
let parse_file_with_recovery = parse_file' ~recovery:true Lexer.mode

(* Import file name resolution *)

type resolve_result = (Syntax.prog * ResolveImport.resolved_imports) Diag.result

let resolve_flags ~is_main ~base pkg_opt =
  let resolve_path_flag flag =
    if not is_main then !flag else
    !flag |> Option.map (fun p ->
      (* moc.js has no real CWD; resolve relative flag paths against the project root set via setProjectRoot *)
      match !Flags.js_project_root with
      | Some root when Filename.is_relative p ->
        let p = Filename.concat root p |> Lib.FilePath.normalise in
        flag := Some p; p
      | _ -> p)
  in
  ResolveImport.{
    package_urls = !Flags.package_urls;
    actor_aliases = !Flags.actor_aliases;
    actor_idl_path = resolve_path_flag Flags.actor_idl_path;
    include_all_libs = pkg_opt = None && Flags.(!all_libs || !ai_errors || Option.is_some !implicit_package);
    enhanced_migration = if is_main then resolve_path_flag Flags.enhanced_migration else None;
  }

let resolve_prog (prog, base) : resolve_result =
  Diag.map
    (fun libs -> (prog, libs))
    (ResolveImport.resolve
       (resolve_flags ~is_main:true ~base None)
       prog base)


(* Printing dependency information *)

let print_deps (file : string) : unit =
  let (prog, _) =  Diag.run (parse_file no_region file) in
  let imports = Diag.run (ResolveImport.collect_imports prog file) in
  List.iter (fun (url, path) ->
      if String.starts_with ~prefix:"blob:" url then () else
      match path with
      | None -> Printf.printf "%s\n" url
      | Some path -> Printf.printf "%s %s\n" url path
    ) imports

(* Checking *)

let async_cap_of_prog prog =
  let open Syntax in
  let open Source in
  match (CompUnit.comp_unit_of_prog false prog).it.body.it with
  | ActorClassU _ -> Async_cap.NullCap
  | ActorU _ -> Async_cap.initial_cap()
  | MixinU _ -> Async_cap.initial_cap()
  | ModuleU _ -> assert false
  | ProgU _ ->
     if !Flags.compiled then
       Async_cap.NullCap
     else
       Async_cap.initial_cap()

let infer_prog
    ?(enable_type_recovery=false)
    ~stable_baseline_sig
    pkg_opt
    senv
    async_cap
    prog : (Type.typ * Scope.scope) Diag.result =
  let filename = prog.note.Syntax.filename in
  phase "Checking" filename;
  Cons.with_scope filename (fun () ->
    let r = Typing.infer_prog ~enable_type_recovery ~stable_baseline_sig pkg_opt senv async_cap prog in
    if !Flags.trace && !Flags.verbose then begin
      match r with
      | Ok ((_, scope), _) ->
        print_ce scope.Scope.con_env;
        print_stat_ve scope.Scope.val_env;
        dump_prog Flags.dump_tc prog;
      | Error _ -> ()
    end;
    phase "Definedness" filename;
    let open Diag.Syntax in
    let* t_sscope = r in
    let* () = Definedness.check_prog prog in
    Diag.return t_sscope)

let check_lib ~stable_baseline_sig senv pkg_opt lib : Scope.scope Diag.result =
  let filename = lib.note.Syntax.filename in
  Cons.with_scope filename (fun () ->
    phase "Checking" (Filename.basename filename);
    let open Diag.Syntax in
    let* sscope = Typing.check_lib ~stable_baseline_sig senv pkg_opt lib in
    phase "Definedness" (Filename.basename filename);
    let* () = Definedness.check_lib lib in
    Diag.return sscope)

let lib_of_prog f prog : Syntax.lib  =
  let lib = CompUnit.comp_unit_of_prog true prog in
  { lib with note = { lib.note with Syntax.filename = f } }

(* Prelude and internals *)

let builtin_error phase what (msgs : Diag.messages) =
  Printf.eprintf "%s %s failed\n" phase what;
  Diag.print_messages msgs;
  exit 1

let check_builtin what src senv0 : Syntax.prog * stat_env =
  let lexer = Lexing.from_string src in
  let parse = Parser.Incremental.parse_prog in
  match parse_with Lexer.mode_priv lexer parse what with
  | Error es -> builtin_error "parsing" what es
  | Ok (prog, _ws) ->
    match infer_prog ~stable_baseline_sig:None senv0 None Async_cap.NullCap prog with
    | Error es -> builtin_error "checking" what es
    | Ok ((_t, sscope), _ws) ->
      let senv1 = Scope.adjoin senv0 sscope in
      prog, senv1

let prelude, initial_stat_env0 =
  check_builtin "prelude" Prelude.prelude Typing.initial_scope
let internals, initial_stat_env =
  check_builtin "internals" Prelude.internals initial_stat_env0

(* Stable compatibility *)


let parse_stab_sig s name  =
  let open Diag.Syntax in
  let mode = Lexer.{privileged = false} in
  let lexer = Lexing.from_string s in
  let parse = Parser.Incremental.parse_stab_sig in
  let* sig_ = generic_parse_with mode lexer parse name in
  Diag.return sig_

let parse_stab_sig_from_file filename : Syntax.stab_sig Diag.result =
  let ic = Stdlib.open_in filename in
  Diag.finally (fun () -> close_in ic) (
    let open Diag.Syntax in
    let mode = Lexer.{privileged = false} in
    let lexer = Lexing.from_channel ic in
    let parse = Parser.Incremental.parse_stab_sig in
    let* sig_ = generic_parse_with mode lexer parse filename in
    Diag.return sig_
  )

let load_stab_sig path : Type.stab_sig Diag.result =
  let open Diag.Syntax in
  let* p = parse_stab_sig_from_file path in
  Cons.with_scope p.note.Syntax.filename (fun () ->
    Typing.check_stab_sig initial_stat_env0 p)

let stable_compatible pre post : unit Diag.result =
  let open Diag.Syntax in
  let* s1 = load_stab_sig pre in
  let* s2 = load_stab_sig post in
  Stability.match_stab_sig s1 s2

(* basic sanity checking of emitted stable signatures *)
let validate_stab_sig s : unit Diag.result =
  let open Diag.Syntax in
  (*  Printf.printf "stable sig %s" s; *)
  let name = "stable-types" in
  Cons.with_scope name (fun () ->
    let* p1 = parse_stab_sig s name in
    let* p2 = parse_stab_sig s name in
    let* s1 = Typing.check_stab_sig initial_stat_env0 p1 in
    let* s2 = Typing.check_stab_sig initial_stat_env0 p2 in
    Type.(match s1, s2 with
    | Single s1, Single s2 ->
      (* check we can self-upgrade *)
      Stability.match_stab_sig (Single s1) (Single s2)
    | PrePost (pre1, post1), PrePost (pre2, post2) ->
      (* check we can at least self-upgrade,
         with a possibly different or no migration function *)
       Stability.match_stab_sig (Single post1) (Single post2)
    | Multi {chain=c1; post=post1}, Multi {chain=c2;post=post2} ->
      (* check we can at least self-upgrade,
         with a possibly different or no migration function *)
      Stability.match_stab_sig (Single post1) (Single post2)
    | _, _ -> assert false))

(* Load --stable-baseline .most for the resume-point boundary check (match_stab_em_fields). *)
let load_stable_baseline () : Type.stab_sig option Diag.result =
  let open Diag.Syntax in
  match !Flags.stable_baseline, !Flags.enhanced_migration with
  | None, _ | _, None -> Diag.return None
  | Some path, Some _ ->
    let* s = load_stab_sig path in
    Diag.return (Some s)

(* The prim module *)

let prim_name = "prim"

let prim_error phase (msgs : Diag.messages) =
  Printf.eprintf "%s prim failed\n" phase;
  Diag.print_messages msgs;
  exit 1

let check_prim () : Syntax.lib * stat_env =
  let lexer = Lexing.from_string (Prelude.prim_module ~local_actors:!Flags.experimental_local_actors ~timers:!Flags.global_timer ()) in
  let parse = Parser.Incremental.parse_prog in
  match parse_with Lexer.mode_priv lexer parse prim_name with
  | Error es -> prim_error "parsing" es
  | Ok (prog, _ws) ->
    let open Syntax in
    let open Source in
    let senv0 = initial_stat_env in
    (* Propagate deprecations *)
    let fs = List.map (fun d ->
      let trivia = Trivia.find_trivia prog.note.trivia d.at in
      let depr = Trivia.deprecated_of_trivia_info trivia in
      {vis = Public depr @@ no_region; dec = d; stab = None} @@ d.at) prog.it
    in
    let body = {it = ModuleU (None, fs); at = no_region; note = empty_typ_note} in
    let lib = {
      it = { imports = []; body };
      at = no_region;
      note = { filename = "@prim"; trivia = Trivia.empty_triv_table }
    } in
    match check_lib ~stable_baseline_sig:None senv0 None lib with
    | Error es -> prim_error "checking" es
    | Ok (sscope, _ws) ->
      let senv1 = Scope.adjoin senv0 sscope in
      lib, senv1

(* Imported file loading *)

(*
Loading a file (or string) implies lexing, parsing, resolving imports to
libraries, and typechecking.
The resulting prog is typechecked.
The Typing.scope field in load_result is the accumulated scope.
When we load a declaration (i.e from the REPL), we also care about the type
and the newly added scopes, so these are returned separately.
*)

type scope_cache = Scope.t Type.Env.t

type load_result_cached =
    ( Syntax.lib list
    * (Syntax.prog * string list * Scope.t * Scope.t) list
    * scope_cache ) Diag.result

type load_result =
  (Syntax.lib list * Syntax.prog * Scope.scope) Diag.result

type load_decl_result =
  (Syntax.lib list * Syntax.prog * Scope.scope * Type.typ * Scope.scope) Diag.result

let resolved_import_name ri = Syntax.lib_key_of_resolved_import ri.it

let chase_imports_shared ~stable_baseline_sig parsefn senv0 imports cache failed
    : (Syntax.lib list * Scope.scope) Diag.result
  =
  (*
  This function loads and type-checks the files given in `imports`,
  including any further dependencies.

  The resulting `Syntax.libraries` list is in dependency order. To achieve this,
  the function go below does an depth-first traversal of the import DAG.
  * To detected illegal cycles, pending is a set of filenames that we started
    processing, but did not add yet.
  * To avoid duplicates, i.e. load each file at most once, we check the
    senv.
  * We accumulate the resulting libraries in reverse order, for O(1) appending.
  * `cache` holds the scopes of already checked libraries and `failed` the
    libraries that did not check. Both outlive the call, so several entry
    points check each library at most once and report its errors once.
  *)

  let open Diag.Syntax in

  let open ResolveImport.S in
  let pending = ref empty in
  let senv = ref senv0 in
  let libs = ref [] in
  let resolve = ResolveImport.resolver () in

  let rec go_cached pkg_opt ri =
    let ri_name = resolved_import_name ri in
    match Type.Env.find_opt ri_name !cache with
    | None -> Cons.with_scope ri_name (fun () -> go pkg_opt ri)
    | Some sscope ->
      senv := Scope.adjoin !senv sscope;
      Diag.return ()
  and go pkg_opt ri =
    let it = ri.it in
    let ri_name = resolved_import_name ri in
    match it with
    | Syntax.PrimPath ->
      (* a bit of a hack, lib_env should key on resolved_import *)
      if Type.Env.mem "@prim" !senv.Scope.lib_env then
        Diag.return ()
      else
        let lib, sscope = check_prim () in
        libs := lib :: !libs; (* NB: Conceptually an append *)
        senv := Scope.adjoin !senv sscope;
        cache := Type.Env.add ri_name sscope !cache;
        Diag.return ()
    | Syntax.Unresolved -> assert false
    | Syntax.(LibPath {path = f; package = lib_pkg_opt}) ->
      if Type.Env.mem f !senv.Scope.lib_env then
        Diag.return ()
      else if mem it !failed then
        (* already reported *)
        Stdlib.Error []
      else if mem it !pending then
        Diag.error
          ri.at
          "M0003"
          "import"
          (Printf.sprintf "file %s must not depend on itself" f)
      else begin
        pending := add it !pending;
        let r =
          let* prog, base = parsefn ri.at f in
          let* () = Static.prog prog in
          let cur_pkg_opt = if lib_pkg_opt <> None then lib_pkg_opt else pkg_opt in
          let* more_imports = resolve (resolve_flags ~is_main:false ~base cur_pkg_opt) prog base in
          let* () = go_set cur_pkg_opt more_imports in
          let lib = lib_of_prog f prog in
          let* sscope = check_lib ~stable_baseline_sig !senv cur_pkg_opt lib in
          libs := lib :: !libs; (* NB: Conceptually an append *)
          senv := Scope.adjoin !senv sscope;
          cache := Type.Env.add ri_name sscope !cache;
          Diag.return ()
        in
        pending := remove it !pending;
        if Result.is_error r then failed := add it !failed;
        r
      end
    | Syntax.ImportedValuePath full_path ->
      let sscope = Scope.lib ~package:None full_path Type.blob in
      senv := Scope.adjoin !senv sscope;
      Diag.return ()
    | Syntax.(IDLPath (f, _) | IDLTypesPath f) ->
      let types_only = match it with Syntax.IDLTypesPath _ -> true | _ -> false in
      if Type.Env.mem ri_name !senv.Scope.lib_env then
        Diag.return ()
      else
      (* TODO: [Idllib.Pipeline.check_file] will perform a similar pipeline,
         going recursively through imports of the IDL path to parse and
         typecheck them. We should extend the cache system to it as well. *)
      let* prog, idl_scope, actor_opt = Idllib.Pipeline.check_file f in
      let local_type_ids =
        let Idllib.Syntax.{ decs; _ } = prog.it in
        List.filter_map (fun (d : Idllib.Syntax.dec) ->
          match d.it with
          | Idllib.Syntax.TypD (id, _) -> Some id.it
          | _ -> None) decs
      in
      if actor_opt = None then
        Diag.error
          ri.at
          "M0004"
          "import"
          (Printf.sprintf "file %s does not define a service" f)
      else if types_only && List.mem "Self" local_type_ids then
        Diag.error
          ri.at
          "M0004"
          "import"
          (Printf.sprintf "file %s declares type Self, which is reserved for the imported service type" f)
      else
        let check =
          if types_only
          then Mo_idl.Idl_to_mo.check_prog_types_only local_type_ids
          else Mo_idl.Idl_to_mo.check_prog
        in
        match check idl_scope actor_opt with
        | exception Idllib.Exception.UnsupportedCandidFeature error_message ->
          Stdlib.Error [
            Diag.error_message
              ri.at
              "M0153"
              "import"
              (Printf.sprintf "file %s uses Candid types without corresponding Motoko type" f);
            error_message ]
        | actor ->
          let sscope = Scope.lib ~package:None ri_name actor in
          senv := Scope.adjoin !senv sscope;
          cache := Type.Env.add ri_name sscope !cache;
          Diag.return ()
  and go_set pkg_opt todo = Diag.traverse_ (go_cached pkg_opt) todo
  in
  Diag.map (fun () -> List.rev !libs, !senv) (go_set None imports)

let chase_imports ~stable_baseline_sig parsefn senv0 imports : (Syntax.lib list * Scope.scope) Diag.result =
  chase_imports_shared ~stable_baseline_sig parsefn senv0 imports
    (ref Type.Env.empty) (ref ResolveImport.S.empty)

(* Loads one entry point: parses it, loads its imports, and checks it in a
   scope holding only the libraries it imports. *)
let load_entry ?check_actors ~enable_type_recovery ~stable_baseline_sig
    parsefn senv0 cache failed file =
  let open Diag.Syntax in
  let* parsed = parsefn no_region file in
  let* prog, rims = resolve_prog parsed in
  (* `public actor* class` facades, rewritten before ANY typing
     (Typing.check_actors runs first and would see the unrewritten class); the pass's own
     diagnostics ride out with the typechecker's. A no-op without --experimental-local-actors. *)
  let prog, facade_msgs = Local_facades.rewrite_prog prog in
  let with_facades r = match facade_msgs, r with
    | [], _ -> r
    | ms, Ok (_, ws) -> Error (ms @ ws)
    | ms, Error es -> Error (ms @ es) in
  let* libs, senv =
    chase_imports_shared ~stable_baseline_sig parsefn senv0 rims cache failed
  in
  let* () = Typing.check_actors ?check_actors senv prog in
  (* [infer_prog] seems to annotate the AST with types by mutating some of its
     nodes, therefore, we always run the type checker for programs. *)
  let async_cap = async_cap_of_prog prog in
  let* _t, sscope =
    with_facades (infer_prog ~enable_type_recovery ~stable_baseline_sig senv None async_cap prog)
  in
  let imports = List.map resolved_import_name rims in
  Diag.return (libs, (prog, imports, sscope, Scope.adjoin senv sscope))

(* Loads several independent entry points, e.g. for checking all files of a
   project. A failing entry does not stop the others. A file that is both an
   entry and imported is checked twice, so an entry drops the messages an
   earlier entry already reported. *)
let load_progs_cached
    ?check_actors
    ?(enable_type_recovery=false)
    parsefn
    files
    senv
    scope_cache : load_result_cached =
  let open Diag.Syntax in
  let* stable_baseline_sig = load_stable_baseline () in
  let cache = ref scope_cache in
  let failed = ref ResolveImport.S.empty in
  let reported = Hashtbl.create 16 in
  let fresh msgs =
    let msgs = List.filter (fun m -> not (Hashtbl.mem reported m)) msgs in
    List.iter (fun m -> Hashtbl.replace reported m ()) msgs;
    msgs
  in
  let ok, libs, entries, msgs =
    Lib.FilePath.with_dir_cache (fun () ->
      List.fold_left (fun (ok, libs, entries, msgs) file ->
        match
          load_entry ?check_actors ~enable_type_recovery ~stable_baseline_sig
            parsefn senv cache failed file
        with
        | Ok ((libs', entry), msgs') -> ok, libs' :: libs, entry :: entries, fresh msgs' :: msgs
        | Error msgs' -> false, libs, entries, fresh msgs' :: msgs)
        (true, [], [], []) files)
  in
  let msgs = List.concat (List.rev msgs) in
  if ok
  then Ok ((List.concat (List.rev libs), List.rev entries, !cache), msgs)
  else Error msgs

let load_prog ?check_actors parsefn file senv : load_result =
  let open Diag.Syntax in
  let* libs, entries, _cache =
    load_progs_cached ?check_actors parsefn [file] senv Type.Env.empty
  in
  match entries with
  | [prog, _imports, _sscope, senv] -> Diag.return (libs, prog, senv)
  | _ -> assert false

let load_decl parse_one senv : load_decl_result =
  let open Diag.Syntax in
  let* parsed = parse_one in
  let* prog, libs = resolve_prog parsed in
  let* stable_baseline_sig = load_stable_baseline () in
  let* libs, senv' =
    Lib.FilePath.with_dir_cache (fun () ->
      chase_imports ~stable_baseline_sig parse_file senv libs)
  in
  let* t, sscope = infer_prog ~stable_baseline_sig senv' (Some "<toplevel>") (Async_cap.(AwaitCap top_cap)) prog in
  let senv'' = Scope.adjoin senv' sscope in
  Diag.return (libs, prog, senv'', t, sscope)


(* Interpretation (Source) *)

let interpret_prog denv prog : (Value.value * Interpret.scope) option =
  let open Interpret in
  let filename = prog.note.Syntax.filename in
  phase "Interpreting" filename;
  Cons.with_scope filename (fun () ->
    let flags = { trace = !Flags.trace; print_depth = !Flags.print_depth } in
    Interpret.interpret_prog flags denv prog)

let rec interpret_libs denv libs : Interpret.scope =
  let open Interpret in
  match libs with
  | [] -> denv
  | lib::libs' ->
    let filename = lib.note.Syntax.filename in
    phase "Interpreting" (Filename.basename filename);
    let flags = { trace = !Flags.trace; print_depth = !Flags.print_depth } in
    let dscope =
      Cons.with_scope filename (fun () -> interpret_lib flags denv lib)
    in
    let denv' = adjoin_scope denv dscope in
    interpret_libs denv' libs'

let interpret_file (senv0, denv0) file : (Scope.scope * Interpret.scope) option =
  let open Lib.Option.Syntax in
  let* libs, prog, senv1 = Diag.flush_messages (load_prog parse_file file senv0) in
  let denv1 = interpret_libs denv0 libs in
  let* _v, dscope = interpret_prog denv1 prog in
  Some (senv1, Interpret.adjoin_scope denv1 dscope)

let run_builtin prog denv : dyn_env =
  match interpret_prog denv prog with
  | None -> builtin_error "initializing" prog.note.Syntax.filename []
  | Some (_v, dscope) ->
    Interpret.adjoin_scope denv dscope

let initial_dyn_env = run_builtin internals (run_builtin prelude Interpret.empty_scope)

let initial_env = (initial_stat_env, initial_dyn_env)


(* Only checking *)

type check_result = unit Diag.result

(* Each file is checked in its own scope, sharing the checked imports *)
let check_files ?(enable_recovery=false) files : check_result =
  let parsefn = if enable_recovery
    then parse_file_with_recovery
    else parse_file
  in
  Diag.map ignore (load_progs_cached parsefn files initial_stat_env Type.Env.empty)

(* Generate IDL *)

let generate_idl file : Idllib.Syntax.prog Diag.result =
  let open Diag.Syntax in
  let* _libs, prog, senv = load_prog ~check_actors:true parse_file file initial_stat_env in
  Diag.return (Mo_idl.Mo_to_idl.prog (prog, senv))

(* Running *)

let run_file file : unit option =
  Option.map ignore (interpret_file initial_env file)

(* Interactively *)

let continuing = ref false

let lexer_stdin buf len =
  let prompt = if !continuing then "  " else "> " in
  printf "%s" prompt; flush_all ();
  continuing := true;
  let rec loop i =
    if i = len then i else
    let ch = input_char stdin in
    Bytes.set buf i ch;
    if ch = '\n' then i + 1 else loop (i + 1)
  in loop 0

let parse_lexer lexer : parse_result =
  let open Lexing in
  if lexer.lex_curr_pos >= lexer.lex_buffer_len - 1 then continuing := false;
  match parse_with Lexer.mode lexer Parser.Incremental.parse_prog_interactive "stdin" with
  | Error es ->
    Lexing.flush_input lexer;
    (* Reset beginning-of-line, too, to sync consecutive positions. *)
    lexer.lex_curr_p <- {lexer.lex_curr_p with pos_bol = 0};
    Error es
  | Ok (prog, ws) -> Ok ((prog, Filename.current_dir_name), ws)

let is_exp dec = match dec.it with Syntax.ExpD _ -> true | _ -> false

let output_scope (senv, _) t v sscope dscope =
  print_scope senv sscope dscope.Interpret.val_env;
  if v <> Value.unit then print_val senv t v

let run_stdin lexer (senv, denv) : env option =
  match Diag.flush_messages (load_decl (parse_lexer lexer) senv) with
  | None ->
    if !Flags.verbose then printf "\n";
    None
  | Some (libs, prog, senv', t, sscope) ->
    let denv' = interpret_libs denv libs in
    match interpret_prog denv' prog with
    | None ->
      if !Flags.verbose then printf "\n";
      None
    | Some (v, dscope) ->
      phase "Finished" "stdin";
      let denv' = Interpret.adjoin_scope denv dscope in
      let env' = (senv', denv') in
      (* TBR: hack *)
      let t', v' =
        if Option.fold ~none:false ~some:is_exp (Lib.List.last_opt prog.it)
        then t, v
        else Type.unit, Value.unit
      in
      output_scope env' t' v' sscope dscope;
      if !Flags.verbose then printf "\n";
      Some env'

let run_stdin_from_file file : Value.value option =
  let open Lib.Option.Syntax in
  let (senv, denv) = initial_env in
  let* (libs, prog, senv', t, sscope) =
    Diag.flush_messages (Lib.FilePath.with_dir_cache (fun () ->
      load_decl (parse_file no_region file) senv)) in
  let denv' = interpret_libs denv libs in
  let* (v, dscope) = interpret_prog denv' prog in
  print_val senv t v;
  Some v

let run_file_and_stdin file_opt =
  let open Lib.Option.Syntax in
  let lexer = Lexing.from_function lexer_stdin in
  let* env = match file_opt with
    | None -> Some initial_env
    | Some file -> interpret_file initial_env file
  in
  let rec loop env = loop (Lib.Option.get (run_stdin lexer env) env) in
  try loop env with End_of_file ->
    printf "\n%!";
    Some ()

(* Desugaring *)

(* --experimental-local-actors admits `actor*` through type-checking (see Type.LocalActor),
   so a well-typed program using it can reach here -- `--check` accepts it (that codepath
   never calls desugar_unit), but there is no lowering for `actor*` yet (turning it into
   ordinary code needs captures, a receiver, Candid transport, persistent state and a
   registry of instances). Reject cleanly here,
   before Lowering.Desugar ever pattern-matches on Type.LocalActor and hits
   the `assert false` its `T.Memory | T.Mixin` cases already use for sorts
   desugar cannot produce. *)
let find_local_actor_sort (decs : Syntax.dec list) : Source.region option =
  let open Syntax in
  let found = ref None in
  let note (s : Syntax.obj_sort) =
    if !found = None && s.it = Type.LocalActor then found := Some s.at
  in
  let check_exp e = (match e.it with ObjBlockE (_, s, _, _) -> note s | _ -> ()); e in
  let rec scan_decs ds = List.iter scan_dec ds
  and scan_dec d =
    ignore (Traversals.over_dec check_exp d);
    match d.it with
    | ClassD (_, _, s, _, _, _, _, _, dfs) ->
      note s;
      scan_decs (List.map (fun df -> df.it.dec) dfs)
    | MixinD (_, _, dfs) ->
      scan_decs (List.map (fun df -> df.it.dec) dfs)
    | TypD _ | ExpD _ | VarD _ | LetD _ | IncludeD _ -> ()
  in
  scan_decs decs;
  !found

let decs_of_unit_body (body : Syntax.comp_unit_body) : Syntax.dec list =
  let open Syntax in
  let decs_of_dfs dfs = List.map (fun df -> df.it.dec) dfs in
  match body.it with
  | ProgU decs -> decs
  | ActorU (_, _, _, dfs) | ModuleU (_, dfs) | MixinU (_, _, dfs) -> decs_of_dfs dfs
  | ActorClassU (_, _, _, _, _, _, _, _, dfs) -> decs_of_dfs dfs

let desugar_unit imports u name : Ir.prog Diag.result =
  match u.it.Syntax.body.it with
  | Syntax.MixinU _ ->
    let at = u.it.Syntax.body.at in
    Diag.error at "M0225" "compile" "A mixin cannot be used as an entry point. It needs to be included in an actor (class)"
  | _ ->
  (* any `actor*` the parser accepted -- a type or a reference as well as a declaration. *)
  let seen = match !Flags.local_actor_seen with
    | Some (file, line, column) ->
      let p = Source.{file; line; column} in Some Source.{left = p; right = p}
    | None -> find_local_actor_sort (decs_of_unit_body u.it.Syntax.body) in
  (match seen with
   | Some at ->
     Diag.error at "M0279" "compile"
       "`actor*` cannot be compiled yet: --experimental-local-actors admits its grammar and \
        typing rules only, so `moc --check` accepts a well-typed program that uses `actor*`, \
        but there is no lowering for it"
   | None ->
  phase "Desugaring" name;
  let open Lowering.Desugar in
  let prog_ir' : Ir.prog = link_declarations
    (import_prelude prelude @ import_prelude internals @ imports)
    (transform_unit u) in
  dump_ir Flags.dump_lowering prog_ir';
  if !Flags.check_ir
  then Check_ir.check_prog !Flags.verbose "Desugaring" prog_ir';
  Diag.return prog_ir')

(* IR transforms *)

let transform transform_name trans prog name =
  phase transform_name name;
  let prog_ir' : Ir.prog = trans prog in
  dump_ir Flags.dump_lowering prog_ir';
  if !Flags.check_ir
  then Check_ir.check_prog !Flags.verbose transform_name prog_ir';
  prog_ir'

let transform_if transform_name trans flag prog name =
  if flag then transform transform_name trans prog name
  else prog

let await_lowering =
  transform_if "Await Lowering" Await.transform

let async_lowering mode =
  transform_if "Async Lowering" Async.transform

let tailcall_optimization =
  transform_if "Tailcall optimization" Tailcall.transform

let typ_field_translation =
  transform_if "Erase type components" Erase_typ_field.transform

let show_translation =
  transform_if "Translate show" Show.transform

let eq_translation =
  transform_if "Translate polymorphic equality" Eq.transform

let analyze analysis_name analysis prog name =
  phase analysis_name name;
  analysis prog;
  if !Flags.check_ir
  then Check_ir.check_prog !Flags.verbose analysis_name prog

let ir_passes mode prog_ir name =
  (* erase typ components from objects *)
  let prog_ir = typ_field_translation true prog_ir name in
  (* translations that extend the progam and must be done before await/cps conversion *)
  let prog_ir = show_translation true prog_ir name in
  let prog_ir = eq_translation true prog_ir name in
  (* cps conversion and local transformations *)
  let prog_ir = await_lowering !Flags.await_lowering prog_ir name in
  let prog_ir = async_lowering mode !Flags.async_lowering prog_ir name in
  let prog_ir = tailcall_optimization true prog_ir name in
  analyze "constness analysis" Const.analyze prog_ir name;
  prog_ir


(* Compilation *)

let load_as_rts () =
  let rts = if !Flags.sanity then Rts.wasm_debug else Rts.wasm_release in
  (* only the source map and the DWARF line table read the regions *)
  let regions = !Flags.source_map || !Flags.debug_info in
  Wasm_exts.CustomModuleDecode.decode ~regions "rts.wasm" (Lazy.force rts)

type compile_result = (Idllib.Syntax.prog * Wasm_exts.CustomModule.extended_module) Diag.result

(* This transforms the flat list of libs (some of which are classes)
   into a list of imported libs and (compiled) classes *)
let rec compile_libs mode libs : Lowering.Desugar.import_declaration =
  let open Source in
  let rec go imports = function
    | [] -> imports
    | l :: libs ->
      let { Syntax.body = cub; _ } = l.it in
      let filename = l.note.Syntax.filename in
      let new_imports =
        Cons.with_scope filename (fun () ->
          match cub.it with
          | Syntax.ActorClassU _ ->
            (* Okay to "run" here, as `compile_unit_to_wasm` only fails on Syntax.MixinU *)
            let wasm = Diag.run (compile_unit_to_wasm mode None imports l) in
            Lowering.Desugar.import_compiled_class l wasm
          | _ ->
            Lowering.Desugar.import_unit l)
      in
      go (imports @ new_imports) libs
  in go [] libs

and compile_unit mode (enhanced_migration:string option) imports u : Wasm_exts.CustomModule.extended_module Diag.result =
  let open Diag.Syntax in
  let name = u.note.Syntax.filename in
  Cons.with_scope name (fun () ->
    let* prog_ir = desugar_unit imports u name in
    let prog_ir = ir_passes mode prog_ir name in
    phase "Compiling" name;
    Diag.return (Codegen.Compile.compile mode ~enhanced_migration (load_as_rts ()) prog_ir))

and compile_unit_to_wasm mode (enhanced_migration:string option) imports (u : Syntax.comp_unit) : string Diag.result =
  let open Diag.Syntax in
  let* wasm_mod = compile_unit mode enhanced_migration imports u in
  let (_source_map, wasm) = Wasm_exts.CustomModuleEncode.encode wasm_mod in
  Diag.return wasm

and compile_prog mode libs prog : Wasm_exts.CustomModule.extended_module Diag.result =
  let imports = compile_libs mode libs in
  let u = CompUnit.comp_unit_of_prog false prog in
  compile_unit mode (!Flags.enhanced_migration) imports u

let compile_file mode file : compile_result =
  let open Diag.Syntax in
  let* libs, prog, senv = load_prog ~check_actors:true parse_file file initial_stat_env in
  let idl = Mo_idl.Mo_to_idl.prog (prog, senv) in
  let* ext_module = compile_prog mode libs prog in
  (* validate any stable type signature, as a sanity check *)
  let* () =
    match Wasm_exts.CustomModule.(ext_module.motoko.stable_types_text) with
    | Some ss -> validate_stab_sig ss
    | None -> Diag.return ()
  in
  let* () =
    if Wasm_exts.CustomModule.(ext_module.wasm_features) <> []
    then Diag.warn no_region "M0191" "compile" (Printf.sprintf "code requires Wasm features %s to execute" (String.concat "," Wasm_exts.CustomModule.(ext_module.wasm_features)))
    else Diag.return ()
  in
  Diag.return (idl, ext_module)


(* Interpretation (IR) *)

(*
   This transforms the flat list of libs into a list of imported units,
   Unlike, `compile_libs`, classes are imported as IR for interpretation,
   not compiled to wasm
*)
let import_libs libs : Lowering.Desugar.import_declaration =
  List.concat_map Lowering.Desugar.import_unit libs

let interpret_ir_prog libs prog =
  let open Diag.Syntax in
  let name = prog.note.Syntax.filename in
  let imports = import_libs libs in
  let u = CompUnit.comp_unit_of_prog false prog in
  let* prog_ir = desugar_unit imports u name in
  let prog_ir = ir_passes (!Flags.compile_mode) prog_ir name in
  phase "Interpreting" name;
  let open Interpret_ir in
  let flags = { trace = !Flags.trace; print_depth = !Flags.print_depth } in
  Diag.return (interpret_prog flags prog_ir)

let interpret_ir_file file =
  Diag.flush_messages (Diag.bind
    (load_prog parse_file file initial_stat_env)
    (fun (libs, prog, _) -> interpret_ir_prog libs prog))
