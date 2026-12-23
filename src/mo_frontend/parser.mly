%{
open Mo_def
open Mo_types
open Mo_values
open Mo_config

open Syntax
open Source
open Operator
open Parser_lib


(* Position handling *)

let position_to_pos position =
  { file = position.Lexing.pos_fname;
    line = position.Lexing.pos_lnum;
    column = position.Lexing.pos_cnum - position.Lexing.pos_bol
  }

(* Phrases reduced one after another often start or end at the same token, so
   the last region is kept and its positions are shared where they match *)
let last_startpos = ref Lexing.dummy_pos
let last_endpos = ref Lexing.dummy_pos
let last_region =
  ref { left = position_to_pos Lexing.dummy_pos;
        right = position_to_pos Lexing.dummy_pos }

let shared_pos position =
  if position == !last_startpos then !last_region.left
  else if position == !last_endpos then !last_region.right
  else position_to_pos position

let positions_to_region position1 position2 =
  if position1 == !last_startpos && position2 == !last_endpos
  then !last_region
  else begin
    let region =
      { left = shared_pos position1; right = shared_pos position2 } in
    last_startpos := position1;
    last_endpos := position2;
    last_region := region;
    region
  end

let at (startpos, endpos) = positions_to_region startpos endpos

let syntax_error at code msg =
  Diag.add_msg (Option.get !msg_store)
    (Diag.error_message at code "syntax" msg)

(* Helpers *)

let persistent bool at = { it = bool; at = at; note = [] }

let funcT (sort, tbs, t1, t2) =
  match sort.it, t2.it with
  | Type.Local, AsyncT _ -> FuncT (sort, ensure_scope_bind "" tbs, t1, t2)
  | Type.Shared _, _ -> FuncT (sort, ensure_scope_bind "" tbs, t1, t2)
  | _ -> FuncT(sort, tbs, t1, t2)


let dup_var x = VarE (x.it @~ x.at) @? x.at

let name_exp e =
  match e.it with
  | VarE x -> [], e, dup_var x
  | _ ->
    let x = anon_id "val" e.at @@ e.at in
    [LetD (VarP x @! x.at, e, None) @? e.at], dup_var x, dup_var x

let assign_op lhs rhs_f at =
  let ds, lhs', rhs' =
    match lhs.it with
    | VarE x -> [], lhs, dup_var x
    | DotE (e1, x, n) ->
      let ds, ex11, ex12 = name_exp e1 in
      ds, DotE (ex11, x, n) @? lhs.at, DotE (ex12, x.it @@ x.at, n) @? lhs.at
    | IdxE (e1, e2) ->
      let ds1, ex11, ex12 = name_exp e1 in
      let ds2, ex21, ex22 = name_exp e2 in
      ds1 @ ds2, IdxE (ex11, ex21) @? lhs.at, IdxE (ex12, ex22) @? lhs.at
    | _ ->
      name_exp lhs
  in
  let e = AssignE (lhs', rhs_f rhs') @? at in
  match ds with
  | [] -> e
  | ds -> BlockE (ds @ [ExpD e @? e.at]) @? at

let no_inst () : inst = { it = None; at = no_region; note = [] }

let annot_exp e = function
  | None -> e
  | Some t -> AnnotE(e, t) @? span t.at e.at

let annot_pat p = function
  | None -> p
  | Some t -> AnnotP(p, t) @! span t.at p.at


let rec normalize_let p e =
    match p.it with
    | AnnotP(p', t) -> p', AnnotE(e, t) @? p.at
    | ParP p' -> normalize_let p' e
    | _ -> (p, e)

let let_or_exp named x e' at =
  if named
  then LetD(VarP x @! x.at, e' @? at, None) @? at
       (* If you change the above regions,
          modify is_sugared_func_or_module to match *)
  else ExpD(e' @? at) @? at

let is_sugared_func_or_module dec = match dec.it with
  | LetD({it = VarP _; _}, exp, None) ->
    dec.at = exp.at &&
    (match exp.it with
    | ObjBlockE (_, sort, _, _) ->
      sort.it = Type.Module
    | FuncE _ ->
      true
    | _ -> false
    )
  | _ -> false


let func_exp f s tbs p t_opt braced e =
  FuncE(f, s, tbs, p, t_opt, func_note braced, e)

let share_typ t =
  match t.it with
  | FuncT ({it = Type.Local; _} as s, tbs, t1, t2) ->
    { t with it = funcT ({s with it = Type.Shared Type.Write}, tbs, t1, t2)}
  | _ -> t

let share_typfield' = function
  | TypF (c, tps, t) -> TypF (c, tps, t)
  | ValF (x, t, m) -> ValF (x, share_typ t, m)

let share_typfield (tf : typ_field) = { tf with it = share_typfield' tf.it }

let share_exp e =
  match e.it with
  | FuncE (x, ({it = Type.Local; _} as sp), tbs, p, t_opt, note, e1) ->
    FuncE (x, {sp with it = Type.Shared (Type.Write, WildP @! sp.at)}, tbs, p, t_opt, note, e1) @? e.at
  | _ -> e

let share_dec d =
  match d.it with
  | LetD (p, e, f) -> LetD (p, share_exp e, f) @? d.at
  | _ -> d

let share_stab default_stab stab_opt dec =
  match stab_opt with
  | None ->
    (match dec.it with
     | VarD _
     | LetD _ -> Some (default_stab ())
     | _ -> None)
  | _ -> stab_opt

let ensure_system_cap (df : dec_field) =
  match df.it.dec.it with
    | LetD ({ it = VarP { it = "preupgrade" | "postupgrade"; _}; _} as pat, ({ it = FuncE (x, sp, tbs, p, t_opt, s, e); _ } as value), other) ->
      let it = LetD (pat, { value with it = FuncE (x, sp, ensure_scope_bind "" tbs, p, t_opt, s, e) }, other) in
      { df with it = { df.it with dec = { df.it.dec with it } } }
    | _ -> df

(* share_dec_field for `actor*` bodies: fields get a stability default, but only a public
   method returning `async T` is made `shared` (it is part of the exported interface). Every
   other method stays a local function: an `async*` computation or a synchronous method
   (Typing's actor* method check, M0280). *)
let local_actor_share_stab default_stab (df : dec_field) =
  match df.it.vis.it with
  | Public _ ->
    (* The actor pattern on actor*: a public
       `func ... : async T` is promoted to shared -- the exported interface, rewritten into
       facades before typing (Local_facades); `async*` computations stay as written; a
       synchronous `shared(ctx)` method names only the local context and keeps no scope bind. *)
    let dec = match df.it.dec.it with
      | LetD (_, {it = FuncE (_, _, _, _, Some {it = AsyncT (Type.Fut, _, _); _}, _, _); _}, _) ->
        share_dec df.it.dec
      | LetD (p, ({it = FuncE (x, ({it = Type.Shared _; _} as sp), tbs, pat, t_opt, s, body); _} as e), f)
        when (match t_opt with Some {it = AsyncT _; _} -> false | _ -> true) ->
        (* The parser does not wrap a `shared … : ()` block body as a one-way message (the
           typer elaborates bodies, elab_func_body), so the block already runs in place. *)
        LetD (p, {e with it = FuncE (x, sp, List.filter (fun tb -> tb.it.sort.it <> Type.Scope) tbs, pat, t_opt, s, body)}, f) @? df.it.dec.at
      | _ -> df.it.dec in
    {df with it = {df.it with dec; stab = share_stab (fun () -> Flexible @@ dec.at) df.it.stab dec}}
  | System -> ensure_system_cap df
  | _ when is_sugared_func_or_module (df.it.dec) ->
    {df with it =
       {df.it with stab =
          match df.it.stab with
          | None -> Some (Flexible @@ df.it.dec.at)
          | some -> some}
    }
  | _ ->
    {df with it =
       {df.it with stab =
          match df.it.stab with
          | None ->
             (match df.it.dec.it with
             | ExpD _
             | TypD _
             | MixinD _
             | ClassD _ -> None
             | _ -> Some (default_stab()))
          | some -> some}
    }

(* In a field, `transient actor* …` makes the actor* transient (it does not
   follow upgrades), not the field. The grammar reads `transient` as the field's stability, so
   move it onto the actor* when the declaration starts AT the actor* -- `transient let x =
   actor* {}` keeps moc's meaning: a transient field holding a persistent local actor. *)
let transient_local_actor (s : stab option) (d : dec) : stab option * dec =
  match s with
  | Some {it = Flexible; at = kw; _} ->
    let starts_here (sort : obj_sort) = sort.at.left = d.at.left in
    let mark (sort : obj_sort) = { sort with note = { sort.note with it = false; at = kw } } in
    (match d.it with
     | ClassD (eo, sp, sort, cid, tps, p, t, x, dfs) when sort.it = Type.LocalActor ->
       None, { d with it = ClassD (eo, sp, mark sort, cid, tps, p, t, x, dfs) }
     | LetD (pt, ({it = ObjBlockE (eo, sort, ids, efs); _} as e), f)
       when sort.it = Type.LocalActor && starts_here sort ->
       None, { d with it = LetD (pt, { e with it = ObjBlockE (eo, mark sort, ids, efs) }, f) }
     | ExpD ({it = ObjBlockE (eo, sort, ids, efs); _} as e)
       when sort.it = Type.LocalActor && starts_here sort ->
       None, { d with it = ExpD { e with it = ObjBlockE (eo, mark sort, ids, efs) } }
     | _ -> s, d)
  | _ -> s, d

(* Remember the first `actor*` the parser accepted (see Flags.local_actor_seen). *)
let note_local_actor (r : Source.region) =
  (* The Prim module's own actor* primitives (Prelude.local_actors_api) are not a use. *)
  if !Flags.local_actor_seen = None && r.left.file <> "prim" then
    Flags.local_actor_seen := Some (r.left.file, r.left.line, r.left.column)

let share_dec_field default_stab (df : dec_field) =
  match df.it.vis.it with
  | Public _ ->
    {df with it = {df.it with
      dec = share_dec df.it.dec;
      stab = share_stab (fun () -> Flexible @@ df.it.dec.at) df.it.stab df.it.dec}}
  | System -> ensure_system_cap df
  | _ when is_sugared_func_or_module (df.it.dec) ->
    {df with it =
       {df.it with stab =
          match df.it.stab with
          | None -> Some (Flexible @@ df.it.dec.at)
          | some -> some}
    }
  | _ ->
    {df with it =
       {df.it with stab =
          match df.it.stab with
          | None ->
             (match df.it.dec.it with
             | ExpD _
             | TypD _
             | MixinD _
             | ClassD _ -> None
             | _ -> Some (default_stab()))
          | some -> some}
    }


and objblock eo s id ty dec_fields =
  List.iter (fun df ->
    match df.it.vis.it, df.it.dec.it with
    | Public _, ClassD (_, _, _, id, _, _, _, _, _) when is_anon_id id ->
      syntax_error df.it.dec.at "M0158" "a public class cannot be anonymous, please provide a name"
    | _ -> ()) dec_fields;
  ObjBlockE(eo, s, (id, ty), dec_fields)

%}

%token EOF
(* Never lexed: the tokens of the dead stand-ins, see ob/bl *)
%token DISALLOWED DISALLOWED_CONT DISALLOWED_BIN

%token LET VAR
%token LPAR RPAR LBRACKET RBRACKET LCURLY RCURLY
(* MIGRATION BRIDGE — retired in moc v3 (#6352): whitespace-shaped variants of the tokens that can both continue a head
   and start the legacy bare branch or body after it. Only head mode (see ob/bl) tells them apart.
   `(`/`[` written tight (no space before it) extend a head with a call or index; a spaced one starts the branch *)
%token TIGHT_LPAR TIGHT_LBRACKET
(* `#tag`, `-x`, `+x`, `^x` written prefix-shaped (glued to what follows, not to what precedes): in a head they
   start the branch — a variant or a unary operator; anywhere else they are also the binary operators they
   always were (`a #b`, `n -1`) *)
%token TIGHT_HASH TIGHT_ADDOP TIGHT_SUBOP TIGHT_XOROP
%token AWAIT AWAITSTAR AWAITQUEST ASYNC ASYNCSTAR BREAK CASE CATCH CONTINUE DO LABEL DEBUG
%token IF IGNORE IN IMPLICIT ELSE SWITCH LOOP WHILE FOR RETURN TRY THROW FINALLY WITH
%token ARROW ASSIGN
%token FUNC TYPE OBJECT ACTOR CLASS PUBLIC PRIVATE SHARED SYSTEM QUERY
%token SEMICOLON SEMICOLON_EOL COMMA COLON SUB DOT QUEST BANG
%token AND OR NOT
%token IMPORT INCLUDE MODULE MIXIN
%token DEBUG_SHOW
%token TO_CANDID FROM_CANDID
%token ASSERT
%token ADDOP SUBOP MULOP DIVOP MODOP POWOP
%token WRAPADDOP WRAPSUBOP WRAPMULOP WRAPPOWOP
%token ANDOP OROP XOROP SHLOP SHROP ROTLOP ROTROP
%token EQOP NEQOP LEOP LTOP GTOP GEOP
%token HASH
%token EQ LT GT
%token PLUSASSIGN MINUSASSIGN MULASSIGN DIVASSIGN MODASSIGN POWASSIGN CATASSIGN
%token ANDASSIGN ORASSIGN XORASSIGN SHLASSIGN SHRASSIGN ROTLASSIGN ROTRASSIGN
%token WRAPADDASSIGN WRAPSUBASSIGN WRAPMULASSIGN WRAPPOWASSIGN
%token NULL
%token NULLCOALESCE
%token STABLE
%token TRANSIENT PERSISTENT
%token<string> DOT_NUM
%token<string> NAT
%token<string * string> NUM_DOT_ID
%token<string> FLOAT
%token<Mo_values.Value.unicode> CHAR
%token<bool> BOOL
%token<string> ID [@recover.expr "__error_recovery_var__"]
%token<string> TEXT
%token PIPE
%token PRIM
%token UNDERSCORE
%token COMPOSITE
%token WEAK

(* EXP_NO_JUXTA: the precedence of stopping a variant pattern at its bare tag.
   It loses to LPAR/LCURLY (top level below), so `#a(p)` and `#a { f }` grab the payload instead of stopping at `#a`. *)
%nonassoc EXP_NO_JUXTA
%nonassoc RETURN_NO_ARG BREAK_NO_ARG IF_NO_ELSE LOOP_NO_WHILE TRY_CATCH_NO_FINALLY
%nonassoc ELSE WHILE FINALLY

%left COLON
%left PIPE
%left OR
%left AND
%nonassoc EQOP NEQOP LEOP LTOP GTOP GEOP
%left ADDOP SUBOP WRAPADDOP WRAPSUBOP HASH TIGHT_ADDOP TIGHT_SUBOP TIGHT_HASH
%left MULOP WRAPMULOP DIVOP MODOP
%left OROP
%left ANDOP
%left XOROP TIGHT_XOROP
%nonassoc SHLOP SHROP ROTLOP ROTROP
%left POWOP WRAPPOWOP

(* tl;dr: after `if (c)` the next token decides "still the condition" vs "start of a legacy bare branch".
   EXP_ATOM is the precedence of the reduction that commits the atom to growing into an extended head — and a grown head only accepts braced branches.
   Spaced operators and tight `(`/`[` rank below it, so growing wins over shifting them as a branch start.
   Spaced `(`/`[`, `{`, and the prefix-shaped `#tag`/`-x`/`+x`/`^x` never compete: head mode has no reading that continues with them
   (see exp_cont and binop_asym), so the branch is the only parse and no precedence is consulted.
   Every other branch starter (identifiers, literals, statement keywords) could never continue a head anyway, so it needs no precedence at all.
   LPAR/LCURLY also sit above EXP_NO_JUXTA, so a variant pattern grabs its `(...)` or `{...}` payload greedily. *)
%nonassoc TIGHT_LPAR TIGHT_LBRACKET
%nonassoc EXP_ATOM
%nonassoc LPAR LCURLY

%type<Mo_def.Syntax.exp> exp(ob, ob) exp_nullary(ob) exp_plain exp_obj exp_nest(ob) exp_nest(bl)
%type<Mo_def.Syntax.exp * bool> exp_arg(ob) exp_arg(bl)
%type<Mo_def.Syntax.typ_item> typ_item
%type<Mo_def.Syntax.typ> typ_un typ_nullary typ typ_pre typ_nobin
%type<Mo_def.Syntax.vis> vis
%type<Mo_def.Syntax.typ_tag> typ_tag
%type<Mo_def.Syntax.typ_tag list> typ_variant
%type<Mo_def.Syntax.typ_field> typ_field
%type<Mo_def.Syntax.typ_bind> typ_bind
%type<Mo_def.Syntax.typ list> typ_args
%type<region -> Mo_def.Syntax.pat> pat_opt
%type<Mo_def.Syntax.typ_tag list> seplist1(typ_tag,semicolon) seplist(typ_tag,semicolon)
%type<Mo_def.Syntax.typ_item list> seplist(typ_item,COMMA)
%type<Mo_def.Syntax.typ_field list> typ_obj seplist(typ_field,semicolon)
%type<Mo_def.Syntax.typ_bind list> seplist(typ_bind,COMMA)
%type<Mo_def.Syntax.typ list> seplist(typ,COMMA)
%type<Mo_def.Syntax.pat_field list> seplist(pat_field,semicolon)
%type<Mo_def.Syntax.pat list> seplist(pat_bin,COMMA)
%type<Mo_def.Syntax.dec list> seplist(imp,semicolon) seplist(imp,SEMICOLON) seplist(dec,semicolon) seplist(dec,SEMICOLON)
%type<Mo_def.Syntax.exp list> seplist(exp_nonvar(ob, ob),COMMA) seplist(exp(ob, ob),COMMA)
%type<Mo_def.Syntax.exp_field list> seplist1(exp_field,semicolon) seplist(exp_field,semicolon)
%type<Mo_def.Syntax.exp list> separated_nonempty_list(AND, exp_post(ob, ob))
%type<Mo_def.Syntax.dec_field list> seplist(dec_field,semicolon) obj_body
%type<Mo_def.Syntax.case list> cases
%type<Mo_def.Syntax.typ option> annot_opt
%type<Mo_def.Syntax.path> path
%type<Mo_def.Syntax.pat> pat pat_un pat_plain pat_nullary pat_bin case_pat case_pat_un pat_paren
%type<Mo_def.Syntax.pat_field> pat_field
%type<Mo_def.Syntax.typ list option> option(typ_args)
%type<unit option> option(EQ)
%type<Mo_def.Syntax.exp> exp_un(ob, ob) exp_un(bl, ob) exp_un(bl, bl) exp_post(ob, ob) exp_post(bl, ob) exp_post(bl, bl) exp_nullary(bl) exp_nonvar(ob, ob) exp_nonvar(bl, ob) exp_nonvar(bl, bl) exp_nondec(ob, ob) exp_nondec(bl, ob) exp_nondec(bl, bl) block exp_bin(ob, ob) exp_bin(bl, ob) exp_bin(bl, bl) exp(bl, ob) exp(bl, bl)
%type<Mo_def.Syntax.exp -> region -> Mo_def.Syntax.exp> exp_cont(ob) exp_cont(bl) exp_cont_loose dead_cont
%type<Mo_def.Syntax.exp> dead_exp dead_bin
%type<Mo_def.Syntax.exp> exp_head exp_head_bin exp_head_un exp_head_post if_exp(ob) if_exp(bl) else_branch if_braced
%type<bool * Mo_def.Syntax.exp> func_body(ob) func_body(bl)
%type<Mo_def.Syntax.lit> lit
%type<Mo_def.Syntax.dec> dec imp dec_var(ob) dec_var(bl) dec_nonvar(ob) dec_nonvar(bl)
%type<Mo_def.Syntax.exp_field> exp_field
%type<Mo_def.Syntax.dec_field> dec_field
%type<Mo_def.Syntax.id * Mo_def.Syntax.dec_field list> class_body
%type<Mo_def.Syntax.case> catch(ob) catch(bl) case
%type<Mo_def.Syntax.dec list> import_list
%type<Mo_def.Syntax.inst> inst
%type<Mo_def.Syntax.stab option> stab

%type<Mo_def.Syntax.dec> typ_dec
%type<Mo_def.Syntax.dec list> seplist(typ_dec,semicolon)
%type<Mo_def.Syntax.typ_field list> seplist(stab_field,semicolon)
%type<Mo_def.Syntax.typ_field> stab_field

(* recovery comment: force recovery to emit less tokens *)
%[@recover.default_cost_of_symbol     1000]
%[@recover.default_cost_of_production 1]

%[@recover.prelude
    open Mo_def.Syntax

    (* mk_stub_expr loc = VarE ("__error_recovery_var__" @~ loc) @? loc *)
    let mk_stub_expr loc = LoopE (BlockE [] @? loc, None, new_loop_flags ()) @? loc
 ]

%type<unit> start
%start<string -> Mo_def.Syntax.prog> parse_prog
%start<string -> Mo_def.Syntax.prog> parse_prog_interactive
%start<unit> parse_module_header (* Result passed via the Parser_lib.Imports exception *)
%start<string -> Mo_def.Syntax.stab_sig> parse_stab_sig
%on_error_reduce exp_bin(ob, ob) exp_bin(bl, ob) exp_bin(bl, bl) exp_nondec(ob, ob) exp_nondec(bl, ob) exp_nondec(bl, bl)
%%


(* Helpers *)

(* recovery comment: force to insert ";" rather immediate reduction *)
seplist(X, SEP) :
  | (* empty *) { [] }
  | x=X { [x] } [@recover.cost inf]
  | x=X SEP xs=seplist(X, SEP) { x::xs }

seplist1(X, SEP) :
  | x=X { [x] }
  | x=X SEP xs=seplist(X, SEP) { x::xs }


(* Basics *)

%inline semicolon :
  | SEMICOLON
  | SEMICOLON_EOL { () }

(* Most positions do not care whether `(`/`[` is preceded by whitespace *)
%inline lpar :
  | LPAR
  | TIGHT_LPAR { () }

%inline lbracket :
  | LBRACKET
  | TIGHT_LBRACKET { () }

%inline hash :
  | HASH
  | TIGHT_HASH { () }

%inline id :
  | id=ID { id @@ at $sloc }

%inline implicit :
  | IMPLICIT { "implicit" @@ at $sloc }

%inline typ_id :
  | id=ID { id @= at $sloc }

%inline id_opt :
  | id=id { fun _ _ -> true, id }
  | (* empty *) { fun sort sloc -> false, anon_id sort (at sloc) @@ at sloc }

%inline var_opt :
  | (* empty *) { Const @@ no_region }
  | VAR { Var @@ at $sloc }

%inline typ_obj_sort :
  | OBJECT { Type.Object @@ at $sloc }
  | ACTOR { Type.Actor @@ at $sloc }
  | ACTOR MULOP {
      (* `actor* {...}` as a TYPE -- the type of an actor* instance or a
         reconstituted reference. Gated like the declaration form. *)
      if not !Flags.experimental_local_actors then
        syntax_error (at $sloc) "M0001"
          "unexpected token '*'; pass --experimental-local-actors to enable the `actor*` language extension";
      note_local_actor (at $sloc);
      Type.LocalActor @@ at $sloc }
  | MODULE {Type.Module @@ at $sloc }

%inline obj_sort :
  | OBJECT { (persistent false no_region, Type.Object @@ at $sloc) }
  | po=persistent ACTOR { (po, Type.Actor @@ at $sloc) }
  | po=persistent ACTOR MULOP {
      (* `actor*`. Without --experimental-local-actors this is rejected as a plain
         syntax error; the AST node is still produced so recovery/downstream passes
         see a normal obj_sort instead of a hole. *)
      if not !Flags.experimental_local_actors then
        syntax_error (at $sloc) "M0001"
          "unexpected token '*'; pass --experimental-local-actors to enable the `actor*` language extension";
      note_local_actor (at $sloc);
      (po, Type.LocalActor @@ at $sloc)
    }
  | MODULE { (persistent false no_region, Type.Module @@ at $sloc) }

%inline obj_sort_opt :
  | os=obj_sort { os }
  | (* empty *) {
      (persistent true no_region, Type.Object @@ no_region)
    }

%inline query:
  | QUERY { Type.Query }
  | COMPOSITE QUERY { Type.Composite }

%inline func_sort_opt :
  | (* empty *) { Type.Local @@ no_region }
  | SHARED qo=query? { Type.Shared (Lib.Option.get qo Type.Write) @@ at $sloc }
  | q=query { Type.Shared q @@ at $sloc }

%inline shared_pat_opt :
  | (* empty *) { Type.Local @@ no_region }
  | SHARED qo=query? op=pat_opt { Type.Shared (Lib.Option.get qo Type.Write, op (at $sloc)) @@ at $sloc }
  | q=query op=pat_opt { Type.Shared (q, op (at $sloc)) @@ at $sloc }


(* Paths *)

path :
  | x=id
    { IdH x @! at $sloc }
  | p=path DOT x=id
    { DotH (p, x) @! at $sloc }

typ_path :
  | x=id
    { IdH x @= at $sloc }
  | p=path DOT x=id
    { DotH (p, x) @= at $sloc }


(* Types *)

typ_obj :
  | LCURLY tfs=seplist(typ_field, semicolon) RCURLY
    { tfs }

typ_variant :
  | LCURLY HASH RCURLY
    { [] }
  | LCURLY tfs=seplist1(typ_tag, semicolon) RCURLY
    { tfs }

typ_nullary :
  | lpar ts=seplist(typ_item, COMMA) RPAR
    { (match ts with
       | [(Some id, t)] -> NamedT(id, t)
       | [(None, t)] -> ParT t
       | _ -> TupT(ts)) @! at $sloc }
  | p=typ_path tso=typ_args?
    { PathT(p, Lib.Option.get tso []) @! at $sloc }
  | lbracket m=var_opt t=typ RBRACKET
    { ArrayT(m, t) @! at $sloc }
  | tfs=typ_obj
    { ObjT(Type.Object @@ at $sloc, tfs) @! at $sloc }
  | tfs=typ_variant
    { VariantT tfs @! at $sloc }

typ_un :
  | t=typ_nullary
    { t }
  | QUEST t=typ_un
    { OptT(t) @! at $sloc }
  | WEAK t=typ_un
    { WeakT(t) @! at $sloc }

typ_pre :
  | t=typ_un
    { t }
  | PRIM s=TEXT
    { PrimT(s) @! at $sloc }
  | ASYNC t=typ_pre
    { AsyncT(Type.Fut, scopeT (at $sloc), t) @! at $sloc }
  | ASYNCSTAR t=typ_pre
    { AsyncT(Type.Cmp, scopeT (at $sloc), t) @! at $sloc }
  | s=typ_obj_sort tfs=typ_obj
    { let tfs' =
        if s.it = Type.Actor then List.map share_typfield tfs else tfs
      in ObjT(s, tfs') @! at $sloc }

typ_nobin :
  | t=typ_pre
    { t }
  | s=func_sort_opt tps=typ_params_opt t1=typ_un ARROW t2=typ_nobin
    { funcT(s, tps, t1, t2) @! at $sloc }

typ :
  | t=typ_nobin
    { t }
  | t1=typ AND t2=typ
    { AndT(t1, t2) @! at $sloc }
  | t1=typ OR t2=typ
    { OrT(t1, t2) @! at $sloc }

typ_item :
  | i=implicit COLON t = typ { Some i, t }
  | i=id COLON t=typ { Some i, t }
  | t=typ { None, t }

typ_args :
  | LT ts=seplist(typ, COMMA) GT { ts }

(* [inst] is deliberately non-nullable — plain calls are built by the exp_cont* rules with [no_inst].
   If it were nullable, the parser would have to commit to "a call follows" before seeing the argument,
   and that collides (a reduce/reduce conflict, beyond what precedence can fix) with the option of ending an unparenthesized head right there. *)
inst :
  | LT ts=seplist(typ, COMMA) GT
    { { it = Some (false, ts); at = at $sloc; note = [] } }
  | LT SYSTEM ts=preceded(COMMA, typ)* GT
    { { it = Some (true, ts); at = at $sloc; note = [] } }

%inline type_typ_params_opt :
  | (* empty *) { [] }
  | LT ts=seplist(typ_bind, COMMA) GT { ts }

%inline typ_params_opt :
  | ts=type_typ_params_opt { ts }
  | LT SYSTEM ts=preceded(COMMA, typ_bind)* GT { ensure_scope_bind "" ts }

typ_field :
  | TYPE c=typ_id  tps=type_typ_params_opt EQ t=typ
    { TypF (c, tps, t) @@ at $sloc }
  | mut=var_opt x=id COLON t=typ
    { ValF (x, t, mut) @@ at $sloc }
  | x=id tps=typ_params_opt t1=typ_nullary COLON t2=typ
    { let t = funcT(Type.Local @@ no_region, tps, t1, t2)
              @! span x.at t2.at in
      ValF (x, t, Const @@ no_region) @@ at $sloc }

typ_tag :
  | hash x=id t=annot_opt
    { {tag = x; typ = Lib.Option.get t (TupT [] @! at $sloc)} @@ at $sloc }

typ_bind :
  | x=id SUB t=typ
    { {var = x; sort = Type.Type @@ no_region; bound = t} @= at $sloc }
  | x=id
    { {var = x; sort = Type.Type @@ no_region; bound = PrimT "Any" @! at $sloc} @= at $sloc }

annot_opt :
  | COLON t=typ { Some t }
  | (* empty *) { None }

%inline system_opt :
  | (* Empty *) { false }
  | LT SYSTEM GT { true }

(* Expressions *)

lit :
  | NULL { NullLit }
  | b=BOOL { BoolLit b }
  | s=NAT { PreLit (s, Type.Nat) }
  | s=FLOAT { PreLit (s, Type.Float) }
  | c=CHAR { CharLit c }
  | t=TEXT { PreLit (t, Type.Text) }

%inline unop :
  | ADDOP | TIGHT_ADDOP { PosOp }
  | SUBOP | TIGHT_SUBOP { NegOp }
  | XOROP | TIGHT_XOROP { NotOp }

%inline binop :
  | ADDOP { AddOp }
  | SUBOP { SubOp }
  | MULOP { MulOp }
  | DIVOP { DivOp }
  | MODOP { ModOp }
  | POWOP { PowOp }
  | WRAPADDOP { WAddOp }
  | WRAPSUBOP { WSubOp }
  | WRAPMULOP { WMulOp }
  | WRAPPOWOP { WPowOp }
  | ANDOP { AndOp }
  | OROP  { OrOp }
  | XOROP { XorOp }
  | SHLOP { ShLOp }
  | SHROP { ShROp }
  | ROTLOP { RotLOp }
  | ROTROP { RotROp }
  | HASH { CatOp }

(* The prefix-shaped spellings of the operators that are also unary (or, for `#`, a variant introduction).
   Binary only in operand mode (exp_bin_asym), so that after a head they can only start a branch. *)
%inline binop_asym :
  | TIGHT_ADDOP { AddOp }
  | TIGHT_SUBOP { SubOp }
  | TIGHT_XOROP { XorOp }
  | TIGHT_HASH { CatOp }

%inline relop :
  | EQOP  { EqOp }
  | NEQOP { NeqOp }
  | LTOP  { LtOp }
  | LEOP  { LeOp }
  | GTOP  { GtOp }
  | GEOP  { GeOp }

%inline unassign :
  | PLUSASSIGN { PosOp }
  | MINUSASSIGN { NegOp }
  | XORASSIGN { NotOp }

%inline binassign :
  | PLUSASSIGN { AddOp }
  | MINUSASSIGN { SubOp }
  | MULASSIGN { MulOp }
  | DIVASSIGN { DivOp }
  | MODASSIGN { ModOp }
  | POWASSIGN { PowOp }
  | WRAPADDASSIGN { WAddOp }
  | WRAPSUBASSIGN { WSubOp }
  | WRAPMULASSIGN { WMulOp }
  | WRAPPOWASSIGN { WPowOp }
  | ANDASSIGN { AndOp }
  | ORASSIGN { OrOp }
  | XORASSIGN { XorOp }
  | SHLASSIGN { ShLOp }
  | SHRASSIGN { ShROp }
  | ROTLASSIGN { RotLOp }
  | ROTRASSIGN { RotROp }
  | CATASSIGN { CatOp }


(* The grammar modes as a conditional: `ob(x, _)` is `x`, `bl(_, dead)` is `dead` — a stand-in whose token is never lexed,
   so that alternative is dead and both modes share one rule. The stand-ins still carry a value, which keeps error recovery total.
   Guard only an alternative that *starts* with the conditional part (an operand, a continuation, a whole binary form), never a token
   in the middle of a production: a dead token there turns up as a lookahead and conflicts with the other dead alternatives.
   Each stand-in has a token of its own for the same reason: after `if c`, an operand may start the legacy branch while a
   continuation is what the reduction to a head expects next. *)
%inline ob(X, DEAD) : x=X { x }
%inline bl(X, DEAD) : x=DEAD { x }

dead_exp : DISALLOWED { PrimE("dummy") @? at $sloc }
dead_cont : DISALLOWED_CONT { fun e _ -> e }
dead_bin : DISALLOWED_BIN { PrimE("dummy") @? at $sloc }

%inline parenthetical:
  | lpar base=exp_post(ob, ob)? WITH fs=seplist(exp_field, semicolon) RPAR
    { Some (ObjE (Option.(to_list base), fs) @? at $sloc) }

%inline parenthetical_opt :
  | p=parenthetical { p }
  | (*empty*) { None }

exp_obj :
  | LCURLY efs=seplist(exp_field, semicolon) RCURLY
    { ObjE ([], efs) @? at $sloc }
  | LCURLY base=exp_post(ob, ob) AND bases=separated_nonempty_list(AND, exp_post(ob, ob)) RCURLY
    { ObjE (base :: bases, []) @? at $sloc }
  | LCURLY bases=separated_nonempty_list(AND, exp_post(ob, ob)) WITH efs=seplist1(exp_field, semicolon) RCURLY
    { ObjE (bases, efs) @? at $sloc }

exp_plain :
  | l=lit
    { LitE(ref l) @? at $sloc }
  | lpar es=seplist(exp(ob, ob), COMMA) RPAR
    { match es with [e] -> e | _ -> TupE(es) @? at $sloc }

(* recovery comment: force to emit special variable instead of "_" to filter spurious errors *)
exp_nullary [@recover.expr mk_stub_expr loc] (B) :
  | e=B(exp_obj, dead_exp)
  | e=exp_plain
    { e }
  | x=id
    { VarE (x.it @~ x.at) @? at $sloc }
  | PRIM s=TEXT
    { PrimE(s) @? at $sloc }
  | UNDERSCORE
    { VarE ("_" @~ at $sloc) @? at $sloc }

(* Two grammar modes say which tokens still belong to the expression and which already belong to the surrounding construct:
   - B ("begin"): may it START with `{`?
     Under `ob` a leading `{` is a record; under `bl` it is not part of the expression at all — it is a block (statement position) or the construct's body (head position).
   - R ("rest"): is this a head? Under `bl` (head mode) the expression may not contain a `{` later on — as a record argument,
     variant payload, or operand — so after a head a `{` always means the body (Rust's rule for struct literals in conditions);
     and it can only be continued by what whitespace marks as a continuation: a tight `(`/`[` (exp_cont), a spaced or
     tight-both-sides operator (binop). A spaced `(`/`[`, a juxtaposed atom like `f x`, and a prefix-shaped `#tag`/`-x`/`+x`/`^x`
     (binop_asym) already belong to the legacy branch or body after the head.
   Heads (`switch`/`for` scrutinees, extended `if`/`while` heads) parse as (bl, bl),
   statement position is (bl, ob), and anything parenthesized resets to (ob, ob). *)

exp_arg(B):
  | e=B(exp_obj, dead_exp) { e, false }
  | l=lit
    { LitE(ref l) @? at $sloc, false }
  | lpar es=seplist(exp(ob, ob), COMMA) RPAR
    { match es with [e] -> e, true | _ -> TupE(es) @? at $sloc, false }
  | x=id
    { VarE (x.it @~ x.at) @? at $sloc, false }
  | PRIM s=TEXT
    { PrimE(s) @? at $sloc, false }
  | UNDERSCORE
    { VarE ("_" @~ at $sloc) @? at $sloc, false }


exp_post(B, R) :
  | e=exp_nullary(B) %prec EXP_ATOM
    { e }
  | e=exp_post_ext(B, R)
    { e }

(* The postfix forms that grow an expression past a single atom: calls, indexing, projection, `!`.
   Shared with exp_head_post, which is exactly these forms without the bare atom. *)
%inline exp_post_ext(B, R) :
  | lbracket m=var_opt es=seplist(exp_nonvar(ob, ob), COMMA) RBRACKET
    { ArrayE(m, es) @? at $sloc }
  | e1=exp_post(B, R) c=exp_cont(R)
    { c e1 (at $sloc) }
  | e=exp_post(B, R) s=DOT_NUM
    { ProjE (e, int_of_string s) @? at $sloc }
  | e=exp_post(B, R) DOT x=id
    { DotE(e, x, ref None) @? at $sloc }
  | nid = NUM_DOT_ID
    { let (num, id) = nid in
      let {left; right} = at $sloc in
      let e =
	LitE(ref (PreLit (num, Type.Nat))) @?
	{ left;
	  right = { right with column = left.column + String.length num }}
      in
      let x =
	id @@
	{ left = { left with column = right.column - String.length id };
	  right } in
      DotE(e, x, ref None) @? at $sloc
    }
  | e1=exp_post(B, R) inst=inst e2=exp_arg(R)
    {
      let e2, sugar = e2 in
      CallE(None, e1, inst, (sugar, ref e2)) @? at $sloc
    }
  | e1=exp_post(B, R) BANG
    { BangE(e1) @? at $sloc }
  | lpar SYSTEM e1=exp_post(B, R) DOT x=id RPAR
    { DotE(
        DotE(e1, "system" @@ at ($startpos($1),$endpos($1)), ref None) @? at $sloc,
        x, ref None) @? at $sloc }

(* A postfix continuation is "the rest of a call or indexing": give it the expression parsed so far and it returns that expression with the argument or index attached.
   A tight `(`/`[` continues in every mode. The loose forms — a spaced `(`/`[`, a juxtaposed record, literal, or identifier like `f x` —
   only in operand mode: in a head they already belong to the branch or body that follows. *)
exp_cont(R) :
  | TIGHT_LPAR es=seplist(exp(ob, ob), COMMA) RPAR
    { let e2, sugar =
        match es with [e] -> e, true | _ -> TupE(es) @? at $sloc, false in
      fun e1 at -> CallE(None, e1, no_inst (), (sugar, ref e2)) @? at }
  | TIGHT_LBRACKET e2=exp(ob, ob) RBRACKET
    { fun e1 at -> IdxE(e1, e2) @? at }
  | c=R(exp_cont_loose, dead_cont)
    { c }

exp_cont_loose :
  | LPAR es=seplist(exp(ob, ob), COMMA) RPAR
    { let e2, sugar =
        match es with [e] -> e, true | _ -> TupE(es) @? at $sloc, false in
      fun e1 at -> CallE(None, e1, no_inst (), (sugar, ref e2)) @? at }
  | LBRACKET e2=exp(ob, ob) RBRACKET
    { fun e1 at -> IdxE(e1, e2) @? at }
  | e2=exp_obj
    { fun e1 at -> CallE(None, e1, no_inst (), (false, ref e2)) @? at }
  | l=lit
    { let e2 = LitE(ref l) @? at $sloc in
      fun e1 at -> CallE(None, e1, no_inst (), (false, ref e2)) @? at }
  | x=id
    { let e2 = VarE (x.it @~ x.at) @? at $sloc in
      fun e1 at -> CallE(None, e1, no_inst (), (false, ref e2)) @? at }
  | PRIM s=TEXT
    { let e2 = PrimE(s) @? at $sloc in
      fun e1 at -> CallE(None, e1, no_inst (), (false, ref e2)) @? at }
  | UNDERSCORE
    { let e2 = VarE ("_" @~ at $sloc) @? at $sloc in
      fun e1 at -> CallE(None, e1, no_inst (), (false, ref e2)) @? at }

exp_un(B, R) :
  | e=exp_post(B, R)
    { e }
  | e=exp_un_ext(B, R)
    { e }

(* The prefix forms (variant, `?`, unary and `not`, parenthetical notes, Candid conversions, `do`), shared with exp_head_un.
   `do { }` is an operand at this level, so no postfix form follows it: `do { r }.a` reads as if `.a` were inside the block. *)
%inline exp_un_ext(B, R) :
  | DO e=block
    { e.it @? at $sloc }
  | DO QUEST e=block
    { DoOptE(e) @? at $sloc }
  | par=parenthetical e=exp_post(B, R)
     { match e.it with
       | CallE (None, e1, inst, args) ->
         CallE (par, e1, inst, args) @? at $sloc
       | _ ->
         syntax_error (at $sloc) "M0210"
           "misplaced parenthetical note: it must precede a function call";
         e }
  | hash x=id
    { TagE (x, TupE([]) @? at $sloc) @? at $sloc }
  | hash x=id e=exp_nullary(R)
    { TagE (x, e) @? at $sloc }
  | QUEST e=exp_un(R, R)
    { OptE(e) @? at $sloc }
  | op=unop e=exp_un(R, R)
    { match op, e.it with
      | (PosOp | NegOp), LitE {contents = PreLit (s, (Type.(Nat | Float) as typ))} ->
        let signed = match op with NegOp -> "-" ^ s | _ -> "+" ^ s in
        LitE(ref (PreLit (signed, Type.(if typ = Nat then Int else typ)))) @? at $sloc
      | _ -> UnE(ref Type.Pre, op, e) @? at $sloc
    }
  | op=unassign e=exp_un(R, R)
    { assign_op e (fun e' -> UnE(ref Type.Pre, op, e') @? at $sloc) (at $sloc) }
  | ACTOR e=exp_plain
    { ActorUrlE e @? at $sloc }
  | ACTOR MULOP e=exp_plain
    { (* reconstitute an actor* reference, `actor*(owner, id)` *)
      if not !Flags.experimental_local_actors then
        syntax_error (at $sloc) "M0001"
          "unexpected token '*'; pass --experimental-local-actors to enable the `actor*` language extension";
      note_local_actor (at $sloc);
      LocalActorRefE e @? at $sloc }
  | NOT e=exp_un(R, R)
    { NotE e @? at $sloc }
  | DEBUG_SHOW e=exp_un(R, R)
    { ShowE (ref Type.Pre, e) @? at $sloc }
  | TO_CANDID lpar es=seplist(exp(ob, ob), COMMA) RPAR
    { ToCandidE es @? at $sloc }
  | FROM_CANDID e=exp_un(R, R)
    { FromCandidE e @? at $sloc }

%public exp_bin(B, R) :
  | e=exp_un(B, R)
    { e }
  | e=exp_bin_ext(B, R)
    { e }
  | e=R(exp_bin_asym(B), dead_bin)
    { e }

(* The prefix-shaped operators read as binary operators (`n -1`, `a #b`): an operand-mode reading only.
   A rule of its own, so that in head mode the whole alternative is dead and such a token can only start the branch after the head. *)
%inline exp_bin_asym(B) :
  | e1=exp_bin(B, ob) op=binop_asym e2=exp_bin(ob, ob)
    { BinE(ref Type.Pre, e1, op, e2) @? at $sloc }

(* The binary forms (operators, `and`/`or`, `:`, `|>`), shared with exp_head_bin *)
%inline exp_bin_ext(B, R) :
  | e1=exp_bin(B, R) op=binop e2=exp_bin(R, R)
    { BinE(ref Type.Pre, e1, op, e2) @? at $sloc }
  | e1=exp_bin(B, R) op=relop e2=exp_bin(R, R)
    { RelE(ref Type.Pre, e1, op, e2) @? at $sloc }
  | e1=exp_bin(B, R) AND e2=exp_bin(R, R)
    { AndE(e1, e2) @? at $sloc }
  | e1=exp_bin(B, R) OR e2=exp_bin(R, R)
    { OrE(e1, e2) @? at $sloc }
  | e=exp_bin(B, R) COLON t=typ_nobin
    { AnnotE(e, t) @? at $sloc }
  | e1=exp_bin(B, R) PIPE e2=exp_bin(R, R)
    { let x = "_" @@ e1.at in
      BlockE [
        LetD (VarP x @! x.at, e1, None) @? e1.at;
        ExpD e2 @? e2.at
      ] @? at $sloc }


%public exp_nondec(B, R) :
  | e=exp_bin(B, R)
    { e }
  | e1=exp_bin(B, R) ASSIGN e2=exp(R, R)
    { AssignE(e1, e2) @? at $sloc}
  | e1=exp_bin(B, R) NULLCOALESCE e2=exp(R, R)
    { NullCoalesceE(e1, e2) @? at $sloc }
  | e1=exp_bin(B, R) op=binassign e2=exp(R, R)
    { assign_op e1 (fun e1' -> BinE(ref Type.Pre, e1', op, e2) @? at $sloc) (at $sloc) }
  | RETURN %prec RETURN_NO_ARG
    { RetE(TupE([]) @? at $sloc) @? at $sloc }
  | RETURN e=exp(R, R)
    { RetE(e) @? at $sloc }
  | par=parenthetical_opt ASYNC e=legacy_body(R)
    { AsyncE(par, Type.Fut, scope_bind (anon_id "async" (at $sloc)) (at $sloc), e) @? at $sloc }
  | ASYNCSTAR e=legacy_body(R)
    { AsyncE(None, Type.Cmp, scope_bind (anon_id "async*" (at $sloc)) (at $sloc), e) @? at $sloc }
  | AWAIT e=legacy_operand(R)
    { AwaitE(Type.AwaitFut false, e) @? at $sloc }
  | AWAITQUEST e=legacy_operand(R)
    { AwaitE(Type.AwaitFut true, e) @? at $sloc }
  | AWAITSTAR e=legacy_operand(R)
    { AwaitE(Type.AwaitCmp, e) @? at $sloc }
  | ASSERT e=legacy_operand(R)
    { AssertE(Runtime, e) @? at $sloc }
  | LABEL x=id rt=annot_opt e=legacy_operand(R)
    { let x' = ("continue " ^ x.it) @@ x.at in
      let unit () = TupT [] @! at $sloc in
      let e' =
        match e.it with
        | WhileE (e1, e2, flags) -> WhileE (e1, LabelE (x', unit (), e2) @? e2.at, flags) @? e.at
        | LoopE (e1, eo, flags) -> LoopE (LabelE (x', unit (), e1) @? e1.at, eo, flags) @? e.at
        | ForE (p, e1, e2, flags) -> ForE (p, e1, LabelE (x', unit (), e2) @? e2.at, flags) @? e.at
        | _ -> e
      in
      LabelE(x, Lib.Option.get rt (unit ()), e') @? at $sloc }
  | BREAK x=id %prec BREAK_NO_ARG
    { let e = TupE([]) @? at $sloc in
      BreakE(Break, Some x, e) @? at $sloc }
  | BREAK x=id e=exp(R, R)
    { BreakE(Break, Some x, e) @? at $sloc }
  | BREAK
    { let e = TupE([]) @? at $sloc in
      BreakE(Break, None, e) @? at $sloc }
  | CONTINUE
    { let e = TupE([]) @? at $sloc in
      BreakE(Continue, None, e) @? at $sloc }
  | CONTINUE x=id
    { let e = TupE([]) @? at $sloc in
      let x' = ("continue " ^ x.it) @@ x.at in
      BreakE(Continue, Some x', e) @? at $sloc }
  | DEBUG e=legacy_operand(R)
    { DebugE(e) @? at $sloc }
  | e=if_exp(R)
    { e }
  | TRY e1=legacy_body(R) c=catch(R) %prec TRY_CATCH_NO_FINALLY
    { TryE(e1, [c], None) @? at $sloc }
  | TRY e1=legacy_body(R) c=catch(R) FINALLY e2=legacy_body(R)
    { TryE(e1, [c], Some e2) @? at $sloc }
  | TRY e1=legacy_body(R) FINALLY e2=legacy_body(R)
    { TryE(e1, [], Some e2) @? at $sloc }
(* TODO: enable multi-branch TRY (already supported by compiler)
  | TRY e=exp_nest(R) LCURLY cs=cases RCURLY
    { TryE(e, cs) @? at $sloc }
*)
  | THROW e=legacy_operand(R)
    { ThrowE(e) @? at $sloc }
  | SWITCH e=head LCURLY cs=cases RCURLY
    { SwitchE(e, cs) @? at $sloc }
  (* LEGACY(v3): bare `while (c) body`; the target is `while c { }` below *)
  | WHILE e1=exp_nullary(bl) e2=legacy_body(R)
    { WhileE(e1, e2, new_loop_flags ()) @? at $sloc }
  | WHILE e1=exp_head e2=block
    { WhileE(e1, e2, new_loop_flags ()) @? at $sloc }
  | LOOP e=legacy_body(R) %prec LOOP_NO_WHILE
    { LoopE(e, None, new_loop_flags ()) @? at $sloc }
  | LOOP e1=legacy_body(R) WHILE e2=legacy_operand(R)
    { LoopE(e1, Some e2, new_loop_flags ()) @? at $sloc }
  (* LEGACY(v3): parenthesized `for (p in e) body`; the target is `for p in e { }` below *)
  | FOR lpar p=pat IN e1=exp(ob, ob) RPAR e2=legacy_body(R)
    { ForE(p, e1, e2, new_loop_flags ()) @? at $sloc }
  | FOR p=pat IN e1=head e2=block
    { ForE(p, e1, e2, new_loop_flags ()) @? at $sloc }
  | IGNORE e=legacy_operand(R)
    { IgnoreE(e) @? at $sloc }

exp_nonvar(B, R) :
  | e=exp_nondec(B, R)
    { e }
  | d=dec_nonvar(R)
    { match d.it with ExpD e -> e | _ -> BlockE([d]) @? at $sloc }

(* recovery comment: force to emit special variable rather than "return" *)
exp [@recover.expr mk_stub_expr loc] (B, R) :
  | e=exp_nonvar(B, R)
    { e }
  | d=dec_var(R)
    { BlockE([d]) @? at $sloc }

(* MIGRATION BRIDGE — retired in moc v3 (#6352, rule 5: no optional blocks).
   In the target grammar a position is either a *body*, where only a braced block parses, or an *operand*,
   where `{` is a record and a block is spelled `do { }`. `exp_nest` is the legacy `block | exp` alternative
   that admits both. Every use site goes through one of two aliases naming which way it flips at v3:
     legacy_body(R)     -> `block`        (rule 2: `if`/`while`/`for`/`loop` bodies, `case`/`catch` arms, `try`/`finally`, `async`)
     legacy_operand(R)  -> `exp(R, R)` (rule 3: `assert`, `ignore`, `throw`, `await`, `debug`, `label`, `let … else`, `loop … while`)
   The v3 flip is: apply those two substitutions, delete `exp_nest` and the aliases, then drop the `bl` mode
   everywhere except control heads. The other bridge pieces are the productions marked LEGACY(v3) below
   and the TIGHT_* tokens in lexer.ml. *)
%public exp_nest(R) :
  | e=block
  | e=exp(bl, R)
    { e }

%inline legacy_body(R) :
  | e=exp_nest(R) { e }

%inline legacy_operand(R) :
  | e=exp_nest(R) { e }

block :
  | LCURLY ds=seplist(dec, semicolon) RCURLY
    { BlockE(ds) @? at $sloc }

case :
  | CASE p=case_pat e=legacy_body(ob)
    { {pat = p; exp = e} @@ at $sloc }

(* The `;` between cases is optional: every case starts with the `case` keyword, so the separator disambiguates nothing. *)
cases :
  | (* empty *) { [] }
  | c=case cs=cases { c::cs }
  | c=case semicolon cs=cases { c::cs }

catch(R) :
  | CATCH p=case_pat e=legacy_body(R)
    { {pat = p; exp = e} @@ at $sloc }

(* `if` has two coupled shapes.
   An atomic head (identifier, literal, or parenthesized expression) keeps the free-form branches Motoko always had;
   an extended head (anything more — see exp_head) demands braced branches, with `else if` chains allowed.
   The coupling is the point: `if f(x) { } else { }` works, while `if f(x) e1 else e2` never becomes writable. *)
if_exp(R) :
  (* LEGACY(v3): bare branches after an atomic head, `if (c) e1 else e2`; the target is `if c { } else { }` *)
  | IF b=exp_nullary(bl) e1=legacy_body(R) %prec IF_NO_ELSE
    { IfE(b, e1, TupE([]) @? at $sloc) @? at $sloc }
  | IF b=exp_nullary(bl) e1=legacy_body(R) ELSE e2=legacy_body(R)
    { IfE(b, e1, e2) @? at $sloc }
  | IF b=exp_head e1=block %prec IF_NO_ELSE
    { IfE(b, e1, TupE([]) @? at $sloc) @? at $sloc }
  | IF b=exp_head e1=block ELSE e2=else_branch
    { IfE(b, e1, e2) @? at $sloc }

(* `else if` chains only into the braced shape, so a legacy bare-branch `if` cannot ride on an extended head *)
else_branch :
  | e=block { e }
  | e=if_braced { e }

if_braced :
  | IF b=head e1=block %prec IF_NO_ELSE
    { IfE(b, e1, TupE([]) @? at $sloc) @? at $sloc }
  | IF b=head e1=block ELSE e2=else_branch
    { IfE(b, e1, e2) @? at $sloc }

(* The one head grammar shared by `if`, `while`, `switch`, and `for`: an atom or an extended head (see exp_head).
   In the target grammar (#6352, rule 1) a head is simply any expression except a bare record literal — `do { }` included,
   as in Rust — and this alias collapses into `exp(bl)` once bodies are brace-only. Until then it is the bridge's
   approximation of that, kept identical across the four constructs so that none accepts a head another rejects. *)
%inline head :
  | b=exp_nullary(bl) { b }
  | b=exp_head { b }

(* An extended head: a scrutinee or condition that is more than a single atom — at least one call, projection, indexing, operator, or prefix form.
   It is disjoint from exp_nullary by construction, which is what lets if_exp couple head shape to branch shape without ambiguity.
   Statement-like heads (assignments, `return`, nested `if`/loops, declarations) are left out:
   they make no sense as conditions, and admitting them would only grow the grammar — parenthesize in the unlikely case one is needed. *)
exp_head_post :
  | e=exp_post_ext(bl, bl)
    { e }

exp_head_un :
  | e=exp_head_post
    { e }
  | e=exp_un_ext(bl, bl)
    { e }

exp_head_bin :
  | e=exp_head_un
    { e }
  | e=exp_bin_ext(bl, bl)
    { e }

exp_head :
  | e=exp_head_bin
    { e }
  | e1=exp_bin(bl, bl) NULLCOALESCE e2=exp(bl, bl)
    { NullCoalesceE(e1, e2) @? at $sloc }
  | AWAIT e=legacy_operand(bl)
    { AwaitE(Type.AwaitFut false, e) @? at $sloc }
  | AWAITQUEST e=legacy_operand(bl)
    { AwaitE(Type.AwaitFut true, e) @? at $sloc }
  | AWAITSTAR e=legacy_operand(bl)
    { AwaitE(Type.AwaitCmp, e) @? at $sloc }

exp_field :
  | m=var_opt x=id t=annot_opt
    { let e = VarE (x.it @~ x.at) @? x.at in
      { mut = m; id = x; exp = annot_exp e t; } @@ at $sloc }
  | m=var_opt x=id t=annot_opt EQ e=exp(ob, ob)
    { { mut = m; id = x; exp = annot_exp e t; } @@ at $sloc }

dec_field :
  | v=vis s=stab d=dec
    { let s, d = transient_local_actor s d in
      {dec = d; vis = v; stab = s} @@ at $sloc }

vis :
  | (* empty *) { Private @@ no_region }
  | PRIVATE { Private @@ at $sloc }
  | PUBLIC {
    let at = at $sloc in
    let trivia = Trivia.find_trivia !triv_table at in
    let depr = Trivia.deprecated_of_trivia_info trivia in
    Public depr @@ at }
  | SYSTEM { System @@ at $sloc }

stab :
  | (* empty *) { None }
  | STABLE { Some (Stable @@ at $sloc) }
  | TRANSIENT { Some (Flexible @@ at $sloc) }

%inline persistent :
  | (* empty *) { persistent true no_region }
  | PERSISTENT { persistent true (at $sloc) }

(* Patterns *)

pat_plain :
  | UNDERSCORE
    { WildP @! at $sloc }
  | x=id
    { VarP(x) @! at $sloc }
  | l=lit
    { LitP(ref l) @! at $sloc }
  | lpar ps=seplist(pat_bin, COMMA) RPAR
    { (match ps with [p] -> ParP(p) | _ -> TupP(ps)) @! at $sloc }

pat_nullary :
  | p=pat_plain
    { p }
  | LCURLY fps=seplist(pat_field, semicolon) RCURLY
    { ObjP(fps) @! at $sloc }

pat_un :
  | p=pat_nullary
    { p }
  | hash x=id %prec EXP_NO_JUXTA
    { TagP(x, TupP [] @! at $sloc) @! at $sloc }
  | hash x=id p=pat_nullary
    { TagP(x, p) @! at $sloc }
  | QUEST p=pat_un
    { OptP(p) @! at $sloc }
  | op=unop l=lit
    { match op, l with
      | (PosOp | NegOp), PreLit (s, (Type.(Nat | Float) as typ)) ->
        let signed = match op with NegOp -> "-" ^ s | _ -> "+" ^ s in
        LitP(ref (PreLit (signed, Type.(if typ = Nat then Int else typ)))) @! at $sloc
      | _ -> SignP(op, ref l) @! at $sloc
    }

pat_bin :
  | p=pat_un
    { p }
  | p1=pat_bin OR p2=pat_bin
    { AltP(p1, p2) @! at $sloc }
  | p1=pat_bin AND p2=pat_bin
    { AndP(p1, p2) @! at $sloc }
  | p=pat_bin COLON t=typ
    { AnnotP(p, t) @! at $sloc }

pat :
  | p=pat_bin
    { p }

(* Deliberately just the parenthesized form of pat_plain: an unparenthesized case pattern must parenthesize its payload,
   so that in `case #tag { ... }` the braces are unambiguously the case body. *)
pat_paren :
  | lpar ps=seplist(pat_bin, COMMA) RPAR
    { (match ps with [p] -> ParP(p) | _ -> TupP(ps)) @! at $sloc }

(* Case patterns that end unambiguously without parentheses: `case null`, `case 0`, `case -1`, `case ?p`, `case #tag`, `case #tag(p)`,
   and `or`/`and`/`: T` over those, as in `case #less or #equal { ... }` — no expression starts with `or`, `and`, or `:`.
   A variant payload always takes parentheses, `#tag(p)`, like a call. *)
case_pat :
  | p=case_pat_un
    { p }
  | p1=case_pat OR p2=case_pat
    { AltP(p1, p2) @! at $sloc }
  | p1=case_pat AND p2=case_pat
    { AndP(p1, p2) @! at $sloc }
  | p=case_pat COLON t=typ
    { AnnotP(p, t) @! at $sloc }

case_pat_un :
  | p=pat_nullary
    { p }
  | hash x=id %prec EXP_NO_JUXTA
    { TagP(x, TupP [] @! at $sloc) @! at $sloc }
  | hash x=id p=pat_paren
    { TagP(x, p) @! at $sloc }
  | QUEST p=case_pat_un
    { OptP(p) @! at $sloc }
  | op=unop l=lit
    { match op, l with
      | (PosOp | NegOp), PreLit (s, (Type.(Nat | Float) as typ)) ->
        let signed = match op with NegOp -> "-" ^ s | _ -> "+" ^ s in
        LitP(ref (PreLit (signed, Type.(if typ = Nat then Int else typ)))) @! at $sloc
      | _ -> SignP(op, ref l) @! at $sloc
    }

pat_field :
  | x=id t=annot_opt
    { ValPF(x, annot_pat (VarP x @! x.at) t) @@ at $sloc }
  | x=id t=annot_opt EQ p=pat
    { ValPF(x, annot_pat p t) @@ at $sloc }
  | TYPE x=typ_id
    { TypPF(x) @@ at $sloc }

pat_opt :
  | p=pat_plain
    { fun sloc -> p }
  | (* empty *)
    { fun sloc -> WildP @! sloc }

func_pat :
  | xf=id_opt ts=typ_params_opt p=pat_plain { (xf, ts, p) }

(* Declarations *)

dec_var(R) :
  | VAR x=id t=annot_opt EQ e=exp(R, R)
    { VarD(x, annot_exp e t) @? at $sloc }
  | VAR x=id COLON t=typ
    (* No initializer - use PrimE "_" : None as placeholder *)
    (* Type checker will verify this is only allowed for stable variables with --enhanced-migration *)
    { let init_exp = PrimE "_" @? at $sloc in
      VarD(x, annot_exp init_exp (Some t)) @? at $sloc }

dec_nonvar(R) :
  | LET p=pat EQ e=exp(R, R)
    { let p', e' = normalize_let p e in
      LetD (p', e', None) @? at $sloc }
  | LET p=pat
    (* because of shift/reduce conflict with LET id COLON typ,
       we parse a full pat but reject during typing *)
    { let p', e' = normalize_let p (PrimE "_" @? at $sloc) in
      LetD (p', e', None) @? at $sloc }
  | TYPE x=typ_id tps=type_typ_params_opt EQ t=typ
    { TypD(x, tps, t) @? at $sloc }
  | sp=shared_pat_opt FUNC
      xf_tps_p=func_pat t=annot_opt fb=func_body(R)
    { let xf, tps, p = xf_tps_p in
      let named, x = xf "func" $sloc in
      let braced, e = fb in
      let_or_exp named x (func_exp x.it sp tps p t braced e) (at $sloc) }
  | eo=parenthetical_opt mk_d=obj_or_class_dec  { mk_d eo }
  | MIXIN system=system_opt p=pat_plain dfs=obj_body {
     let dfs = List.map (share_dec_field (fun () -> Stable @@ no_region)) dfs in
     MixinD(system, p, dfs) @? at $sloc
  }
  | INCLUDE x=id system=system_opt e=exp(R, R) { IncludeD(x, system, e, ref None) @? at $sloc }

obj_or_class_dec :
  | ds=obj_sort xf=id_opt t=annot_opt EQ? efs=obj_body
    { fun eo ->
      let (persistent, s) = ds in
      let sort = Type.(match s.it with
                       | Actor -> "actor" | Module -> "module" | Object -> "object"
                       | LocalActor -> "actor_star"
                       | _ -> assert false) in
      let named, x = xf sort $sloc in
      let e =
        if s.it = Type.Actor then
          let default_stab () = (if persistent.it then Stable else Flexible) @@ no_region in
          let id = if named then Some x else None in
          AwaitE
            (Type.AwaitFut false,
             AsyncE(None, Type.Fut, scope_bind (anon_id "async" (at $sloc)) (at $sloc),
                    objblock eo { s with note = persistent } id t (List.map (share_dec_field default_stab) efs) @? at $sloc)
             @? at $sloc) @? at $sloc
        else if s.it = Type.LocalActor then
          (* Unlike an actor, constructing an `actor*` value is a plain local operation
             (`let root = actor* {...}` binds synchronously, with no implicit await/async),
             and only its public `async T` methods are promoted to `shared`
             (local_actor_share_stab).
             Its fields default to Flexible: they are not stable variables of the
             container, so M0131 does not apply to them. Whether they persist is decided
             by the actor* itself (persistent unless `transient`), not by the container. *)
          let default_stab () = Flexible @@ no_region in
          let id = if named then Some x else None in
          objblock eo { s with note = persistent } id t (List.map (local_actor_share_stab default_stab) efs) @? at $sloc
        else objblock eo { s with note = persistent } None t efs @? at $sloc
      in
      let_or_exp named x e.it e.at }
  | sp=shared_pat_opt ds=obj_sort_opt CLASS
      xf_tps_p=func_pat t=annot_opt  cb=class_body
    { fun eo ->
      let (persistent, s) = ds in
      let xf, tps, p = xf_tps_p in
      let (_, id) = xf "class" $sloc in
      let cid = id.it @= id.at in
      let x, dfs = cb in
      let dfs', tps' =
       if s.it = Type.Actor then
         let default_stab () = (if persistent.it then Stable else Flexible) @@ no_region in
          (List.map (share_dec_field default_stab) dfs,
           ensure_scope_bind "" tps)
        else if s.it = Type.LocalActor then
          (* As for the object literal above: Flexible fields, and only the public
             `async T` methods are made `shared`. *)
          let default_stab () = Flexible @@ no_region in
          (* No implicit scope binder: an actor* class is constructed by a synchronous local
             call, so its initializer holds the system capability only under an explicit
             `<system>` head (M0197 otherwise). *)
          (List.map (local_actor_share_stab default_stab) dfs,
           tps)
        else (dfs, tps)
      in
      ClassD(eo, sp, {s with note = persistent}, cid, tps', p, t, x, dfs') @? at $sloc }

dec :
  | d=dec_var(ob)
    { d }
  | d=dec_nonvar(ob)
    { d }
  | e=exp_nondec(ob, ob)
    { ExpD e @? at $sloc }
  | LET p=pat EQ e=exp(ob, ob) ELSE fail=legacy_operand(ob)
    { let p', e' = normalize_let p e in
      LetD (p', e', Some fail) @? at $sloc }
  (* error production: `x = e` where a declaration is expected is almost always a record field written where braces mean a block
     (or an object body), or a mis-spelled `let`/`:=` (M0272) *)
  | x=id EQ e=exp(ob, ob)
    { syntax_error (at $sloc) "M0272"
        "`x = e` is a record field, but this position holds declarations, not a record literal; to declare a variable or field, use `let` (or `var`); to assign, use `:=`; to produce a record from a block, nest it as the block's result: `{ { x = 0 } }`";
      let ef = { mut = Const @@ no_region; id = x; exp = e } @@ at $sloc in
      ExpD (ObjE ([], [ef]) @? at $sloc) @? at $sloc }

func_body(R) :
  (* LEGACY(v3): `= e` bodies retire, a function body is a block.
     Both forms type and run the same, so the formatter can rewrite `= e` to `{ e }`. *)
  | EQ e=exp(R, R) { (false, e) }
  | e=block { (true, e) }

obj_body :
  | LCURLY dfs=seplist(dec_field, semicolon) RCURLY { dfs }

class_body :
  | EQ xf=id_opt dfs=obj_body { snd (xf "object" $sloc), dfs }
  | dfs=obj_body { anon_id "object" (at $sloc) @@ at $sloc, dfs }


(* Programs *)

imp :
  | IMPORT p=pat_nullary EQ? f=TEXT
    { LetD(p, ImportE(f, ref Unresolved) @? at $sloc, None) @? at $sloc }

start : (* dummy non-terminal to satisfy ErrorReporting.ml, that requires a non-empty parse stack *)
  | (* empty *) { () }

parse_prog :
  | start is=seplist(imp, semicolon) ds=seplist(dec, semicolon) EOF
    {
      let trivia = !triv_table in
      fun filename -> { it = is @ ds; at = at $sloc; note = { filename; trivia }} }

parse_prog_interactive :
  | start is=seplist(imp, SEMICOLON) ds=seplist(dec, SEMICOLON) SEMICOLON_EOL
    {
      let trivia = !triv_table in
      fun filename -> {
        it = is @ ds;
        at = at $sloc;
        note = { filename; trivia }
      }
    }

import_list :
  | is=seplist(imp, semicolon) { raise (Imports is) }

parse_module_header :
  | start import_list EOF {}

(* stable signatures (.most files) *)

typ_dec :
  | TYPE x=typ_id tps=type_typ_params_opt EQ t=typ
    { TypD(x, tps, t) @? at $sloc }

stab_field :
  | STABLE mut=var_opt x=id COLON t=typ
    { ValF (x, t, mut) @@ at $sloc }

pre_stab_field :
  | r=req mut=var_opt x=id COLON t=typ
    { (r, ValF (x, t, mut) @@ at $sloc) }

%inline req :
  | STABLE { false @@ at $sloc }
  | IN { true @@ at $sloc }

mig_lab : t=TEXT { t @@ at $sloc }
mig_field :
  | mt=mig_lab COLON t=typ
    { {tag=mt; typ=t} @@ at $sloc }

parse_stab_sig :
  | start ds=seplist(typ_dec, semicolon) ACTOR LCURLY sfs=seplist(stab_field, semicolon) RCURLY
    { let trivia = !triv_table in
      let sigs = Single sfs in
      fun filename -> {
          it = (ds, {it = sigs; at = at $sloc; note = ()});
          at = at $sloc;
          note = { filename; trivia } }
    }
  | start ds=seplist(typ_dec, semicolon)
       ACTOR lpar LCURLY sfs_pre=seplist(pre_stab_field, semicolon) RCURLY COMMA
             LCURLY sfs_post=seplist(stab_field, semicolon) RCURLY  RPAR
    { let trivia = !triv_table in
      let sigs = PrePost(sfs_pre, sfs_post) in
      fun filename ->
        { it = (ds, {it = sigs; at = at $sloc; note = ()});
          at = at $sloc;
          note = { filename; trivia } }
    }
  | start ds=seplist(typ_dec, semicolon)
    LCURLY chain = seplist(mig_field, semicolon) RCURLY
    ACTOR LCURLY sfs_post=seplist(stab_field, semicolon) RCURLY
    { let trivia = !triv_table in
      let sigs = Multi{chain;post=sfs_post} in
      fun filename ->
        { it = (ds, {it = sigs; at = at $sloc; note = ()});
          at = at $sloc;
          note = { filename; trivia } }
    }


%%
