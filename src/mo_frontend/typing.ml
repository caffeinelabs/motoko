open Mo_def
open Mo_types
open Mo_values
module Flags = Mo_config.Flags
open Scope

open Syntax
open Source

module T = Type
module A = Effect
module C = Async_cap

module S = Set.Make(String)
type usage = { assigned : bool }

(* Contexts *)

(* availability, used to mark actor constructors as unavailable in compiled code
   FUTURE: mark unavailable, non-shared variables *)
type avl = Available | Unavailable

type lab_env = T.typ T.Env.t
type val_info = T.typ * region * Scope.val_kind * avl
type val_env  = val_info T.Env.t

(* separate maps for values and types; entries only for _public_ elements *)
type visibility_src = {depr : string option; id_region : region; field_region : region}
type visibility_env = visibility_src T.Env.t * visibility_src T.Env.t

let available env = T.Env.map (fun (ty, at, kind) -> (ty, at, kind, Available)) env

let initial_scope =
  { Scope.empty with
    Scope.typ_env = T.Env.singleton T.default_scope_var C.top_cap;
    Scope.con_env = T.ConSet.singleton C.top_cap;
  }

module UWSet = Set.Make(struct
  type t = string * region * Scope.val_kind
  let compare (_, r1, _) (_, r2, _) = Region_ord.compare r1 r2
end)

type env =
  { vals : val_env;
    (* The types of the bindings in [vals] that are, or may still become,
       modules: contextual dot and implicit arguments look for fields only
       in these *)
    modules : T.typ T.Env.t;
    libs : Scope.lib_env;
    typs : Scope.typ_env;
    cons : Scope.con_env;
    objs : Scope.obj_env;
    (* NOTE: This is a bit of a hack, as the map here is going to end
       up holding entries with file paths _and_ imported names.
       Might be cleaner to split it up into two maps.
     *)
    mixins : Scope.mixin_env;
    labs : lab_env;
    rets : ret_env;
    async : C.async_cap;
    in_actor : bool;
    in_local_actor : bool; (* directly in an actor* body *)
    local_actor_outer : val_env option; (* the scope an enclosing actor* body closed over *)
    in_prog : bool;
    context : exp' list;
    pre : bool;
    weak : bool;
    msgs : Diag.msg_store;
    scopes : region T.ConEnv.t;
    check_unused : bool;
    used_identifiers : usage T.Env.t ref;
    unused_warnings : UWSet.t ref;
    shared_pat_regions : region list ref;
    errors_only : bool;
    type_recovery : bool;
    srcs : Field_sources.t;
    closest_loop : (Syntax.loop_flags * T.typ) option;
    closest_scrutinee : (region * T.typ) option;
    enhanced_migration : string option;
    (* --stable-baseline stab sig; None if flag unset. *)
    stable_baseline_sig : T.stab_sig option;
    (* Inside the args of a call whose own instantiation/implicit is being suggested for removal:
       M0223/M0237 probes drop the donated expected type (it vanishes once applied),
       avoiding suggestions that are unsound when applied together. *)
    enclosing_removal : bool;
    (* Names of the `module M { ... }` declarations whose bodies we are inside.
       Their fields are all directly in scope there, so nested implicit search
       must not reach the same bindings again through `M.` *)
    enclosing_modules : string list;
    (* Source files read for suggestions, each read once per type check *)
    src_cache : Source_cache.t;
  }
and ret_env =
  | NoRet
  | Ret of T.typ
  | BimatchRet of (env -> exp -> unit)

(* Whether [T.normalize t] is a module type, or may become one once a type
   constructor still without its definition gets it. A definition met again
   does not unfold to anything else; such a binding is kept, and the search
   decides about it as it does for any other. *)
let may_be_module t =
  let rec go seen t =
    match t with
    | T.Con (c, ts) ->
      (match Cons.kind c with
       | T.Def (_, t') -> List.memq c seen || go (c :: seen) (T.open_ ts t')
       | T.Abs (_, T.Pre) -> true
       | T.Abs _ -> false)
    | T.Named (_, t') -> go seen t'
    | _ -> T.is_module t
  in
  go [] t

(* Records a binding of [id] at type [t] in [modules];
   a binding that is no module hides the module of the same name *)
let add_module id t modules =
  if may_be_module t then T.Env.add id t modules else T.Env.remove id modules

let adjoin_modules modules ve =
  T.Env.fold (fun id (t, _, _) modules -> add_module id t modules) ve modules

let env_of_scope msgs scope =
  { vals = available scope.Scope.val_env;
    modules = adjoin_modules T.Env.empty scope.Scope.val_env;
    libs = scope.Scope.lib_env;
    mixins = scope.Scope.mixin_env;
    typs = scope.Scope.typ_env;
    cons = scope.Scope.con_env;
    objs = T.Env.empty;
    labs = T.Env.empty;
    rets = NoRet;
    async = Async_cap.NullCap;
    in_actor = false;
    in_local_actor = false;
    local_actor_outer = None;
    in_prog = true;
    context = [];
    pre = false;
    weak = false;
    msgs;
    scopes = T.ConEnv.empty;
    check_unused = true;
    used_identifiers = ref T.Env.empty;
    unused_warnings = ref UWSet.empty;
    shared_pat_regions = ref [];
    errors_only = false;
    type_recovery = false;
    srcs = Field_sources.of_immutable_map scope.Scope.fld_src_env;
    closest_loop = None;
    closest_scrutinee = None;
    enhanced_migration = None;
    stable_baseline_sig = None;
    enclosing_removal = false;
    enclosing_modules = [];
    src_cache = Source_cache.create ();
  }

let is_implicit_package pkg =
  match !Flags.implicit_package, pkg with
  | Some ip, Some p -> ip = p
  | _ -> false

let is_implicit_lib env path =
  match T.Env.find_opt path env.libs with
  | Some info -> is_implicit_package info.lib_package
  | None -> false

let use_identifier env id =
  env.used_identifiers := T.Env.update id (function
    | Some u -> Some u
    | None -> Some { assigned = false }
  ) !(env.used_identifiers)

let assign_identifier env id =
  env.used_identifiers := T.Env.add id { assigned = true } !(env.used_identifiers)

let is_unused_identifier env id =
  not (T.Env.mem id !(env.used_identifiers))

let is_unassigned_identifier env id =
  match T.Env.find_opt id !(env.used_identifiers) with
  | Some { assigned = false } -> true
  | _ -> false

let get_identifiers identifiers =
  T.Env.fold (fun id _ set -> S.add id set) identifiers S.empty

let add_unused_warning env warning =
  env.unused_warnings := UWSet.add warning !(env.unused_warnings)

let kind_of_field_pattern pf = match pf.it with
  | ValPF(id, { it = VarP pat_id; _ }) when id = pat_id -> Scope.FieldReference
  | _ -> Scope.Declaration

let con_map env =
  let choose c p1 p2 = if T.compare_path p1 p2 <= 0 then Some p1 else Some p2
  in
  let update p1 o = match o with
    | None -> Some p1
    | Some p2 -> if T.compare_path p1 p2 <= 0 then Some p1 else Some p2
  in
  let m = ref T.ConEnv.empty in
  T.Env.iter (fun id (typ, _, _, _) ->
      m := T.ConEnv.union choose (!m) (T.paths (T.IdP id) typ))
    env.vals;
  T.Env.iter (fun id c -> m := T.ConEnv.update c (update (T.IdP id)) !m) env.typs;
  !m

(* Error bookkeeping *)

exception Recover

let recover_with (x : 'a) (f : 'b -> 'a) (y : 'b) = try f y with Recover -> x
let recover_opt f y = recover_with None (fun y -> Some (f y)) y
let recover f y = recover_with () f y

let try_both f x y =
  match recover_opt f x, recover_opt f y with
  | Some x, Some y -> x, y
  | _ -> raise Recover

let try_all f xs =
  let errored = ref false in
  let res = List.filter_map (fun x ->
    try Some(f x)
    with Recover ->
      errored := true;
      None) xs in
  if !errored then raise Recover else res

(** Backtracking inference used ONLY for raising tricky warnings in order to avoid false-positives.

    MUST not run on expressions that were already typechecked in non-pre phase.
    (Because of the assertion and because of the mutation happening during the non-pre phase that would skew the backtracking trial)

    PERF: Shortcuts early returning [None] in the pre phase to limit exponential explosion of backtracking.
 *)
 let with_backtracking env infer =
  (* Backtracking should only be considered in non-pre phase *)
  if env.pre then None else (* Limit exponential explosion of backtracking by not running it in pre phase *)
  match Diag.with_message_store (recover_opt (fun msgs ->
    (* Note: inferring in pre mode is not accurate, but a good enough approximation before we allow proper backtracking in non-pre mode *)
    infer { env with msgs; pre = true }))
  with
  | Error _ -> None
  | Ok (a, _) -> Some a

let eq_ts ts ts' = List.length ts = List.length ts' && List.for_all2 (T.eq ?src_fields:None) ts ts'

let eq_ts_opt ts = function
  | Some ts' -> eq_ts ts ts'
  | None -> false

let quote s = "`"^s^"`"

let display_lab = Lib.Format.display T.pp_lab

let display_typ = Lib.Format.display T.pp_typ

let display_typ_oneline ppf t = Format.pp_print_string ppf (T.string_of_typ t)

let display_typ_expand = Lib.Format.display T.pp_typ_expand
let display_typ_expand_inline = Lib.Format.display_inline T.pp_typ_expand

let display_explanation t1 t2 ppf explanation =
  if T.is_redundant_explanation t1 t2 explanation then () else
  Format.fprintf ppf "\nbecause %s" (T.string_of_explanation explanation)

let display_many display p xs =
  List.iter (display p) xs

let plural_typs types = if List.length types = 1 then "" else "s"

let display_expected_arg_types fmt types =
  if types = [] then
    Format.fprintf fmt "Expected no arguments"
  else
    Format.fprintf fmt "Expected %d argument%s of type:%a" (List.length types) (plural_typs types) (display_many display_typ_expand) types

let display_given_arg_types fmt types =
  if types = [] then
    Format.fprintf fmt "But got no arguments"
  else
    Format.fprintf fmt "But got %d argument%s of type:%a" (List.length types) (plural_typs types) (display_many display_typ_expand) types

let display_obj fmt typ =
  match T.normalize typ with
  | T.Obj(s, fs, tfs) ->
     if !Flags.ai_errors || (List.length fs) + (List.length tfs) < 16 then
       Format.fprintf fmt "type:%a" display_typ_expand typ
     else
       Format.fprintf fmt "%s."
         T.(match s with
          | Actor -> "actor"
          | Module -> "module"
          | Object -> "object"
          | LocalActor -> "actor*"
          (* these should not occur, but let's be forgiving*)
          | Mixin -> "mixin"
          | Memory -> "memory")
  | _ -> Format.fprintf fmt "type:%a" display_typ typ

let display_vals fmt vals =
  if !Flags.ai_errors then
    let tfs = T.Env.fold (fun x (t, _, _, _) acc ->
      if x = "Prim" || Syntax.is_privileged x
      then acc
      else (x, t)::acc)
      vals []
    in
    let ty = T.obj T.Object tfs in
    Format.fprintf fmt " in environment:%a" display_typ ty

let display_labs fmt labs =
  if !Flags.ai_errors then
    let tfs = List.of_seq (T.Env.to_seq labs) in
    let ty = T.obj T.Object tfs in
    Format.fprintf fmt " in label environment:%a" display_typ ty

let display_typs fmt typs =
  if !Flags.ai_errors then
    let tfs = T.Env.fold (fun x c acc ->
      if Syntax.(is_privileged x || is_scope x) ||
        T.(match Cons.kind c with
          | Def ([], (Prim _ | Any | Non)) -> string_of_con c = x
          | _ -> false)
      then acc
      else (x, c)::acc)
      typs []
    in
    let ty = T.obj' T.Object [] tfs in
    Format.fprintf fmt " in type environment:%a" display_typ ty

let type_error at code text notes spans edits : Diag.message =
  Diag.error_message at code "type" text ~notes ~spans ~edits

let type_warning at code text notes spans edits : Diag.message =
  Diag.warning_message at code "type" text ~notes ~spans ~edits

let type_info at text : Diag.message =
  Diag.info_message at "type" text

module Format = struct
  let with_con_map env k =
    T.set_con_map (lazy (con_map env));
    fun x ->
      T.clear_con_map ();
      k x

  let kasprintf env k = Format.kasprintf (with_con_map env k)
  let asprintf env = with_con_map env Format.asprintf
  let sprintf env = with_con_map env Format.sprintf
  let fprintf env = with_con_map env Format.fprintf
end

let error ?(notes = []) ?(spans = []) ?(edits = []) env at code fmt =
  Format.kasprintf env (fun s ->
      Diag.add_msg env.msgs (type_error at code s notes spans edits);
      raise Recover)
    fmt

let local_error ?(notes = []) ?(spans = []) ?(edits = []) env at code fmt =
  Format.kasprintf env (fun s ->
      Diag.add_msg env.msgs (type_error at code s notes spans edits))
    fmt

let warn ?(notes = []) ?(spans = []) ?(edits = []) env at code fmt =
  Format.kasprintf env (fun s ->
      if not env.errors_only then Diag.add_msg env.msgs (type_warning at code s notes spans edits))
    fmt

let info env at fmt =
  Format.kasprintf env (fun s ->
      if not env.errors_only then Diag.add_msg env.msgs (type_info at s))
    fmt

let primary env at fmt =
  Format.kasprintf env (fun s -> Diag.{ prio = Primary; at_span = at; label = s }) fmt

let secondary env at fmt =
  Format.kasprintf env (fun s -> Diag.{ prio = Secondary; at_span = at; label = s }) fmt

let suggest_span env at = function
  | None -> []
  | Some s -> [primary env at "%s" s]

let edit at replacement : Diag.edit =
  Diag.{ at_edit = at; suggested_replacement = replacement }

(* Each argument owns the text up to the next one or the closing `)`, trailing comma included, so removing several arguments of one call never overlaps. *)
let remove_arg_edit call_at (arg : exp) (next : exp option) =
  match next with
  | Some next -> edit { arg.at with right = next.at.left } ""
  | None when arg.at.right = call_at.right -> edit arg.at "()" (* `f x` needs an argument to stay a call *)
  | None -> edit { arg.at with right = { call_at.right with column = call_at.right.column - 1 } } ""

let check_deprecation env at desc id depr =
  match depr with
  | None -> ()
  | Some ("M0235" as code) ->
    warn env at code "%s %s is deprecated for caffeine" desc id
  | Some msg ->
    match Lib.String.chop_prefix "M0235 " msg with
    | Some m -> warn env at "M0235" ~notes:[m] "%s %s is deprecated for caffeine" desc id
    | None -> warn env at "M0154" ~notes:[msg] "%s %s is deprecated" desc id

let flag_of_compile_mode mode =
  match mode with
  | Flags.ICMode -> ""
  | Flags.WASIMode -> " and flag -wasi-system-api"

let diag_in type_diag modes env at code notes spans edits fmt =
  let mode = !Flags.compile_mode in
  if !Flags.compiled && List.mem mode modes then
    begin
      Printf.ksprintf
        (fun s ->
          let s =
            Printf.sprintf "%s\n  (This is a limitation of the current version%s.)"
            s
            (flag_of_compile_mode mode)
          in
          Diag.add_msg env.msgs (type_diag at code s notes spans edits)) fmt;
      true
    end
  else false

let error_in modes env at code ?(notes=[]) ?(spans=[]) ?(edits=[]) fmt =
  if diag_in type_error modes env at code notes spans edits fmt then
    raise Recover

let plural cs = if T.ConSet.cardinal cs = 1 then "" else "s"

let warn_lossy_bind_type env at bind t1 t2 =
  if not T.(sub ~src_fields:env.srcs t1 t2 || sub ~src_fields:env.srcs t2 t1) then
    warn env at "M0190" "pattern variable %s has larger type%a\nbecause its types in the pattern alternatives are unrelated smaller types:\ntype in left pattern is%a\ntype in right pattern is%a"
      bind
      display_typ_expand (T.lub ~src_fields:env.srcs t1 t2)
      display_typ_expand t1
      display_typ_expand t2

let expect_option_type ~op env exp t =
  try
    T.as_opt_sub t
  with Invalid_argument _ ->
    error env exp.at "M0065"
      "expected option type before '%s', but expression produces type%a"
      op
      display_typ_expand t

let error_inconsistent_type env at at1 t1 at2 t2 =
  error env at "M0245"
    ~spans:[
      secondary env at1 "has type `%a`" display_typ_expand_inline t1;
      secondary env at2 "has type `%a`" display_typ_expand_inline t2;
    ]
    "cannot find best common type for%a\nand%a"
    display_typ_expand t1
    display_typ_expand t2

(* Currently unused *)
let _warn_in modes env at code notes spans edits fmt =
  ignore (diag_in type_warning modes env at code notes spans edits fmt)

(* Unused identifier detection *)

let emit_unused_warnings env =
  let is_in_shared_pat pos = !(env.shared_pat_regions) |> List.exists Pos_ord.(fun region ->
    compare region.left pos <= 0 && compare pos region.right <= 0)
  in
  let emit (id, region, kind) =
    match kind with
    | Scope.Declaration ->
      (* NOTE: Emitting special error codes for bindings in shared patterns for easier detection for Caffeine *)
      let err_code = if is_in_shared_pat region.left then "M0240" else "M0194" in
      warn env region err_code
        ~spans: [primary env region  "help: if this is intentional, prefix it with an underscore: `_%s`" id]
        "unused identifier: `%s`" id
    | Scope.FieldReference ->
      let err_code = if is_in_shared_pat region.left then "M0241" else "M0198" in
      warn env region err_code
        ~spans: [primary env region  "help: if this is intentional, delete or rewrite as `%s = _`" id]
        "unused field in pattern: `%s`" id
    | Scope.MutableNotAssigned ->
      warn env region "M0244" "variable %s is never reassigned, consider using `let`" id
    | Scope.MixinIncluded -> ()
  in
  UWSet.iter emit !(env.unused_warnings)

let ignore_warning_for_id id =
  Syntax.(is_underscored id || is_privileged id)

let detect_unused env inner_identifiers =
  if not env.pre && env.check_unused then
    T.Env.iter (fun id (typ, at, kind) ->
      if not (ignore_warning_for_id id) then begin
        if is_unused_identifier env id then
          add_unused_warning env (id, at, kind)
        else if T.is_mut typ && is_unassigned_identifier env id then
          add_unused_warning env (id, at, Scope.MutableNotAssigned)
      end
    ) inner_identifiers

let enter_scope env : usage T.Env.t =
  !(env.used_identifiers)

let leave_scope env inner_identifiers initial_usage =
  detect_unused env inner_identifiers;
  (* Inside the scope usage only grows from [initial_usage], so outside the scope's own
     identifiers it is the current usage; those identifiers get back their usage from before *)
  env.used_identifiers := T.Env.fold (fun id _ usage ->
    match T.Env.find_opt id initial_usage with
    | Some u -> T.Env.add id u usage
    | None -> T.Env.remove id usage
  ) inner_identifiers !(env.used_identifiers)

(* Value environments *)

let singleton id t = T.Env.singleton id.it (t, id.at, Scope.Declaration)
let add_id val_env id t = T.Env.add id.it (t, id.at, Scope.Declaration) val_env

(* Context extension *)

let add_lab env x t = {env with labs = T.Env.add x t env.labs}

let add_val env id t =
  { env with
    vals = T.Env.add id.it (t, id.at, Scope.Declaration, Available) env.vals;
    modules = add_module id.it t env.modules;
  }

let add_typs env xs cs =
  { env with
    typs = List.fold_right2 T.Env.add xs cs env.typs;
    cons = List.fold_right T.ConSet.disjoint_add cs env.cons;
  }

let adjoin env scope =
  { env with
    vals = T.Env.adjoin env.vals (available scope.Scope.val_env);
    modules = adjoin_modules env.modules scope.Scope.val_env;
    libs = T.Env.adjoin env.libs scope.Scope.lib_env;
    typs = T.Env.adjoin env.typs scope.Scope.typ_env;
    cons = T.ConSet.union env.cons scope.Scope.con_env;
    objs = T.Env.adjoin env.objs scope.Scope.obj_env;
    mixins = T.Env.adjoin env.mixins scope.Scope.mixin_env;
  }

let adjoin_vals env ve =
  { env with
    vals = T.Env.adjoin env.vals (available ve);
    modules = adjoin_modules env.modules ve;
  }
let adjoin_typs env te ce =
  { env with
    typs = T.Env.adjoin env.typs te;
    cons = T.ConSet.disjoint_union env.cons ce;
  }

let disjoint_union env at code fmt env1 env2 =
  try T.Env.disjoint_union env1 env2
  with T.Env.Clash k -> error env at code fmt k


let sub env at t1 t2 =
  try T.sub ~src_fields:env.srcs t1 t2 with T.Undecided ->
    error env at "M0200" "cannot decide subtyping between type%a\nand%a"
      display_typ_expand t1
      display_typ_expand t2

let sub_explained env at t1 t2 =
  try T.sub_explained ~src_fields:env.srcs [] t1 t2 with T.Undecided ->
    error env at "M0200" "cannot decide subtyping between type%a\nand%a"
      display_typ_expand t1
      display_typ_expand t2

let check_sub_explained env at t1 t2 on_incompatible =
  match sub_explained env at t1 t2 with
  | T.Incompatible explanation -> on_incompatible explanation
  | T.Compatible -> ()

let eq env at t1 t2 =
  try T.eq ~src_fields:env.srcs t1 t2 with T.Undecided ->
    error env at "M0200" "cannot decide equality between type%a\nand%a"
      display_typ_expand t1
      display_typ_expand t2


let eq_kind env at k1 k2 =
  try T.eq_kind ~src_fields:env.srcs k1 k2 with T.Undecided ->
    error env at "M0200" "cannot decide type constructor equality"

(* Coverage *)

let warn_unreached env unreached =
  List.iter (fun at -> warn env at "M0146" "this pattern is never matched") unreached

let coverage' warnOrError category env f x t at =
  let uncovered, unreached = f x t in
  warn_unreached env unreached;
  if uncovered <> [] then
    warnOrError ?notes:None ?spans:None ?edits:None env at "M0145"
      ("this %s of type%a\ndoes not cover value\n  %s" : (_, _, _, _) format4 )
      category
      display_typ_expand t
      (String.concat " or\n  " uncovered)

let coverage_cases category env cases t at =
  coverage' warn category env Coverage.check_cases cases t at

let coverage_pat warnOrError env pat t =
  coverage' warnOrError "pattern" env Coverage.check_pat pat t pat.at

let coverage_let_else env pat t =
  let uncovered, unreached = Coverage.check_pat pat t in
  warn_unreached env unreached;
  if uncovered = [] then
    warn env pat.at "M0243" "this pattern will always match, so the else clause is useless. Consider removing the else clause"

(* Types *)

let check_ids env kind member ids = Lib.List.iter_pairs
  (fun (x, hx) (y, hy) ->
    (if x.it = y.it
    then
      let spans = [
        secondary env x.at "first use of %s" x.it;
        secondary env y.at "used more than once";
      ] in
      error env y.at "M0018" ~spans "duplicate %s name %s in %s" member y.it kind);
    if hx = hy
    then error env y.at "M0019" "%s names %s and %s in %s have colliding hashes" member x.it y.it kind;
  ) (List.map (fun id -> id, Hash.hash id.it) ids)

let infer_mut mut : T.typ -> T.typ =
  match mut.it with
  | Const -> Fun.id
  | Var -> fun t -> T.Mut t


(* System method types *)

let system_funcs tfs =
  [
    ("heartbeat", T.heartbeat_type);
    ("timer", T.timer_type);
    T.("preupgrade", Func (Local, Returns, [scope_bind], [], []));
    T.("postupgrade", Func (Local, Returns, [scope_bind], [], []));
    ("lowmemory", T.low_memory_type);
    ("inspect",
     let record_typ =
       T.(obj Object [("caller", principal); ("arg", blob); ("msg", T.decode_msg_typ tfs)]) in
     T.(Func (Local, Returns, [], [record_typ], [bool])))
  ]


let check_closed env id k at =
  let is_typ_param c =
    match Cons.kind c with
    | T.Def _
    | T.Abs( _, T.Pre) -> false (* an approximated type constructor *)
    | T.Abs( _, _) -> true in
  let typ_params = T.ConSet.filter is_typ_param env.cons in
  let cs_k = T.cons_kind k in
  let free_params = T.ConSet.inter typ_params cs_k in
  if not (T.ConSet.is_empty free_params) then
    let op, sbs, st = T.strings_of_kind k in
    error env at "M0137"
      "type %s%s %s %s references type parameter%s %s from an outer scope"
      id.it sbs op st
      (plural free_params)
      (String.concat ", " (T.ConSet.fold (fun c cs -> T.string_of_con c::cs) free_params []))

(* Imports *)

let check_import env at f ri =
  let full_path = match !ri with
    | Unresolved -> error env at "M0020" "unresolved import %s" f
    | ri -> lib_key_of_resolved_import ri in
  match T.Env.find_opt full_path env.libs with
  | Some {lib_typ = T.Pre; _} ->
    error env at "M0021" "cannot infer type of forward import %s" f
  | Some info -> info.lib_typ
  | None ->
    match T.Env.find_opt full_path env.mixins with
    | Some mix -> mix.Scope.typ
    | None -> error env at "M0022" "imported file %s not loaded" full_path


(* Paths *)

let rec check_obj_path env path : T.obj_sort * T.field list * T.typ_field list =
  match T.promote (check_obj_path' env path) with
  | T.Obj (s, fs, tfs) as t ->
    path.note <- t;
    (s, fs, tfs)
  | t ->
    error env path.at "M0023"
      "expected module, object, or actor type, but path expression produces type%a"
      display_typ_expand t

and check_obj_path' env path : T.typ =
  match path.it with
  | IdH id ->
    use_identifier env id.it;
    (match T.Env.find_opt id.it env.vals with
     | Some (T.Pre, _, _, _) ->
       error env id.at "M0024" "cannot infer type of forward variable reference %s" id.it
     | Some (t, _, _, Available) -> t
     | Some (t, _, _, Unavailable) ->
       error env id.at "M0025" "unavailable variable %s" id.it
     | None ->
       error env id.at "M0026"
         ~spans:(suggest_span env id.at (Suggest.suggest_id "variable" id.it (T.Env.keys env.vals)))
         "unbound variable %s%a" id.it
         display_vals env.vals
    )
  | DotH (path', id) ->
    let s, fs, tfs = check_obj_path env path' in
    match T.lookup_val_field id.it fs with
    | T.Pre ->
      error env id.at "M0027" "cannot infer type of forward field reference %s" id.it
    | t -> t
    | exception Invalid_argument _ ->
      error env id.at "M0028"
        ~spans:(suggest_span env id.at
          (Suggest.suggest_id "field" id.it (List.map (fun f -> f.T.lab) fs)))
        "field %s does not exist in %a"
        id.it
        display_obj (T.Obj(s, fs, tfs))

let rec check_typ_path env path : T.con =
  let c = check_typ_path' env path in
  path.note <- Some c;
  c

and check_typ_path' env path : T.con =
  match path.it with
  | IdH id ->
    use_identifier env id.it;
    (match T.Env.find_opt id.it env.typs with
    | Some c -> c
    | None ->
      error env id.at "M0029"
        ~spans:(suggest_span env id.at (Suggest.suggest_id "type" id.it (T.Env.keys env.typs)))
        "unbound type %s%a" id.it
        display_typs env.typs
    )
  | DotH (path', id) ->
    let s, fs, tfs = check_obj_path env path' in
    match T.lookup_typ_field id.it tfs with
      | c ->
        check_deprecation env path.at "type field" id.it (T.lookup_typ_deprecation id.it tfs);
        c
      | exception Invalid_argument _ ->
        error env id.at "M0030"
          ~spans:(suggest_span env id.at
            (Suggest.suggest_id "type field" id.it (List.map (fun f -> f.T.lab) fs)))
          "type field %s does not exist in %a"
          id.it
          display_obj (T.Obj(s, fs, tfs))

(* Type helpers *)

let error_shared env t at code fmt =
  match T.find_unshared t with
  | None -> error env at code fmt
  | Some t1 ->
    let s =
      Format.asprintf env "\ntype%a\nis or contains non-shared type%a"
        display_typ_expand t
        display_typ_expand t1
    in
    Format.kasprintf env (fun s1 -> Diag.add_msg env.msgs (type_error at code (s1^s) [] [] []); raise Recover) fmt

let as_domT t =
  match t.it with
  | TupT tis -> tis
  | _ -> [(None, t)]

let as_codomT sort t =
  match sort, t.it with
  | T.Shared _,  AsyncT (T.Fut, _, t1) ->
    T.Promises, as_domT t1
  | _ -> T.Returns, as_domT t

let check_shared_binds env at tbs =
  (* ensured by elab_func_body *)
  assert (List.length tbs > 0 &&
            (List.hd(tbs)).T.sort = T.Scope);
  (* shared functions can't have user declared type parameters *)
  if List.length tbs > 1 then
    error env at "M0180"
      "shared function has unexpected type parameters"

let check_shared_return env at sort c ts =
  match sort, c, ts with
  | T.Shared _, T.Promises,  _ -> ()
  | T.Shared T.Write, T.Returns, [] -> ()
  | T.Shared T.Write, _, _ -> error env at "M0035" "shared function must have syntactic return type '()' or 'async <typ>'"
  | T.Shared T.Query, _, _ -> error env at "M0036" "shared query function must have syntactic return type 'async <typ>'"
  | _ -> ()

let region_of_scope env typ =
  match T.normalize typ with
  | T.Con(c,_) ->
    T.ConEnv.find_opt c env.scopes
  | _ -> None

let string_of_region r =
  let open Source in
  let { left; right } = r in
  let basename = if left.file = "" then "" else Filename.basename left.file in
  string_of_region
    { left =  { left with file = basename };
      right = { right with file = basename } }

let associated_region env at ppf typ =
  match region_of_scope env typ with
  | Some r ->
    Format.fprintf env ppf "\n  scope %a is %s" T.pp_typ typ (string_of_region r);
  | None ->
    if eq env at typ (T.Con(C.top_cap,[])) then
      Format.fprintf env ppf "\n  scope %a is the global scope" T.pp_typ typ
    else ()

let scope_info env typ at =
  match region_of_scope env typ with
  | Some r ->
    let s = {left = r.left; right = r.left} in
    let l = { r.right with column = r.right.column - 1 } in
    let e = {left = l; right = l} in
    info env s "start of scope %s mentioned in error at %s"
      (T.string_of_typ_expand typ) (string_of_region at);
    info env e "end of scope %s mentioned in error at %s"
      (T.string_of_typ_expand typ) (string_of_region at);
  | None -> ()

let infer_async_cap env sort cs tbs body_opt at =
  let open T in
  match sort, cs, tbs with
  | Shared Write, c::_,  { T.sort = Scope; _ }::_ ->
    { env with typs = Env.add default_scope_var c env.typs;
               scopes = ConEnv.add c at env.scopes;
               async = C.AsyncCap c }
  | Shared Query, c::_,  { sort = Scope; _ }::_ ->
    { env with typs = Env.add default_scope_var c env.typs;
               scopes = ConEnv.add c at env.scopes;
               async = C.QueryCap c }
  | Shared Composite, c::_,  { sort = Scope; _ }::_ ->
    { env with typs = Env.add default_scope_var c env.typs;
               scopes = ConEnv.add c at env.scopes;
               async = C.CompositeCap c }
  | Shared _, _, _ -> assert false (* impossible: elab_func_body adds the scope binder *)
  | Local, c::_,  { sort = Scope; _ }::_ ->
    let async = match body_opt with
      | Some exp when not (is_asyncE exp) -> C.SystemCap c
      | _ -> C.AsyncCap c
    in
    { env with typs = Env.add default_scope_var c env.typs;
               scopes = ConEnv.add c at env.scopes;
               async }
  | _ -> { env with async = C.NullCap }

(* What a function's return type makes of its body, written as a block or as `= e` alike *)
type body_kind =
  | Plain
  | Async of T.async_sort (* the body runs as `async { ... }` or `async* { ... }` *)
  | Oneway                (* the body of a one-way shared function runs as `ignore async { ... }` *)

let annotated_body_kind sort typ_opt =
  match sort, typ_opt with
  | _, Some {it = AsyncT (s, _, _); _} -> Async s
  | T.Shared _, (None | Some {it = TupT []; _}) -> Oneway
  | _ -> Plain

(* The body kind of a local function without type parameters that is checked against
   [Func (s, _, tbs, _, ts2)]: an unannotated function takes its kind from [ts2].
   [None] if the binders do not fit the kind, which then leaves the function to inference. *)
let checked_body_kind sort typ_opt s tbs ts2 =
  if T.is_shared_sort sort then None else
  let kind = match typ_opt, ts2 with
    | None, [T.Async (s', _, _)] -> Async s'
    | _ -> annotated_body_kind sort typ_opt
  in
  match kind, tbs with
  | Plain, [] -> Some kind
  | Async _, [{T.sort = T.Scope; _}] when s = T.Local -> Some kind
  | _ -> None

(* Whether checking against [t] alone makes the body of a function without a return type async *)
let async_body_from_expected sort typ_opt t =
  match typ_opt, t with
  | None, T.Func (s, _, tbs, _, ts2) ->
    (match checked_body_kind sort typ_opt s tbs ts2 with
     | Some (Async _) -> true
     | _ -> false)
  | _ -> false

(* Adds the implicit scope binder and `async` that the kind calls for, and records them for the interpreter and lowering *)
let elab_func_body ?(local_actor = false) env name sort kind (pat, typ_opt) typ_binds body note =
  (* In an actor* body only an `async T` method is a message (see check_shared_pat); a
     `shared(ctx)` method returning `async*` or nothing is LOCAL. Elaborate it as the
     local function it is -- no message scope, no one-way wrapping. *)
  let local_message = local_actor && T.is_shared_sort sort
    && (match typ_opt with Some {it = AsyncT (T.Fut, _, _); _} -> false | _ -> true) in
  let sort = if local_message then T.Local else sort in
  let kind = if local_message then annotated_body_kind T.Local typ_opt else kind in
  let typ_binds' =
    if kind <> Plain || T.is_shared_sort sort then ensure_scope_bind "" typ_binds else typ_binds in
  let spelled_out = match kind, body.it with
    | Async s, AsyncE (par, s', _, inner) when s = s' -> Some (par, inner)
    | Oneway, IgnoreE {it = AsyncE (par, T.Fut, _, inner)
                          | AnnotE ({it = AsyncE (par, T.Fut, _, inner); _}, _); _} -> Some (par, inner)
    | _ -> None
  in
  let redundant = Option.is_some spelled_out in
  (* An actor* method may spell out its body as a computation
     (`public shared(ctx) func who() : async* C = async* { … }`); M0277 does not apply to it. *)
  if redundant && not env.pre && not local_actor then begin
    let par, edits = match spelled_out with
      | Some (par, inner) ->
        let left = match typ_opt with Some t -> t.at.right | None -> pat.at.right in
        (* `= async <inner>` and `= ignore (async <inner>)` become ` { <inner> }`, or just ` <inner>` for a block *)
        let opening, closing = match inner.it with BlockE _ -> " ", "" | _ -> " { ", " }" in
        let trailing = { left = inner.at.right; right = body.at.right } in
        par, (match par with
          | Some _ -> []
          | None ->
            edit { left; right = inner.at.left } opening ::
            (if closing = "" && trailing.left = trailing.right then [] else [edit trailing closing]))
      | None -> None, []
    in
    let notes = if par = None then [] else
      ["A parenthetical goes at the call site instead, e.g. `(with cycles = 1_000) f()`."] in
    match kind with
    | Async s ->
      let async = match s with T.Fut -> "async" | T.Cmp -> "async*" in
      local_error ~notes ~edits env body.at "M0277"
        "redundant `%s`: the body of a function returning `%s` is already `%s`" async async async
    | _ ->
      local_error ~notes ~edits env body.at "M0277"
        "redundant `ignore async`: the body of a one-way shared function is already `ignore async`"
  end;
  let body' = match kind with
    | _ when redundant -> body
    | Plain -> body
    | Async s -> asyncE s (scope_bind name body.at) body
    (* In an actor*, a `shared … : ()` method is a local call -- its block runs in
       place, not as a one-way message (else the body is a misplaced async, M0037/M0092). *)
    | Oneway when local_actor -> body
    | Oneway -> ignore_asyncE (scope_bind name body.at) body
  in
  if not env.pre then note.elab <- Some (typ_binds', body');
  typ_binds', body'

let check_AsyncCap env s at : T.typ * (T.con -> C.async_cap) =
   match env.async with
   | C.AwaitCap c
   | C.AsyncCap c -> T.Con(c, []), fun c' -> C.AwaitCap c'
   | C.CompositeCap c -> T.Con(c, []), fun c' -> C.CompositeAwaitCap c'
   | C.QueryCap c -> T.Con(c, []), fun _c' -> C.ErrorCap
   | C.ErrorCap ->
      local_error env at "M0037" "misplaced %s; a query cannot contain an %s" s s;
      T.Con(C.bogus_cap,[]), fun c -> C.NullCap
   | C.(NullCap | SystemCap _) ->
      local_error env at "M0037" "misplaced %s; try enclosing in an async function" s;
      T.Con(C.bogus_cap,[]), fun c -> C.NullCap
   | C.CompositeAwaitCap _ ->
      local_error env at "M0037" "misplaced %s; a composite query cannot contain an %s" s s;
      T.Con(C.bogus_cap,[]), fun c -> C.NullCap

let check_AwaitCap env s at =
   match env.async with
   | C.(AwaitCap c
        | CompositeAwaitCap c) -> T.Con(c, [])
   | C.AsyncCap _
   | C.QueryCap _
   | C.CompositeCap _
     ->
      local_error env at "M0038" "misplaced %s; try enclosing in an async expression" s;
      T.Con(C.bogus_cap,[])
   | C.(ErrorCap | NullCap | SystemCap _) ->
      local_error env at "M0038" "misplaced %s" s;
      T.Con(C.bogus_cap,[])

let check_ErrorCap env s at =
   match env.async with
   | C.AwaitCap c -> ()
   | C.ErrorCap -> ()
   | C.CompositeAwaitCap c -> ()
   | C.AsyncCap _
   | C.QueryCap _
   | C.CompositeCap _ ->
     local_error env at "M0039" "misplaced %s; try enclosing in an async expression or query function" s
   | C.(NullCap | SystemCap _) ->
     local_error env at "M0039" "misplaced %s" s

and scope_of_env env =
  C.(match env.async with
     | AsyncCap c
     | QueryCap c
     | CompositeCap c
     | CompositeAwaitCap c
     | AwaitCap c
     | SystemCap c -> Some (T.Con(c, []))
     | ErrorCap | NullCap -> None)

(* What may cross an actor*
   boundary -- a method's parameters and result, a constructor's parameter, a captured outer
   value. Immutable data is projected (copied); an actor or actor* reference is an identity; a
   shared function is a (principal, method) pair. A mutable cell, a local closure or an object
   with methods would alias another actor*'s heap. *)
let supports_immutable_projection (t : T.typ) : bool =
  let seen = ref [] in
  let rec visit t =
    let t = T.promote t in
    List.exists (fun t' -> T.eq t t') !seen || begin
      seen := t :: !seen;
      match t with
      | T.Prim (T.Error | T.Region) -> false
      | T.Prim _ | T.Non -> true
      | T.Array t1 | T.Opt t1 | T.Named (_, t1) -> visit t1
      | T.Tup ts -> List.for_all visit ts
      | T.Variant fs | T.Obj (T.Object, fs, _) -> List.for_all (fun (f : T.field) -> visit f.T.typ) fs
      | T.Obj ((T.Actor | T.LocalActor), _, _) -> true
      | T.Func (T.Shared _, _, _, _, _) -> true
      | _ -> false
    end in
  visit t

let check_local_actor_value env at role t =
  if not env.pre && t <> T.Pre && not (supports_immutable_projection t) then
    local_error env at "M0280" "actor* %s requires an immutable projectable value or actor identity; got%a"
      role display_typ_expand t

let infer_class_cap env obj_sort (tbs : T.bind list) cs =
  match tbs, cs with
  | T.{sort = T.Scope; _} :: tbs', c :: cs' ->
    (* HACK:
       choosing top_cap just to support compilation of actor classes
       which currently won't have any binding for c
       (T.LocalActor needs the same substitution: an `actor*` class's own scope con `c`
       is never bound by a caller either, since construction is a synchronous local call,
       not an async/await.)
    *)
    let c = if obj_sort = T.Actor || obj_sort = T.LocalActor then C.top_cap else c in
    C.SystemCap c,
    tbs',
    cs'
  | _ ->
    C.NullCap, tbs, cs

(* Types *)

let rec check_typ env (typ : typ) : T.typ =
  let t = check_typ' env typ in
  typ.note <- t;
  t

and check_typ_item env typ_item =
  match typ_item with
  | (None, typ) -> check_typ env typ
  | (Some id, typ) -> T.Named (id.it, check_typ env typ)

and check_typ' env typ : T.typ =
  match typ.it with
  | PathT (path, typs) ->
    let c = check_typ_path env path in
    let ts = List.map (check_typ env) typs in
    let T.Def (tbs, _) | T.Abs (tbs, _) = Cons.kind c in
    let tbs' = List.map (fun tb -> { tb with T.bound = T.open_ ts tb.T.bound }) tbs in
    check_typ_bounds env tbs' ts (List.map (fun typ -> typ.at) typs) typ.at;
    T.Con (c, ts)
  | PrimT "Any" -> T.Any
  | PrimT "None" -> T.Non
  | PrimT s ->
    (try T.Prim (T.prim s) with Invalid_argument _ ->
      error env typ.at "M0040" "unknown primitive type"
    )
  | ArrayT (mut, typ) ->
    let t = check_typ env typ in
    T.Array (infer_mut mut t)
  | TupT typ_items ->
    T.Tup (try_all (check_typ_item env) typ_items)
  | FuncT (sort, binds, typ1, typ2) ->
    let cs, tbs, te, ce = check_typ_binds env binds in
    let env' = infer_async_cap (adjoin_typs env te ce) sort.it cs tbs None typ.at in
    let typs1 = as_domT typ1 in
    let c, typs2 = as_codomT sort.it typ2 in
    let ts1, ts2 = try_both (try_all (check_typ_item env')) typs1 typs2 in
    check_shared_return env typ2.at sort.it c ts2;
    if not env.pre && Type.is_shared_sort sort.it then begin
      check_shared_binds env typ.at tbs;
      let t1 = T.seq ts1 in
      if not (T.shared t1) then
        error_shared env t1 typ1.at "M0031" "shared function has non-shared parameter type%a"
          display_typ_expand t1;
      List.iter (fun t ->
        if not (T.shared t) then
          error_shared env t typ.at "M0032"
            "shared function has non-shared return type%a"
            display_typ_expand t;
      ) ts2;
      match c, ts2 with
      | T.Returns, [] when sort.it = T.Shared T.Write -> ()
      | T.Promises, _ -> ()
      | _ ->
        error env typ2.at "M0041"
          "shared function has non-async result type%a"
          display_typ_expand (T.seq ts2)
      end;
    T.Func (sort.it, c, T.close_binds cs tbs, List.map (T.close cs) ts1, List.map (T.close cs) ts2)
  | OptT typ ->
    T.Opt (check_typ env typ)
  | VariantT tags ->
    check_ids env "variant type" "tag"
      (List.map (fun (tag : typ_tag) -> tag.it.tag) tags);
    let fs = List.map (check_typ_tag env) tags in
    T.Variant (List.sort T.compare_field fs)
  | AsyncT (s, typ0, typ) ->
    let t0 = check_typ env typ0 in
    let t = check_typ env typ in
    (* only a future's result crosses a message boundary; a computation runs in its awaiter.
       A local actor reference is shareable content for an actor* future. *)
    if not env.pre && s = T.Fut && not (T.shared_async_content t) then
      error_shared env t typ.at
        "M0033" "async has non-shared content type%a"
        display_typ_expand t;
    T.Async (s, t0, t)
  | ObjT (sort, fields) ->
    check_ids env "object type" "field"
      (List.filter_map (fun (field : typ_field) ->
        match field.it with ValF (x, _, _) -> Some x | _ -> None
      ) fields);
    check_ids env "object type" "type field"
      (List.filter_map (fun (field : typ_field) ->
        match field.it with TypF (x, _, _) -> Some x | _ -> None
      ) fields);
    let all_fields = try_all (check_typ_field env sort.it) fields in
    let fs, tfs = List.partition_map Fun.id all_fields in
    T.Obj (sort.it, List.sort T.compare_field fs, List.sort T.compare_field tfs)
  | AndT (typ1, typ2) ->
    let t1, t2 = try_both (check_typ env) typ1 typ2 in
    let t = try T.glb ~src_fields:env.srcs t1 t2 with T.PreEncountered ->
      error env typ2.at "M0168"
        "cannot compute intersection of types containing recursive or forward references to other type definitions"
    in
    if not env.pre && sub env typ.at t T.Non && not (sub env typ1.at t1 T.Non || sub env typ2.at t2 T.Non) then
      warn env typ.at "M0166"
        "this intersection results in type%a\nbecause operand types are inconsistent,\nleft operand is%a\nright operand is%a"
        display_typ t
        display_typ_expand t1
        display_typ_expand t2;
    t
  | OrT (typ1, typ2) ->
    let t1, t2 = try_both (check_typ env) typ1 typ2 in
    let t = try T.lub ~src_fields:env.srcs t1 t2 with T.PreEncountered ->
      error env typ2.at "M0168"
        "cannot compute union of types containing recursive or forward references to other type definitions"
    in
    if not env.pre && sub env typ.at T.Any t && not (sub env typ1.at T.Any t1 || sub env typ2.at T.Any t2) then
      warn env typ.at "M0167"
        "this union results in type%a\nbecause operand types are inconsistent,\nleft operand is%a\nright operand is%a"
        display_typ t
        display_typ_expand t1
        display_typ_expand t2;
    t
  | ParT typ ->
    check_typ env typ
  | NamedT (name, typ) ->
    T.Named (name.it, check_typ env typ)
  | WeakT typ ->
    T.Weak (check_typ env typ)

and check_typ_def env at (id, typ_binds, typ) : T.kind =
  let cs, tbs, te, ce = check_typ_binds {env with pre = true} typ_binds in
  let env' = adjoin_typs env te ce in
  let t = check_typ env' typ in
  let k = T.Def (T.close_binds cs tbs, T.close cs t) in
  check_closed env id k at;
  k

and check_typ_field env s typ_field : (T.field, T.typ_field) Either.t = match typ_field.it with
  | ValF (id, typ, mut) ->
    let t = infer_mut mut (check_typ env typ) in
    if not env.pre && s = T.Actor then begin
      if not (T.is_shared_func t) then
        error env typ.at "M0042" "actor field %s must have shared function type, but has type\n  %s"
          id.it (T.string_of_typ_expand t)
    end;
    Field_sources.add_src env.srcs id.at;
    Either.Left(T.{lab = id.it; typ = t; src = {empty_src with track_region = id.at}})
  | TypF (id, typ_binds, typ) ->
    let k = check_typ_def env typ_field.at (id, typ_binds, typ) in
    let c = Cons.fresh id.it k in
    Field_sources.add_src env.srcs id.at;
    Either.Right(T.{lab = id.it; typ = c; src = {empty_src with track_region = id.at}})

and check_typ_tag env typ_tag =
  let {tag; typ} = typ_tag.it in
  let t = check_typ env typ in
  Field_sources.add_src env.srcs tag.at;
  T.{lab = tag.it; typ = t; src = {empty_src with track_region = tag.at}}

and check_typ_binds_acyclic env typ_binds cs ts  =
  let n = List.length cs in
  let ce = List.fold_right2 T.ConEnv.add cs ts T.ConEnv.empty in
  let chase typ_bind c =
    let rec chase i ts c' =
      if i > n then
        error env typ_bind.at "M0043" "type parameter %s has cyclic bounds %s"
          (T.string_of_con c)
          (String.concat " <: " (List.map T.string_of_typ ts)) (List.rev ts)
      else
        match T.ConEnv.find_opt c' ce with
        | None -> ()
        | Some t ->
          (match T.normalize t with
           | T.Con (c'', []) as t' ->
             chase (i+1) (t'::ts) c''
           | _ -> ())
    in chase 0 [] c
  in List.iter2 chase typ_binds cs

and check_typ_bind_sorts env tbs =
  (* assert, don't error, since this should be a syntactic invariant of parsing *)
  List.iteri (fun i tb -> assert (i = 0 || (tb.T.sort = T.Type))) tbs;

and check_typ_binds env typ_binds : T.con list * T.bind list * Scope.typ_env * Scope.con_env =
  let xs = List.map (fun typ_bind -> typ_bind.it.var.it) typ_binds in
  let cs =
    List.map2 (fun x tb ->
      match tb.note with
      | Some c -> c
      | None -> Cons.fresh x (T.Abs ([], T.Pre))) xs typ_binds in
  let te = List.fold_left2 (fun te typ_bind c ->
      let id = typ_bind.it.var in
      if T.Env.mem id.it te then
        error env id.at "M0044" "duplicate type name %s in type parameter list" id.it;
      T.Env.add id.it c te
    ) T.Env.empty typ_binds cs in
  let pre_env' = add_typs {env with pre = true} xs cs  in
  let tbs = List.map (fun typ_bind ->
    { T.var = typ_bind.it.var.it;
      T.sort = typ_bind.it.sort.it;
      T.bound = check_typ pre_env' typ_bind.it.bound }) typ_binds
  in
  check_typ_bind_sorts env tbs;
  let ts = List.map (fun tb -> tb.T.bound) tbs in
  check_typ_binds_acyclic env typ_binds cs ts;
  let ks = List.map (fun t -> T.Abs ([], t)) ts in
  List.iter2 (fun c k ->
    match Cons.kind c with
    | T.Abs (_, T.Pre) -> T.set_kind c k
    | k' -> assert (eq_kind env no_region k k')
  ) cs ks;
  let env' = add_typs env xs cs in
  let _ = List.map (fun typ_bind -> check_typ env' typ_bind.it.bound) typ_binds in
  List.iter2 (fun typ_bind c -> typ_bind.note <- Some c) typ_binds cs;
  cs, tbs, te, T.ConSet.of_list cs

and check_typ_bind env typ_bind : T.con * T.bind * Scope.typ_env * Scope.con_env =
  match check_typ_binds env [typ_bind] with
  | [c], [tb], te, cs -> c, tb, te, cs
  | _ -> assert false

and check_typ_bounds env (tbs : T.bind list) (ts : T.typ list) ats at =
  let pars = List.length tbs in
  let args = List.length ts in
  if pars <> args then begin
    let consider_scope x = match tbs with
      | hd :: _ when hd.T.sort = T.Scope -> x - 1
      | _ -> x in
    error env at "M0045"
      "wrong number of type arguments: expected %d but got %d"
      (consider_scope pars)
      (consider_scope args)
    end;
  let rec go tbs' ts' ats' =
    match tbs', ts', ats' with
    | tb::tbs', t::ts', at'::ats' ->
      if not env.pre then
        let u = T.open_ ts tb.T.bound in
        if not (sub env at' t u) then
          local_error env at' "M0046"
            "type argument%a\ndoes not match parameter bound%a"
            display_typ_expand t
            display_typ_expand u;
        go tbs' ts' ats'
    | [], [], [] -> ()
    | _  -> assert false
  in go tbs ts ats

(* Check type definitions productive and non-expansive *)
and check_con_env env at ce =
  check_productive env at (Productive.non_productive ce);

  begin match Mo_types.Expansive.is_expansive ce with
  | None -> ()
  | Some msg ->
    error env at "M0156" "block contains expansive type definitions%s" msg
  end;

and check_productive env at cs =
  if not (T.ConSet.is_empty cs) then
    error env at "M0157" "block contains non-productive definition%s %s"
      (plural cs)
      (String.concat ", " (List.sort compare (List.map Cons.name (T.ConSet.elements cs))))

and infer_inst env sort tbs typs t_ret at =
  let ts = List.map (check_typ env) typs in
  let ats = List.map (fun typ -> typ.at) typs in
  match tbs, typs with
  | {T.bound; sort = T.Scope; _}::tbs', typs' ->
    assert (List.for_all (fun tb -> tb.T.sort = T.Type) tbs');
    let local_async () =
      match t_ret with T.Async (T.Cmp, _, _) -> "async*" | _ -> "async" in
    (match env.async with
     | cap when sort = T.Local && not (T.is_async t_ret) ->
       begin
         match cap with
         | C.(SystemCap c | AwaitCap c | AsyncCap c) ->
           (T.Con(c, [])::ts, at::ats)
         | _ ->
          if not env.pre then
            local_error env at "M0197"
              "`system` capability required, but not available\n (need an enclosing async expression or function body or explicit `system` type parameter)";
          (T.Con(C.bogus_cap, [])::ts, at::ats)
       end
     | C.(AwaitCap c | AsyncCap c) when T.(sort = Shared Query || sort = Shared Write || sort = Local) ->
        (T.Con(c, [])::ts, at::ats)
     | C.(AwaitCap c | AsyncCap c) when sort = T.(Shared Composite) ->
        error env at "M0186"
         "composite send capability required, but not available\n  (cannot call a `composite query` function from a non-`composite query` function)"
     | C.(CompositeAwaitCap c | CompositeCap c) ->
       begin
         match sort with
         | T.(Shared (Composite | Query)) ->
           (T.Con(c, [])::ts, at::ats)
         | T.(Shared Write) ->
           error env at "M0187"
             "send capability required, but not available\n  (cannot call a `shared` function from a `composite query` function; only calls to `query` and `composite query` functions are allowed)"
         | T.Local ->
           error env at "M0187"
             "send capability required, but not available\n  (cannot call a local `%s` function from a `composite query` function, since such functions may call any `shared` function; only calls to `query` and `composite query` functions are allowed)"
             (local_async ())
       end
     | C.(ErrorCap | QueryCap _) when sort = T.Local ->
        error env at "M0188"
         "send capability required, but not available\n  (cannot call a local `%s` function from a `query` function, since such functions may call `shared` functions)"
         (local_async ())
     | C.ErrorCap
     | C.QueryCap _ ->
        error env at "M0188"
         "send capability required, but not available\n  (cannot call a `shared` function from a `query` function)"
     | C.NullCap
     | _ ->
        error env at "M0047"
          "send capability required, but not available\n (need an enclosing async expression or function body)"
    )
  | tbs', typs' ->
    assert (List.for_all (fun tb -> tb.T.sort = T.Type) tbs');
    ts, ats

and check_inst_bounds env sort tbs inst t_ret at =
  let ts, ats = infer_inst env sort tbs inst t_ret at in
  check_typ_bounds env tbs ts ats at;
  ts


(* Subgrammar of explicitly typed expressions *)

(* Roughly, this defines the sublanguage of expressions whose inferred type
   is determined by explicit type annotations or previously defined identifiers,
   or by expressions whose type is unambiguous and can be weakened only to Any
   or via lossy width subtyping on records.

   The intuition is that for an explicit expression, the inferred type is a
   "good enough" choice to resolve overloading of operators that have it as
   an operand.

   Specifically, this excludes expression forms that are either overloaded
   or have a principal type like None or Null, that are subtypes of other
   non-trivial types. These must be excluded so that examples like the
   following do not run into checking mode with a type that is too small:

     null == ?0
     [] == [0]
     (break) == 0
*)

let is_explicit_lit l =
  match l with
  | BoolLit _ -> true
  | _ -> false

let rec is_explicit_pat p =
  match p.it with
  | WildP | VarP _ -> false
  | LitP l | SignP (_, l) -> is_explicit_lit !l
  | OptP p1 | TagP (_, p1) | ParP p1 -> is_explicit_pat p1
  | TupP ps -> List.for_all is_explicit_pat ps
  | ObjP pfs -> List.for_all is_explicit_pat_field pfs
  | AltP (p1, p2) -> is_explicit_pat p1 && is_explicit_pat p2
  | AndP (p1, p2) -> is_explicit_pat p1 || is_explicit_pat p2
  | AnnotP _ -> true

and is_explicit_pat_field pf =
  match pf.it with
  | ValPF(_, p) -> is_explicit_pat p
  (* NOTE(Christoph): Being conservative here, it might be fine to allow type pattern fields *)
  | TypPF(_) -> false

let rec is_explicit_exp e =
  match e.it with
  | HoleE _ -> false (* tbr *)
  | PrimE _ | ActorUrlE _ | LocalActorRefE _
  | TagE _
  | BreakE _ | RetE _ | ThrowE _ ->
    false
  | VarE _
  | RelE _ | NotE _ | AndE _ | OrE _ | NullCoalesceE _ | ShowE _ | ToCandidE _ | FromCandidE _
  | AssignE _ | IgnoreE _ | AssertE _ | DebugE _
  | WhileE _ | ForE _
  | AnnotE _ | ImportE _ | ImplicitLibE _ ->
    true
  | LitE l -> is_explicit_lit !l
  | UnE (_, _, e1) | OptE e1 | DoOptE e1
  | ProjE (e1, _) | DotE (e1, _, _) | BangE e1 | IdxE (e1, _) | CallE (_, e1, _, _)
  | LabelE (_, _, e1) | AsyncE (_, _, _, e1) | AwaitE (_, e1) ->
    is_explicit_exp e1
  | BinE (_, e1, _, e2) | IfE (_, e1, e2) ->
    is_explicit_exp e1 || is_explicit_exp e2
  | TupE es -> List.for_all is_explicit_exp es
  | ObjE (bases, efs) ->
    List.(for_all is_explicit_exp bases
          && for_all (fun (ef : exp_field) -> is_explicit_exp ef.it.exp) efs)
  | ObjBlockE (_, _e_opt, _, dfs) ->
    List.for_all (fun (df : dec_field) -> is_explicit_dec df.it.dec) dfs
  | ArrayE (_, es) -> List.exists is_explicit_exp es
  | SwitchE (e1, cs) ->
    is_explicit_exp e1 &&
    List.exists (fun (c : case) -> is_explicit_exp c.it.exp) cs
  | TryE (e1, cs, _) ->
    is_explicit_exp e1 &&
    (cs = [] || List.exists (fun (c : case) -> is_explicit_exp c.it.exp) cs)
  | BlockE ds -> List.for_all is_explicit_dec ds
  | FuncE (_, _, _, p, t_opt, _, _) -> is_explicit_pat p && t_opt <> None
  | LoopE (_, e_opt, _) -> e_opt <> None

and is_explicit_dec d =
  match d.it with
  | ExpD e | LetD (_, e, _) | VarD (_, e) -> is_explicit_exp e
  | TypD _ -> true
  | ClassD (_, _, _, _, _, p, _, _, dfs) ->
    is_explicit_pat p &&
    List.for_all (fun (df : dec_field) -> is_explicit_dec df.it.dec) dfs
  | MixinD (_, p, dfs) ->
    is_explicit_pat p &&
    List.for_all (fun (df : dec_field) -> is_explicit_dec df.it.dec) dfs
  | IncludeD (_, _, e, _) -> is_explicit_exp e


(* Literals *)

let check_lit_val env t of_string at s =
  try of_string s with Invalid_argument _ ->
    error env at "M0048" "literal out of range for type %s"
      (T.string_of_typ (T.Prim t))

let check_nat env = check_lit_val env T.Nat Numerics.Nat.of_string
let check_nat8 env = check_lit_val env T.Nat8 Numerics.Nat8.of_string
let check_nat16 env = check_lit_val env T.Nat16 Numerics.Nat16.of_string
let check_nat32 env = check_lit_val env T.Nat32 Numerics.Nat32.of_string
let check_nat64 env = check_lit_val env T.Nat64 Numerics.Nat64.of_string
let check_int env = check_lit_val env T.Int Numerics.Int.of_string
let check_int8 env = check_lit_val env T.Int8 Numerics.Int_8.of_string
let check_int16 env = check_lit_val env T.Int16 Numerics.Int_16.of_string
let check_int32 env = check_lit_val env T.Int32 Numerics.Int_32.of_string
let check_int64 env = check_lit_val env T.Int64 Numerics.Int_64.of_string
let check_float env = check_lit_val env T.Float Numerics.Float.of_string
let check_float32 env at s =
  check_lit_val env T.Float32 Numerics.Float32.of_string at s

(* Shortest decimal that round-trips to the float [v]: try 1..[cap] significant
   digits with the printer + parser we already have (no shortest-float dep). *)
let shortest_roundtrip (cap, to_float, eq, of_string) v : string =
  let f = to_float v in
  let rec go n =
    let cand = Printf.sprintf "%.*g" n f in
    if n >= cap || (try eq (of_string cand) v with _ -> false)
    then cand
    else go (n + 1)
  in
  go 1

let float32_shortest = shortest_roundtrip Numerics.Float32.(9, to_float, eq, of_string)
let float_shortest   = shortest_roundtrip Numerics.Float.(17, to_float, eq, of_string)

(* Significant digits of a decimal float/int literal lexeme; [None] for a hex
   float (which we don't analyse). Strips digit separators, the exponent, the
   point, and leading/trailing zeros — so 1.0, 1e3, 0.10 count as 1. *)
let decimal_sig_digits (s : string) : int option =
  let s = String.concat "" (String.split_on_char '_' s) in
  let s = String.lowercase_ascii s in
  if String.length s >= 2 && s.[0] = '0' && s.[1] = 'x' then None
  else begin
    let mant = match String.index_opt s 'e' with
      | Some i -> String.sub s 0 i
      | None -> s in
    let digits =
      String.to_seq mant
      |> Seq.filter (fun c -> c >= '0' && c <= '9')
      |> String.of_seq in
    let n = String.length digits in
    let i = ref 0 in while !i < n && digits.[!i] = '0' do incr i done;
    let j = ref (n - 1) in while !j >= !i && digits.[!j] = '0' do decr j done;
    Some (if !j >= !i then !j - !i + 1 else 0)
  end

(* Warn (M0266) when a float literal carries more significant digits than its
   type [ty] can hold — the surplus is silently discarded by rounding. Fires
   only on genuine excess: a minimal literal equals its own shortest round-trip
   form ([shortest]), so 0.1, 3.14, 1.5 etc. stay quiet. *)
let check_float_precision env at ty shortest s =
  match decimal_sig_digits s with
  | None -> ()
  | Some used ->
    let short = shortest () in
    (match decimal_sig_digits short with
     | Some need when used > need ->
       warn env at "M0266"
         "literal %s has more precision than %s can represent; it rounds to %s (the surplus digits are discarded)"
         s (T.string_of_typ (T.Prim ty)) short
     | _ -> ())

let check_text env at s =
  if not (Lib.Utf8.is_valid s) then
    local_error env at "M0049" "string literal \"%s\": is not valid utf8" (String.escaped s);
  s

let infer_lit env lit at : T.prim =
  match !lit with
  | NullLit -> T.Null
  | BoolLit _ -> T.Bool
  | NatLit _ -> T.Nat
  | Nat8Lit _ -> T.Nat8
  | Nat16Lit _ -> T.Nat16
  | Nat32Lit _ -> T.Nat32
  | Nat64Lit _ -> T.Nat64
  | IntLit _ -> T.Int
  | Int8Lit _ -> T.Int8
  | Int16Lit _ -> T.Int16
  | Int32Lit _ -> T.Int32
  | Int64Lit _ -> T.Int64
  | FloatLit _ -> T.Float
  | Float32Lit _ -> T.Float32
  | CharLit _ -> T.Char
  | TextLit _ -> T.Text
  | BlobLit _ -> T.Blob
  | PreLit (s, T.Nat) ->
    if not env.pre then
      lit := NatLit (check_nat env at s); (* default *)
    T.Nat
  | PreLit (s, T.Int) ->
    if not env.pre then
      lit := IntLit (check_int env at s); (* default *)
    T.Int
  | PreLit (s, T.Float) ->
    if not env.pre then begin
      let v = check_float env at s in
      check_float_precision env at T.Float (fun () -> float_shortest v) s;
      lit := FloatLit v (* default *)
    end;
    T.Float
  | PreLit (s, T.Text) ->
    if not env.pre then
      lit := TextLit (check_text env at s); (* default *)
    T.Text
  | PreLit _ ->
    assert false

let check_lit env t lit at suggest =
  let sub', error' = sub, error in
  let open T in
  match t, !lit with
  | Prim Nat, PreLit (s, Nat) ->
    lit := NatLit (check_nat env at s)
  | Prim Nat8, PreLit (s, Nat) ->
    lit := Nat8Lit (check_nat8 env at s)
  | Prim Nat16, PreLit (s, Nat) ->
    lit := Nat16Lit (check_nat16 env at s)
  | Prim Nat32, PreLit (s, Nat) ->
    lit := Nat32Lit (check_nat32 env at s)
  | Prim Nat64, PreLit (s, Nat) ->
    lit := Nat64Lit (check_nat64 env at s)
  | Prim Int, PreLit (s, (Nat | Int)) ->
    lit := IntLit (check_int env at s)
  | Prim Int8, PreLit (s, (Nat | Int)) ->
    lit := Int8Lit (check_int8 env at s)
  | Prim Int16, PreLit (s, (Nat | Int)) ->
    lit := Int16Lit (check_int16 env at s)
  | Prim Int32, PreLit (s, (Nat | Int)) ->
    lit := Int32Lit (check_int32 env at s)
  | Prim Int64, PreLit (s, (Nat | Int)) ->
    lit := Int64Lit (check_int64 env at s)
  | Prim Float, PreLit (s, (Nat | Int | Float)) ->
    let v = check_float env at s in
    check_float_precision env at T.Float (fun () -> float_shortest v) s;
    lit := FloatLit v
  | Prim Float32, PreLit (s, (Nat | Int | Float)) ->
    let v = check_float32 env at s in
    check_float_precision env at T.Float32 (fun () -> float32_shortest v) s;
    lit := Float32Lit v
  | Prim Blob, PreLit (s, Text) ->
    lit := BlobLit s
  | t, _ ->
    let t' = Prim (infer_lit env lit at) in
    if not (sub' env at t' t) then
    error' env at "M0050"
      "literal of type%a\ndoes not have expected type%a%s"
      display_typ t'
      display_typ_expand t
      (if suggest then Suggest.suggest_conversion env.libs env.vals t' t else "")

(* Coercions *)

let array_obj t =
  let open T in
  (* in [compare_field] order; `put` (mutable arrays only) sorts between `keys` and `size` *)
  let fields t put =
    {lab = "get";  typ = Func (Local, Returns, [], [Prim Nat], [t]); src = empty_src} ::
    {lab = "keys"; typ = Func (Local, Returns, [], [], [iter_obj (Prim Nat)]); src = empty_src} ::
    put @
    [ {lab = "size";  typ = Func (Local, Returns, [], [], [Prim Nat]); src = empty_src};
      {lab = "vals"; typ = Func (Local, Returns, [], [], [iter_obj t]); src = empty_src};
      {lab = "values"; typ = Func (Local, Returns, [], [], [iter_obj t]); src = empty_src};
    ] in
  Object,
  match t with
  | Mut t' ->
    fields t' [ {lab = "put"; typ = Func (Local, Returns, [], [Prim Nat; t'], []); src = empty_src} ]
  | t -> fields t []

let blob_obj =
  let open T in
  Object,
  [ {lab = "get";  typ = Func (Local, Returns, [], [Prim Nat], [Prim Nat8]); src = empty_src};
    {lab = "vals"; typ = Func (Local, Returns, [], [], [iter_obj (Prim Nat8)]); src = empty_src};
    {lab = "values"; typ = Func (Local, Returns, [], [], [iter_obj (Prim Nat8)]); src = empty_src};
    {lab = "size";  typ = Func (Local, Returns, [], [], [Prim Nat]); src = empty_src};
    {lab = "keys"; typ = Func (Local, Returns, [], [], [iter_obj (Prim Nat)]); src = empty_src};
  ]

let text_obj =
  let open T in
  Object,
  [ {lab = "chars"; typ = Func (Local, Returns, [], [], [iter_obj (Prim Char)]); src = empty_src};
    {lab = "size";  typ = Func (Local, Returns, [], [], [Prim Nat]); src = empty_src};
  ]


(* Expressions *)

let error_duplicate env kind id =
  error env id.at "M0051" "duplicate definition for %s%s in block" kind id.it


let error_bin_op env at t1 t2 =
  error env at "M0060"
    "operator is not defined for operand types%a\nand%a"
    display_typ_expand t1
    display_typ_expand t2

(* NOTE: Keep in sync with mo_types/type.ml:compare_field *)
let compare_pat_field pf1 pf2 = match pf1.it, pf2.it with
  | TypPF(id1), TypPF(id2) -> String.compare id1.it id2.it
  | TypPF(_), _ -> -1
  | _, TypPF(_) -> 1
  | ValPF(id1, _), ValPF(id2, _) -> String.compare id1.it id2.it

let rec combine_pat_fields_srcs env t tfs pfs =
  let cmp tf (id, _) = String.compare tf.T.lab id in
  Lib.List.align cmp tfs pfs |>
  Seq.iter (function | Lib.Both (tf, (_, pat)) -> combine_pat_srcs env tf.T.typ pat | _ -> ())

and combine_id_srcs env t id : unit =
  match T.Env.find_opt id.it env.vals with
  | None -> ()
  | Some (t', _, _, _) ->
    (* Use [sub] to merge the fields of sources, if one type is indeed a subtype
       of the other. *)
    try ignore (T.sub ~src_fields:env.srcs t t') with
    | T.Undecided | T.PreEncountered -> ()

and combine_pat_srcs env t pat : unit =
  match pat.it with
  | WildP -> ()
  | VarP id -> combine_id_srcs env t id
  | LitP _ -> ()
  | SignP _ -> ()
  | TupP pats ->
    let ts = T.as_tup_sub (List.length pats) t in
    List.iter2 (combine_pat_srcs env) ts pats
  | ObjP pfs ->
    let value_pfs = List.filter_map (fun pf -> match pf.it with
      | TypPF(_) -> None
      | ValPF(id, pat) -> Some(id.it, pat)) pfs in
    let value_pfs = List.stable_sort (fun (id1, _) (id2, _) -> String.compare id1 id2) value_pfs in
    let _, tfs = T.as_obj_sub (List.map fst value_pfs) t in
    combine_pat_fields_srcs env t tfs value_pfs
  | OptP pat1 ->
    let t1 = T.as_opt_sub t in
    combine_pat_srcs env t1 pat1
  | TagP (id, pat1) ->
    let t1 =
      match T.lookup_val_field_opt id.it (T.as_variant_sub id.it t) with
      | Some t1 -> t1
      | None -> T.Non
    in
    combine_pat_srcs env t1 pat1
  | AltP (pat1, pat2) ->
    combine_pat_srcs env t pat1;
    combine_pat_srcs env t pat2;
  | AndP (pat1, pat2) ->
    combine_pat_srcs env t pat1;
    combine_pat_srcs env t pat2;
  | AnnotP (pat1, _typ) -> combine_pat_srcs env t pat1
  | ParP pat1 -> combine_pat_srcs env t pat1


type hole_candidate =
  { path: exp;
    typ : T.typ;
    module_ref_opt: T.lab option; (* root module name (from `vals`) or path (from `libs`) *)
    desc : T.lab; (* dotted path for display, e.g. `M.Nested.compare` *)
    id : T.lab;
  }

let desc_of_candidate candidate = quote candidate.desc

let import_suggestion_of_candidate candidate =
  match candidate.module_ref_opt with
  | Some module_ref -> Some (Suggest.module_name_as_url module_ref)
  | None -> None

let disambiguate_resolutions (rel : 'candidate -> 'candidate -> bool) (candidates : 'candidate list) =
  let add_candidate (frontiers : 'candidate list) (c : 'candidate) =
    let rec go (fs : 'candidate list) = match fs with
      | [] -> [c]
      | f::fs' ->
         if rel c f then
           if rel f c then
             (* c = f, so we keep both *)
             f :: go fs'
           else
             (* c <: f, so f absorbs c *)
             fs
         else if rel f c then
           (* f <: c, so c absorbs f *)
           go fs'
         else
           (* no relation at all, so we keep both *)
           f :: go fs'
    in
    go frontiers
  in
  match List.fold_left add_candidate [] candidates with
  | [dom] -> `Single dom
  | [] -> `Empty
  | frontier -> `Many frontier

let is_module_typ (n, t) =
  match T.normalize t with
  | T.Obj (T.Module, fs, _) -> Some (n, fs)
  | _ -> None

let is_lib_module (n, (info : lib_info)) = is_module_typ (n, info.lib_typ)

let dot_module_exp module_exp name =
  DotE(module_exp @? name.at, name, ref None)

let module_ref_of_dot_module_exp (path : exp) =
  match path.it with
  | DotE ({ it = VarE { it = module_name; _ }; _ }, _, _) -> Some module_name
  | DotE ({ it = ImplicitLibE module_path; _ }, _, _) -> Some module_path
  | _ -> None

let as_implicit = function
  | T.Named (_inf_arg_name, (T.Named ("implicit", T.Named (arg_name, t)))) ->
    (* override inferred arg_name *)
    Some (arg_name, t)
  | T.Named (inf_arg_name, (T.Named ("implicit", t))) ->
    (* non-overriden, use inferred arg_name *)
    Some (inf_arg_name, t)
  | _ -> None

(* Partition a function's arg types into (non_implicit_args, (name, inner_type) list) *)
let erase_implicits args =
  List.partition_map (fun arg ->
    match as_implicit arg with
    | Some (name, inner_typ) -> Either.Right (name, inner_typ)
    | None -> Either.Left arg
  ) args

type hole_error =
  | HoleSuggestions of hole_candidate list * derivation_note option
  | HoleAmbiguous of hole_candidate list

and derivation_note = hole_candidate * derivation_error

and derivation_error =
  | InnerErrors of (T.lab * T.typ * hole_error) list
  | DepthLimited

let render_derivation_leaves env = function
  | None -> []
  | Some note ->
  let rec collect_note ((_, deriv_err) : derivation_note) acc =
    match deriv_err with
    | DepthLimited ->
      Printf.sprintf "depth limit reached (increase with `--implicit-derivation-depth`, current: %d)"
        !(Flags.implicit_derivation_depth) :: acc
    | InnerErrors inner_errors -> List.fold_left collect_error acc inner_errors
  and collect_error acc (name, typ, err) = match err with
    | HoleSuggestions (lib_terms, note_opt) ->
      let imports = List.filter_map import_suggestion_of_candidate lib_terms in
      if imports <> [] then
        Format.asprintf env "`%s : %a` not found, try importing %s"
          name display_typ_oneline typ (List.hd imports) :: acc
      else (match note_opt with
      | Some note -> collect_note note acc
      | None ->
        Format.asprintf env "`%s : %a` not found"
          name display_typ_oneline typ :: acc)
    | HoleAmbiguous ambiguous_candidates ->
      Format.asprintf env "`%s : %a` has ambiguous solutions: %s"
        name display_typ_oneline typ
        (String.concat ", " (List.map desc_of_candidate ambiguous_candidates)) :: acc
  in
  let leaves = collect_note note [] |> List.rev in
  if leaves = [] then [] else
  let lines = List.map (fun l -> "\n  " ^ l) leaves in
  ["Implicit derivation failed:" ^ String.concat "" lines]

(* One scope search for contextual dot and implicit arguments, in tiers from the closest.
   The tiers are the local value, the direct fields of the modules in scope, the fields of their nested modules,
   then the same two tiers for the libraries of the implicit package that are not imported.
   The first tier with a matching candidate decides, so a closer candidate hides farther ones
   and a module reached through a facade never competes with a module in scope, as in Kotlin, C# and Scala 3. *)
module Search = struct
  type site =
    { module_ref : T.lab option; (* root module: a name from `vals` or a path from `libs`; None for the local value *)
      container : exp' option; (* path of the module holding the value; None for the local value *)
      desc : string; (* dotted path of the container for messages, or the name itself *)
      typ : T.typ }

  (* Modules can be defined recursively, so we set a conservative limit for search depth *)
  let max_depth = 8

  (* Fields named [name] of the module of type [t] at [path], and of the modules nested in it up to [depth] *)
  let rec find_fields depth path desc t name = match T.normalize t with
    | T.Obj (T.Module, fs, _) when depth > 0 ->
      let direct = match T.find_val_field_opt name fs with
      | Some f when not (T.is_mut f.T.typ) -> Seq.return (path, desc, f)
      | _ -> Seq.empty in
      let nested = if depth = 1 then Seq.empty else Seq.concat_map (fun f ->
        match T.normalize f.T.typ with
        | T.Obj (T.Module, _, _) ->
          let path = dot_module_exp path (f.T.lab @@ no_region) in
          let desc = desc ^ "." ^ f.T.lab in
          find_fields (depth - 1) path desc f.T.typ name
        | _ -> Seq.empty) (List.to_seq fs) in
      Seq.append direct nested
    | _ -> Seq.empty

  let local env name =
    match T.Env.find_opt name env.vals with
    | Some (t, _, _, _) when not (T.is_mut t) ->
      [{ module_ref = None; container = None; desc = name; typ = t }]
    | _ -> []

  (* The direct fields of the given root modules, or with [~nested] the fields of their nested modules only *)
  let fields ~nested name roots =
    roots |> Seq.concat_map (fun (lab, root, depth, t) ->
      find_fields (if nested then depth else 1) root lab t name
      |> Seq.filter (fun (path, _, _) -> nested <> (path == root))
      |> Seq.map (fun (path, desc, f) ->
        { module_ref = Some lab; container = Some path; desc; typ = f.T.typ }))
    |> List.of_seq

  let in_modules ~nested env name =
    T.Env.to_seq env.modules
    (* only modules have fields to find *)
    |> Seq.filter (fun (_, t) -> T.is_module (T.normalize t))
    |> Seq.map (fun (lab, t) ->
      (* Inside `module M`, its nested modules are in scope by themselves, so M contributes only its direct fields *)
      let depth = if List.mem lab env.enclosing_modules then 1 else max_depth in
      (lab, VarE (lab @~ no_region), depth, t))
    |> fields ~nested name

  let in_libs ~nested env name =
    T.Env.to_seq env.libs |> Seq.map (fun (path, (info : Scope.lib_info)) ->
      (path, ImplicitLibE path, max_depth, info.lib_typ))
    |> fields ~nested name

  (* Only the libraries of the implicit package resolve; the others feed import hints *)
  let in_implicit_libs ~nested env name =
    if Option.is_none !Flags.implicit_package then [] else
    T.Env.to_seq env.libs
    |> Seq.filter (fun (path, _) -> is_implicit_lib env path)
    |> Seq.map (fun (path, (info : Scope.lib_info)) ->
      (path, ImplicitLibE path, max_depth, info.lib_typ))
    |> fields ~nested name

  let in_all_libs env name = in_libs ~nested:false env name @ in_libs ~nested:true env name

  (* Resolves [name] tier by tier with [tier], which resolves within one tier and answers [None] to move on.
     Returns the first answer and whether it came from a library tier, where an ambiguity is no resolution rather than an error.
     Sites are built afresh for each call, so a resolution never shares AST nodes with another. *)
  let resolve env name tier =
    match tier (local env name) with
    | Some r -> Some (r, false)
    | None ->
    match tier (in_modules ~nested:false env name) with
    | Some r -> Some (r, false)
    | None ->
    match tier (in_modules ~nested:true env name) with
    | Some r -> Some (r, false)
    | None ->
    match tier (in_implicit_libs ~nested:false env name) with
    | Some r -> Some (r, true)
    | None ->
    match tier (in_implicit_libs ~nested:true env name) with
    | Some r -> Some (r, true)
    | None -> None

  let found = function
    | `Empty -> None
    | `Single c -> Some (`Single c)
    | `Many cs -> Some (`Many cs)
end

module SynthesizeWrapper = struct
  (* Fresh AST nodes are required at each use site — type-checking annotates in
     place, so sharing a node triggers an "already-annotated" assertion. *)
  let mk e = e @? no_region
  let var n = mk (VarE (n @~ no_region))
  let id lab = lab @@ no_region
  let inst () = Source.annotate [] None no_region
  let var_pat n = VarP (n @@ no_region) @! no_region
  let thunk body =
    let unit_pat = TupP [] @! no_region in
    let sort_pat = T.Local @@ no_region in
    mk (FuncE ("", sort_pat, [], unit_pat, None, func_note false, body))
  let call path arg =
    mk (CallE (None, path, inst (), (false, ref arg)))
  let func_ ~name param_names body =
    let sort_pat = T.Local @@ no_region in
    let pat = match param_names with
      | [p] -> var_pat p
      | ps -> TupP (List.map var_pat ps) @! no_region in
    mk (FuncE (name, sort_pat, [], pat, None, func_note false, body))

  (** Wraps resolved implicit paths into a function that calls [candidate_path],
      threading explicit params through and substituting implicits. *)
  let derived_wrapper cand_args ~name candidate_path resolved_paths =
    let param_idx = ref 0 in
    let fresh_name () =
      let n = !param_idx in incr param_idx;
      Printf.sprintf "$impl_arg%d" n in
    let call_args_rev, param_names_rev, remaining =
      List.fold_left (fun (args_acc, params_acc, impls) arg_typ ->
        match as_implicit arg_typ with
        | Some _ ->
          (match impls with
           | path :: rest -> (path :: args_acc, params_acc, rest)
           | [] -> assert false)
        | None ->
          let n = fresh_name () in
          (var n :: args_acc, n :: params_acc, impls)
      ) ([], [], resolved_paths) cand_args in
    assert (remaining = []);
    let call_arg_exp = match List.rev call_args_rev with
      | [arg] -> arg | args -> mk (TupE args) in
    func_ ~name (List.rev param_names_rev) (call candidate_path call_arg_exp)

  (** Wraps array entries in [combiner_path([entries...])] inside a function. *)
  let combiner_wrapper ~name combiner_path param_names entries =
    let array_arg = mk (ArrayE (Const @@ no_region, entries)) in
    func_ ~name param_names (call combiner_path array_arg)

  (** Record: [func($r) { combiner([("f1", func() { impl1($r.f1) }), ...]) }] *)
  let record_wrapper record_fields arity ~name combiner_path field_impl_paths =
    let params = match arity with `Unary -> ["$r"] | `Binary -> ["$r1"; "$r2"] in
    let entries = List.map2 (fun T.{lab; _} impl_path ->
      let label_lit = mk (LitE (ref (TextLit lab))) in
      let impl_arg = match arity with
        | `Unary -> mk (DotE (var "$r", id lab, ref None))
        | `Binary ->
          let a1 = mk (DotE (var "$r1", id lab, ref None)) in
          let a2 = mk (DotE (var "$r2", id lab, ref None)) in
          mk (TupE [a1; a2]) in
      mk (TupE [label_lit; thunk (call impl_path impl_arg)])
    ) record_fields field_impl_paths in
    combiner_wrapper ~name combiner_path params entries

  (** Tuple: [func($t) { combiner([func() { impl0($t.0) }, ...]) }] *)
  let tuple_wrapper arity ~name combiner_path elem_impl_paths =
    let params = match arity with `Unary -> ["$t"] | `Binary -> ["$t1"; "$t2"] in
    let entries = List.mapi (fun i impl_path ->
      let impl_arg = match arity with
        | `Unary -> mk (ProjE (var "$t", i))
        | `Binary ->
          let p1 = mk (ProjE (var "$t1", i)) in
          let p2 = mk (ProjE (var "$t2", i)) in
          mk (TupE [p1; p2]) in
      thunk (call impl_path impl_arg)
    ) elem_impl_paths in
    combiner_wrapper ~name combiner_path params entries

  (** Variant: [func($v) { combiner(switch $v { case (#tag0 $x) ("tag0", func() { impl0($x) }); ... }) }].
      The combiner is applied once to the matched [(tag, thunk)] so [combiner_path] is not shared across cases. *)
  let variant_wrapper variant_fields ~name combiner_path case_impl_paths =
    let cases = List.map2 (fun T.{lab; _} impl_path ->
      let pat = TagP (id lab, var_pat "$x") @! no_region in
      let label_lit = mk (LitE (ref (TextLit lab))) in
      let entry = mk (TupE [label_lit; thunk (call impl_path (var "$x"))]) in
      { pat; exp = entry } @@ no_region
    ) variant_fields case_impl_paths in
    let matched = mk (SwitchE (var "$v", cases)) in
    func_ ~name ["$v"] (call combiner_path matched)
end

(** Checks [args -> rets  <:  req_args -> req_rets] via subtyping or
    bidirectional matching when [tbs] are present. Returns [Some inst] or [None].

    [inst] is the maximal solution, s.t [?A -> ?B  <:  ?Nat -> ?Int] solves [Nat <: A <: Any] and [Non <: B <: Int] as [A := Nat, B := Int]:
    To achieve this, we treat [args] as covariant and [rets] as contravariant.
    *)
let sub_or_bimatch_func tbs args rets req_args req_rets =
  assert (List.length args = List.length req_args);
  assert (List.length rets = List.length req_rets);
  if tbs = [] then
    if List.for_all2 (fun a b -> T.sub a b) req_args args
    && List.for_all2 (fun a b -> T.sub a b) rets req_rets
    then Some [] else None
  else
    let arg_subs = List.map2 (fun ra ea -> (ra, ea, no_region)) req_args args in
    let ret_subs = List.map2 (fun cr rr -> (cr, rr, no_region)) rets req_rets in
    let ret_opt = Some (T.Func (T.Local, T.Returns, [], rets, args)) in (* Note: Flipped to get the maximal solution! *)
    try
      let (inst, c) = Bi_match.bi_match_subs None tbs ret_opt (arg_subs @ ret_subs) ~must_solve:[] in
      ignore (Bi_match.finalize inst c []);
      Some inst
    with Bi_match.Bimatch { message; _ } ->
      (* Printing the types can fail, which must not pass for a failed match *)
      ignore (Lazy.force message); None

module ImplicitHoles = struct
  type hole = {
    hole_name : string;
    hole_typ : T.typ;
  }

  type rec_entry = {
    entry_name : string;
    hole : hole;
    mutable func_exp : exp option;
  }

  let find_matching_entry rec_bindings {hole_name; hole_typ} =
    !rec_bindings |> List.find_opt (fun entry ->
      entry.hole.hole_name = hole_name &&
      (try T.eq entry.hole.hole_typ hole_typ
       with T.Undecided -> false))

  (* Candidates for implicits match the required type either directly ... *)
  let is_matching_typ hole candidate_typ = T.sub candidate_typ hole.hole_typ

  (* ... or by filling the implicit holes in the candidate type with recursively resolved implicits *)
  type func_with_holes = {
    cand_args : T.typ list; (* Not substituted! Use only to determine the argument name *)
    holes : hole list;
    func_without_holes : T.typ;
  }

  (* Only Local/Returns functions are eligible for derivation:
     Shared and Composite functions (actors, async) are excluded
     since implicits are a local-scope, synchronous mechanism. *)
  let is_matching_typ_with_holes hole candidate_typ =
    match hole.hole_typ, T.promote candidate_typ with
    | T.Func (T.Local, T.Returns, [], req_args, req_rets),
      T.Func (T.Local, T.Returns, cand_tbs, cand_args, cand_rets) ->
      let (explicit_args, implicit_args) = erase_implicits cand_args in
      if implicit_args = [] then None
      else if List.length explicit_args <> List.length req_args then None
      else if List.length cand_rets <> List.length req_rets then None
      else
        sub_or_bimatch_func cand_tbs explicit_args cand_rets req_args req_rets
        |> Option.map (fun inst ->
          let inst_args = List.map (T.open_ inst) explicit_args in
          let inst_rets = List.map (T.open_ inst) cand_rets in
          let func_without_holes = T.Func (T.Local, T.Returns, [], inst_args, inst_rets) in
          let holes = List.map (fun (hole_name, t) -> {hole_name; hole_typ = T.open_ inst t}) implicit_args in
          { cand_args; holes; func_without_holes})
    | _ -> None

  (* Structural synthesis: functions whose sole explicit parameter starts with "__"
     signal that the compiler should decompose a structural type and build the argument.
     The parameter type determines the synthesis kind:
       __record : [(Text, () -> T)] -> R   — record combiner (lazy per-field thunks)
       __tuple  : [() -> T]         -> R   — tuple combiner  (lazy per-element thunks)
       __variant: (Text, () -> T)   -> R   — matched variant case (tag + lazy payload thunk)
  *)
  type structural_info = {
    kind : [ `Record of T.field list | `Tuple of T.typ list | `Variant of T.field list ];
    arity : [ `Unary | `Binary ];
    ret : T.typ;
  }

  let as_structural_combiner_typ candidate_typ =
    let with_thunk_elem kind thunk_typ ret_typ =
      match T.normalize thunk_typ with
      | T.Func (T.Local, T.Returns, [], [], [elem_typ]) ->
        Some (kind, elem_typ, ret_typ)
      | _ -> None in
    match T.promote candidate_typ with
    | T.Func (T.Local, T.Returns, [], [T.Named ("__record", inner_typ)], [ret_typ]) ->
      (match T.normalize inner_typ with
      | T.Array (T.Tup [txt; thunk_typ]) when T.normalize txt = T.Prim T.Text ->
        with_thunk_elem `Record thunk_typ ret_typ
      | _ -> None)
    | T.Func (T.Local, T.Returns, [], [T.Named ("__tuple", inner_typ)], [ret_typ]) ->
      (match T.normalize inner_typ with
      | T.Array thunk_typ ->
        with_thunk_elem `Tuple thunk_typ ret_typ
      | _ -> None)
    | T.Func (T.Local, T.Returns, [], [T.Named ("__variant", inner_typ)], [ret_typ]) ->
      (match T.normalize inner_typ with
      | T.Tup [txt; thunk_typ] when T.normalize txt = T.Prim T.Text ->
        with_thunk_elem `Variant thunk_typ ret_typ
      | _ -> None)
    | _ -> None

  let structural_kind_tag = function `Record _ -> `Record | `Tuple _ -> `Tuple | `Variant _ -> `Variant

  let is_matching_structural_combiner {kind; ret; _} typ =
    match as_structural_combiner_typ typ with
    | Some (k, elem_typ, comb_ret) when k = structural_kind_tag kind && T.sub comb_ret ret ->
      Some elem_typ
    | _ -> None

  let structural_info_of_hole hole_typ = match hole_typ with
    | T.Func (T.Local, T.Returns, [], [dom], [ret]) ->
      (match T.normalize dom with
       | T.Obj (T.Object, fs, _) -> Some { kind = `Record fs; arity = `Unary; ret }
       | T.Tup elems when List.length elems >= 2 -> Some { kind = `Tuple elems; arity = `Unary; ret }
       | T.Variant fs when fs <> [] -> Some { kind = `Variant fs; arity = `Unary; ret }
       | _ -> None)
    | T.Func (T.Local, T.Returns, [], [d1; d2], [ret]) ->
      (match T.normalize d1, T.normalize d2 with
       | T.Obj (T.Object, fs, _), T.Obj (T.Object, _, _) when T.eq d1 d2 -> Some { kind = `Record fs; arity = `Binary; ret }
       | T.Tup e1, T.Tup _ when List.length e1 >= 2 && T.eq d1 d2 -> Some { kind = `Tuple e1; arity = `Binary; ret }
       | _ -> None)
    | _ -> None

  let candidate_of_site name { Search.module_ref; container; desc; typ } =
    match container with
    | None ->
      { path = VarE (name @~ no_region) @? no_region; typ; module_ref_opt = None; desc = name; id = name }
    | Some container ->
      { path = dot_module_exp container (name @@ no_region) @? no_region; typ;
        module_ref_opt = module_ref; desc = desc ^ "." ^ name; id = name }

  let matching hole sites = sites |> List.filter_map (fun ({ Search.typ; _ } as site) ->
    if is_matching_typ hole typ then Some (candidate_of_site hole.hole_name site) else None)

  let matching_with_holes hole sites = sites |> List.filter_map (fun ({ Search.typ; _ } as site) ->
    is_matching_typ_with_holes hole typ
    |> Option.map (fun holes -> holes, candidate_of_site hole.hole_name site))

  let matching_structural info hole sites = sites |> List.filter_map (fun ({ Search.typ; _ } as site) ->
    is_matching_structural_combiner info typ
    |> Option.map (fun elem_typ -> elem_typ, candidate_of_site hole.hole_name site))

  (* All candidates are subtypes of the required type. The "greatest" of these types is the "closest" to the required type.
  If we can uniquely identify a single candidate that is the supertype of all other candidates we pick it. *)
  let disambiguate_holes = disambiguate_resolutions (fun (c1 : hole_candidate) c2 -> T.sub c1.typ c2.typ)
  let disambiguate_func_with_holes = disambiguate_resolutions (fun ((x : func_with_holes), (_ : hole_candidate)) (y, _) ->
    T.sub x.func_without_holes y.func_without_holes)
  let disambiguate_structural_elems = disambiguate_resolutions (fun ((_, c1) : T.typ * hole_candidate) (_, c2) ->
    T.sub c1.typ c2.typ)

  (** Searches for hole resolutions for a given [hole_name] and [typ].
      Returns [Ok(candidate)] when a single resolution is
      found, [Error(file_paths)] when no resolution was found, but a
      matching module could be imported, and reports an ambiguity error
      when finding multiple resolutions.
      When direct resolution fails, attempts implicit derivation from
      polymorphic candidates whose inner implicits can be recursively resolved
      (up to [Flags.implicit_derivation_depth]).
      Detects recursive derivation cycles via [rec_bindings] and generates
      self-referential wrapper functions.
  *)
  let rec resolve_hole ~depth ~rec_bindings env at ({hole_name; hole_typ} as hole) =

    match find_matching_entry rec_bindings hole with
    | Some entry ->
      let id = entry.entry_name in
      Ok { path = SynthesizeWrapper.var id; typ = hole_typ; module_ref_opt = None; desc = id; id }
    | None ->

    let try_derive_with holes wrapper candidates ~depth =
      match candidates with
      | `Single ((_, (candidate : hole_candidate)) as derivation) -> `Committed (
        (* Check depth limit *)
        if depth >= !(Flags.implicit_derivation_depth) then Error (candidate, DepthLimited) else

        (* Add entry to rec_bindings *)
        let my_rec_name = Printf.sprintf "$derived_implicit_%d" (List.length !rec_bindings) in
        let entry = { entry_name = my_rec_name; hole; func_exp = None } in
        rec_bindings := entry :: !rec_bindings;

        (* Resolve inner holes *)
        let failed, resolved = holes derivation |> List.partition_map (fun inner_hole ->
          match resolve_hole ~depth:(depth + 1) ~rec_bindings env at inner_hole with
          | Error err -> Either.Left (inner_hole.hole_name, inner_hole.hole_typ, err)
          | Ok ok -> Either.Right ok.path) in
        if failed = [] then begin
          entry.func_exp <- Some (wrapper derivation ~name:my_rec_name candidate.path resolved);
          Ok { candidate with path = SynthesizeWrapper.var my_rec_name; typ = hole_typ }
        end else
          Error (candidate, InnerErrors failed)
        )
      | `Many matches -> `Ambiguous (List.map (fun (_, c) -> c) matches)
      | `Empty -> `Empty
    in
    let holes (h, _) = h.holes in
    let wrapper (h, _) = SynthesizeWrapper.derived_wrapper h.cand_args in
    let try_derive candidates = try_derive_with holes wrapper (disambiguate_func_with_holes candidates) in

    (* Import hints list the libraries with a candidate, imported or not, and grow as the stages are tried *)
    let lib_sites = lazy (Search.in_all_libs env hole_name) in
    let lib_fields = lazy (matching hole (Lazy.force lib_sites)) in
    let suggest lib_fields note = Error (HoleSuggestions (Lazy.force lib_fields, note)) in

    let direct sites =
      let candidates = matching hole sites in
      match disambiguate_holes candidates with
      | `Many _ -> Some (`Many candidates)
      | r -> Search.found r in
    match Search.resolve env hole_name direct with
    | Some (`Single term, _) -> Ok term
    | Some (`Many cs, false) -> Error (HoleAmbiguous cs)
    | Some (`Many _, true) | None ->

    (* No direct candidate : try implicit derivation
      1. Find a matching candidate with holes
      2. Resolve holes recursively
      3. Synthesize wrapper function that applies the candidate to the resolved inner implicits *)
    let lib_fields_with_holes = lazy (
      Lazy.force lib_fields @ List.map snd (matching_with_holes hole (Lazy.force lib_sites))) in
    let derived = function
      | `Empty -> None
      | `Committed r -> Some (`Committed r)
      | `Ambiguous cs -> Some (`Ambiguous cs) in
    let derive sites = derived (try_derive ~depth (matching_with_holes hole sites)) in
    match Search.resolve env hole_name derive with
    | Some (`Committed (Ok term), _) -> Ok term
    | Some (`Committed (Error e), from_lib) ->
      suggest (if from_lib then lib_fields_with_holes else lib_fields) (Some e)
    | Some (`Ambiguous cs, false) -> Error (HoleAmbiguous cs)
    | Some (`Ambiguous _, true) | None ->

    let lib_fields = lib_fields_with_holes in
    let structural_holes {arity; kind; _} (elem_typ, _) =
      let elements = match kind with
      | `Record record_fields -> List.map (fun f -> T.as_immut f.T.typ) record_fields
      | `Tuple elem_typs -> elem_typs
      | `Variant variant_fields -> List.map (fun f -> f.T.typ) variant_fields
      in
      elements |> List.map (fun ft ->
        let args = match arity with
        | `Unary -> [ft]
        | `Binary -> [ft; ft] in
        {hole_name; hole_typ = T.Func (T.Local, T.Returns, [], args, [elem_typ])})
    in
    let structural_wrapper {arity; kind; _} _ = match kind with
      | `Record record_fields ->
        SynthesizeWrapper.record_wrapper record_fields arity
      | `Tuple elem_typs ->
        SynthesizeWrapper.tuple_wrapper arity
      | `Variant variant_fields ->
        SynthesizeWrapper.variant_wrapper variant_fields
    in
    let try_derive_structural info candidates =
      try_derive_with (structural_holes info) (structural_wrapper info) (disambiguate_structural_elems candidates)
    in

    (* Short-circuit: avoid O(modules × fields) traversals when the hole cannot possibly
       match a structural combiner (i.e. its domain is not a record, tuple, or variant type). *)
    match structural_info_of_hole hole_typ with
    | None -> suggest lib_fields None
    | Some info ->

    (* Try structural synthesis (record/tuple/variant) in the same tiers.
       Candidate functions filter by kind + ret during collection;
       try_derive_structural disambiguates and synthesizes with no further filtering. *)
    let lib_fields_structural = lazy (
      Lazy.force lib_fields @ List.map snd (matching_structural info hole (Lazy.force lib_sites))) in
    let structural sites = derived (try_derive_structural info (matching_structural info hole sites) ~depth) in
    match Search.resolve env hole_name structural with
    | Some (`Committed (Ok term), _) -> Ok term
    | Some (`Committed (Error e), from_lib) ->
      suggest (if from_lib then lib_fields_structural else lib_fields) (Some e)
    | Some (`Ambiguous cs, false) -> Error (HoleAmbiguous cs)
    | Some (`Ambiguous _, true) | None -> suggest lib_fields_structural None

end

let resolve_hole env at hole_name hole_typ =
  let open ImplicitHoles in
  let rec_bindings = ref [] in
  resolve_hole ~depth:0 ~rec_bindings env at {hole_name; hole_typ}
  (* [func_exp = None] only exists when the derivation failed (when the result is Error).
     So the assert below is safe as long as the no-backtracking invariant holds *)
  |> Result.map (fun candidate ->
    let bindings = !rec_bindings
      |> List.rev
      |> List.map (fun entry ->
        match entry.func_exp with
        | Some e -> (entry.entry_name, entry.hole.hole_typ, e)
        | None -> assert false)
    in
    (candidate, bindings))

let mk_recursive_block at bindings outermost_path hole_typ =
  let mk_dec typ d = { Source.it = d; at; note = {empty_typ_note with note_typ = typ} } in
  let mk_pat name typ = Source.annotate typ (VarP (name @@ no_region)) no_region in
  let let_decs = bindings |> List.map (fun (name, typ, func_exp) ->
    mk_dec typ (LetD (mk_pat name typ, func_exp, None))) in
  let exp_dec = mk_dec hole_typ (ExpD outermost_path) in
  { Source.it = BlockE (let_decs @ [exp_dec]);
    at; note = {empty_typ_note with note_typ = hole_typ; note_eff = T.Triv} }

type ctx_dot_candidate =
  { module_ref : T.lab option; (* optional module reference : name (from `vals`) or path (from `libs`) *)
    desc : T.lab; (* dotted path of the containing module for display, e.g. `M.Nested` *)
    path : exp;
    arg_ty : T.typ;
    func_ty : T.typ;
    inst : T.typ list;
  }

(** Searches for contextual resolutions for [name] on a given
    [receiver_ty]. Returns [Ok(candidate)] when a single resolution is
    found, [Error(file_paths)] when no resolution was found, but a
    matching module could be imported, and reports an ambiguity error
    when finding multiple resolutions.
 *)

(* Does an instantiation for [tbs] exist that makes [t1] <: [t2]? *)
let permissive_sub scope t1 (tbs, t2) =
  try
    (* Solve only tvars from the receiver, let the unused tvars be unsolved *)
    let (inst, c) = Bi_match.bi_match_subs scope tbs None [t1, t2, no_region] ~must_solve:[t2] in
    (* Call finalize to verify the instantiation (sanity checks), optional step. *)
    ignore (Bi_match.finalize inst c []);
    Some inst
  with _ ->
    None

type 'a context_dot_error =
  | DotSuggestions of (env -> string list)
  | DotAmbiguous of (env -> 'a)

module CtxDot = struct
  let is_matching_func scope func_ty receiver_ty =
    match T.normalize func_ty with
    | T.Func (_, _, tbs, T.Named("self", first_arg)::_, _) as func_ty ->
      (match permissive_sub scope receiver_ty (tbs, first_arg) with
        | Some inst -> Some (T.open_ inst first_arg, func_ty, inst)
        | _ -> None)
    | _ -> None
end

let contextual_dot env name receiver_ty : (ctx_dot_candidate, 'a context_dot_error) Result.t =
  let open Lib.Option.Syntax in
  let scope = scope_of_env env in
  let candidate { Search.module_ref; container; desc; typ } =
    let* (arg_ty, func_ty, inst) = CtxDot.is_matching_func scope typ receiver_ty in
    let path = match container with
      | None -> VarE (name.it @~ name.at) @? name.at
      | Some container -> dot_module_exp container name @? name.at in
    Some { module_ref; desc; path; func_ty; arg_ty; inst } in
  (* All candidate functions accept supertypes of the required type as their first arguments.
     The "smallest" of these types is the closest to the required type. *)
  let tier sites =
    Search.found (disambiguate_resolutions (fun c1 c2 -> T.sub c2.arg_ty c1.arg_ty) (List.filter_map candidate sites)) in
  match Search.resolve env name.it tier with
  | Some (`Single c, _) -> Ok c
  | Some (`Many cs, false) -> Error (DotAmbiguous (fun env ->
    let modules = String.concat ", " (List.map (fun (c : ctx_dot_candidate) -> c.desc) cs) in
    error env name.at "M0224" "overlapping resolution for `%s` in scope from these modules: %s" name.it modules))
  | Some (`Many _, true) | None -> Error (DotSuggestions (fun _ ->
    (* Nested candidates within one lib share an import; dedupe the suggestions *)
    Search.in_all_libs env name.it
    |> List.filter_map candidate
    |> List.filter_map (fun c -> Option.map Suggest.module_name_as_url c.module_ref)
    |> List.fold_left (fun urls url -> if List.mem url urls then urls else url :: urls) []
    |> List.rev))

type contextual_dot_suggestion =
  { module_url : T.lab;
    func_name : T.lab;
    func_ty : T.typ;
  }
let contextual_dot_suggestions libs receiver_ty =
  let find_candidate (module_path, fs) =
    List.to_seq fs |>
    Seq.filter_map (fun fld ->
      CtxDot.is_matching_func None fld.T.typ receiver_ty |>
      Option.map (fun (_, func_ty, _inst) ->
        { module_url = Suggest.module_name_as_url module_path; func_name = fld.T.lab; func_ty }))
  in
  T.Env.to_seq libs |>
    Seq.filter_map is_lib_module |>
    Seq.flat_map find_candidate |>
    List.of_seq

let contextual_dot_module (exp : Syntax.exp) =
  match exp.it with
  | DotE (_, id, note) ->
    let open Lib.Option.Syntax in
    let* path = !note in
    let* module_ref = module_ref_of_dot_module_exp path in
    Some (Suggest.module_name_as_url module_ref, id.it)
  | _ -> None

let dot_rewrite_receiver exp es ts_size =
  match exp.it, es with
  | DotE (_, id, _), e :: rest
    (* Ad hoc rule: Skip rewrite for equal and compare methods. Q: Legacy stylistic choice? Should we allow it? *)
    when not (ts_size = 2 && (id.it = "equal" || Lib.String.chop_prefix "compare" id.it <> None))
    (* Skip non-postfix or multi-line receivers: `(complex).f()` is a debatable style change and we'd emit no autofix anyway *)
    && Syntax.is_postfix_exp e && e.at.left.line = e.at.right.line -> Some (id, e, rest)
  | _ -> None

(* The field view a receiver type exposes to `e.f`: object fields, or the built-in pseudo-fields of arrays, blobs and text. *)
let dot_field_view id t1 =
  try Some (snd (T.as_obj_sub [id] t1)) with Invalid_argument _ ->
  try Some (snd (array_obj (T.as_array_sub t1))) with Invalid_argument _ ->
  try T.as_prim_sub T.Blob t1; Some (snd blob_obj) with Invalid_argument _ ->
  try T.as_prim_sub T.Text t1; Some (snd text_obj) with Invalid_argument _ ->
  None

let dot_error_not_obj env receiver_at t0 =
  type_error receiver_at "M0070"
    (Format.asprintf env "expected object type, but expression produces type%a" display_typ_expand t0) [] [] []

let dot_field_suggestions env id fs =
  suggest_span env id.at (Suggest.suggest_id "field" id.it (List.map (fun f -> f.T.lab) fs))

let dot_error_missing_field env id t0 fs =
  type_error id.at "M0072"
    (Format.asprintf env "field %s does not exist in %a" id.it display_obj t0)
    [] (dot_field_suggestions env id fs) []

type 'a dot_callee_resolution =
  (* The receiver's own field — it shadows contextual dot. *)
  | DotField of T.typ * T.field list
  (* Contextual dot resolution, with the field-access error to report when contextual dot fails too. *)
  | DotCtxDot of (ctx_dot_candidate, 'a context_dot_error) Result.t * (unit -> Diag.message)

let warn_deprecated_vals env id fs =
  if id.it = "vals" && T.lookup_val_field_opt "values" fs <> None then
    warn env id.at "M0269" ~edits:[edit id.at "values"] "member `.vals()` is deprecated; use `.values()` instead"

(* How a dot callee `e.f(...)` resolves: a function-typed field of the receiver shadows contextual dot.
   The single source of that precedence — [infer_callee] and the M0236 suggestion both resolve through it, so they cannot drift.
   [t1] is the promoted receiver type; [t0] the unpromoted one, only for error messages. *)
let resolve_dot_callee env id receiver_at t0 t1 =
  let is_func_typ t = T.(match promote t with Func _ | Non -> true | _ -> false) in
  match dot_field_view id.it t1 with
  | None ->
    DotCtxDot (contextual_dot env id t1, fun () -> dot_error_not_obj env receiver_at t0)
  | Some fs ->
    match T.lookup_val_field_opt id.it fs with
    | Some T.Pre -> DotField (T.Pre, fs)
    | Some t when is_func_typ (T.as_immut t) -> DotField (t, fs)
    | field ->
      DotCtxDot (contextual_dot env id t1, fun () ->
        match field with
        | Some _ ->
          type_error id.at "M0234"
            (Format.asprintf env "field %s does exist in %a\nbut is not a function." id.it display_obj t0)
            [] (dot_field_suggestions env id fs) []
        | None -> dot_error_missing_field env id t0 fs)

(* The names along a path `M.N.f`, last first; [~const] requires an immutable root *)
let rec path_names ~const e =
  match e.it with
  | VarE {it; note = (mut, _); _} when not const || mut = Const -> Some [it]
  | DotE (e1, id, _) -> Option.map (fun names -> id.it :: names) (path_names ~const e1)
  | _ -> None

let check_can_dot env m0236_prep tys exp at =
  match m0236_prep, tys with
  | Some (id, e, es_rest, Some inferred), receiver_ty :: _ ->
    (match exp.it, path_names ~const:true exp with
     | DotE (old_receiver, _, _), Some written ->
       (* Suggest `M.f(e, ...)` -> `e.f(...)` only when `e` infers to the SAME receiver type —
          a mere subtype could change the chosen instantiation...
          (This check runs for every function: it also links the fields of the two types for the language server.) *)
       if not (T.eq ~src_fields:env.srcs inferred receiver_ty) then () else
       (* ...when the first parameter is named `self`, as the dot notation requires... *)
       if (match receiver_ty with T.Named ("self", _) -> false | _ -> true) then () else
       (* ...and when `e.f` still resolves to the same `M.f` (or `M.N.f`) — a same-named function field on the receiver would shadow it. *)
       (match resolve_dot_callee env id e.at inferred (T.promote inferred) with
        | DotField _ -> ()
        | DotCtxDot (Error _, _) -> ()
        | DotCtxDot (Ok {path; _}, _) ->
          if path_names ~const:false path = Some written then
            (match Source_cache.read_region_in env.src_cache e.at with
             | None -> ()
             | Some receiver_text ->
               warn env at "M0236" "You can use the dot notation `%s.%s(...)` here"
                 ~edits:[edit old_receiver.at receiver_text; remove_arg_edit at e (Lib.List.hd_opt es_rest)]
                 receiver_text
                 id.it))
     | _ -> ())
  | _ -> ()


let rec infer_exp env exp : T.typ =
  infer_exp' T.as_immut env exp

and infer_exp_mut env exp : T.typ =
  infer_exp' Fun.id env exp

and infer_exp_promote env exp : T.typ =
  snd (infer_exp_and_promote env exp)

and infer_exp_and_promote env exp : T.typ * T.typ =
  let t = infer_exp env exp in
  let t' = T.promote t in
  if t' = T.Pre then
    error env exp.at "M0053"
      "cannot infer type of expression while trying to infer surrounding class type,\nbecause its type is a forward reference to type%a"
      display_typ_expand t;
  t, t'


and infer_exp_wrapper inf f env exp : T.typ =
  assert (exp.note.note_typ = T.Pre);
  let t = inf env exp in
  assert (t <> T.Pre);
  let t' = f t in
  if not env.pre then begin
    let t'' = T.normalize t' in
    assert (t'' <> T.Pre);
    let note_eff = A.infer_effect_exp exp in
    exp.note <- {note_typ = t''; note_eff}
  end;
  t'

and infer_exp' f env exp : T.typ = infer_exp_wrapper infer_exp'' f env exp

and infer_exp'' env exp : T.typ =
  let context = env.context in
  let in_actor = env.in_actor in
  let in_local_actor = env.in_local_actor in
  let env = {env with in_actor = false; in_local_actor = false; in_prog = false; context = exp.it::env.context} in
  match exp.it with
  | HoleE (_, e) ->
    (* TODO: this should probably be an assert, not an error *)
      error env exp.at "M0232" "cannot infer type of implicit argument"
  | PrimE "_" -> T.Non
  | PrimE _ ->
    error env exp.at "M0054" "cannot infer type of primitive"
  | VarE id ->
    use_identifier env id.it;
    (match T.Env.find_opt id.it env.vals with
    | Some (T.Pre, _, _, _) ->
      error env id.at "M0055" "cannot infer type of forward variable %s" id.it;
    | Some (t, _, _, Unavailable) ->
      if !Flags.compiled then
        error env id.at "M0056" "variable %s is in scope but not available in compiled code" id.it
      else t
    | Some (t, at_def, _, Available) ->
      id.note <- (if T.is_mut t then (Var, None) else (Const, None));
      (* A variable bound OUTSIDE the enclosing actor* body -- the same binding (by its site),
         not merely the same name -- is a capture. Captured code (a module or local function)
         is not checked here (that needs its transitive dependencies); any other captured value
         must be projectable. *)
      (match env.local_actor_outer with
       | Some outer when not env.pre ->
         (match T.Env.find_opt id.it outer with
          | Some (_, at_outer, _, _) when at_outer = at_def ->
            (match T.promote t with
             | T.Obj (T.Module, _, _) | T.Func (T.Local, _, _, _, _) -> ()
             | _ -> check_local_actor_value env id.at ("capture of " ^ id.it) t)
          | _ -> ())
       | _ -> ());
      t
    | None ->
      let candidate_libs =
        if Option.is_some(!Flags.implicit_package) then
          T.Env.to_seq env.libs |>
            Seq.filter (fun (name, info) ->
              is_implicit_package info.lib_package &&
                let lib_id = Filename.basename name |> Filename.chop_extension in
                lib_id = id.it) |>
            List.of_seq
        else []
      in
      match candidate_libs with
      | [(name, info)] ->
        let typ = info.lib_typ in
        id.note <-
          (Const, Some { it = ImplicitLibE name; at = exp.at; note = {note_typ = typ; note_eff = T.Triv} });
        typ
      | c1::c2::cs ->
        let import_suggestions = List.map (fun (name, _) -> Suggest.module_name_as_url name) candidate_libs in
        error env id.at "M0057"
          ~spans:[primary env id.at "help: Did you mean to import %s?" (String.concat " or " import_suggestions)]
          "unbound variable %s%a"
          id.it
          display_vals env.vals
      | [] ->
        error env id.at "M0057"
          ~spans:(suggest_span env id.at
            (Suggest.suggest_id "variable" id.it (T.Env.keys env.vals)))
          "unbound variable %s%a" id.it
          display_vals env.vals
    )
  | LitE lit ->
    T.Prim (infer_lit env lit exp.at)
  | ActorUrlE exp' ->
    if not env.pre then check_exp_strong env T.text exp';
    error env exp.at "M0058" "no type can be inferred for actor reference"
  | LocalActorRefE exp' ->
    (* Like `actor "url"`, a
       reference has no type of its own -- it takes the expected actor* type. *)
    if not env.pre then check_exp_strong env T.(Tup [Opt (Prim Principal); Prim Principal]) exp';
    error env exp.at "M0058" "no type can be inferred for actor* reference"
  | UnE (ot, op, exp1) ->
    let t1 = infer_exp_promote env exp1 in
    let t = Operator.type_unop op t1 in
    if not env.pre then begin
      assert (!ot = Type.Pre);
      if not (Operator.has_unop op t) then
        error env exp.at "M0059" "operator is not defined for operand type%a"
          display_typ_expand t;
      ot := t;
    end;
    t
  | BinE (ot, exp1, op, exp2) ->
    let t1, t2 = infer_bin_exp env exp1 exp2 in
    let t = Operator.type_binop op (T.lub ~src_fields:env.srcs (T.promote t1) (T.promote t2)) in
    if not env.pre then begin
      assert (!ot = Type.Pre);
      if not (Operator.has_binop op t) then
        error_bin_op env exp.at t1 t2
      else if op = Operator.SubOp && eq env exp.at t T.nat then
        warn env exp.at "M0155" "operator may trap for inferred type%a"
          display_typ_expand t;
      ot := t
    end;
    t
  | RelE (ot, exp1, op, exp2) ->
    if not env.pre then begin
      assert (!ot = Type.Pre);
      let t1, t2 = infer_bin_exp env exp1 exp2 in
      let t = Operator.type_relop op (T.lub ~src_fields:env.srcs (T.promote t1) (T.promote t2)) in
      if not (Operator.has_relop op t) then
        error_bin_op env exp.at t1 t2;
      (* operands that already have the single-valued type were declared so on purpose,
         but a literal-like operand only takes its type from the other one *)
      let checked = is_explicit_exp exp1 <> is_explicit_exp exp2 in
      (* Not at Any under --experimental-local-actors: some actor* identity projections are
         typed at Any until they get a concrete type, and comparing them is meaningful.
         Without the flag, comparisons at Any keep M0276 (run-drun/options.mo). *)
      let actor_star_any = !Flags.experimental_local_actors && (match t with T.Any -> true | _ -> false) in
      if checked && eq env exp.at t T.Any && not actor_star_any then
        warn env exp.at "M0276"
          "this comparison always has the same result, because both operands are compared at type%a\nwhich has a single value"
          display_typ_expand t
      else if T.singleton t && not actor_star_any && not (eq env exp1.at t t1 && eq env exp2.at t t2) then
        if eq env exp.at t1 t2 then
          warn env exp.at "M0276"
            "this comparison always has the same result, because it compares abstract type%a\nto itself at supertype%a\nwhich has a single value"
            display_typ_expand t1
            display_typ_expand t
        else
          warn env exp.at "M0276"
            "this comparison always has the same result, because it compares type%a\nwith type%a\nat their common supertype%a\nwhich has a single value"
            display_typ_expand t1
            display_typ_expand t2
            display_typ_expand t
      else if not (eq env exp1.at t t1 || eq env exp2.at t t2) && not (sub env exp1.at T.nat t1 && sub env exp2.at T.nat t2) then
        if eq env exp.at t1 t2 then
          warn env exp.at "M0061"
            "comparing abstract type%a\nto itself at supertype%a"
            display_typ_expand t1
            display_typ_expand t
        else
          warn env exp.at "M0062"
            "comparing incompatible types%a\nand%a\nat common supertype%a"
            display_typ_expand t1
            display_typ_expand t2
            display_typ_expand t;
      ot := t;
    end;
    T.bool
  | ShowE (ot, exp1) ->
    if not env.pre then begin
      let t = infer_exp_promote env exp1 in
      if not (Show.can_show t) then
        error env exp.at "M0063" "show is not defined for operand type%a"
          display_typ_expand t;
      ot := t
    end;
    T.text
  | ToCandidE exps ->
    if not env.pre then begin
        let ts = List.map (infer_exp env) exps in
        if not (T.shared (T.seq ts)) then
          error env exp.at "M0175" "to_candid argument must have shared type, but instead has non-shared type%a"
            display_typ_expand (T.seq ts);
      end;
    T.Prim T.Blob
  | FromCandidE exp1 ->
    error env exp.at "M0176" "from_candid requires but is missing a known type (from context)"
  | TupE exps ->
    let ts = List.map (infer_exp env) exps in
    T.Tup ts
  | OptE exp1 ->
    let t1 = infer_exp env exp1 in
    T.Opt t1
  | DoOptE exp1 ->
    let env' = add_lab env "!" (T.Prim T.Null) in
    let t1 = infer_exp env' exp1 in
    T.Opt t1
  | BangE exp1 ->
    begin
      let t1 = infer_exp_promote env exp1 in
      if Option.is_none (T.Env.find_opt "!" env.labs) then
        local_error env exp.at "M0064" "misplaced '!' (no enclosing 'do ? { ... }' expression)";
      expect_option_type ~op:"!" env exp1 t1
    end
  | TagE (id, exp1) ->
    let t1 = infer_exp env exp1 in
    Field_sources.add_src env.srcs id.at;
    T.Variant [T.{lab = id.it; typ = t1; src = {empty_src with track_region = id.at}}]
  | ProjE (exp1, n) ->
    let t1 = infer_exp_promote env exp1 in
    (try
      let ts = T.as_tup_sub n t1 in
      match List.nth_opt ts n with
      | Some t -> t
      | None ->
        error env exp.at "M0066" "tuple projection %n is out of bounds for type%a"
          n
          display_typ_expand t1
    with Invalid_argument _ ->
      error env exp1.at "M0067"
        "expected tuple type, but expression produces type%a"
        display_typ_expand t1
    )
  | ObjBlockE (exp_opt, obj_sort, typ_opt, dec_fields) as e ->
    check_local_actor_persistence env obj_sort;
    let _typ_opt = infer_migration env obj_sort exp_opt in
    if obj_sort.it = T.Actor then begin
      error_in Flags.[WASIMode] env exp.at "M0068"
        "actors are not supported";
      match context with
      | (AsyncE _ :: AwaitE _ :: _ :: _ ) ->
         error_in Flags.[ICMode] env exp.at "M0069"
           "non-toplevel actor; an actor can only be declared at the toplevel of a program"
      | _ -> ()
      end;
    let env' =
      if obj_sort.it = T.Actor then
        { env with
          in_actor = true;
          async = C.SystemCap C.top_cap }
      else env
    in
    let t = infer_obj env' obj_sort exp_opt dec_fields exp.at in
    begin match env.pre, typ_opt with
      | false, (_, Some typ) ->
        let t' = check_typ env' typ in
        (match sub_explained env exp.at t t' with
        | T.Incompatible explanation ->
          local_error env exp.at "M0192"
            "body of type%a\ndoes not match expected type%a%a"
            display_typ_expand t
            display_typ_expand t'
            (display_explanation t t') explanation
        | T.Compatible -> detect_lost_fields env t' e)
      | _ -> ()
    end;
    t
  | ObjE (exp_bases, exp_fields) ->
    infer_check_bases_fields env [] exp.at exp_bases exp_fields
  | DotE (exp1, id, _) ->
    (match try_infer_dot_exp env exp.at exp1 id with
    | Ok t -> t
    | Error mk_e ->
      if env.pre && env.type_recovery then T.Non else
      let e = mk_e() in
      Diag.add_msg env.msgs e;
      raise Recover)
  | AssignE (exp1, exp2) ->
    if not env.pre then begin
      (match exp1.it with
       | VarE id -> assign_identifier env id.it
       | _ -> ());
      let t1 = infer_exp_mut env exp1 in
      try
        let t2 = T.as_mut t1 in
        check_exp_strong env t2 exp2
      with Invalid_argument _ ->
        error env exp.at "M0073" "expected mutable assignment target";
    end;
    T.unit
  | ArrayE (mut, exps) ->
    let ts = List.map (infer_exp env) exps in
    let t1 = List.fold_left (T.lub ~src_fields:env.srcs) T.Non ts in
    if not env.pre && inconsistent t1 ts then
      warn env exp.at "M0074"
        "this array has type%a\nbecause elements have inconsistent types"
        display_typ (T.Array t1);
    T.Array (match mut.it with Const -> t1 | Var -> T.Mut t1)
  | IdxE (exp1, exp2) ->
    let t1 = infer_exp_promote env exp1 in
    begin match t1 with
    | T.(Prim Blob) ->
      if not env.pre then check_exp_strong env T.nat exp2;
      T.(Prim Nat8)
    | _ ->
      try
        let t = T.as_array_sub t1 in
        if not env.pre then check_exp_strong env T.nat exp2;
        t
      with Invalid_argument _ ->
        error env exp1.at "M0075"
          "expected array type or Blob, but expression produces type%a"
          display_typ_expand t1
    end
  | FuncE (name, shared_pat, typ_binds, pat, typ_opt, note, exp1) ->
    if not env.pre && not in_actor && not in_local_actor && T.is_shared_sort shared_pat.it then begin
      error_in Flags.[WASIMode] env exp1.at "M0076"
        "shared functions are not supported";
      if not in_actor then
        error_in Flags.[ICMode] env exp1.at "M0077"
          "a shared function is only allowed as a public field of an actor";
    end;
    if not env.pre && T.is_shared_sort shared_pat.it && Option.is_none typ_opt then
      warn env exp1.at "M0242" "this declares an implicit oneway function.\n  if this is intentional, annotate explicitly with `: ()`, otherwise annotate with `: async ()`";
    let typ = match typ_opt with
      | Some typ -> typ
      | None -> {it = TupT []; at = no_region; note = T.Pre}
    in
    let kind = annotated_body_kind shared_pat.it typ_opt in
    let typ_binds, exp1 = elab_func_body ~local_actor:in_local_actor env name shared_pat.it kind (pat, typ_opt) typ_binds exp1 note in
    let sort, ve = check_shared_pat ~local_actor:in_local_actor ~typ_opt env shared_pat in
    let cs, tbs, te, ce = check_typ_binds env typ_binds in
    let c, ts2 = as_codomT sort typ in
    check_shared_return env typ.at sort c ts2;
    let env' = infer_async_cap (adjoin_typs env te ce) sort cs tbs (Some exp1) exp.at in
    let t1, ve1 = infer_pat_exhaustive (if T.is_shared_sort sort then local_error else warn) env' pat in
    let ve2 = T.Env.adjoin ve ve1 in
    let ts2 = List.map (check_typ_item env') ts2 in
    typ.note <- T.seq ts2; (* HACK *)
    let codom = T.codom c (fun () -> T.Con(List.hd cs,[])) ts2 in
    if not env.pre then begin
      let env'' =
        { env' with
          labs = T.Env.empty;
          rets = Ret codom;
          (* async = None; *) }
      in
      let initial_usage = enter_scope env'' in
      check_exp_strong (adjoin_vals env'' ve2) codom exp1;
      leave_scope env ve2 initial_usage;

      if Type.is_shared_sort sort then begin
        check_shared_binds env exp.at tbs;
        if not (T.shared t1) then
          error_shared env t1 pat.at "M0031"
            "shared function has non-shared parameter type%a"
            display_typ_expand t1;
        List.iter (fun t ->
          if not (T.shared t) then
            error_shared env t typ.at "M0032"
              "shared function has non-shared return type%a"
              display_typ_expand t;
        ) ts2;
        match c, ts2 with
        | T.Returns, [] when sort = T.Shared T.Write -> ()
        | T.Promises, _ -> ()
        | _ ->
          error env typ.at "M0041" "shared function has non-async result type%a"
            display_typ_expand codom
      end
    end;
    let ts1 = match pat.it with TupP _ -> T.seq_of_tup t1 | _ -> [t1] in
    T.Func (sort, c, T.close_binds cs tbs, List.map (T.close cs) ts1, List.map (T.close cs) ts2)
  | CallE (par_opt, exp1, inst, exp2) ->
    let t = infer_call env exp1 inst exp2 exp.at None in
    if not env.pre then check_parenthetical env (Some exp1.note.note_typ) par_opt;
    t
  | BlockE decs ->
    let t, _ = infer_block env decs exp.at false in
    t
  | NotE exp1 ->
    if not env.pre then check_exp_strong env T.bool exp1;
    T.bool
  | AndE (exp1, exp2) ->
    if not env.pre then begin
      check_exp_strong env T.bool exp1;
      check_exp_strong env T.bool exp2
    end;
    T.bool
  | OrE (exp1, exp2) ->
    if not env.pre then begin
      check_exp_strong env T.bool exp1;
      check_exp_strong env T.bool exp2
    end;
    T.bool
  | NullCoalesceE (e1, e2) ->
    let t1 = infer_exp env e1 in
    let t_inner1 = expect_option_type ~op:"??" env e1 t1 in
    let t2 = infer_exp env e2 in
    let t = T.lub ~src_fields:env.srcs t_inner1 t2 in
    if not env.pre && inconsistent t [t_inner1; t2] then
      error_inconsistent_type env exp.at e1.at t_inner1 e2.at t2;
    t
  | IfE (exp1, exp2, exp3) ->
    if not env.pre then check_exp_strong env T.bool exp1;
    let t2 = infer_exp env exp2 in
    let t3 = infer_exp env exp3 in
    let t = T.lub ~src_fields:env.srcs t2 t3 in
    if not env.pre && inconsistent t [t2; t3] then
      warn env exp.at "M0081"
        "this if has type%a\nbecause branches have inconsistent types,\ntrue produces%a\nfalse produces%a"
        display_typ t
        display_typ_expand t2
        display_typ_expand t3;
    t
  | SwitchE (exp1, cases) ->
    let t1 = infer_exp_promote env exp1 in
    let t = infer_cases env t1 T.Non cases in
    if not env.pre then
      coverage_cases "switch" env cases t1 exp.at;
    t
  | TryE (exp1, cases, exp2_opt) ->
    let t1 = infer_exp env exp1 in
    let t2 = infer_cases env T.catch T.Non cases in
    if not env.pre then begin
      check_ErrorCap env "try" exp.at;
      if cases <> [] then
        coverage_cases "try handler" env cases T.catch exp.at;
      Option.iter (check_exp_strong { env with async = C.NullCap; rets = NoRet; labs = T.Env.empty } T.unit) exp2_opt
    end;
    T.lub ~src_fields:env.srcs t1 t2
  | WhileE (exp1, exp2, flags) ->
    if not env.pre then begin
      check_exp_strong env T.bool exp1;
      check_loop_body env exp2 flags ~loop_typ:T.unit
    end;
    T.unit
  | LoopE (exp1, None, flags) ->
    if not env.pre then begin
      check_loop_body env exp1 flags ~loop_typ:T.Non
    end;
    T.Non
  | LoopE (exp1, Some exp2, flags) ->
    if not env.pre then begin
      check_loop_body env exp1 flags ~loop_typ:T.unit;
      check_exp_strong env T.bool exp2
    end;
    T.unit
  | ForE (pat, exp1, exp2, flags) ->
    if not env.pre then begin
      let t1 = infer_exp_promote env exp1 in
      (try
        let _, tfs = T.as_obj_sub ["next"] t1 in
        let t = T.lookup_val_field "next" tfs in
        let t1, t2 = T.as_mono_func_sub t in
        if not (sub env exp1.at T.unit t1) then raise (Invalid_argument "");
        let t2' = T.as_opt_sub t2 in
        let ve = check_pat_exhaustive warn env t2' pat in
        check_loop_body (adjoin_vals env ve) exp2 flags ~loop_typ:T.unit
      with Invalid_argument _ | Not_found ->
        local_error env exp1.at "M0082"
          "expected iterable type, but expression has type%a"
          display_typ_expand t1
      );
    end;
    T.unit
  | LabelE (id, typ, exp1) ->
    let t = check_typ env typ in
    if not env.pre then check_exp (add_lab env id.it t) t exp1;
    t
  | DebugE exp1 ->
    if not env.pre then check_exp_strong env T.unit exp1;
    T.unit
  | BreakE (kind, None, exp1) ->
    (match env.closest_loop with
    | None ->
      let op = match kind with Break -> "break" | Continue -> "continue" in
      local_error env exp.at "M0238" "%s outside of loop" op
    | Some (flags, loop_typ) ->
      let loop_typ = match kind with
        | Break -> (flags.has_break <- true; loop_typ)
        | Continue -> (flags.has_continue <- true; T.unit)
      in
      if not env.pre then check_exp_strong env loop_typ exp1);
    T.Non
  | BreakE (kind, Some id, exp1) ->
    (match T.Env.find_opt id.it env.labs with
    | Some t ->
      if not env.pre then check_exp env t exp1
    | None -> match Lib.String.chop_prefix "continue " id.it with
      | Some name when T.Env.mem name env.labs ->
        local_error env exp.at "M0238" "continue outside of loop"
      | name ->
        local_error env id.at "M0083"
          ~spans:(suggest_span env id.at (Suggest.suggest_id "label" id.it (T.Env.keys env.labs)))
          "unbound label %s%a"
           (Option.value ~default:id.it name)
           display_labs env.labs
    );
    T.Non
  | RetE exp1 ->
    if not env.pre then begin
      match env.rets with
      | Ret T.Pre ->
        local_error env exp.at "M0084" "cannot infer return type"
      | Ret t ->
        check_exp_strong env t exp1
      | BimatchRet k ->
        k env exp1
      | NoRet ->
        local_error env exp.at "M0085" "misplaced return"
    end else begin
      (* Pre-pass must still run BimatchRet to infer return types for generic lambdas *)
      match env.rets with
      | BimatchRet k -> k env exp1
      | _ -> ()
    end;
    T.Non
  | ThrowE exp1 ->
    if not env.pre then begin
      check_ErrorCap env "throw" exp.at;
      check_exp_strong env T.throw exp1
    end;
    T.Non
  | AsyncE (par_opt, s, typ_bind, exp1) ->
    error_in Flags.[WASIMode] env exp1.at "M0086"
      "async expressions are not supported";
    if not env.pre then check_parenthetical env None par_opt;
    let t1, next_cap = check_AsyncCap env "async expression" exp.at in
    let c, tb, ce, cs = check_typ_bind env typ_bind in
    let ce_scope = T.Env.add T.default_scope_var c ce in (* pun scope var with c *)
    let env' =
      {(adjoin_typs env ce_scope cs) with
        labs = T.Env.empty;
        rets = Ret T.Pre;
        async = next_cap c;
        scopes = T.ConEnv.add c exp.at env.scopes } in
    let t = infer_exp env' exp1 in
    let t' = T.open_ [t1] (T.close [c] t)  in
    if s = T.Fut && not (T.shared_async_content t') then
      error_shared env t' exp1.at "M0033" "async type has non-shared content type%a"
        display_typ_expand t';
    T.Async (s, t1, t')
  | AwaitE (s, exp1) ->
    let t0 = check_AwaitCap env "await" exp.at in
    let t1 = infer_exp_promote env exp1 in
    let s1 = match s with
      | T.AwaitFut _ -> T.Fut (* we can await/await? an async *)
      | T.AwaitCmp -> T.Cmp in (* we can await* an async* *)
    (try
       let (t2, t3) = T.as_async_sub s1 t0 t1 in
       if not (eq env exp.at t0 t2) then begin
          local_error env exp1.at "M0087"
            "ill-scoped await: expected async type from current scope %a, found async type from other scope %a%a%a"
            T.pp_typ t0
            T.pp_typ t2
            (associated_region env exp.at) t0
            (associated_region env exp.at) t2;
         scope_info env t0 exp.at;
         scope_info env t2 exp.at;
       end;
       t3
     with Invalid_argument _ ->
       error env exp1.at "M0088"
         "expected async%s type, but expression has type%a%s"
         (if s1 = T.Fut then "" else "*")
         display_typ_expand t1
         (if T.is_async t1 then
            (if s1 = T.Fut then
              "\nUse keyword 'await*' (not 'await' or 'await?') to consume this type."
            else
              "\nUse keyword 'await' or 'await?' (not 'await*') to consume this type.")
          else "")
    )
  | AssertE (_, exp1) ->
    if not env.pre then check_exp_strong env T.bool exp1;
    T.unit
  | AnnotE (exp1, typ) ->
    let t = check_typ env typ in
    if not env.pre then check_exp_strong env t exp1;
    t
  | IgnoreE exp1 ->
    if not env.pre then begin
      check_exp_strong env T.Any exp1;
      if sub env exp1.at exp1.note.note_typ T.unit then
        warn env exp.at "M0089" "redundant ignore, operand already has type ()";
      if T.is_cmp exp1.note.note_typ then
        warn env exp.at "M0222" "ignored argument of `async*` type has no effect"
    end;
    T.unit
  | ImportE (f, ri) ->
    check_import env exp.at f ri
  | ImplicitLibE lib ->
    match T.Env.find_opt lib env.libs with
    | Some info -> info.lib_typ
    | None -> failwith "ImplicitLibE not found in env.libs"

and infer_bin_exp env exp1 exp2 =
  match is_explicit_exp exp1, is_explicit_exp exp2 with
  | true, false ->
    let t1 = T.normalize (infer_exp env exp1) in
    if not env.pre then check_exp_weak env t1 exp2;
    t1, t1
  | false, true ->
    let t2 = T.normalize (infer_exp env exp2) in
    if not env.pre then check_exp_weak env t2 exp1;
    t2, t2
  | _ ->
    let t1 = T.normalize (infer_exp env exp1) in
    let t2 = T.normalize (infer_exp env exp2) in
    t1, t2

(* Returns `Ok` on an object with a matching field, `Error` with the message to report.
   Dot callees take a different path: [infer_callee] resolves them via [resolve_dot_callee], where contextual dot may apply. *)
and try_infer_dot_exp env at exp id =
  let t0, t1 = infer_exp_and_promote env exp in
  match dot_field_view id.it t1 with
  | None -> Error (fun () -> dot_error_not_obj env exp.at t0)
  | Some fs -> begin
    match T.lookup_val_field_opt id.it fs with
    | Some(T.Pre) ->
      error env at "M0071"
        "cannot infer type of forward field reference %s"
        id.it
    | Some(t) ->
      if not env.pre then begin
        check_deprecation env at "field" id.it (T.lookup_val_deprecation id.it fs);
        warn_deprecated_vals env id fs
      end;
      Ok(t)
    | None ->
      Error (fun () -> dot_error_missing_field env id t0 fs)
    end

and infer_exp_field env rf =
  let { mut; id; exp } = rf.it in
  let t = infer_exp env exp in
  let t1 = if mut.it = Syntax.Var then T.Mut t else t in
  Field_sources.add_src env.srcs id.at;
  T.{lab = id.it; typ = t1; src = {empty_src with track_region = id.at}}

and infer_check_bases_fields env (check_fields : T.field list) exp_at exp_bases exp_fields =
  let open List in
  check_ids env "object" "field"
    (map (fun (ef : exp_field) -> ef.it.id) exp_fields);

  let infer_or_check (exp_field : exp_field) =
    let id = exp_field.it.id.it in
    match T.find_val_field_opt id check_fields with
    | Some ft ->
      check_exp_field env exp_field [ft];
      ft
    | _ -> infer_exp_field env exp_field
  in
  let fts = map infer_or_check exp_fields in
  let bases = map (fun b -> infer_exp_promote env b, b) exp_bases in

  (* removing explicit fields from the bases *)
  let strip (base_t, base) =
    let s, base_fs, base_tfs =
      try T.as_obj' base_t with Invalid_argument _ ->
        error env base.at "M0093"
          "expected object type, but expression produces type%a"
          display_typ_expand base_t in
    (* forbid actors as bases *)
    if s = T.Actor then
      error env base.at "M0178"
        "actors cannot serve as bases in record extensions";
    T.(Obj (Object, filter (fun ft -> Option.is_none (T.lookup_val_field_opt ft.T.lab fts)) base_fs, base_tfs))
  in
  let stripped_bases = map strip bases in

  let field_map = Hashtbl.create 0 in
  let typ_field_map = Hashtbl.create 0 in
  iter2 (fun t exp ->
    let _, fs, tfs = T.as_obj' t in
    fs |> iter (fun f ->
      match Hashtbl.find_opt field_map f.T.lab with
      | Some at ->
        info env at "field also present in base, here (consider overwriting)";
        error env exp.at "M0177" "ambiguous field in base%a" display_lab f.T.lab
      | None -> Hashtbl.add field_map f.T.lab exp.at);
    tfs |> iter (fun tf ->
      match Hashtbl.find_opt typ_field_map tf.T.lab with
      | Some (typ, at) ->
        if not (T.eq_con typ tf.T.typ) then begin
          info env at "type field also present in base, here";
          error env exp.at "M0177" "ambiguous type field in base%a" display_lab tf.T.lab
        end;
      | None -> Hashtbl.add typ_field_map tf.T.lab (tf.T.typ, exp.at))
  ) stripped_bases exp_bases;

  let t_base = T.(fold_left (glb ~src_fields:env.srcs) (Obj (Object, [], [])) stripped_bases) in
  T.(glb ~src_fields:env.srcs t_base (Obj (Object, sort T.compare_field fts, [])))

and check_exp_strong env t exp =
  check_exp {env with weak = false} t exp

and check_exp_weak env t exp =
  check_exp {env with weak = true} t exp

and check_exp env t exp =
  assert (not env.pre);
  assert (exp.note.note_typ = T.Pre);
  assert (t <> T.Pre);
  let t' = check_exp' env (T.normalize t) exp in
  let e = A.infer_effect_exp exp in
  exp.note <- {exp.note with note_typ = t'; note_eff = e}

and check_exp' env0 t exp : T.typ =
  let env = {env0 with in_prog = false; in_actor = false; context = exp.it :: env0.context } in
  match exp.it, t with
  | HoleE (hole_name, exp_ref), hole_typ ->
    check_hole env exp.at hole_name hole_typ exp_ref;
    t
  | PrimE s, T.Func _ ->
    t
  | LitE lit, _ ->
    check_lit env t lit exp.at true;
    t
  | ActorUrlE exp', t' ->
    check_exp_strong env T.text exp';
    begin match T.normalize t' with
    | T.(Obj (Actor, _, _)) -> t'
    | _ -> error env exp.at "M0090" "actor reference must have an actor type"
    end
  | LocalActorRefE exp', t' ->
    check_exp_strong env T.(Tup [Opt (Prim Principal); Prim Principal]) exp';
    begin match T.normalize t' with
    | T.(Obj (LocalActor, _, _)) -> t'
    | _ -> error env exp.at "M0090" "actor* reference must have an actor* type"
    end
  | UnE (ot, op, exp1), _ when Operator.has_unop op t ->
    ot := t;
    check_exp env t exp1;
    t
  | BinE (ot, exp1, op, exp2), _ when Operator.has_binop op t ->
    ot := t;
    check_exp env t exp1;
    check_exp env t exp2;
    if env.weak && op = Operator.SubOp && eq env exp.at t T.nat then
      warn env exp.at "M0155" "operator may trap for inferred type%a"
        display_typ_expand t;
    t
  | ToCandidE exps, _ ->
    if not env.pre then begin
      let ts = List.map (infer_exp env) exps in
      if not (sub env exp.at (T.Prim T.Blob) t) then
        error env exp.at "M0172" "to_candid produces a Blob that is not a subtype of%a"
          display_typ_expand t;
      if not (T.shared (T.seq ts)) then
          error env exp.at "M0173" "to_candid argument must have shared type, but instead has non-shared type%a"
          display_typ_expand (T.seq ts);
      end;
    T.Prim T.Blob
  | FromCandidE exp1, t when T.shared t && T.is_opt t ->
    check_exp env (T.Prim T.Blob) exp1;
    t
  | FromCandidE _, t ->
    error env exp.at "M0174" "from_candid produces an optional shared type, not type%a"
      display_typ_expand t
  | TupE exps, T.Tup ts when List.length exps = List.length ts ->
    List.iter2 (check_exp env) ts exps;
    t
  | ObjE (exp_bases, exp_fields), T.Obj(T.Object, fs, tfs) ->
    let t' = infer_check_bases_fields env fs exp.at exp_bases exp_fields in
    let fs', tfs' = match T.promote t' with
      | T.Obj(T.Object, fs', tfs') -> fs', tfs'
      | _ -> [], []
    in
    let missing_val_field_labs = fs
      |> List.filter T.(fun ft -> Option.is_none (lookup_val_field_opt ft.lab fs'))
      |> List.map (fun ft -> Printf.sprintf "'%s'" ft.T.lab)
    in
    begin match missing_val_field_labs with
    | [] -> check_inferred env0 env t t' exp
    | fts ->
      (* Future work: Replace this error with a general subtyping error once better explanations are available. *)
      let s = if List.length fts = 1 then "" else "s" in
      local_error env exp.at "M0151" "missing field%s %s from expected type%a" s (String.concat ", " fts) display_typ_expand t;
      t'
    end
  | OptE exp1, _ when T.is_opt t ->
    check_exp env (T.as_opt t) exp1;
    t
  | DoOptE exp1, _ when T.is_opt t ->
    let env' = add_lab env "!" (T.Prim T.Null) in
    check_exp env' (T.as_opt t) exp1;
    t
  | BangE exp1, t ->
    if Option.is_none (T.Env.find_opt "!" env.labs) then
      local_error env exp.at "M0064" "misplaced '!' (no enclosing 'do ? { ... }' expression)";
    check_exp env (T.Opt t) exp1;
    t
  | ArrayE (mut, exps), T.Array t' ->
    if (mut.it = Var) <> T.is_mut t' then
      local_error env exp.at "M0091"
        "%smutable array expression cannot produce expected type%a"
        (if mut.it = Const then "im" else "")
        display_typ_expand (T.Array t');
    List.iter (check_exp env (T.as_immut t')) exps;
    t
  | AsyncE (par, s1, tb, exp1), T.Async (s2, t1', t') ->
    error_in Flags.[WASIMode] env exp1.at "M0086"
      "async expressions are not supported";
    let t1, next_cap = check_AsyncCap env "async expression" exp.at in
    if s1 <> s2 then begin
      local_error env exp.at "M0183"
        "async expression cannot produce expected async type %a.\n%s"
        display_typ_expand t
        (if s2 = T.Fut then
          "Use keyword 'async' (not 'async*') to produce the expected type."
         else
          "Use keyword 'async*' (not 'async') to produce the expected type.")
    end;
    if not (eq env exp.at t1 t1') then begin
      local_error env exp.at "M0092"
        "async at scope%a\ncannot produce expected scope%a%a%a"
        display_typ_expand t1
        display_typ_expand t1'
        (associated_region env exp.at) t1 (*FIX ME?*)
        (associated_region env exp.at) t1';
      scope_info env t1 exp.at;
      scope_info env t1' exp.at
    end;
    let c, tb, ce, cs = check_typ_bind env tb in
    let ce_scope = T.Env.add T.default_scope_var c ce in (* pun scope var with c *)
    let env' =
      {(adjoin_typs env ce_scope cs) with
        labs = T.Env.empty;
        rets = Ret t';
        async = next_cap c;
        scopes = T.ConEnv.add c exp.at env.scopes;
      } in
    check_exp env' t' exp1;
    if not env.pre then check_parenthetical env None par;
    t
  | BlockE decs, _ ->
    ignore (check_block env t decs exp.at);
    t
  | NullCoalesceE (e1, e2), _ ->
    check_exp env (T.Opt t) e1;
    check_exp env t e2;
    t
  | IfE (exp1, exp2, exp3), _ ->
    check_exp_strong env T.bool exp1;
    check_exp env t exp2;
    check_exp env t exp3;
    t
  | SwitchE (exp1, cases), _ ->
    let t1 = infer_exp_promote env exp1 in
    let env' = { env with closest_scrutinee = Some (exp1.at, t1) } in
    check_cases env' t1 t cases;
    coverage_cases "switch" env cases t1 exp.at;
    t
  | TryE (exp1, cases, exp2_opt), _ ->
    check_ErrorCap env "try" exp.at;
    check_exp env t exp1;
    check_cases env T.catch t cases;
    if cases <> []
    then coverage_cases "try handler" env cases T.catch exp.at;
    if not env.pre then
      Option.iter (check_exp_strong { env with async = C.NullCap; rets = NoRet; labs = T.Env.empty } T.unit) exp2_opt;
    t
  | FuncE (name, shared_pat, [], pat, typ_opt, note, body), T.Func (s, c, tbs, ts1, ts2) ->
    begin match checked_body_kind shared_pat.it typ_opt s tbs ts2 with
    | None -> check_inferred env0 env t (infer_exp env0 exp) exp
    | Some kind ->
      let env', t2, codom, body =
        check_func_step ~in_local_actor:env0.in_local_actor env0.in_actor env (name, shared_pat, pat, typ_opt, note, body) kind exp.at (s, c, ts1, ts2) in
      check_func_return env body t2 codom;
      check_exp_strong env' t2 body;
      t
    end
  | CallE (par_opt, exp1, inst, exp2), _ ->
    let t' = infer_call env exp1 inst exp2 exp.at (Some t) in
    check_sub_explained env exp1.at t' t (fun explanation ->
      local_error env0 exp.at "M0096"
        "expression of type%a\ncannot produce expected type%a%a"
        display_typ_expand t'
        display_typ_expand t
        (display_explanation t t') explanation);
    if not env.pre then check_parenthetical env (Some exp1.note.note_typ) par_opt;
    t'
  | TagE (id, exp1), T.Variant fs when List.exists (fun T.{lab; _} -> lab = id.it) fs ->
    let {T.typ; _} = List.find (fun T.{lab; typ;_} -> lab = id.it) fs in
    check_exp env typ exp1;
    t
  | (ImportE _ | ImplicitLibE _), t ->
    t
  | LoopE (exp1, None, flags), _ ->
    check_loop_body env exp1 flags ~loop_typ:t;
    t
  | _, _ ->
    let t' = infer_exp env0 exp in
    check_inferred env0 env t t' exp

and check_hole env at hole_name hole_typ exp_ref =
  match resolve_hole env at hole_name hole_typ with
  | Ok ({path; _}, []) ->
    exp_ref := path;
    check_exp env hole_typ path
  | Ok ({path; _}, bindings) ->
    let env_rec = List.fold_left (fun env (name, typ, _) ->
      { env with
        vals = T.Env.add name
          (typ, Source.no_region, Scope.Declaration, Available) env.vals;
        modules = add_module name typ env.modules;
      }
    ) env bindings in
    List.iter (fun (_, typ, func_exp) -> check_exp env_rec typ func_exp) bindings;
    check_exp env_rec hole_typ path;
    exp_ref := mk_recursive_block at bindings path hole_typ
  | Error (HoleAmbiguous ambiguous_candidates) ->
    let descs = List.map desc_of_candidate ambiguous_candidates in
    let notes = [Printf.sprintf "The ambiguous implicit candidates are: %s." (String.concat ", " descs)] in
    error env at "M0231" ~notes "ambiguous implicit argument %s of type %a."
      ("named " ^ quote hole_name) display_typ hole_typ
  | Error (HoleSuggestions (lib_terms, derivation_notes)) ->
    if env.pre then () else
    let derivation_sug = render_derivation_leaves env derivation_notes in
    let import_sug =
      if lib_terms = [] then
        if derivation_sug <> [] then [] else
        let desc = " named " ^ quote hole_name in
        [Stdlib.Format.sprintf
          "If you're trying to omit an implicit argument%s you need to have a matching declaration%s in scope."
          desc desc]
      else
        (* Nested candidates within one lib share an import; dedupe the suggestions *)
        let imports = List.sort_uniq String.compare (List.filter_map import_suggestion_of_candidate lib_terms) in
        [Stdlib.Format.sprintf "Did you mean to import %s?" (String.concat " or " imports)]
    in
    let notes = import_sug @ derivation_sug in
    local_error ~notes env at "M0230" "Cannot determine implicit argument %s of type%a"
      (quote hole_name)
      display_typ hole_typ

and check_inferred env0 env t t' exp =
  (match sub_explained env exp.at t' t with
  | T.Incompatible explanation ->
    local_error env0 exp.at "M0096"
      "expression of type%a\ncannot produce expected type%a%a%s"
      display_typ_expand t'
      display_typ_expand t
      (display_explanation t' t) explanation
      (Suggest.suggest_conversion env.libs env.vals t' t)
  | T.Compatible ->
    detect_lost_fields env t exp.it);
  t'

and check_exp_field env (ef : exp_field) fts =
  let { mut; id; exp } = ef.it in
  let update_srcs src =
    if !Mo_config.Flags.typechecker_combine_srcs then
      let r1 = src.T.track_region in
      let r2 = id.at in
      let srcs =
        Region_set.union
          (Field_sources.get_srcs env.srcs r1)
          (Field_sources.get_srcs env.srcs r2)
      in
      Field_sources.Srcs_tbl.replace env.srcs r1 srcs;
      Field_sources.Srcs_tbl.replace env.srcs r2 srcs
  in
  let ft_opt = List.find_opt (fun ft -> ft.T.lab = id.it) fts in
  match ft_opt with
  | Some { T.lab = _; typ = T.Mut t; src } ->
    if mut.it <> Syntax.Var then
      error env ef.at "M0149" "expected mutable 'var' field %s of type%a\nbut found immutable field (insert 'var'?)"
        id.it
        display_typ t;
    update_srcs src;
    check_exp env t exp
  | Some { T.lab = _; typ = t; src } ->
    if mut.it = Syntax.Var then
      error env ef.at "M0150" "expected immutable field %s of type%a\nbut found mutable 'var' field (delete 'var'?)"
        id.it
        display_typ t;
    update_srcs src;
    check_exp env t exp
  | None ->
    if !Mo_config.Flags.typechecker_combine_srcs then
      Field_sources.add_src env.srcs id.at;
    ignore (infer_exp env exp);

(** Performs the first step of checking that the given [FuncE (_, shared_pat, [], pat, typ_opt, _, body)] expression has type [T.Func (s, c, tbs, ts1, ts2)],
  where [kind] is what [checked_body_kind] gives for [tbs].
  Used to prepare the new env for checking the elaborated body of the function.
  Returns:
  - the env for the elaborated body,
  - [exp_typ], the expected type of the elaborated body,
  - [codom], the codomain of the function (built from [ts2]). The caller must check that [sub exp_typ codom], see [check_func_return],
  - the elaborated body.
 *)
and check_func_step ?(in_local_actor = false) in_actor env (name, shared_pat, pat, typ_opt, note, body) kind at (s, c, ts1, ts2) : env * T.typ * T.typ * exp =
  let sort, ve = check_shared_pat ~local_actor:in_local_actor ~typ_opt env shared_pat in
  if not env.pre && not in_actor && not in_local_actor && T.is_shared_sort sort then
    error_in Flags.[ICMode] env body.at "M0077"
      "a shared function is only allowed as a public field of an actor";
  let typ_binds, body = elab_func_body ~local_actor:in_local_actor env name shared_pat.it kind (pat, typ_opt) [] body note in
  let cs, tbs, te, ce = check_typ_binds env typ_binds in
  (* the function's own scope, if any, stands for the expected type's binder *)
  let scopes = List.map (fun c -> T.Con (c, [])) cs in
  let ts1 = List.map (T.open_ scopes) ts1 in
  let ts2 = List.map (T.open_ scopes) ts2 in
  let env = infer_async_cap (adjoin_typs env te ce) sort cs tbs (Some body) at in
  let ve1 = check_pat_exhaustive (if T.is_shared_sort sort then local_error else warn) env (T.seq ts1) pat in
  let ve2 = T.Env.adjoin ve ve1 in
  let codom = T.codom c (fun () -> assert false) ts2 in
  let exp_typ = match typ_opt with
    | None -> codom
    | Some typ -> check_typ env typ
  in
  if sort <> s then
    error env body.at "M0094"
      "%sshared function does not match expected %sshared function type"
      (if sort = T.Local then "non-" else "")
      (if s = T.Local then "non-" else "");
  let env' =
    { env with
      labs = T.Env.empty;
      rets = Ret exp_typ; }
  in
  (adjoin_vals env' ve2), exp_typ, codom, body

(** Checks [sub exp_typ codom] for the results of [check_func_step]. *)
and check_func_return env body exp_typ codom =
  check_sub_explained env no_region exp_typ codom (fun explanation ->
    error env body.at "M0095"
      "function return type%a\ndoes not match expected return type%a%a"
      display_typ_expand exp_typ
      display_typ_expand codom
      (display_explanation exp_typ codom) explanation)

and check_loop_body env body (flags : loop_flags) ~loop_typ =
  let env' = { env with closest_loop = Some (flags, loop_typ) } in
  check_exp_strong env' T.unit body

and detect_lost_fields env t = function
  | _ when env.pre || not (T.is_obj t) -> ()
  | ObjE (bs, flds) ->
    let [@warning "-8"] T.Obj (_, fts, _) = t in
    List.iter
      (fun (fld : exp_field) ->
         let id = fld.it.id.it in
         match T.lookup_val_field_opt id fts with
         | Some _ -> ()
         | None ->
            warn env fld.at "M0215"
              "field `%s` is provided but not expected in record%s of type%a"
              id (if bs = [] then "" else " extension")
              display_typ t)
      flds
  | ObjBlockE (_exp_opt, { it = Type.Object; _}, _typ_opt, dec_fields) ->
    let pub_types, pub_fields = pub_fields dec_fields in
    let [@warning "-8"] T.Obj (_, fs, tfs) = t in
    List.iter
      (fun id ->
        match T.lookup_val_field_opt id fs with
        | Some _ -> ()
        | None ->
           warn env ((T.Env.find id pub_fields).id_region) "M0215"
             "public field `%s` is provided but not expected in object of type%a"
             id
             display_typ t)
      (T.Env.keys pub_fields);
    List.iter
      (fun id ->
        match T.lookup_typ_field_opt id tfs with
        | Some _ -> ()
        | None ->
           warn env ((T.Env.find id pub_types).id_region) "M0215"
             "public type `%s` is provided but not expected in object of type%a"
             id
             display_typ t)
      (T.Env.keys pub_types)
  | _ -> ()

and infer_callee env exp =
  match exp.it with
  | DotE(exp1, id, note) -> begin
    let t0, t1 = infer_exp_and_promote env exp1 in
    match resolve_dot_callee env id exp1.at t0 t1 with
    | DotField (T.Pre, _) ->
      error env exp.at "M0071" "cannot infer type of forward field reference %s" id.it
    | DotField (t, fs) ->
      if not env.pre then begin
        check_deprecation env exp.at "field" id.it (T.lookup_val_deprecation id.it fs);
        warn_deprecated_vals env id fs
      end;
      infer_exp_wrapper (fun _ _ -> t) T.as_immut env exp, None
    | DotCtxDot (Error (DotSuggestions mk_suggestions), mk_e) ->
      if env.pre && env.type_recovery then T.Non, None else
      (* TODO: move this logic into mk_suggestions *)
      let suggestions = mk_suggestions env in
      let e = mk_e () in
      let e1 =
        if suggestions = []
        then e
        else Diag.{e with text =
          e.text ^
          Stdlib.Format.sprintf "\nHint: Did you mean to import %s?" (String.concat " or " suggestions)}
      in
      Diag.add_msg env.msgs e1; raise Recover
    | DotCtxDot (Error (DotAmbiguous mk_error), _) ->
      mk_error env
    | DotCtxDot (Ok { path; func_ty; inst; _ }, _) ->
      note := Some path;
      if not env.pre then begin
        check_exp env func_ty path;
        let note_eff = A.infer_effect_exp exp in
        exp.note <- {note_typ = func_ty; note_eff}
      end;
      func_ty, Some (exp1, t0, id.it, inst)
     end
  | _ ->
     infer_exp_promote env exp, None

(** With implicits we can either fully specify all implicit arguments or none
  Saturated arity is the number of expected arguments when all arguments are fully specified
  Implicits arity is the number of non-implicit arguments, when all implicit arguments are omitted
  *)
and arity_with_implicits t_args =
  let saturated_arity = List.length t_args in
  let implicits_arity = List.to_seq t_args |> Seq.filter (fun t -> Option.is_none (as_implicit t)) |> Seq.length in
  saturated_arity, implicits_arity

and insert_holes at ts es =
  let mk_hole pos hole_id =
    {it = HoleE (hole_id, ref {it = PrimE "hole"; at; note=empty_typ_note });
      at;
      note = empty_typ_note }
  in
  let rec go n ts es =
    match ts with
    | [] -> es
    | t :: ts1 ->
      match as_implicit t with
      | Some (arg_name, _) ->
        mk_hole n arg_name :: go (n + 1) ts1 es
      | None ->
        match es with
        | e :: es1 -> e :: go (n + 1) ts1 es1
        | [] -> []
  in
  match go 0 ts es with
  | [arg] -> arg.it
  | args -> TupE args

(* Splits args into (implicit positions with param-name + typ + next-arg, kept args for the M0237 trial). *)
and partition_implicit_args t_args syntax_args =
  let _, implicits, kept =
    List.fold_right2
      (fun typ arg (next_arg, imps, keeps) ->
        let next' = Some arg in
        match as_implicit typ with
        | None -> next', imps, arg :: keeps
        | Some (name, _) -> next', (arg, next_arg, name, typ) :: imps, keeps)
      t_args syntax_args (None, [], [])
  in
  implicits, kept

(* Check if all implicits would resolve to the explicitly provided arguments. *)
and m0237_validate_candidates env ts implicit_positions =
  let exception Bail in
  try
    implicit_positions |> List.map (fun (arg, next_arg, name, typ_unopened) ->
      let typ = T.open_ ts typ_unopened in
      match resolve_hole env arg.at name typ with
      | Error _ -> raise_notrace Bail
      | Ok ({path; _}, _) ->
        match path.it, arg.it with
        | VarE {it = id0; _},
          VarE {it = id1; note = (Const, _); _} when id0 = id1 ->
          (id1, arg, next_arg)
        | DotE ({ it = VarE {it = mod_id0; _};_ },
                { it = id0; _},
                _),
          DotE ({ it = VarE {it = mod_id1; note = (Const, _); _};_ },
                { it = id1; _},
                _) when mod_id0 = mod_id1 && id0 = id1 ->
          (mod_id1 ^ "." ^ id1, arg, next_arg)
        | _ -> raise_notrace Bail)
  with Bail -> []

and emit_m0237_warnings env call_at candidates =
  List.iter (fun (name, exp, next_arg) ->
    if exp.at = Source.no_region then () else (* no warnings for compiler-generated calls *)
    warn env exp.at "M0237"
      ~edits:[remove_arg_edit call_at exp next_arg]
      "The `%s` argument can be inferred and omitted here (the function parameter is `implicit`)." name) candidates

(* Post-inference M0237 check: validates the prepared candidates against [ts] and emits warnings iff the trial confirms it's safe. *)
and check_explicit_arguments env call_at ts = function
  | None -> false
  | Some (ts', candidates) ->
    candidates <> [] && eq_ts ts ts' && (emit_m0237_warnings env call_at candidates; true)

and infer_call env exp1 inst (parenthesized, ref_exp2) at t_expect_opt =
  let exp2 = !ref_exp2 in
  let n = match inst.it with None -> 0 | Some (_, typs) -> List.length typs in
  let (t1, ctx_dot) = infer_callee env exp1 in
  let sort, tbs, t_args, t_ret =
    try T.as_func_sub T.Local n t1
    with Invalid_argument _ ->
      local_error env exp1.at "M0097"
        "expected function type, but expression produces type%a"
        display_typ_expand t1;
      if inst.it = None then
        info env (between exp1.at exp2.at)
          "this looks like an unintended function call, perhaps a missing ';'?";
      T.as_func_sub T.Local n T.Non
  in
  (* Syntactic arguments:
    - exp1(e1 .. en) => [e1 .. en]
    - exp1((e1 .. en)) => [(e1 .. en)] (single argument! parenthesized)
   *)
  let syntax_args = match exp2.it with
    | TupE es when not parenthesized -> es
    | _ -> [exp2]
  in
  let t_args, receiver = match ctx_dot with
    | None ->
      t_args, None
    | Some(e, t0, _id, _inst) -> begin
      match t_args with
      | t'::ts -> ts, Some (t0, t', e.at)
      | [] -> assert false
    end
  in
  (* Inference solves against the promoted receiver *)
  let extra_subtype_problems = match receiver with
    | None -> []
    | Some (t0, t', at) -> [(T.promote t0, t', at)]
  in
  let saturated_arity, implicits_arity = arity_with_implicits t_args in
  let is_correct_arity =
    let n = List.length syntax_args in
    n = saturated_arity || n = implicits_arity
  in
  let needs_holes = List.length syntax_args = implicits_arity in (* Implicit arguments are holes *)
  let exp2 =
    if needs_holes
    then { exp2 with it = insert_holes at t_args syntax_args}
    else exp2
  in
  (* Elaboration for contextual dot and implicits relies on the syntactic shape of the arguments,
    so we need to require the exact arity *)
  let require_exact_arity = needs_holes || Option.is_some ctx_dot in
  let t_arg =
    if require_exact_arity && not is_correct_arity
    then wrong_call_args env tbs ctx_dot exp2.at t_args implicits_arity syntax_args
    else T.seq t_args
  in
  if not env.pre then ref_exp2 := exp2; (* TODO: is this good enough *)
  (* A `<system>` the callee does not require is redundant: check the call as if it were absent *)
  let redundant_system = match inst.it, tbs with
    | Some (true, _), ([] | T.{ sort = Type; _ } :: _) -> not T.(is_shared_sort sort || is_async t_ret)
    | _ -> false
  in
  let inst_it = match inst.it with
    | Some (true, []) when redundant_system -> None
    | Some (true, typs) when redundant_system -> Some (false, typs)
    | it -> it
  in
  let has_explicit_inst = match tbs, inst_it with
    | [], (None | Some (_, []))  (* no inference required *)
    | [T.{sort = Scope;_}], _  (* special case to allow t_arg driven overload resolution *)
    | _, Some _ -> true
    | _ -> false
  in
  let typs = match inst_it with None -> [] | Some (_, typs) -> typs in
  let explicit_ts =
    if has_explicit_inst
    then Some (check_inst_bounds env sort tbs typs t_ret at)
    else None
  in
  (* Prep for the "Redundant implicit argument check". MUST run before the actual type inference non-pre phase *)
  (* Note: Do not let the 'redundant type instantiation' suggestion clash with the other warnings! *)
  let m0237_prep =
    if env.pre
      || Flags.get_warning_level "M0237" = Flags.Allow
      || List.length syntax_args <> saturated_arity
      || implicits_arity >= saturated_arity
    then None
    else
      let implicits, args = partition_implicit_args t_args syntax_args in
      match explicit_ts with
      | Some ts -> Some (ts, m0237_validate_candidates env ts implicits)
      | None ->
        let exp2_with_holes = { exp2 with it = insert_holes at t_args args; note = empty_typ_note } in
        (* Drop the fragile expected type under enclosing removal; keep [extra_subtype_problems] (the receiver constraint survives). *)
        let t_expect_opt = if env.enclosing_removal then None else t_expect_opt in
        with_backtracking env (fun env' ->
          let ts', _, _ = infer_call_instantiation env' t1 ctx_dot tbs t_arg t_ret exp2_with_holes at t_expect_opt extra_subtype_problems in
          ts', m0237_validate_candidates env ts' implicits)
  in
  let m0237_fires = match m0237_prep with
    | Some (_, candidates) -> candidates <> [] (* over-approximate without checking [ts] here *)
    | None -> false in
  (* Prep for the "Dot-rewrite suggestion". MUST run before the actual type inference non-pre phase *)
  (* Note: Do not let the 'redundant type instantiation' suggestion clash with the other warnings! *)
  let m0236_prep =
    if env.pre
      || Option.is_some ctx_dot (* already dotted *)
      || at = Source.no_region (* no warnings for compiler-generated calls *)
      || Flags.get_warning_level "M0236" = Flags.Allow
    then None
    else match dot_rewrite_receiver exp1 syntax_args (List.length t_args) with
      | Some (id, e, es_rest) ->
        let inferred = with_backtracking env (fun env' -> infer_exp env' e) in
        Some (id, e, es_rest, inferred)
      | _ -> None
  in
  (* ONLY report this warning if there are not other warnings that could have relied on the explicit instantiation! *)
  let is_redundant_inst = ref false in
  let ts, t_arg', t_ret' =
    match explicit_ts with
    | Some ts -> begin
      (* explicit instantiation, check argument against instantiated domain *)
      let t_arg' = T.open_ ts t_arg in
      let t_ret' = T.open_ ts t_ret in
      if not env.pre then begin
        (* The receiver of a contextual dot must fit [self] under the explicit instantiation.
           Check the unpromoted receiver, so a type variable keeps its identity. *)
        receiver |> Option.iter (fun (t, t_self, at) ->
          let t_self' = T.open_ ts t_self in
          check_sub_explained env at t t_self' (fun explanation ->
            local_error env at "M0096"
              "expression of type%a\ncannot produce expected type%a%a"
              display_typ_expand t
              display_typ_expand t_self'
              (display_explanation t t_self') explanation));
        (* M0223 redundancy probe; MUST precede [check_exp_strong]. Drop only the fragile expected type. *)
        let probe_expect = if env.enclosing_removal then None else t_expect_opt in
        is_redundant_inst := typs <> [] && Flags.is_warning_enabled "M0223" &&
          eq_ts_opt ts (with_backtracking env (fun env' ->
            let ts', _, _ = infer_call_instantiation env' t1 ctx_dot tbs t_arg t_ret exp2 at probe_expect extra_subtype_problems in ts'));
        (* Dropping this instantiation makes the args' expected type fragile, so flag inner probes.
           A same-call M0237 keeps the instantiation instead, leaving the context stable. *)
        let env = { env with enclosing_removal = env.enclosing_removal || (!is_redundant_inst && not m0237_fires) } in
        check_exp_strong env t_arg' exp2
      end;
      ts, t_arg', t_ret'
    end
    | None -> (* implicit, infer *)
      let env = { env with enclosing_removal = env.enclosing_removal || m0237_fires } in
      infer_call_instantiation env t1 ctx_dot tbs t_arg t_ret exp2 at t_expect_opt extra_subtype_problems
  in
  inst.note <- ts;
  if not env.pre then begin
    if Type.is_shared_sort sort then begin
      if not (T.concrete t_arg') then
        error env exp1.at "M0099"
          "shared function argument contains abstract type%a"
          display_typ_expand t_arg';
      if not (T.concrete t_ret') then
        error env exp2.at "M0100"
          "shared function call result contains abstract type%a"
          display_typ_expand t_ret';
    end;
    if redundant_system then begin
      let system_at = match typs with
        | [] -> inst.at (* `<system>` *)
        | typ :: _ -> { inst.at with left = { inst.at.left with column = inst.at.left.column + 1 }; right = typ.at.left } (* `system, ` *)
      in
      warn env inst.at "M0196" ~edits:[edit system_at ""] "`system` capability is not required by this function"
    end;
    begin match T.(is_shared_sort sort || is_async t_ret'), inst.it, tbs with
    | false, (None | Some (false, _)), T.{ sort = Scope; _ } :: _ ->
       warn env at "M0195" "this function call implicitly requires `system` capability and may perform undesired actions (please review the call and provide a type instantiation `<system%s>` to suppress this warning)" (if List.length tbs = 1 then "" else ", ...")
    | _ -> ()
    end;
    check_can_dot env m0236_prep (List.map (T.open_ ts) t_args) exp1 at;
    let warned = check_explicit_arguments env at ts m0237_prep in
    if not warned && !is_redundant_inst then
      warn env inst.at "M0223" ~edits:[edit inst.at ""] "redundant type instantiation"
  end;
  (* note t_ret' <: t checked by caller if necessary *)
  t_ret'

and wrong_call_args env tbs ctx_dot at t_args implicits_arity syntax_args =
  let inst =
    match ctx_dot with
    | Some (_, _, _, inst) -> inst
    | None -> T.open_binds tbs
  in
  let subst t = if inst = [] then t else T.open_ inst t in
  let given_types = List.map (infer_exp env) syntax_args in
  let expected_types =
    t_args
    |> List.filter (fun t -> as_implicit t = None)
    |> List.map subst
  in
  error env at "M0233"
    "wrong number of arguments: expected %d but got %d\n%a\n%a"
    implicits_arity
    (List.length syntax_args)
    display_expected_arg_types expected_types
    display_given_arg_types given_types

and infer_call_instantiation env t1 ctx_dot tbs t_arg t_ret exp2 at t_expect_opt extra_subtype_problems =

  (*
  Partial Argument Inference:
  We need to infer the type of the argument and find the best instantiation for the call expression.
  However, some expressions cannot be inferred, e.g. unannotated lambdas like `func x = x + 1`.
  Idea:
  - Decompose the argument into sub-expressions and defer inference for those that would fail.
  - Find a partial instantiation first using the inferred sub-expressions.
  - Substitute and proceed with the remaining sub-expressions to get the full instantiation.
  *)
  let infer_subargs_for_bimatch_or_defer env exp target_type =
    let subs, deferred, to_fix, must_solve = ref [], ref [], ref [], ref [] in
    let rec decompose exp target_type =
      match exp.it, T.normalize target_type with
      | TupE exps, T.Tup ts when List.length exps = List.length ts ->
        let ts' = List.map2 decompose exps ts in
        let target_type' = T.Tup ts' in
        (* exp.note needs to be fixed later after the substitution *)
        to_fix := (exp, target_type') :: !to_fix;
        target_type'
      (* Future work: more cases to decompose, e.g. T.Opt, T.Obj, T.Variant... *)
      | FuncE (_, shared_pat, typ_binds, pat, typ_opt, _, _), normalized_target
        when not (is_explicit_pat pat)
          || typ_binds = [] && async_body_from_expected shared_pat.it typ_opt normalized_target ->
        (* Cannot infer unannotated func, nor one that only the target makes async, defer it *)
        deferred := (exp, target_type) :: !deferred;
        must_solve := (* Inputs of deferred functions must be solved first *)
          (match normalized_target with
          (* the inputs stay under the function's own binders, such as an async function's scope, so their indices stay valid *)
          | T.Func (s, c, tbs, ts1, _) -> T.Func (s, c, tbs, ts1, []) :: !must_solve
          | _ -> normalized_target :: !must_solve);
        target_type
      | HoleE _, normalized_target ->
        deferred := (exp, target_type) :: !deferred;
        target_type
      (* Future work: more cases to defer? *)
      | _ ->
        (* Infer and add a subtype problem for bi_match *)
        let t = infer_exp env exp in
        subs := (t, target_type, exp.at) :: !subs;
        t
    in
    let t2 = decompose exp target_type in
    t2, !subs, !deferred, !to_fix, !must_solve
  in

  (* Infer the argument as much as possible, defer sub-expressions that cannot be inferred *)
  let t2, subs, deferred, to_fix, must_solve = infer_subargs_for_bimatch_or_defer env exp2 t_arg in

  if Bi_match.debug then debug_print_infer_defer_split exp2 t_arg t2 subs deferred;

  (* In case of an early error, we need to replace Type.Var with Type.Con for a better error message *)
  let err_ts = ref
      (match ctx_dot with
      | Some (_, _, _, ts) -> Some ts
      | _ -> None)
  in
  let err_subst t =
    let ts = match !err_ts with
      | None -> T.open_binds tbs
      | Some ts -> ts
    in
    T.open_ ts t
  in

  (* Incorporate the return type into the subtyping constraints *)
  let ret_typ_opt, subs =
    let subs = List.rev subs in
    match t_expect_opt with
    | None -> Some t_ret, subs
    | Some expected_ret -> None, (t_ret, Bi_match.name_ret_typ expected_ret, at) :: subs
  in
  (* Make sure the order of constraints is: receiver, expected return type and arguments starting from the first one *)
  let subs = extra_subtype_problems @ subs in

  try
    (* i.e. exists minimal ts .
            t2 <: open_ ts t_arg /\
            t_expect_opt == Some t -> open ts_ t_ret <: t *)
    let (ts, remaining) = Bi_match.bi_match_subs (scope_of_env env) tbs ret_typ_opt subs ~must_solve in

    (* A partial solution for a better error message in case of an error *)
    err_ts := Some ts;

    (* Prepare subtyping constraints for the 2nd round *)
    let subs = ref [] in
    let infer_body body_typ env body =
      let actual_t = infer_exp env body in
      subs := (actual_t, body_typ, body.at) :: !subs
    in
    deferred |> List.iter (fun (exp, typ) ->
      (* Substitute fixed type variables *)
      let typ = T.open_ ts typ in
      match exp.it, T.normalize typ with
      | FuncE (name, shared_pat, [], pat, typ_opt, note, body), T.Func (s, c, tbs, ts1, ts2) ->
        begin match checked_body_kind shared_pat.it typ_opt s tbs ts2 with
        | None -> subs := (infer_exp env exp, typ, exp.at) :: !subs
        | Some kind ->
          (* Check that all type variables in the function input type are fixed, fail otherwise *)
          Bi_match.fail_when_types_are_not_closed remaining ts1;
          (* Check the function input type and prepare for inferring the body *)
          let env', body_typ, codom, body =
            check_func_step false env (name, shared_pat, pat, typ_opt, note, body) kind exp.at (s, c, ts1, ts2) in
          (* [codom] comes from [ts2] which might contain unsolved type variables. *)
          let closed_codom = Bi_match.is_closed remaining codom in
          (* An open [codom] gets its subtype problem below *)
          if closed_codom then check_func_return env body body_typ codom;
          (* Closed [codom] implies closed [body_typ]. [body_typ] is closed when it comes from [typ_opt] *)
          let closed_body_typ = closed_codom || Option.is_some typ_opt in
          let env' = if closed_body_typ then env' else { env' with rets = BimatchRet (infer_body body_typ) } in
          if closed_body_typ && not env.pre then begin
            assert (Bi_match.is_closed remaining body_typ);
            check_exp env' body_typ body;
          end;

          (* When [codom] is open, we need to solve it *)
          if not closed_codom then
            if body_typ <> codom then
              (* [body_typ] is closed, body is already checked above, we just need to solve the subtype problem *)
              subs := (body_typ, codom, body.at) :: !subs
            else begin
              (* We just have open [codom], we need to infer the body *)
              infer_body body_typ env' body;
            end
        end
      | HoleE _, _ -> () (* check after the last round *)
      | _ ->
        (* Future work: Inferring will fail, we could report an explicit error instead *)
        subs := (infer_exp env exp, typ, exp.at) :: !subs
    );
    let ts, subst_env = Bi_match.finalize ts remaining !subs in

    if not env.pre then begin
      (* Fix the manually decomposed terms as if they were inferred *)
     let fix substitute = List.iter (fun (e, t) ->
         match e.it with
         | HoleE _ -> ()
         | _ -> ignore (infer_exp_wrapper (fun _ _ -> substitute t) T.as_immut env e)) in
      fix (T.open_ ts) to_fix;
      fix (T.open_ ts) deferred;
      (* Check implicit arguments after all type variables are solved *)
      deferred |> List.iter (fun (exp, typ) ->
        match exp.it with
        | HoleE _ -> check_exp env (T.open_ ts typ) exp
        | _ -> ());
    end;
  (*
    if not env.pre then
      info env at "inferred instantiation <%s>"
        (String.concat ", " (List.map T.string_of_typ ts));
  *)
    ts, T.open_ ts t_arg, T.open_ ts t_ret
  with Bi_match.Bimatch { message; hint; reason } ->
    let message = Lazy.force message in
    reason |> Option.iter (fun Bi_match.{ actual; expected; at } ->
      error env at "M0096"
        "expression of type%a\ncannot produce expected type%a"
        display_typ_expand actual
        display_typ_expand expected);

    let t1 = T.normalize t1 in
    let remove_holes_nary ts =
      match exp2.it, ts with
        HoleE _, [_] ->
        ts
      | TupE es, ts when List.length es = List.length ts ->
        let ets = List.combine es ts in
        List.filter_map (fun (e, t) ->
          match e.it with
          | HoleE _ -> None
          | _ -> Some t)
          ets
      | e -> ts
    in
    let strip_receiver ty = match ty with
      | T.Func(s, c, tbs, t1::ts1, ts2) ->
        T.Func(s, c, tbs, ts1, ts2)
      |  _ -> ty
    in
    let desc, t1'  = match ctx_dot with
      | None -> "function", t1
      | Some (_, receiver_ty, id, _) ->
        Printf.sprintf "function `.%s`" id,
        strip_receiver t1
    in
    let t1'' = match T.normalize t1' with
      | T.Func(s, c, tbs, ts1, ts2) ->
        T.Func(s, c, tbs, remove_holes_nary ts1, ts2)
      | t1 -> t1
    in
    let remove_holes typ =
      T.seq (remove_holes_nary (match typ with T.Tup ts -> ts | t -> [t]))
    in
    let t2' = remove_holes t2 in
    error env at "M0098"
      "cannot apply %s of type%a\nto argument of type%a\nbecause %s%s"
      desc
      display_typ t1''
      display_typ (err_subst t2')
      message
      (match hint with
       | None -> ""
       | Some hint -> Stdlib.Format.asprintf "\n%s" hint)

and debug_print_infer_defer_split exp2 t_arg t2 subs deferred =
  print_endline (Printf.sprintf "exp2 : %s" (Source_cache.read_region_with_markers exp2.at |> Option.value ~default:""));
  print_endline (Printf.sprintf "t_arg : %s" (T.string_of_typ t_arg));
  print_endline (Printf.sprintf "t2 : %s" (T.string_of_typ t2));
  print_endline (Printf.sprintf "subs : %s" (String.concat ", " (List.map (fun (t, t', _at) -> Printf.sprintf "%s <: %s" (T.string_of_typ t) (T.string_of_typ t')) subs)));
  print_endline (Printf.sprintf "deferred : %s" (String.concat ", " (List.map (fun (exp, t) -> Printf.sprintf "%s : %s" (Source_cache.read_region exp.at |> Option.value ~default:"") (T.string_of_typ t)) deferred)));
  print_endline ""

(* Cases *)

and infer_cases env t_pat t cases : T.typ =
  List.fold_left (infer_case env t_pat) t cases

and infer_case env t_pat t case =
  let {pat; exp} = case.it in
  let ve = check_pat env t_pat pat in
  let initial_usage = enter_scope env in
  let t' = recover_with T.Non (infer_exp (adjoin_vals env ve)) exp in
  leave_scope env ve initial_usage;
  let t'' = T.lub ~src_fields:env.srcs t t' in
  if not env.pre && inconsistent t'' [t; t'] then
    warn env case.at "M0101"
      "the switch has type%a\nbecause branches have inconsistent types,\nthis case produces type%a\nthe previous produce type%a"
      display_typ t''
      display_typ_expand t
      display_typ_expand t';
  t''

and check_cases env t_pat t cases =
  List.iter (check_case env t_pat t) cases

and check_case env t_pat t case =
  let {pat; exp} = case.it in
  let initial_usage = enter_scope env in
  let ve = check_pat env t_pat pat in
  let t' = recover (check_exp (adjoin_vals env ve) t) exp in
  leave_scope env ve initial_usage;
  t'

and inconsistent t ts =
  T.opaque t && not (List.exists T.opaque ts)


(* Patterns *)

and infer_pat_exhaustive warnOrError env pat : T.typ * Scope.val_env =
  let t, ve = infer_pat true env pat in
  if not env.pre then
    coverage_pat warnOrError env pat t;
  t, ve

and infer_pat name_types env pat : T.typ * Scope.val_env =
  assert (pat.note = T.Pre);
  let t, ve = infer_pat' name_types env pat in
  if not env.pre then
    pat.note <- T.normalize t;
  t, ve

and infer_pat' name_types env pat : T.typ * Scope.val_env =
  match pat.it with
  | WildP ->
    error env pat.at "M0102" "cannot infer type of wildcard"
  | VarP _ ->
    error env pat.at "M0103" "cannot infer type of variable"
  | LitP lit ->
    T.Prim (infer_lit env lit pat.at), T.Env.empty
  | SignP (op, lit) ->
    let t1 = T.Prim (infer_lit env lit pat.at) in
    let t = Operator.type_unop op t1 in
    if not (Operator.has_unop op t) then
      error env pat.at "M0059" "operator is not defined for operand type%a"
        display_typ_expand t;
    t, T.Env.empty
  | TupP pats ->
    let ts, ve = infer_pats pat.at env pats [] T.Env.empty in
    T.Tup ts, ve
  | ObjP pfs ->
    let (s, tfs), ve = infer_pat_fields pat.at env pfs [] T.Env.empty in
    (* Can't infer type fields from patterns *)
    T.Obj (s, tfs, []), ve
  | OptP pat1 ->
    let t1, ve = infer_pat false env pat1 in
    T.Opt t1, ve
  | TagP (id, pat1) ->
    let t1, ve = infer_pat false env pat1 in
    Field_sources.add_src env.srcs id.at;
    T.Variant [T.{lab = id.it; typ = t1; src = {empty_src with track_region = id.at}}], ve
  | AltP (pat1, pat2) ->
    error env pat.at "M0184"
        "cannot infer the type of this or-pattern, please add a type annotation";
    (*let t1, ve1 = infer_pat env pat1 in
    let t2, ve2 = infer_pat env pat2 in
    let t = T.lub ~src_fields:env.srcs t1 t2 in
    if not (T.compatible t1 t2) then
      error env pat.at "M0104"
        "pattern branches have incompatible types,\nleft consumes%a\nright consumes%a"
        display_typ_expand t1
        display_typ_expand t2;
    if T.Env.keys ve1 <> T.Env.keys ve2 then
      error env pat.at "M0189" "different set of bindings in pattern alternatives";
    if not env.pre then T.Env.(iter (fun k t1 -> warn_lossy_bind_type env pat.at k t1 (find k ve2))) ve1;
    t, T.Env.merge (fun _ -> Lib.Option.map2 (T.lub ~src_fields:env.srcs)) ve1 ve2*)
  | AndP (pat1, pat2) ->
    (* If at least one leg is explicit enough to infer, lift the other
       leg into check-mode against that type. If both are explicit,
       take the glb of their inferred types (both must accept the
       scrutinee). Only reject with M0261 when neither leg carries
       enough annotation to drive inference. *)
    let t, ve1, ve2 =
      match is_explicit_pat pat1, is_explicit_pat pat2 with
      | true, true ->
        let t1, ve1 = infer_pat false env pat1 in
        let t2, ve2 = infer_pat false env pat2 in
        if not (T.compatible t1 t2) then
          error env pat.at "M0262"
            "and-pattern legs have incompatible types,\nleft accepts%a\nright accepts%a"
            display_typ_expand t1
            display_typ_expand t2;
        T.glb ~src_fields:env.srcs t1 t2, ve1, ve2
      | true, false ->
        let t1, ve1 = infer_pat false env pat1 in
        let ve2 = check_pat env t1 pat2 in
        t1, ve1, ve2
      | false, true ->
        let t2, ve2 = infer_pat false env pat2 in
        let ve1 = check_pat env t2 pat1 in
        t2, ve1, ve2
      | false, false ->
        error env pat.at "M0261"
          "cannot infer the type of this and-pattern, please add a type annotation"
    in
    T.Env.iter (fun k _ ->
      if T.Env.mem k ve2 then
        error env pat.at "M0260"
          "variable `%s` bound in both branches of and-pattern" k
    ) ve1;
    t, T.Env.union (fun _ v _ -> Some v) ve1 ve2
  | AnnotP ({it = VarP id; _} as pat1, typ) when name_types ->
    let t = check_typ env typ in
    T.Named (id.it, t), check_pat env t pat1
  | AnnotP (pat1, typ) ->
    let t = check_typ env typ in
    t, check_pat env t pat1
  | ParP pat1 ->
    infer_pat name_types env pat1

and infer_pats at env pats ts ve : T.typ list * Scope.val_env =
  match pats with
  | [] -> List.rev ts, ve
  | pat::pats' ->
    let t, ve1 = infer_pat true env pat in
    let ve' = disjoint_union env at "M0017" "duplicate binding for %s in pattern" ve ve1 in
    infer_pats at env pats' (t::ts) ve'

and infer_pat_fields at env pfs ts ve : (T.obj_sort * T.field list) * Scope.val_env =
  match pfs with
  | [] -> (T.Object, List.sort T.compare_field ts), ve
  | { it = TypPF(id); _}::pfs' ->
    (* NOTE(Christoph): see check_pat_fields *)
    if Option.is_none id.note then
      error env at "M0221" "failed to determine type for type pattern field";
    infer_pat_fields at env pfs' ts ve
  | { it = ValPF(id, pat); _}::pfs' ->
    let typ, ve1 = infer_pat false env pat in
    let ve' = disjoint_union env id.at "M0017" "duplicate binding for %s in pattern" ve ve1 in
    Field_sources.add_src env.srcs id.at;
    infer_pat_fields at env pfs' (T.{lab = id.it; typ; src = {empty_src with track_region = id.at}}::ts) ve'

(* The pattern names an author-only
   capability (`retire`) among its root fields. *)
and requests_retirement (p : pat) =
  match p.it with
  | ObjP pfs -> List.exists (fun (pf : pat_field) -> match pf.it with
      | ValPF (id, _) -> id.it = "retire"
      | TypPF _ -> false) pfs
  | AnnotP (p, _) | ParP p -> requests_retirement p
  | _ -> false

and check_shared_pat ?(local_actor = false) ?(typ_opt = None) env shared_pat : T.func_sort * Scope.val_env =
  match shared_pat.it with
  | T.Local -> T.Local, T.Env.empty
  | T.Shared ((T.Query | T.Write), pat)
    when local_actor
      && (match typ_opt with Some {it = AsyncT (T.Fut, _, _); _} -> false | _ -> true) ->
    (* In an actor* body only an `async T` return is a message
       (the exported interface, rewritten into facades). `async*` and synchronous methods stay
       LOCAL, and `shared(ctx)` names the local message context. *)
    let ctx = if requests_retirement pat then T.local_source_ctxt else T.local_msg_ctxt in
    T.Local, check_pat_exhaustive local_error env ctx pat
  | T.Shared (ss, pat) ->
    if pat.it <> WildP then
      error_in Flags.[WASIMode] env pat.at "M0106" "shared function cannot take a context pattern";
    env.shared_pat_regions := pat.at :: !(env.shared_pat_regions);
    T.Shared ss, check_pat_exhaustive local_error env T.ctxt pat

and check_class_shared_pat env shared_pat obj_sort : Scope.val_env =
  match shared_pat.it, obj_sort.it with
  | T.Local, (T.Module | T.Object | T.Mixin) -> T.Env.empty
  | T.Local, T.Actor ->
    T.Env.empty (* error instead? That's a breaking change *)
  | T.Local, T.LocalActor -> T.Env.empty
  | T.Shared (mode, pat), T.LocalActor ->
    (* An `actor*` class constructor's context pattern destructures the local message
       context (T.local_msg_ctxt), whose `caller` is a local caller, not a Principal: the
       class is never silently handed an implicit Principal. *)
    if pat.it <> WildP then
      error_in Flags.[WASIMode] env pat.at "M0108" "actor class cannot take a context pattern";
    if mode = T.Query then
      error env shared_pat.at "M0109" "class cannot be a query";
    env.shared_pat_regions := pat.at :: !(env.shared_pat_regions);
    check_pat_exhaustive local_error env
      (if requests_retirement pat then T.local_source_ctxt else T.local_msg_ctxt) pat
  | T.Shared (mode, pat), sort ->
    if sort <> T.Actor then
      error env pat.at "M0107" "non-actor class cannot take a context pattern";
    if pat.it <> WildP then
      error_in Flags.[WASIMode] env pat.at "M0108" "actor class cannot take a context pattern";
    if mode = T.Query then
      error env shared_pat.at "M0109" "class cannot be a query";
    env.shared_pat_regions := pat.at :: !(env.shared_pat_regions);
    check_pat_exhaustive local_error env T.ctxt pat
  | _, T.Memory -> assert false


and check_pat_exhaustive warnOrError env t pat : Scope.val_env =
  let ve = check_pat env t pat in
  if not env.pre then
    coverage_pat warnOrError env pat t;
  ve

and check_pat env t pat : Scope.val_env =
  check_pat_aux env t pat Scope.Declaration

and check_pat_aux env t pat val_kind : Scope.val_env =
  assert (pat.note = T.Pre);
  if t = T.Pre then snd (infer_pat false env pat) else
  let t' = T.normalize t in
  let ve = check_pat_aux' env t' t pat val_kind in
  if not env.pre then pat.note <- t';
  ve

and check_pat_aux' env t t_orig pat val_kind : Scope.val_env =
  let add_error_ctx spans = match env.closest_scrutinee with
    | Some (exp_at, exp_ty) ->
      secondary env exp_at "this expression has type `%a`" display_typ_expand_inline exp_ty :: spans
    | None -> spans in
  assert (t <> T.Pre);
  match pat.it with
  | WildP ->
    T.Env.empty
  | VarP id ->
    T.Env.singleton id.it (t_orig, id.at, val_kind)
  | LitP lit ->
    if not env.pre then begin
      if T.opaque t then
        error env pat.at "M0110" "literal pattern cannot consume expected type%a"
          display_typ_expand t;
      if sub env pat.at t T.Non
      then ignore (infer_lit env lit pat.at)
      else check_lit env t lit pat.at false
    end;
    T.Env.empty
  | SignP (op, lit) ->
    if not env.pre then begin
      if not (Operator.has_unop op (T.promote t)) then
        error env pat.at "M0111" "operator pattern cannot consume expected type%a"
          display_typ_expand t;
      if sub env pat.at t T.Non
      then ignore (infer_lit env lit pat.at)
      else check_lit env t lit pat.at false
    end;
    T.Env.empty
  | TupP pats ->
    let ts = try T.as_tup_sub (List.length pats) t with Invalid_argument _ ->
      let tup_spine = match pats with
        | [] -> ""
        | _::xs -> List.fold_left (fun acc _ -> acc ^ ", _") "_" xs in
      let spans = add_error_ctx [primary env pat.at "expected `%a`, got `(%s)`" display_typ_expand_inline t tup_spine] in
      error env pat.at ~spans "M0112" "tuple pattern cannot consume expected type"
    in check_pats env ts pats T.Env.empty pat.at
  | ObjP pfs ->
    check_obj_pat_aux env t pat pfs
  | OptP pat1 ->
    let t1 = match T.promote t with
      | T.Opt t1 -> t1
      | T.Non -> T.Non
      | _ ->
        let spans = add_error_ctx [primary env pat.at "expected `%a`, got `?_`" display_typ_expand_inline t] in
        error env pat.at "M0115" ~spans "option pattern cannot consume expected type"
    in check_pat env t1 pat1
  | TagP (id, pat1) ->
    let tfs = try T.as_variant_sub id.it t with Invalid_argument _ -> [] in
    let t1 = match T.lookup_val_field_opt id.it tfs with
      | Some t1 -> t1
      | None ->
        let suggestion =
          if tfs = [] then [] else
          suggest_span env id.at
            (Suggest.suggest_id ~sigil:"#" "tag" id.it (List.map (fun tf -> tf.T.lab) tfs)) in
        let spans = add_error_ctx
          (primary env pat.at "expected `%a`, got `{#%s : _}`" display_typ_expand_inline t id.it :: suggestion) in
        error env pat.at "M0116" ~spans "variant pattern cannot consume expected type"
    in check_pat env t1 pat1
  | AltP (pat1, pat2) ->
    let ve1 = check_pat env t pat1 in
    let ve2 = check_pat env t pat2 in
    if T.Env.keys ve1 <> T.Env.keys ve2 then
      error env pat.at "M0189" "different set of bindings in pattern alternatives";
    T.Env.(iter (fun k (t1, _, _) ->
      let (t2, _, _) = find k ve2 in
      warn_lossy_bind_type env pat.at k t1 t2)
    ) ve1;
    let merge_entries (t1, at1, kind1) (t2, at2, kind2) = (T.lub ~src_fields:env.srcs t1 t2, at1, kind1) in
    T.Env.merge (fun _ -> Lib.Option.map2 merge_entries) ve1 ve2
  | AndP (pat1, pat2) ->
    (* Both legs must match the scrutinee; bindings from both are
       available in the body. Overlap in binding names is an error. *)
    let ve1 = check_pat env t pat1 in
    let ve2 = check_pat env t pat2 in
    T.Env.iter (fun k _ ->
      if T.Env.mem k ve2 then
        error env pat.at "M0260"
          "variable `%s` bound in both branches of and-pattern" k
    ) ve1;
    T.Env.union (fun _ v _ -> Some v) ve1 ve2
  | AnnotP (pat1, typ) ->
    let t' = check_typ env typ in
    if not (sub env pat.at t t') then
      error env pat.at "M0117"
        "pattern of type%a\ncannot consume expected type%a"
        display_typ_expand t'
        display_typ_expand t;
    check_pat env t' pat1
  | ParP pat1 ->
    check_pat env t pat1

(*
Consider:

  case (P : A) : B


(P : A) :<= B  iff
1: B <: A   P :<= B
2: A <: B   P :<= A
3: B <: A   P :<= A
4: A <: B   P :<= B

1 is implemented, allows

  case ({x} : {}) : {x}  // type annotations are reversed for patterns
  case (1 : Int) : Nat   // type annotations are reversed for patterns
  case (x : Int) : Nat   // type annotations are reversed for patterns

2 would allow

  case ({x} : {x}) : {}  // unsound, x does not exist

3 would allow

  case (-1 : Int) : Nat  // breaks coverage checking

4 would allow

  case (x : Nat) : Int  // x is Int, harmless but misleading

Alternative: pass in two types?
*)
and check_pats env ts pats ve at : Scope.val_env =
  let ts_len = List.length ts in
  let pats_len = List.length pats in
  let rec go ts pats ve =
    match ts, pats with
    | [], [] -> ve
    | t::ts', pat::pats' ->
      let ve1 = check_pat env t pat in
      let ve' = disjoint_union env at "M0017" "duplicate binding for %s in pattern" ve ve1 in
      go ts' pats' ve'
    | _, _ ->
      error env at "M0118" "tuple pattern has %i components but expected type has %i"
        pats_len ts_len
  in
  go ts pats ve

(* Common work for an object-pattern check. *)
and check_obj_pat_aux env t pat pfs : Scope.val_env =
  let pfs' = List.stable_sort compare_pat_field pfs in
  let vpfs = List.filter_map (fun pf -> match pf.it with
    | TypPF _ -> None
    | ValPF(id, _) -> Some(id.it)) pfs' in
  let _, fs =
    try T.as_obj_sub vpfs t
    with Invalid_argument _ ->
      let base = [primary env pat.at "expected `%a`, got object type" display_typ_expand_inline t] in
      let spans = match env.closest_scrutinee with
        | Some (exp_at, exp_ty) ->
          secondary env exp_at "this expression has type `%a`" display_typ_expand_inline exp_ty :: base
        | None -> base
      in
      error env pat.at "M0113" ~spans "object pattern cannot consume expected type"
  in
  check_pat_fields env t fs pfs' T.Env.empty pat.at

and check_pat_fields env t fs pfs ve at : Scope.val_env =
  let cmp (tf : T.field) (id, _, _) = String.compare tf.T.lab id.it in
  let value_pfs = List.filter_map (fun pf -> match pf.it with
    | TypPF id ->
      (* NOTE(Christoph): We check the note to see if we were able to
         resolve this type field in the "types-only" pass. *)
      if Option.is_none id.note then
        error env pf.at "M0221" "failed to determine type for type pattern field";
      None
    | ValPF(id, p) -> Some(id, p, pf)) pfs in
  let last_field = ref "" in
  Lib.List.align cmp fs value_pfs |>
  Seq.fold_left (fun ve -> function
    | Lib.This _ -> ve
    | Lib.That (id, _, pf) ->
      if String.equal !last_field id.it then
        error env pf.at "M0121" "duplicate field %s in object pattern" id.it
      else
        error env pf.at "M0119"
          "object field %s is not contained in expected type%a"
          id.it
          display_typ_expand t
    | Lib.Both(T.{ lab; typ; src }, (id, pat, pf)) ->
      last_field := lab;
      if T.is_mut typ then
        error env pf.at "M0120" "cannot pattern match mutable field %s" lab;
      check_deprecation env pf.at "field" lab src.T.depr;
      let val_kind = kind_of_field_pattern pf in
      let ve1 = check_pat_aux env typ pat val_kind in
      disjoint_union env at "M0017" "duplicate binding for %s in pattern" ve ve1
  ) ve

and check_pat_typ_dec env t pat : Scope.typ_env =
  match pat.it, T.promote t with
  | (WildP, _) | (SignP _, _) | (LitP _, _) ->
    T.Env.empty
  | ObjP pfs, T.Obj (s, fs, tfs) ->
    let pfs' = List.stable_sort compare_pat_field pfs in
    check_pat_fields_typ_dec env t fs tfs pfs' T.Env.empty pat.at
  | TagP (id, pat1), T.Variant tfs ->
    begin match T.lookup_val_field_opt id.it tfs with
      | Some t1 -> check_pat_typ_dec env t1 pat1
      | None -> T.Env.empty
    end
  | TupP pats, T.Tup ts ->
    check_pats_typ_dec env ts pats T.Env.empty pat.at
  | ParP pat1, _ ->
    check_pat_typ_dec env t pat1
  | OptP pat1, T.Opt t_opt ->
    check_pat_typ_dec env t_opt pat1
  | AltP (pat1, pat2), _ ->
    let te1 = check_pat_typ_dec env t pat1 in
    let te2 = check_pat_typ_dec env t pat2 in
    if T.Env.keys te1 <> T.Env.keys te2 then
      error env pat.at "M0189" "different set of type bindings in pattern alternatives";
    let compare_cons (c1 : T.con) (c2 : T.con) = eq_kind env pat.at (Mo_types.Cons.kind c1) (Mo_types.Cons.kind c2) in
    let _ = T.Env.merge (fun s con1 con2 ->
      if not (compare_cons (Option.get con1) (Option.get con2)) then
        (* TODO Actually report the mismatched types *)
        error env pat.at "M0189" "mismatched types for type %s in patterns" s
      else None) te1 te2 in
    te1
  | AndP (pat1, pat2), _ ->
    (* Type-level bindings: union, with error on overlap. *)
    let te1 = check_pat_typ_dec env t pat1 in
    let te2 = check_pat_typ_dec env t pat2 in
    T.Env.iter (fun k _ ->
      if T.Env.mem k te2 then
        error env pat.at "M0260"
          "type identifier `%s` bound in both branches of and-pattern" k
    ) te1;
    T.Env.union (fun _ v _ -> Some v) te1 te2
  | _, _ -> T.Env.empty

and check_pats_typ_dec env ts pats te at : Scope.typ_env =
  let ts_len = List.length ts in
  let pats_len = List.length pats in
  let rec go ts pats te =
    match ts, pats with
    | [], [] -> te
    | t::ts', pat::pats' ->
        let te1 = check_pat_typ_dec env t pat in
        let te' = disjoint_union env at "M0017" "duplicate binding for type %s in pattern" te te1 in
        go ts' pats' te'
    | _, _ ->
        error env at "M0118" "tuple pattern has %i components but expected type has %i"
          pats_len ts_len
  in
  go ts pats te

and check_pat_fields_typ_dec env t fs tfs pfs te at : Scope.typ_env =
  (* Assumes fs, tfs, and pfs are sorted *)
  let typ_pfs, val_pfs = List.partition_map (fun pf -> match pf.it with
    | ValPF(id, p) -> Either.Right(id, p)
    | TypPF id -> Either.Left(id, pf.at)) pfs in
  let cmp tf (id, _) = String.compare tf.T.lab id.it in
  (* Collect types in nested patterns *)
  let te = Lib.List.align cmp fs val_pfs |>
    Seq.fold_left (fun te -> function
      | Lib.Both(T.{ lab; typ; src }, (_, p)) ->
        let te1 = check_pat_typ_dec env typ p in
        disjoint_union env at "M0017" "duplicate type binding for %s in pattern" te te1
      | _ -> te) te in

  let last_field = ref "" in
  Lib.List.align cmp tfs typ_pfs |>
    Seq.fold_left (fun te -> function
      | Lib.Both(T.{ lab; typ; src }, (id, at)) ->
        if !last_field = id.it then
          error env at "M0121" "duplicate type field %s in object pattern" id.it
        else
          last_field := lab;
          id.note <- Some typ;
          T.Env.add id.it typ te
      | Lib.That(id, at) ->
        error env at "M0119"
          "object type field %s is not contained in expected type%a"
          id.it
          display_typ_expand t
      | Lib.This _ -> te) te


(* Objects *)

and nonpub_fields dec_fields : visibility_env =
  List.fold_right nonpub_field dec_fields T.Env.(empty, empty)

and nonpub_field dec_field xs : visibility_env =
  match dec_field.it with
  | {vis = { it = Private | System; _}; dec; _} ->
    vis_dec T.{depr = None; track_region = no_region; region = dec_field.at} dec xs
  | _ -> xs

and pub_fields' dec_fields xs : visibility_env =
  List.fold_right pub_field dec_fields xs

and pub_fields dec_fields : visibility_env =
  pub_fields' dec_fields T.Env.(empty, empty)

and pub_field dec_field xs : visibility_env =
  match dec_field.it with
  | {dec = { it=IncludeD(_, _, _, n); _ }; _} when Option.is_some !n -> pub_fields' (Option.get !n).decs xs
  | {vis = { it = Public depr; _}; dec; _} ->
    vis_dec T.{depr = depr; track_region = no_region; region = dec_field.at} dec xs
  | _ -> xs

and vis_dec src dec xs : visibility_env =
  match dec.it with
  | ExpD _ -> xs
  | LetD (pat, _, _) -> vis_pat src pat xs
  | VarD (id, _) -> vis_val_id src id xs
  | ClassD (_, _, _, id, _, _, _, _, _) ->
    vis_val_id src {id with note = ()} (vis_typ_id src id xs)
  | TypD (id, _, _) -> vis_typ_id src id xs
  | MixinD _
  | IncludeD _ -> xs

and vis_pat src pat xs : visibility_env =
  match pat.it with
  | WildP | LitP _ | SignP _ -> xs
  | VarP id -> vis_val_id src id xs
  | TupP pats -> List.fold_right (vis_pat src) pats xs
  | ObjP pfs -> List.fold_right (vis_pat_field src) pfs xs
  | AltP (pat1, _)
  | OptP pat1
  | TagP (_, pat1)
  | AnnotP (pat1, _)
  | ParP pat1 -> vis_pat src pat1 xs
  | AndP (pat1, pat2) -> vis_pat src pat1 (vis_pat src pat2 xs)

and vis_pat_field src pf xs =
  match pf.it with
  | ValPF(_, pat) -> vis_pat src pat xs
  | TypPF(id) -> (* TODO? *) xs

and vis_typ_id src id (xs, ys) : visibility_env =
  (T.Env.add id.it T.{depr = src.depr; id_region = id.at; field_region = src.region} xs, ys)

and vis_val_id src id (xs, ys) : visibility_env =
  (xs, T.Env.add id.it T.{depr = src.depr; id_region = id.at; field_region = src.region} ys)


(* Object/Scope transformations *)

and scope_of_object val_kind env fs tfs =
  let typ_env = List.fold_left (fun te tf ->
    T.Env.add tf.T.lab tf.T.typ te) T.Env.empty tfs in
  let val_env = List.fold_left (fun te f ->
    T.Env.add f.T.lab (f.T.typ, no_region, val_kind) te) T.Env.empty fs in
  Scope.{ empty with typ_env; val_env }

(* TODO: remove by merging conenv and valenv or by separating typ_fields *)
and object_of_scope env sort dec_fields scope at =
  let pub_typ, pub_val = pub_fields dec_fields in
  let tfs =
    T.Env.fold
      (fun id c tfs ->
        match T.Env.find_opt id pub_typ with
        | Some src ->
          Field_sources.add_src env.srcs src.id_region;
          T.{lab = id; typ = c; src = {depr = src.depr; track_region = src.id_region; region = src.field_region}}::tfs
        | _ when sort = T.Mixin ->
           T.{lab = id; typ = c; src = {depr = None; track_region = at; region = at}}::tfs
        | _ -> tfs
      ) scope.Scope.typ_env []
  in
  let fs =
    T.Env.fold
      (fun id (t, _, _) tfs ->
        match T.Env.find_opt id pub_val with
        | Some src ->
          Field_sources.add_src env.srcs src.id_region;
          T.{lab = id; typ = t; src = {depr = src.depr; track_region = src.id_region; region = src.field_region}}::tfs
        | _ when sort = T.Mixin ->
          T.{lab = id; typ = t; src = {depr = None; track_region = at; region = at}}::tfs
        | _ -> tfs
      ) scope.Scope.val_env []
  in

  (* Add sources for private fields. *)
  if !Flags.typechecker_combine_srcs then begin
    let nonpub_typ, nonpub_val = nonpub_fields dec_fields in
    let add_srcs ids =
      T.Env.iter (fun id _env ->
        match T.Env.find_opt id ids with
        | None -> ()
        | Some src -> Field_sources.add_src env.srcs src.id_region)
    in
    add_srcs nonpub_typ scope.Scope.typ_env;
    add_srcs nonpub_val scope.Scope.val_env;
  end;

  Lib.List.iter_pairs
    (fun (x, hx) (y, hy) ->
      if hx = hy
      then error env at "M0122" "field names %s and %s in %sobject type have colliding hashes"
        x.T.lab y.T.lab (T.string_of_obj_sort sort);
    ) (List.map (fun f -> f, Hash.hash f.T.lab) fs);

  T.Obj (sort, List.sort T.compare_field fs, List.sort T.compare_field tfs)

and is_actor_method dec : bool = match dec.it with
  | LetD ({it = VarP _; _}, {it = FuncE (_, shared_pat, _, _, _, _, _); _}, _) ->
    T.is_shared_sort shared_pat.it
  | _ -> false

and is_typ_dec dec : bool = match dec.it with
  | TypD _ -> true
  | _ -> false

and infer_obj env obj_sort exp_opt dec_fields at : T.typ =
  let s = obj_sort.it in
  let private_fields = if s = T.Mixin then S.empty else
    let scope = List.filter (fun field -> is_private field.it.vis) dec_fields
    |> List.map (fun field -> field.it.dec)
    |> gather_block_decs env in
    get_identifiers scope.Scope.val_env
  in
  let private_identifiers identifiers =
    T.Env.filter (fun id _ -> S.mem id private_fields) identifiers
  in
  let env =
    if s = T.LocalActor then
      { env with in_actor = false; in_local_actor = true; local_actor_outer = Some env.vals }
    else if s <> T.Actor && s <> T.Mixin then
      { env with in_actor = false; in_local_actor = false }
    else
      { env with
        in_actor = true;
        labs = T.Env.empty;
        rets = NoRet;
      }
  in
  let decs = List.map (fun (df : dec_field) -> df.it.dec) dec_fields in
  let initial_usage = enter_scope env in
  let _, scope = infer_block env decs at false in
  let t = object_of_scope env s dec_fields scope at in
  let (_, fs, _) = T.as_obj' t in
  if not env.pre then begin
    if s = T.Actor || s = T.Mixin then begin
      List.iter (fun T.{lab; typ; _} ->
        if not (T.is_shared_func typ) then
          let _, pub_val = pub_fields dec_fields in
          match T.Env.find_opt lab pub_val with
          | None -> () (* Mixins expose private fields as public in their type *)
          | Some v ->
             error env v.id_region "M0124"
               "public actor field %s has non-shared function type%a"
               lab
               display_typ_expand typ
      ) fs;
      List.iter (fun df ->
        if is_public df.it.vis && not (is_actor_method df.it.dec) && not (is_typ_dec df.it.dec) then
          local_error env df.it.dec.at "M0125"
            "public actor field needs to be a manifest function"
      ) dec_fields;
      List.iter (fun df ->
        if df.it.vis.it = Syntax.Private && is_actor_method df.it.dec then
          error_in Flags.[ICMode] env df.it.dec.at "M0126"
            "a shared function cannot be private"
      ) dec_fields;
    end;
    if s = T.LocalActor then begin
      (* The actor* method rules (M0280). Every public field is a method: an async* computation, a synchronous internal method, or the local
         closure the facade pass (Local_facades) leaves for an exported method. An exported
         `async`/`query` method that reaches here was not rewritten -- its class is not a
         `public actor* class` in a container -- so it is refused. *)
      let err at fmt = local_error env at "M0280" fmt in
      let real_binds tbs = List.filter (fun (b : T.bind) -> b.T.sort <> T.Scope) tbs in
      List.iter (fun T.{lab = _; typ; _} ->
        match T.promote typ with
        | T.Func (T.Local, T.Returns, tbs, ts1, results) ->
          let result = match results with [t] -> t | ts -> T.Tup ts in
          let params_and ret =
            List.iter (check_local_actor_value env at "parameter") ts1;
            check_local_actor_value env at "result" ret in
          (* A generic method's parameter and result types mention its own type parameters,
             which have no projectable instance: report the generics alone. *)
          (match T.promote result with
           | T.Async (T.Cmp, _, payload) ->
             if real_binds tbs <> [] then err at "actor* computation methods cannot have unresolved generic types"
             else params_and payload
           | T.Async (T.Fut, _, payload) ->
             if real_binds tbs <> [] then err at "actor* exported-method closures must be monomorphic"
             else params_and payload
           | _ ->
             if real_binds tbs <> [] then err at "actor* synchronous methods must be monomorphic"
             else params_and result)
        | T.Func (T.Shared _, _, _, _, _) ->
          err at "actor* `async` and `query` methods are the exported interface of a `public actor* class` declared in the container; an internal method returns `async*` or a plain type"
        | _ -> err at "actor* public fields must be shared methods or async* computation methods"
      ) fs;
      List.iter (fun df ->
        let dec = df.it.dec in
        (match df.it.vis.it, dec.it with
         | Public _, LetD (_, {it = FuncE (_, {it = Type.Shared (Type.Query, _); _}, _, _, t_opt, _, _); at = fat; _}, _) ->
           let future = match t_opt with Some {it = AsyncT (Type.Fut, _, _); _} -> true | _ -> false in
           if not future then
             err fat "actor* `query` methods return `async T` and are exported through the class's façades; a synchronous internal method is written `public func m() : T`"
         | (Private | System), LetD (_, {it = FuncE (_, {it = Type.Shared (Type.Write, _); _}, _, _, Some {it = AsyncT (Type.Cmp, _, _); _}, _, _); _}, _) ->
           err df.at "actor* computation context requires a public method"
         | _ -> ());
        (* is_actor_method/is_typ_dec as an actor* body needs them: any named function is a
           manifest method (actor* methods are local, not shared), and a class is a type dec. *)
        let manifest = match dec.it with
          | LetD ({it = VarP _; _}, {it = FuncE _; _}, _) -> true
          | _ -> false in
        let typ_like = match dec.it with TypD _ | ClassD _ -> true | _ -> false in
        if is_public df.it.vis && not manifest && not typ_like then
          local_error env dec.at "M0125" "public actor field needs to be a manifest function"
      ) dec_fields
    end;
    if s = T.Module then Static.dec_fields env.msgs dec_fields;
    check_system_fields env s scope fs dec_fields;
    let stab_tfs = check_stab env obj_sort scope dec_fields in
    if s = T.Actor then check_migration env obj_sort stab_tfs exp_opt at;
  end;
  leave_scope env (private_identifiers scope.Scope.val_env) initial_usage;
  t

and check_parenthetical env typ_opt = function
  | None -> ()
  | Some par ->
     let env = { env with async = C.NullCap } in
     begin match typ_opt with
     | Some fun_ty when T.is_func fun_ty ->
       let s, _, _, _, ts2 = T.as_func fun_ty in
       begin match ts2 with
       | _ when T.is_shared_sort s -> ()
       (* only a genuine local async function sends; a plain function that
          merely returns a future does not (must agree with `desugar.ml`) *)
       | _ when T.is_local_async_func fun_ty -> ()
       | [cod] when T.is_cmp cod -> warn env par.at "M0210" "misplaced parenthetical (`async*` calls cannot be modified)"
       | _ -> warn env par.at "M0210" "misplaced parenthetical (this call does not send a message)"
       end
     | _ -> ()
     end;
     let checked = T.[ cycles_fld; timeout_fld ] in
     let [@warning "-8"] par_infer env { it = ObjE (bases, fields); _ } =
       infer_check_bases_fields env checked par.at bases fields in
     let attrs = infer_exp_wrapper par_infer T.as_immut env par in
     let [@warning "-8"] T.Object, attrs_flds = T.as_obj attrs in
     if attrs_flds = [] then warn env par.at "M0211" "redundant empty parenthetical note";
     let check_lab { T.lab; typ; _ } =
       let check want =
         if not (sub env par.at typ want)
         then local_error env par.at "M0214" "field %s in parenthetical is declared with type%a\ninstead of expected type%a" lab
                display_typ typ
                display_typ want in
       match List.find_opt (fun { T.lab = l; _} -> l = lab) checked with
       | Some { T.typ; _} -> check typ
       | None -> () in
     List.iter check_lab attrs_flds;
     let unrecognised = List.(filter T.(fun {lab; _} -> lab <> cycles_lab && lab <> timeout_lab) attrs_flds |> map (fun {T.lab; _} -> lab)) in
     if unrecognised <> [] then warn env par.at "M0212" "unrecognised attribute %s in parenthetical" (List.hd unrecognised);

and check_system_fields env sort scope tfs dec_fields =
  let system_funcs = lazy (system_funcs tfs) in
  List.iter (fun df ->
    match sort, df.it.vis.it, df.it.dec.it with
    | T.Actor, vis,
      LetD({ it = VarP id; _ },
           { it = FuncE _; _ },
           _) ->
      begin
        match List.assoc_opt id.it (Lazy.force system_funcs) with
        | Some t ->
          (* TBR why does Stable.md require this to be a manifest function, not just any expression of appropriate type?  *)
          if vis = System then
            begin
              if id.it = "preupgrade" || id.it = "postupgrade" then
                warn env id.at "M0270" "system function `%s` is deprecated; use migration functions instead" id.it;
              let (t1, _, _) = T.Env.find id.it scope.Scope.val_env in
              if not (sub env id.at t1 t) then
                local_error env df.at "M0127" "system function %s is declared with type%a\ninstead of expected type%a" id.it
                   display_typ t1
                   display_typ t
              else if id.it = "timer" && not !Mo_config.Flags.global_timer then
                local_error env df.at "M0182" "system function timer is present but -no-timer flag is specified"
            end
         else warn env id.at "M0128" "this function has the name of a system method, but is declared without system visibility and will not be called by the system"
        | None ->
          if vis = System then
            local_error env id.at "M0129" "unexpected system method named %s, expected %s"
              id.it
              (String.concat " or " (List.map fst (Lazy.force system_funcs)))
          else ()
      end
    | _, System, _ ->
      local_error env df.it.vis.at "M0130" "misplaced system visibility, did you mean private?"
    | _ -> ())
  dec_fields

and stable_pat pat =
  match pat.it with
  | VarP _ -> true
  | ParP pat'
  | AnnotP (pat', _) -> stable_pat pat'
  | _ -> false

and stable_id pat =
  match pat.it with
  | VarP id -> id
  | ParP pat'
  | AnnotP (pat', _) -> stable_id pat'
  | _ -> assert false

and infer_migration_chain env at =
  match env.enhanced_migration with
  | None -> []
  | Some path ->
     let region_of_file file =
       {left = {file; line = 1; column = 0 };
        right = {file; line = 1; column = 0 } }
     in
     let norm_path = Lib.FilePath.normalise path in
     let chain =
       T.Env.fold (fun lib info acc ->
           if Filename.dirname lib <> norm_path
           then acc else
           match Type.normalize info.lib_typ with
             | T.Obj(T.Module, fields, _) as mod_typ ->
               begin
                match Type.lookup_val_field_opt "migration" fields with
                | Some run_typ -> (lib, mod_typ, run_typ) :: acc
                | None ->
                   warn env (region_of_file lib) "M0278"
                     "this file does not export a public `migration` function, so it is not part of the migration chain";
                    acc
               end
             | _ ->
               warn env (region_of_file lib) "M0278" "this file is not a module, so it is not part of the migration chain";
               acc) env.libs []
       |> List.rev
     in
     if chain = [] then
       local_error env at "M0251"
        "--enhanced-migration: no valid migration modules found (migration modules must export a public `migration` function)";
     chain

(* An actor* is persistent by default, as an actor is, so a written `persistent` is
   redundant (M0217). *)
and check_local_actor_persistence env obj_sort =
  if not env.pre && obj_sort.it = T.LocalActor && obj_sort.note.it
     && obj_sort.note.at <> no_region then
    warn env obj_sort.note.at "M0217" "redundant `persistent` keyword"

and infer_migration env obj_sort exp_opt =
  Option.map
    (fun exp ->
      (* `(with migration = f) persistent actor* class` is the actor*'s own migration
         spelling; its shape check (records of the previous and current layouts) is not
         implemented yet -- the expression is only typed. *)
      if obj_sort.it <> T.Actor && obj_sort.it <> T.LocalActor then
        local_error env exp.at "M0209"
          "misplaced actor migration expression on module or object";
      infer_exp_promote { env with async = C.NullCap; rets = NoRet; labs = T.Env.empty } exp)
    exp_opt

and check_migration_function env typ at =
  let check_fields desc typ =
    match typ with
    | T.Obj(T.Object, fs, _) ->
      if not (T.stable typ) then
       local_error env at "M0201"
         "expected stable type, but migration expression %s non-stable type%a"
         desc
         display_typ_expand typ;
      fs
    | _ ->
     error env at "M0202"
       "expected object type, but migration expression %s non-object type%a"
       desc
       display_typ_expand typ
  in
  try
    let sort, tbs, t_args, t_rng = T.as_func_sub T.Local 0 typ in
    let t_dom = T.seq t_args in
    if sort <> T.Local || tbs <> [] then raise (Invalid_argument "");
    (check_fields "consumes" (T.normalize t_dom),
     check_fields "produces" (T.promote t_rng))
  with Invalid_argument _ ->
    error env at "M0203"
      "expected non-generic, local function type, but migration expression produces type%a"
      display_typ_expand typ;

(* Validate the migration directory against the deployed history recorded by
   a Multi --stable-baseline.

   On upgrade the chain resumes after the recorded head, so a recorded migration
   may be deleted only along with every older one (trimming), a kept one must
   still make its recorded transition (see T.migration_matches), and a local
   migration sorting before the head
   without being part of the history can never run. Each disagreement warns
   M0268 — an error by default — against the offending file.
   Both the directory and the recorded chain are sorted by the labels the
   migrations run in, so a single merge walk aligns them. *)

and check_migration_history env chain recorded at =
  let file_at file =
    let file_pos = { no_pos with file } in { left = file_pos; right = file_pos }
  in
  let missing rf =
    warn env at "M0268"
      "deployed migration `%s` is missing from the migration directory; only the oldest migrations may be trimmed away"
      rf.T.lab
  in
  (* matched: a recorded migration is present locally, so older recorded ones
     can no longer pass as a trimmed prefix *)
  let rec go matched locals recorded =
    match locals, recorded with
    | _, [] -> () (* remaining locals sort after the head: pending, unconstrained *)
    | [], rf :: recorded' ->
      if matched then missing rf;
      go matched [] recorded'
    | (file, _, typ) :: locals', rf :: recorded' ->
      let lab = T.migration_lab_of_filename file in
      let cmp = String.compare lab rf.T.lab in
      if cmp = 0 then begin
        if not (T.migration_matches typ rf.T.typ) then
          warn env (file_at file) "M0268"
            "migration `%s` no longer matches the deployed history: it now has type%a\nbut the stable baseline records%a"
            lab display_typ typ display_typ rf.T.typ;
        go true locals' recorded'
      end
      else if cmp < 0 then begin
        warn env (file_at file) "M0268"
          "migration `%s` is not part of the deployed history recorded by the stable baseline"
          lab;
        go matched locals' recorded
      end
      else begin
        if matched then missing rf;
        go matched locals recorded'
      end
  in
  go false chain recorded

(* Validate the enhanced migration chain from --enhanced-migration directory.

   Each incremental step v_i -> m_{i+1} -> v_{i+1} has the same semantics as
   the old (with migration = fn) syntax: a migration only needs to mention fields
   it transforms (consumes and produces), everything else is inferred from final state.
   Since stable fields of enhanced migrations can't have default initializers,
   all remaining stable fields are deemed necessary and `required` from the previous version
   (like the other inputs to migration functions).

   This code is deliberately similar to check_chain in check_stab_sig below but produces more
   error messages.
 *)

and check_enhanced_migration_chain env chain stab_tfs at =
 if chain = [] then () else
 let baseline_post, baseline_mig_lab =
   (* .most baseline tells us which fields are deployed and what is the most recent applied migration *)
   match env.stable_baseline_sig with
   | None -> None, None
   | Some s ->
     let post_tfs, mig_lab_opt = T.post s in
     Some post_tfs, mig_lab_opt
 in
 (match env.stable_baseline_sig with
  | Some (T.Multi { chain = recorded; _ }) ->
    check_migration_history env chain recorded at
  | _ -> ());
 let check_chain chain post =
   let mfs = List.rev chain in
   (* When the baseline already applied one of the chain's migrations, the upgrade resumes
      after it (see T.pre), so the fields demanded from the baseline are those at the resume
      point, not the initial actor's; `resume` captures that point during the backward walk. *)
   let rec check_mfs step_at post resume mfs =
     match mfs with
     | [] ->
       (* Without a baseline the demand is unverifiable, so each field warns M0254.
          A baseline settles both directions in one sweep: explained fields are
          silent, unexplained fields error with M0267, and deployed fields
          nothing demands error with M0169. *)
       let demanded, resume_lab =
         match resume with
         | Some (resume_post, lab) -> resume_post, Some lab
         | None -> post, None
       in
       (match baseline_post with
        | None ->
          demanded |> List.iter (fun tf ->
            warn env step_at "M0254"
              "initial actor requires field `%s` of type%a"
              tf.T.lab display_typ tf.T.typ)
        | Some baseline ->
          (* the chain's own input demand, computed without the actor fields:
             a missing field in it is not fixable by a new migration file *)
          let chain_input = Stability.chain_input_fields resume_lab chain in
          Stability.match_stab_em_fields env.msgs at resume_lab chain_input baseline demanded)
     | (file, _, typ)::mfs1 ->
        let file_at = let file_pos = { no_pos with file = file} in {left = file_pos; right=file_pos} in
        let mf = T.{lab = T.migration_lab_of_filename file; typ; src = T.empty_src } in
        let resume =
          if resume = None && baseline_mig_lab = Some mf.T.lab
          then Some (post, mf.T.lab)
          else resume
        in
        (* is this a migration function *)
        let (dom_mf, rng_mf) = check_migration_function env mf.T.typ file_at in
        let out =
          rng_mf @
            (List.filter (fun tf ->
                 T.lookup_val_field_opt tf.T.lab dom_mf = None &&
                   T.lookup_val_field_opt tf.T.lab rng_mf = None) post)
          |> List.sort T.compare_field
        in
        Stability.match_stab_fields env.msgs
          step_at
          Stability.enhanced_migration_link
          (Some mf.T.lab)
          out
          (List.map (fun tf -> (T.lookup_val_field_opt tf.T.lab rng_mf = None, tf)) post);
        (* calculate the previous post and iterate *)
        let pre = T.pre_fields mf.T.typ post in
        let prev_post = List.map (fun (_required, tf) -> tf) pre in
        check_mfs file_at prev_post resume mfs1
   in
   (* all migrations compose to produce post *)
   check_mfs at post None mfs
 in
 check_chain chain stab_tfs

and check_migration env obj_sort (stab_tfs : T.field list) exp_opt at =
  let migration_chain = infer_migration_chain env at in
  (* record the chain, for desugar *)
  obj_sort.note.note <- migration_chain;
  match exp_opt with
  | None ->
    check_enhanced_migration_chain env migration_chain stab_tfs at
  | Some exp ->
   let focus = match exp.it with
     | ObjE(_, flds) ->
        (match List.find_opt (fun ({it = {id; _}; _} : exp_field) -> id.it = T.migration_lab) flds with
          | Some fld -> fld.at
          | None -> exp.at)
     | _ -> exp.at
    in
    Static.exp env.msgs exp; (* preclude side effects *)
    let typ =
     try
       let s, fs = T.as_obj_sub [T.migration_lab] exp.note.note_typ in
       if s = T.Actor then raise (Invalid_argument "");
       T.lookup_val_field T.migration_lab fs;
     with Invalid_argument _ ->
       error env focus "M0208"
         "expected expression with field `migration`, but expression has type%a"
          display_typ_expand exp.note.note_typ
    in
    if migration_chain <> [] then
      error env at "M0252"
        "cannot combine `(with migration = ...)` with --enhanced-migration; use one or the other.";
    let dom_tfs, rng_tfs = check_migration_function env typ focus in
    List.iter
      (fun tf ->
       match T.lookup_val_field_opt tf.T.lab rng_tfs with
       | None -> ()
       | Some typ ->
         let context = [T.StableVariable tf.T.lab] in
         let imm_typ = T.as_immut typ in
         let imm_expected = T.as_immut tf.T.typ in
         match T.stable_sub_explained ~src_fields:env.srcs context imm_typ imm_expected with
         | T.Compatible -> ()
         | T.Incompatible explanation ->
           local_error env focus "M0204"
             "migration expression produces field `%s` of type%a\n, not the expected type%a%a"
             tf.T.lab
             display_typ_expand typ
             display_typ_expand tf.T.typ
             (display_explanation imm_typ imm_expected) explanation
      ) stab_tfs;
    (* Construct the pre signature *)
    let pre_tfs = List.map snd (T.pre_fields typ stab_tfs) in
    (* Check for duplicates and hash collisions in pre-signature *)
    let pre_ids = List.map (fun tf -> T.{it = tf.lab; at = tf.src.region; note = ()}) pre_tfs in
    check_ids env "pre actor type" "stable variable" pre_ids;
    (* Reject any fields in range not in post signature (unintended data loss) *)
    let stab_ids = List.map (fun tf -> tf.T.lab) stab_tfs in
    List.iter (fun T.{lab;typ;src} ->
      match T.lookup_val_field_opt lab stab_tfs with
      | Some _ -> ()
      | None ->
        local_error env focus "M0205"
          "migration expression produces unexpected field `%s` of type%a\n%s"
          ~spans:(suggest_span env focus (Suggest.suggest_id "field" lab stab_ids))
           lab
           display_typ_expand typ
          "The actor should declare a corresponding `stable` field.")
      rng_tfs;
    (* Warn about any field in domain, not in range, and declared stable in actor *)
    (* This may indicate unintentional data loss. *)
    List.iter (fun T.{lab;typ;src} ->
      match T.lookup_val_field_opt lab rng_tfs with
      | Some _ -> ()
      | None ->
        if List.mem lab stab_ids then
          (* re-initialized *)
          warn env focus "M0206"
            "migration expression consumes field `%s` of type%a\nbut does not produce it, yet the field is declared in the actor.\n%s\n%s"
            lab
            display_typ_expand typ
            "The declaration in the actor will be reinitialized, discarding its consumed value."
            "If reinitialization is unintended, and you want to preserve the consumed value, either remove this field from the parameter of the migration function or add it to the result of the migration function."
        else
          (* dropped *)
          warn env focus "M0207"
            "migration expression consumes field `%s` of type%a\nbut does not produce it. The field is not declared in the actor.\n%s\n%s"
            lab
            display_typ_expand typ
            "This field will be removed from the actor, discarding its consumed value."
            "If this removal is unintended, declare the field in the actor and either remove the field from the parameter of the migration function or add it to the result of the migration function."
    ) dom_tfs;
    (* Warn the user about unrecognised attributes. *)
    let [@warning "-8"] T.Object, attrs_flds = T.as_obj exp.note.note_typ in
    let unrecognised =
      List.(filter (fun {T.lab; _} -> lab <> T.migration_lab) attrs_flds |>
              map (fun {T.lab; _} -> lab))
    in
    if unrecognised <> [] then
      warn env exp.at "M0212" "unrecognised attribute %s in parenthetical note"
        (List.hd unrecognised);


and check_stable_defaults env sort dec_fields =
  if sort.it <> T.Actor then () else begin
  (* With --enhanced-migration, stable variables must not have initializers *)
  if Option.is_some env.enhanced_migration then begin
    List.iter (fun dec_field ->
      match dec_field.it.stab, dec_field.it.dec.it with
      | Some {it = Stable; _}, LetD (_, exp, _)
      | Some {it = Stable; _}, VarD (_, exp) ->
        (match exp.it with
         | PrimE "_"
         | AnnotE ({it = PrimE "_"; _}, _) -> () (* placeholder for no initializer -- OK *)
         | _ ->
           local_error env exp.at "M0250"
             "with --enhanced-migration, this stable declaration cannot have an initializer.\n Remove the expression and initialize the declaration using a `migration` function.")
      | _ -> ())
    dec_fields
  end;
  let declared_persistent = sort.note.it in
  if declared_persistent then
    begin
      if sort.note.at <> no_region then
        warn env sort.note.at "M0217" ~edits:[edit sort.note.at ""] "redundant `persistent` keyword";
      List.iter (fun dec_field ->
        match dec_field.it.stab, dec_field.it.dec.it with
        | Some {it = Stable; at; _}, (LetD _ | VarD _) ->
          if at <> no_region then
            warn env at "M0218"
              ~edits:[edit at ""]
              "redundant `stable` keyword, this declaration is implicitly stable"
        | _ -> ())
      dec_fields
    end
  end

and check_stab env sort scope dec_fields =
  (* T.LocalActor shares the (T.Actor | T.Mixin) arms below: a `stable` field of an actor*
     is checked as an actor's is. Its fields default to Flexible (see the parser), so only an
     explicit `stable` reaches check_stable. A method field is exempt: an actor's public
     methods are `shared`, which is stable, but an actor*'s stay local functions (M0280). *)
  let check_stable id at =
    match T.Env.find_opt id scope.Scope.val_env with
    | None -> assert false
    | Some (t, _, _) ->
      let t1 = T.as_immut t in
      if sort.it = T.LocalActor && T.is_func t1 then ()
      else if not (T.stable t1) then
        local_error env at "M0131"
          "variable %s is declared stable but has non-stable type%a" id
          display_typ t1;
  in
  let idss = List.map (fun df ->
    match sort.it, df.it.stab, df.it.dec.it with
    | (T.Object | T.Module), None, _ -> []
    | (T.Object | T.Module), Some stab, _ ->
      local_error env stab.at "M0132"
        "misplaced stability declaration on field of non-actor";
      []
    | (T.Actor | T.Mixin | T.LocalActor), _ , IncludeD (_, _, _, note) ->
      let include_note = Option.get !note in
      let fs = check_stab env sort scope include_note.decs in
      List.map (fun f -> {it = f.T.lab; at = no_region; note = ()}) fs
    | (T.Actor | T.Mixin | T.LocalActor), Some {it = Stable; _}, VarD (id, _) ->
      check_stable id.it id.at;
      [id]
    | (T.Actor | T.Mixin | T.LocalActor), Some {it = Stable; _}, LetD (pat, _, _) when stable_pat pat ->
      let ids = T.Env.keys (gather_pat env Scope.empty pat).Scope.val_env in
      List.iter (fun id -> check_stable id pat.at) ids;
      List.map (fun id -> {it = id; at = pat.at; note = ()}) ids;
    | (T.Actor | T.Mixin | T.LocalActor), Some {it = Flexible; _} , (VarD _ | LetD _) -> []
    | (T.Actor | T.Mixin | T.LocalActor), Some stab, _ ->
      let at, desc =
        if stab.at = no_region
        then df.it.dec.at, "implicit "
        else stab.at, ""
      in
      local_error env at "M0133"
        "misplaced %sstability modifier: allowed on var or simple let declarations only" desc;
      []
    | _ -> []) dec_fields
  in
  let ids = List.concat idss in
  check_ids env "actor type" "stable variable" ids;
  check_stable_defaults env sort dec_fields;
  List.sort T.compare_field
    (List.map
      (fun id ->
         let typ, _, _ = T.Env.find id.it scope.Scope.val_env in
         Field_sources.add_src env.srcs id.at;
         T.{ lab = id.it;
             typ;
             src = {depr = None; track_region = id.at; region = id.at}})
      ids)

(* Blocks and Declarations *)

and infer_block env decs at check_unused : T.typ * Scope.scope =
  let initial_usage = enter_scope env in
  let scope = infer_block_decs env decs at in
  let env' = adjoin env scope in
  (* HACK: when compiling to IC, mark class constructors as unavailable *)
  let ve = match !Flags.compile_mode with
    | Flags.ICMode ->
      List.fold_left (fun ve' dec ->
        match dec.it with
        | ClassD(_, _, { it = T.Actor; _}, id, _, _, _,  _, _) ->
          T.Env.mapi (fun id' (typ, at, kind, avl) ->
            (typ, at, kind, if id' = id.it then Unavailable else avl)) ve'
        | _ -> ve') env'.vals decs
    | _ -> env'.vals
  in
  let t = infer_block_exps { env' with vals = ve } decs in
  if check_unused then
    leave_scope env scope.Scope.val_env initial_usage
  else ();
  t, scope

and infer_block_decs env decs at : Scope.t =
  let scope = gather_block_decs env decs in
  let env' = adjoin {env with pre = true} scope in
  let scope_ce = infer_block_typdecs env' (Some at) decs in
  check_con_env env' at scope_ce.Scope.con_env;
  let env'' = adjoin {env' with pre = env.pre} scope_ce in
  let _scope_ce = infer_block_typdecs env'' None decs in
  (* TBR: assertion does not work for types with binders, due to stamping *)
  (* assert (scope_ce = _scope_ce); *)
  infer_block_valdecs (adjoin env'' scope_ce) decs scope_ce

and infer_block_exps env decs : T.typ =
  match decs with
  | [] -> T.unit
  | [dec] -> infer_dec env dec
  | dec::decs' ->
    if not env.pre then recover (check_dec env T.unit) dec;
    infer_block_exps env decs'

and warn_unit_binding binder env (dec : dec) (exp : exp) =
  let binder = match binder with
    | `Let -> "let"
    | `Var -> "var"
  in
  let at = {dec.at with right = exp.at.left} in
  warn env at "M0239" "Avoid binding a unit `()` result; remove `%s` and keep the expression" binder

and check_init env pat_opt exp at =
  (* Check if this is a placeholder for no initializer *)
  match exp.it with
  | PrimE "_"  ->
    local_error env at "M0259"
      "this uninitialized declaration requires a type annotation";
  | AnnotE ({it = PrimE "_"; _}, _) ->
    if Option.is_none env.enhanced_migration || not env.in_actor then
      local_error env at "M0257"
        "this declaration has no initializer. Omitting an initializer is only allowed in an actor and with flag --enhanced-migration.";
    (* check pattern is simple identifier pattern *)
    (match pat_opt with
     | None
     | Some { it = VarP _; _} -> ()
     | Some pat ->
       local_error env at "M0258"
         "this uninitialized `let` can only use a simple identifier pattern `let <id> : <typ>`")
  | _ -> ()

and infer_dec env dec : T.typ =
  let t =
  match dec.it with
  | IncludeD (i, sys, arg, n) ->
    if not env.pre then begin
      use_identifier env i.it;
      if not env.in_actor then
        error env dec.at "M0227" "mixins can only be included in an actor context";
      if sys then begin match env.async with
      | C.(SystemCap c | AwaitCap c | AsyncCap c) -> ()
      | _ -> local_error env i.at "M0197"
        "`system` capability required, but not available\n (need an enclosing async expression or function body or explicit `system` type parameter)"
      end;
      match T.Env.find_opt i.it env.mixins with
      | None -> error env i.at "M0226" "unknown mixin %s" i.it
      | Some mix ->
        (match (mix.Scope.need_system, sys) with
        | true, false -> local_error env i.at "M0264" "mixin include requires system capability";
        | false, true -> warn env i.at "M0265" "`system` capability is not required by this mixin"
        | _ -> ());
        check_exp env mix.Scope.arg.note arg
    end;
    T.unit
  | ExpD exp -> infer_exp env exp
  | LetD (pat, exp, fail_opt) ->
    (match fail_opt with
    | None ->
      (* For developer convenience, ignore top-level actor and module identifiers in unused detection. *)
      (if env.in_prog && CompUnit.(is_actor_def exp || is_module_def exp) then
        match pat.it with
        | VarP id -> use_identifier env id.it
        | _ -> ())
    | Some fail ->
      if not env.pre then
        check_exp env T.Non fail
    );
    let env' = match pat.it, exp.it with
      | VarP id, ObjBlockE (_, {it = T.Module; _}, _, _) ->
        {env with enclosing_modules = id.it :: env.enclosing_modules}
      | _ -> env in
    let t = infer_exp env' exp in
    if not env.pre then check_init env (Some pat) exp dec.at;
    if !Flags.typechecker_combine_srcs then
      combine_pat_srcs env t pat;
    if not env.pre && T.is_unit (T.normalize t) then
      warn_unit_binding `Let env dec exp;
    t
  | VarD (id, exp) ->
    if not env.pre then begin
      let t = infer_exp env exp in
      check_init env None exp dec.at;
      if !Flags.typechecker_combine_srcs then
        combine_id_srcs env t id;
      if T.is_unit (T.normalize t) then
        warn_unit_binding `Var env dec exp;
    end;
    T.unit
  | ClassD (exp_opt, shared_pat, obj_sort, id, typ_binds, pat, typ_opt, self_id, dec_fields) ->
    let (t, _, _, _) = T.Env.find id.it env.vals in
    if not env.pre then begin
      let c = T.Env.find id.it env.typs in
      check_local_actor_persistence env obj_sort;
      let _typ_opt = infer_migration env obj_sort exp_opt in
      let ve0 = check_class_shared_pat env shared_pat obj_sort in
      let cs, tbs, te, ce = check_typ_binds env typ_binds in
      let env' = adjoin_typs env te ce in
      let in_actor = obj_sort.it = T.Actor || obj_sort.it = T.LocalActor || obj_sort.it == T.Mixin in
      (* Top-level actor class identifier is implicitly public and thus considered used. *)
      if env.in_prog && in_actor then use_identifier env id.it;
      (* An actor* class is constructed by a synchronous local call, not installed: its
         parameter is PROJECTED, not serialized, so check_local_actor_value applies, not M0034. *)
      let is_local_actor = obj_sort.it = T.LocalActor in
      (* An actor* constructor's refutable pattern is intended: a mismatch traps the
         construction and rolls it back, so it is not a coverage diagnostic at all (M0145 is
         an error for an object class). *)
      let t_pat, ve =
        if is_local_actor then infer_pat true env' pat
        else infer_pat_exhaustive (if in_actor then error else warn) env' pat
      in
      if is_local_actor then check_local_actor_value env pat.at "constructor parameter" t_pat;
      if in_actor && not is_local_actor && not (T.shared t_pat) then
        error_shared env t_pat pat.at "M0034"
          "shared constructor has non-shared parameter type%a"
          display_typ_expand t_pat;
      let env'' = adjoin_vals (adjoin_vals env' ve0) ve in
      let async_cap, _, class_cs = infer_class_cap env obj_sort.it tbs cs in
      let self_typ = T.Con (c, List.map (fun c -> T.Con (c, [])) class_cs) in
      let env''' =
        { (add_val env'' self_id self_typ) with
          labs = T.Env.empty;
          rets = NoRet;
          async = async_cap;
          in_actor;
        }
      in
      let initial_usage = enter_scope env''' in
      let t' = infer_obj { env''' with check_unused = true } obj_sort exp_opt dec_fields dec.at in
      leave_scope env ve initial_usage;
      match typ_opt, obj_sort.it with
      | None, _ -> ()
      | Some { it = AsyncT (T.Fut, _, typ); _ }, (T.Actor | T.LocalActor)
      | Some typ, T.(Module | Object) ->
        let t'' = check_typ env'' typ in
        if not (sub env dec.at t' t'') then
          local_error env dec.at "M0134"
            "class body of type%a\ndoes not match expected type%a"
            display_typ_expand t'
            display_typ_expand t''
        else ObjBlockE (exp_opt, obj_sort, (None, typ_opt), dec_fields) |> detect_lost_fields env t''
      | Some typ, (T.Actor | T.LocalActor) ->
         local_error env dec.at "M0193" "actor class has non-async return type"
      | _, (T.Memory | T.Mixin) -> assert false
    end;
    T.normalize t
  | MixinD (sys, args, dec_fields) ->
    if not env.in_prog then
      error env dec.at "M0228" "mixins may only be declared at the top-level";
    let t_pat, ve = infer_pat_exhaustive error env args in
    let env' = adjoin_vals env ve in
    let obj_sort : obj_sort = { it = T.Mixin ; at = no_region; note = { it = true; at = no_region; note = [] } }  in
    let t' = infer_obj { env' with check_unused = false; async = if sys then C.SystemCap C.top_cap else C.NullCap } obj_sort None dec_fields dec.at in
    T.normalize t'
  | TypD _ ->
    T.unit
  in
  let eff = A.infer_effect_dec dec in
  dec.note <- {empty_typ_note with note_typ = t; note_eff = eff};
  t


and check_block env t decs at : Scope.t =
  let initial_usage = enter_scope env in
  let scope = infer_block_decs env decs at in
  check_block_exps (adjoin env scope) t decs at;
  leave_scope env scope.Scope.val_env initial_usage;
  scope

and check_block_exps env t decs at =
  match decs with
  | [] ->
    if not (sub env at T.unit t) then
      local_error env at "M0136" "empty block cannot produce expected type%a"
        display_typ_expand t
  | [dec] ->
    check_dec env t dec
  | dec::decs' ->
    recover (check_dec env T.unit) dec;
    recover (check_block_exps env t decs') at

and check_dec env t dec =
  match dec.it with
  | ExpD exp ->
    check_exp env t exp;
    dec.note <- exp.note
  | _ ->
    let t' = infer_dec env dec in
    if not (eq env dec.at t T.unit || sub env dec.at t' t) then
      local_error env dec.at "M0096"
        "expression of type%a\ncannot produce expected type%a"
        display_typ_expand t'
        display_typ_expand t

and infer_val_path env exp : T.typ option =
  match exp.it with
  | ImportE (f, ri) ->
    Some (check_import env exp.at f ri)
  | VarE id ->
    (match T.Env.find_opt id.it env.vals with (* TBR: return None for Unavailable? *)
     | Some (t, _, _, _) -> Some t
     | _ -> None)
  | ImplicitLibE lib ->
    (match T.Env.find_opt lib env.libs with
    | Some info -> Some info.lib_typ
    | None -> None)
  | DotE (path, id, _) ->
    (match infer_val_path env path with
     | None -> None
     | Some t ->
       match T.promote t with
       | T.Obj ( _, fs, _) -> T.lookup_val_field_opt id.it fs
       | _ -> None
    )
  | AnnotE (_, typ) ->
    Some (check_typ {env with pre = true} typ)
  | _ -> None

(* Pass 1: collect:
   * type identifiers and their arity,
   * object identifiers and their fields (if known) (recursively)
   * other value identifiers at type T.Pre
*)
and gather_block_decs env decs : Scope.t =
  List.fold_left (gather_dec env) Scope.empty decs

and gather_dec env scope dec : Scope.t =
  match dec.it with
  (* TODO: generalize beyond let <id> = <obje> *)
  | LetD (
      {it = VarP id; _},
      ( {it = ObjBlockE (_, obj_sort, _, dec_fields); at; _}
      | {it = AwaitE (_, { it = AsyncE (_, _, _, { it = ObjBlockE (_, ({ it = Type.Actor; _} as obj_sort), _, dec_fields); at; _ }) ; _  }); _ }),
       _
    ) ->
    let decs = List.map (fun df -> df.it.dec) dec_fields in
    let open Scope in
    if T.Env.mem id.it scope.val_env then
      error_duplicate env "" id;
    let scope' = gather_block_decs env decs in
    let ve' = add_id scope.val_env id (object_of_scope env obj_sort.it dec_fields scope' at) in
    let obj_env = T.Env.add id.it scope' scope.obj_env in
    { val_env = ve';
      typ_env = scope.typ_env;
      lib_env = scope.lib_env;
      con_env = scope.con_env;
      obj_env = obj_env;
      mixin_env = scope.mixin_env;
      fld_src_env = scope.fld_src_env;
    }
  | LetD (pat, exp, _) -> gather_pat env scope pat
  | VarD (id, _) -> gather_id env scope id Scope.Declaration
  | TypD (id, binds, _) | ClassD (_, _, _, id, binds, _, _, _, _) ->
    let open Scope in
    if T.Env.mem id.it scope.typ_env then
      error_duplicate env "type " id;
    let binds' = match binds with
      | bind::binds when bind.it.sort.it = T.Scope ->
        binds
      | _ -> binds
    in
    let pre_tbs = List.map (fun bind ->
      { T.var = bind.it.var.it;
        T.sort = T.Type;
        T.bound = T.Pre })
      binds'
    in
    let pre_k = T.Abs (pre_tbs, T.Pre) in
    let c = match id.note with
      | None -> let c = Cons.fresh id.it pre_k in id.note <- Some c; c
      | Some c -> c
    in
    let val_env = match dec.it with
      | ClassD _ ->
        if T.Env.mem id.it scope.val_env then
          error_duplicate env "" id;
        add_id scope.val_env id T.Pre
      | _ -> scope.val_env
    in
    { val_env;
      typ_env = T.Env.add id.it c scope.typ_env;
      con_env = T.ConSet.disjoint_add c scope.con_env;
      lib_env = scope.lib_env;
      obj_env = scope.obj_env;
      mixin_env = scope.mixin_env;
      fld_src_env = scope.fld_src_env;
    }
  | IncludeD(i, _, _, _) -> begin
    match T.Env.find_opt i.it env.mixins with
    | None -> error env i.at "M0226" "unknown mixin %s" i.it
    | Some mix ->
      let open Scope in
      let _, fs, tfs = T.as_obj' mix.typ in
      let typ_env = List.fold_left (fun te T.{ lab; typ; _ } ->
        if T.Env.mem lab te then error_duplicate env "type " { it = lab; at = i.at; note = () };
        T.Env.add lab typ te
      ) scope.typ_env tfs in
      let val_env = List.fold_left (fun ve T.{ lab; typ; _ } ->
        if T.Env.mem lab ve then error_duplicate env "" { it = lab; at = i.at; note = () };
        T.Env.add lab (typ, no_region, Scope.MixinIncluded) ve
      ) scope.val_env fs in
      { scope with typ_env; val_env }
    end
  | MixinD _ | ExpD _ -> scope

and gather_pat env (scope : Scope.t) pat : Scope.t =
   gather_pat_aux env Scope.Declaration scope pat

and gather_pat_aux env val_kind scope pat : Scope.t =
  match pat.it with
  | WildP | LitP _ | SignP _ -> scope
  | VarP id -> gather_id env scope id val_kind
  | TupP pats -> List.fold_left (gather_pat env) scope pats
  | ObjP pfs -> List.fold_left (gather_pat_field env) scope pfs
  | TagP (_, pat1) | AltP (pat1, _) | OptP pat1
  | AnnotP (pat1, _) | ParP pat1 -> gather_pat env scope pat1
  | AndP (pat1, pat2) ->
    let scope1 = gather_pat env scope pat1 in
    let scope2 = gather_pat env scope pat2 in
    let check_val () =
      try_all (fun (k, _) ->
        if not (T.Env.mem k scope.Scope.val_env)
        && T.Env.mem k scope2.Scope.val_env then
          let _, at, _ = T.Env.find k scope2.Scope.val_env in
          error env at "M0260"
            "variable `%s` bound in both branches of and-pattern" k
      ) (T.Env.bindings scope1.Scope.val_env)
    in
    let rec find_typ_id_at k p =
      match p.it with
      | ObjP pfs ->
        List.find_map (fun pf -> match pf.it with
          | TypPF id when id.it = k -> Some id.at
          | ValPF (_, pat) -> find_typ_id_at k pat
          | _ -> None) pfs
      | AndP (p1, p2) | AltP (p1, p2) ->
        (match find_typ_id_at k p1 with Some _ as at -> at | None -> find_typ_id_at k p2)
      | TupP pats -> List.find_map (find_typ_id_at k) pats
      | OptP p1 | TagP (_, p1) | AnnotP (p1, _) | ParP p1 -> find_typ_id_at k p1
      | _ -> None
    in
    let check_typ () =
      try_all (fun (k, _) ->
        if not (T.Env.mem k scope.Scope.typ_env)
        && T.Env.mem k scope2.Scope.typ_env then
          let at = Option.value (find_typ_id_at k pat2) ~default:pat.at in
          error env at "M0260"
            "type identifier `%s` bound in both branches of and-pattern" k
      ) (T.Env.bindings scope1.Scope.typ_env)
    in
    let _, _ = try_both (fun f -> f ()) check_val check_typ in
    Scope.adjoin scope1 scope2

and gather_pat_field env scope pf : Scope.t =
  let val_kind = kind_of_field_pattern pf in
  match pf.it with
  | ValPF (id, pat) -> gather_pat_aux env val_kind scope pat
  | TypPF id -> gather_typ_id env scope id

and gather_id env scope id val_kind : Scope.t =
  let open Scope in
  if T.Env.mem id.it scope.val_env then
    error_duplicate env "" id;
  { scope with
    val_env = T.Env.add id.it (T.Pre, id.at, val_kind) scope.val_env }

and gather_typ_id env scope id : Scope.t =
  let open Scope in
  if T.Env.mem id.it scope.typ_env then
    error_duplicate env "type " id;
  (* NOTE: If we decide to require specifying the arity and bounds of
  type constructors on type pattern fields we need to record them here *)
  let pre_k = T.Def ([], T.Pre) in
  let c = Cons.fresh id.it pre_k in
  (* The field binds an existing constructor, so this placeholder is never defined
     and stays out of `con_env`, which is checked for productivity. *)
  { scope with typ_env = T.Env.add id.it c scope.typ_env }

(* Pass 2 and 3: infer type definitions *)
(* With [check_at], the type definitions made so far are checked for
   productivity before each declaration that may unfold types: unfolding a
   non-productive definition does not terminate, so it is reported (at
   [check_at], like the check after this pass) before that can happen *)
and infer_block_typdecs env check_at decs : Scope.t =
  let _env', scope, _checked =
    List.fold_left (fun (env, scope, checked) dec ->
      let checked = match dec.it, check_at with
        | (LetD _ | ClassD _ | IncludeD _), Some at when not checked ->
          check_productive env at
            (Productive.non_productive ~partial:true scope.Scope.con_env);
          true
        | _ -> checked
      in
      let scope' = infer_dec_typdecs env check_at dec in
      (* Most declarations define no types: nothing to add *)
      if scope' == Scope.empty then (env, scope, checked) else
      adjoin env scope', Scope.adjoin scope scope',
      checked && T.ConSet.is_empty scope'.Scope.con_env
    ) (env, Scope.empty, true) decs
  in scope

and infer_dec_typdecs env check_at dec : Scope.t =
  match dec.it with
  | MixinD _ -> Scope.empty
  | IncludeD (i, _, _, n) -> begin
    match T.Env.find_opt i.it env.mixins with
    | None -> error env i.at "M0226" "unknown mixin %s" i.it
    | Some mix ->
      let open Scope in
      n := Some({ imports = mix.imports; pat = mix.arg; decs = mix.decs; trivia = mix.trivia });
      let (_, fs, tfs) = T.as_obj' mix.typ in
      let scope = scope_of_object Scope.MixinIncluded env fs tfs in
      scope
    end
  (* TODO: generalize beyond let <id> = <obje> *)
  | LetD (
      {it = VarP id; _},
      ( {it = ObjBlockE (_exp_opt, obj_sort, _t, dec_fields); at; _}
      | {it = AwaitE (_, { it = AsyncE (_, _, _, { it = ObjBlockE (_exp_opt, ({ it = Type.Actor; _} as obj_sort), _t, dec_fields); at; _ }) ; _ }); _ }),
        _
    ) ->
    let decs = List.map (fun {it = {vis; dec; _}; _} -> dec) dec_fields in
    let scope = T.Env.find id.it env.objs in
    let env' = adjoin env scope in
    let obj_scope_typs = infer_block_typdecs env' check_at decs in
    let obj_scope = Scope.adjoin scope obj_scope_typs in
    Scope.{ empty with
      con_env = obj_scope.con_env;
      val_env = singleton id (object_of_scope env obj_sort.it dec_fields obj_scope at);
      obj_env = T.Env.singleton id.it obj_scope
    }
  (* TODO: generalize beyond let <id> = <valpath> *)
  | LetD ({it = VarP id; _}, exp, _) ->
    begin match infer_val_path env exp with
    | None -> Scope.empty
    | Some t ->
      let open Scope in
      match T.promote t with
      | T.Obj (_, _, _) as t' -> { Scope.empty with val_env = singleton id t' }
      | _ -> { Scope.empty with val_env = singleton id T.Pre }
    end
  | LetD (pat, exp, _) ->
       begin match infer_val_path env exp with
       | Some t ->
          let te = check_pat_typ_dec {env with pre = true} t pat in
          Scope.{empty with typ_env = te}
       | None -> Scope.empty
       end
  | ExpD _ | VarD _ ->
    Scope.empty
  | TypD (id, typ_binds, typ) ->
    let k = check_typ_def env dec.at (id, typ_binds, typ) in
    let c = T.Env.find id.it env.typs in
    Scope.{ empty with
      typ_env = T.Env.singleton id.it c;
      con_env = infer_id_typdecs env dec.at id c k;
    }
  | ClassD (exp_opt, shared_pat, obj_sort, id, binds, pat, _typ_opt, self_id, dec_fields) ->
     (*TODO exp_opt *)
    let c = T.Env.find id.it env.typs in
    let ve0 = check_class_shared_pat {env with pre = true} shared_pat obj_sort in
    let cs, tbs, te, ce = check_typ_binds {env with pre = true} binds in
    let env' = adjoin_typs (adjoin_vals {env with pre = true} ve0) te ce in
    let _, ve = infer_pat true env' pat in
    let in_actor = obj_sort.it = T.Actor || obj_sort.it = T.Mixin in
    let async_cap, class_tbs, class_cs = infer_class_cap env obj_sort.it tbs cs in
    let self_typ = T.Con (c, List.map (fun c -> T.Con (c, [])) class_cs) in
    let env'' =
     { (add_val (adjoin_vals env' ve) self_id self_typ) with
          labs = T.Env.empty;
          rets = NoRet;
          async = async_cap;
          in_actor}
    in
    let t = infer_obj { env'' with check_unused = false } obj_sort exp_opt dec_fields dec.at in
    let k = T.Def (T.close_binds class_cs class_tbs, T.close class_cs t) in
    check_closed env id k dec.at;
    Scope.{ empty with
      typ_env = T.Env.singleton id.it c;
      con_env = infer_id_typdecs env dec.at id c k;
    }

and infer_id_typdecs env at id c k : Scope.con_env =
  assert (match k with T.Abs (_, T.Pre) -> false | _ -> true);
  (match Cons.kind c with
  | T.Abs (_, T.Pre) -> T.set_kind c k; id.note <- Some c
  | k' -> assert (eq_kind env at k' k) (* may diverge on expansive types *)
  );
  T.ConSet.singleton c

(* Pass 4: infer value types *)
and infer_block_valdecs env decs scope : Scope.t =
  let _, scope' =
    List.fold_left (fun ((env, scope) as acc) dec ->
      let scope' = infer_dec_valdecs env dec in
      if scope' == Scope.empty then acc else
      adjoin env scope', Scope.adjoin scope scope'
    ) (env, scope) decs
  in scope'

and infer_dec_valdecs env dec : Scope.t =
  match dec.it with
  | IncludeD(i, _, _, n) -> Scope.empty
  | ExpD _ ->
    Scope.empty
  (* TODO: generalize beyond let <id> = <obje> *)
  | LetD (
      {it = VarP id; _} as pat,
      ( {it = ObjBlockE (_exp_opt, obj_sort, _t, dec_fields); at; _}
      | {it = AwaitE (_, { it = AsyncE (_, _, _, { it = ObjBlockE (_exp_opt, ({ it = Type.Actor; _} as obj_sort), _t, dec_fields); at; _ }) ; _ }); _ }),
        _
    ) ->
    let decs = List.map (fun df -> df.it.dec) dec_fields in
    let obj_scope = T.Env.find id.it env.objs in
    (* A let-bound actor* literal's members are pre-typed here, before infer_obj
       sees them; its body is an actor* body for check_shared_pat too (a `shared(ctx)` method
       returning async* is local), or M0035 fires on a method infer_obj accepts. *)
    let in_local_actor = obj_sort.it = T.LocalActor in
    let obj_scope' =
      infer_block_valdecs
        (adjoin {env with pre = true; in_local_actor} obj_scope)
        decs obj_scope
    in
    let obj_typ = object_of_scope env obj_sort.it dec_fields obj_scope' at in
    let _ve = check_pat env obj_typ pat in
    Scope.{empty with val_env = singleton id obj_typ}
  | LetD (pat, exp, fail) ->
     let t = infer_exp {env with pre = true; check_unused = false} exp in
     let env' = { env with closest_scrutinee = Some (exp.at, t) } in
     let ve' = match fail with
       | None -> check_pat_exhaustive warn env' t pat
       | Some _ ->
          let ve = check_pat env' t pat in
          if not env.pre then coverage_let_else env pat t;
          ve
     in
     Scope.{empty with val_env = ve'}
  | VarD (id, exp) ->
    let t = infer_exp {env with pre = true} exp in
    Scope.{empty with val_env = singleton id (T.Mut t)}
  | TypD (id, _, _) ->
    let c = Option.get id.note in
    Scope.{ empty with
      typ_env = T.Env.singleton id.it c;
      con_env = T.ConSet.singleton c;
    }
  | MixinD (_, _, _) -> Scope.empty
  | ClassD (_exp_opt, _shared_pat, obj_sort, id, typ_binds, pat, _, _, _) ->
    if obj_sort.it = T.Actor then begin
      error_in Flags.[WASIMode] env dec.at "M0138" "actor classes are not supported";
      if not env.in_prog then
        error_in Flags.[ICMode] env dec.at "M0139"
          "inner actor classes are not supported yet; any actor class must come last in your program";
      if not (List.length typ_binds = 1) then
        local_error env dec.at "M0140"
          "actor classes with type parameters are not supported yet";
    end;
    let cs, tbs, te, ce = check_typ_binds env typ_binds in
    let env' = adjoin_typs env te ce in
    let c = T.Env.find id.it env.typs in
    let t1, _ = infer_pat true {env' with pre = true} pat in
    let ts1 = match pat.it with TupP _ -> T.seq_of_tup t1 | _ -> [t1] in
    let class_tbs, _,  class_cs = infer_class_cap env obj_sort.it tbs cs in
    let obj_typ = T.Con (c, List.map (fun c -> T.Con (c, [])) class_cs) in
    let t2 =
      if obj_sort.it = T.Actor then
        T.Async (T.Fut, T.Con (List.hd cs, []), obj_typ)
      else obj_typ
    in
    let t = T.Func (T.Local, T.Returns, T.close_binds cs tbs,
      List.map (T.close cs) ts1,
      [T.close cs t2])
    in
    Scope.{ empty with
      val_env = singleton id t;
      typ_env = T.Env.singleton id.it c;
      con_env = T.ConSet.singleton c;
    }

let infer_import env dec = match dec.it with
  | LetD (pat, ({it = ImportE(s, ri); at; _} as exp), None) ->
    let is_mixin = match !ri with
      | LibPath l -> T.Env.find_opt l.path env.mixins
      | _ -> None
    in
    let t, scope = match is_mixin with
      | Some mix ->
        (match pat.it with
        | VarP id -> mix.Scope.typ, Scope.mixin id.it mix
        | _ -> error env pat.at "M0229" "mixins may only be imported by binding to a name")
      | None ->
        let t = check_import env at s ri in
        let te = check_pat_typ_dec { env with pre = true } t pat in
        let ve = check_pat_exhaustive local_error env t pat in
        t, Scope.{ empty with typ_env = te; val_env = ve }
    in
    let t' = T.normalize t in
    assert (t' <> T.Pre);
    exp.note <- {note_typ = t'; note_eff = T.Triv};
    dec.note <- {empty_typ_note with note_typ = t; note_eff = T.Triv};
    scope
  | _ -> assert false

let infer_imports env ds =
  List.fold_left (fun acc d ->
      let s = infer_import env d in
      Scope.{ empty with
        val_env = disjoint_union env d.at "M0017" "duplicate binding for %s in imports" s.val_env acc.val_env;
        typ_env = disjoint_union env d.at "M0017" "duplicate binding for type %s in imports" s.typ_env acc.typ_env;
        mixin_env = disjoint_union env d.at "M0017" "duplicate binding for mixin %s in imports" s.mixin_env acc.mixin_env;
      }
    ) Scope.empty ds

let infer_split_prog env at check_unused imports decls =
  let iscope = infer_imports env imports in
  let env = adjoin env iscope in
  let t, sscope = infer_block env decls at check_unused in
  if check_unused then leave_scope env iscope.Scope.val_env T.Env.empty;
  t, Scope.adjoin iscope sscope

(* Programs *)
let infer_prog ?(enable_type_recovery=false) ~stable_baseline_sig scope pkg_opt async_cap prog
    : (T.typ * Scope.t) Diag.result
  =
  let recovery_fn = if enable_type_recovery then
    fun f y -> recover_with (Some (T.unit, Scope.empty)) (fun y -> Some (f y)) y;
    else recover_opt;
  in
  Diag.with_message_store ~allow_errors:enable_type_recovery
    (fun msgs ->
      recovery_fn
        (fun prog ->
          let env0 = env_of_scope msgs scope in
          let env = {
              env0 with
              async = async_cap;
              type_recovery = enable_type_recovery;
              enhanced_migration = !Flags.enhanced_migration;
              stable_baseline_sig;
            } in
          let imports, decls = split_imports prog.it in
          let t, sscope = infer_split_prog env prog.at true imports decls in
          if pkg_opt = None && Diag.is_error_free msgs then emit_unused_warnings env;
          let fld_src_env = Field_sources.of_mutable_tbl env.srcs in
          t, {sscope with Scope.fld_src_env}
        ) prog
    )

let is_actor_dec d =
  match d.it with
  | ExpD e
  | LetD (_, e, _) -> CompUnit.is_actor_def e
  | ClassD (exp_opt, shared_pat, obj_sort, id, typ_binds, pat, typ_opt, self_id, dec_fields) ->
    obj_sort.it = T.Actor
  | _ -> false

let check_actors ?(check_actors=false) scope prog : unit Diag.result =
  if not check_actors then Diag.return () else
  Diag.with_message_store
    (fun msgs ->
      recover_opt (fun prog ->
        let prog = prog.it in
        let env = env_of_scope msgs scope in
        let report ds =
          match ds with
            [] -> ()
          | d :: _ ->
            let r = { d.at with right = (Lib.List.last ds).at.right } in
            local_error env r "M0141" "move these declarations into the body of the main actor or actor class"
        in
        let _, decs = split_imports prog in
        let rec go ds = function
          | [] -> ()
          | (d::ds') when is_actor_dec d ->
            if ds <> [] || ds' <> [] then begin
              report (List.rev ds);
              report ds';
              error_in Flags.[ICMode] env d.at "M0141"
                "an actor or actor class must be the only non-imported declaration in a program"
            end
          | (d::ds') -> go (d::ds) ds'
        in
        go [] decs
        ) prog
    )

let check_lib ~stable_baseline_sig scope pkg_opt lib : Scope.t Diag.result =
  Diag.with_message_store
    (fun msgs ->
      recover_opt
        (fun lib ->
          let { imports; body = cub; _ } = lib.it in
          let env =
            { (env_of_scope msgs scope) with
              errors_only = pkg_opt <> None;
              (* For now, only the main actor(class) and mixins support enhanced_migration, not libraries
                 For imported classes, we would need some convention to locate their migration
                 dirs *)
              enhanced_migration = (match cub.it with
                | MixinU _ -> !Flags.enhanced_migration
                | _ -> None);
              stable_baseline_sig;
            } in
          let (imp_ds, ds) = match cub.it with
            | ProgU _ ->
              let r = {
                left = { no_pos with file = lib.note.filename };
                right = { no_pos with file = lib.note.filename }}
              in
              error env r "M0142" "bad import: an imported library should be a module or named actor class"
            | ActorU _ ->
              error env cub.at "M0144" "bad import: expected a module or actor class but found an actor"
            | ModuleU _ | ActorClassU _ | MixinU _ -> CompUnit.decs_of_lib lib
          in
          let typ, _ = infer_split_prog env lib.at false imp_ds ds in
          List.iter2 (fun import imp_d -> import.note <- imp_d.note.note_typ) imports imp_ds;
          cub.note <- {empty_typ_note with note_typ = typ};
          let imp_scope = match cub.it with
            | ModuleU _ ->
              Scope.lib ~package:pkg_opt lib.note.filename typ
            | ActorClassU (_persistence, sp, exp_opt, id, tbs, p, _, self_id, dec_fields) ->
              if is_anon_id id then
                error env cub.at "M0143" "bad import: imported actor class cannot be anonymous";
              let cs = List.map (fun tb -> Option.get tb.note) tbs in
              let ts = List.map (fun c -> T.Con(c, [])) cs in
              let fun_typ = typ in
              let ts1, class_typ =
                match T.normalize fun_typ with
                | T.Func (sort, control, _, ts1, [t2]) ->
                  let t2 = T.normalize (T.open_ ts t2) in
                  (match t2 with
                   | T.Async (_, _, class_typ) -> List.map (T.open_ ts) ts1, class_typ
                   | _ -> assert false)
                | _ -> assert false
              in
              let con = Cons.fresh id.it (T.Def([], class_typ)) in
              let typ = T.(obj' Module [
                (id.it, fun_typ);
                ("system", obj Module [id.it, install_typ (List.map (close cs) ts1) class_typ])
              ] [(id.it, con)]) in
              Scope.lib ~package:pkg_opt lib.note.filename typ
            | MixinU (need_system, arg, decs) ->
              let mixin_note = lib.note in
              Scope.mixin mixin_note.filename Scope.{ imports; need_system; arg; decs; typ; trivia = mixin_note.trivia }
            | ActorU _ | ProgU _ -> assert false (* rejected above *)
          in
          if pkg_opt = None && Diag.is_error_free msgs then emit_unused_warnings env;
          let fld_src_env = Field_sources.of_mutable_tbl env.srcs in
          {imp_scope with Scope.fld_src_env}
        ) lib
    )

let check_stab_sig scope sig_ : T.stab_sig  Diag.result =
  Diag.with_message_store
    (fun msgs ->
      recover_opt
        (fun (decs, sfs) ->
          let env = env_of_scope msgs scope in
          let scope = infer_block_decs env decs sig_.at in
          let env1 = adjoin env scope in
          let check_chain chain post =
            let mfs = List.rev chain in
            let rec check_mfs post mfs  =
              match mfs with
              | [] -> true
              | mf::mfs1 ->
                (* is this a migration function *)
                T.is_migration mf.T.typ &&
                (* does its output match post, treating non-range fields as required *)
                let (dom_mf, rng_mf) = T.as_migration mf.T.typ in
                let out =
                  rng_mf @
                    (List.filter (fun tf ->
                       T.lookup_val_field_opt tf.T.lab dom_mf = None &&
                       T.lookup_val_field_opt tf.T.lab rng_mf = None) post)
                  |> List.sort T.compare_field
                in
                T.match_stab_fields
                  out
                  (List.map (fun tf -> (T.lookup_val_field_opt tf.T.lab rng_mf = None, tf)) post)
                &&
                (* calculate the previous post and iterate *)
                let pre = T.pre_fields mf.T.typ post in
                let prev_post = List.map (fun (_required, tf) -> tf) pre in
                check_mfs prev_post mfs1
            in
            (* at least one migration *)
            chain <> [] &&
            (* all migrations compose to produce post *)
            check_mfs post mfs
          in
          let check_fields sfs =
            check_ids env "object type" "field"
              (List.filter_map (fun (field : typ_field) ->
                   match field.it with ValF (id, _, _) -> Some id | _ -> None)
                 sfs);
            let _ = List.map (check_typ_field {env1 with pre = true} T.Object) sfs in
            (* NOTE: It's correct to drop type fields here, because the parser for stable signatures
               only produces value fields *)
            let fs, _ = List.partition_map (check_typ_field {env1 with pre = false} T.Object) sfs in
            List.iter (fun (field : Syntax.typ_field) ->
                match field.it with
                | TypF _ -> assert false
                | ValF (id, typ, _) ->
                  if not (T.stable typ.note) then
                     error env id.at "M0131" "variable %s is declared stable but has non-stable type%a"
                     id.it
                     display_typ typ.note)
              sfs;
            List.sort T.compare_field fs
          in
          match sfs.it with
          | Single sfs -> T.Single (List.sort T.compare_field (check_fields sfs))
          | PrePost (pre, post) ->
            let reqs = List.map (fun f -> (fst f).it) pre in
            let pres = List.map snd pre in
            T.PrePost
              (List.sort
                 (fun (r1, tf1) (r2, tf2) -> T.compare_field tf1 tf2)
                 (List.combine reqs (check_fields pres)),
               List.sort T.compare_field (check_fields post))
          | Multi {chain=tags; post} ->
             check_ids env "chain type" "tag"
               (List.map (fun (tag : typ_tag) -> tag.it.tag) tags);
             let fs = List.map (check_typ_tag env1) tags in
             let chain = List.sort T.compare_field fs in
             let post = List.sort T.compare_field (check_fields post) in
             if not (check_chain chain post) then error env sfs.at "M0253" "inconsistent migration chain";
             T.Multi{chain; post}
        ) sig_.it
    )
