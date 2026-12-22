open Mo_types
open Ir_def

module E = Env
module Ir = Ir
open Ir
open Ir_effect
module T = Type
open T
open Construct

(* lower the async type itself
   - adds a final reply argument to every awaitable shared function, replace
     the result by unit
   - declares a trapping reject callback in every awaitable shared function
   - transforms types, introductions and eliminations of awaitable shared
     functions only, leaving non-awaitable shared functions unchanged.
   - ensures every call to an awaitable shared function that takes a tuple has
     a manifest tuple argument extended with a final reply continuation.
 *)

module ConRenaming = E.Make(struct type t = con let compare = Cons.compare end)

(* Helpers *)

let selfcallE ts e1 e2 e3 e4 =
  { it = SelfCallE (ts, e1, e2, e3, e4);
    at = no_region;
    note = Note.{ def with typ = unit } }

let error_rep_ty = Tup [Variant catchErrorCodes; text]

let errorMessageE e =
  projE (primE (CastPrim (error, error_rep_ty)) [e]) 1

(* An async value passes its result to the success continuation as one value, even a tuple,
   so the arity stays fixed under subtyping (`async (Nat, Nat) <: async Any`) and substitution (`async T`) *)
let fulfillT typ = Func(Local, Returns, [], [typ], [])

let failT = err_contT unit
let bailT = bail_contT

let cleanT = clean_contT

let t_async_fut t =
  Func (Local, Returns, [], [fulfillT t; failT; bailT],
        [sum [
             ("suspend", unit);
             ("schedule", Func(Local, Returns, [], [], []));
             ("bail", Func(Local, Returns, [], [], []))]])

let t_async_cmp t =
  Func (Local, Returns, [], [fulfillT t; failT; bailT], [])

let new_async_ret t = [t_async_fut t; fulfillT t; failT; cleanT]

let new_asyncT =
  (Func (
       Local,
       Returns,
       [ { var = "T"; sort = Type; bound = Any } ],
       [],
       new_async_ret (Var ("T", 0))))

let new_asyncE () =
  varE (var "@new_async" new_asyncT)

let new_async t =
  let call_new_async = callE (new_asyncE ()) [t] (unitE()) in
  let async = fresh_var "async" (typ (projE call_new_async 0)) in
  let fulfill = fresh_var "fulfill" (typ (projE call_new_async 1)) in
  let fail = fresh_var "fail" (typ (projE call_new_async 2)) in
  let clean = fresh_var "clean" (typ (projE call_new_async 3)) in
  (async, fulfill, fail, clean), call_new_async

let new_nary_async_reply ts =
  let (unary_async, unary_fulfill, fail, clean), call_new_async = new_async (T.seq ts) in
  (* construct the n-ary reply callback that take a *sequence* of values to fulfill the async *)
  let nary_reply =
    let vs, seq_of_vs =
      let vs = fresh_vars "rep" ts in
      vs, seqE (List.map varE vs)
    in
    vs -->* (varE unary_fulfill -*- seq_of_vs)
  in
  let async, reply, reject, cleanup =
    fresh_var "async" (typ_of_var unary_async),
    fresh_var "reply" (typ nary_reply),
    fresh_var "reject" (typ_of_var fail),
    fresh_var "cleanup" (typ_of_var clean)
  in
    (async, reply, reject, cleanup),
      blockE [letP (tupP [varP unary_async; varP unary_fulfill; varP fail; varP clean]) call_new_async]
        (tupE [varE unary_async; nary_reply; varE fail; varE clean])


let let_eta e scope =
  match e.it with
  | VarE (Const, _) -> scope e (* pure, so reduce *)
  | _  ->
    let f = fresh_var "x" (typ e) in
    letD f e :: (scope (varE f)) (* maybe impure; sequence *)

let is_awaitable_func exp =
  match typ exp with
  | Func (Shared _, Promises, _, _, _) -> true
  | _ -> false

(* Given sequence type ts, bind e of type (seq ts) to a
 sequence of expressions supplied to decs d_of_es,
 preserving effects of e when the sequence type is empty.
 d_of_es must not duplicate or discard the evaluation of es.
 *)

let let_seq ts e d_of_vs =
  match ts with
  | [] ->
    (expD e)::d_of_vs []
  | [t] ->
    let x = fresh_var "x" t in
    let p = varP x in
    (letP p e)::d_of_vs [x]
  | ts ->
    let xs = fresh_vars "x" ts in
    let p = tupP (List.map varP xs) in
    (letP p e)::d_of_vs (xs)

(* name e in f unless named already *)
let ensureNamed e f =
  match e.it with
  | VarE (Const, v) -> f (var v (typ e))
  | _ ->
    let v = fresh_var "v" (typ e) in
    blockE [letD v e] (f v)

(* The actual transformation *)

let transform prog =

  (* the state *)
  let con_renaming = ref ConRenaming.empty

  (* maps constructors to new constructors (name name, new stamp, new kind)
     it is initialized with the type constructors defined outside here, which are
     not rewritten.

     If we run this translation on two program fragments (e.g. prelude and program)
     we would have to pass down the `con_renaming`. But this is simply the right thing
     to do for a pass that changes the context.

     Eventually, pipeline will allow us to pass the con_renaming to downstream program
     fragments, then we would simply start with an empty con_renaming and the prelude.
  *)
  in

  (* the translation of each distinct type, and the note of a trivial
     expression of that type, shared by all its occurrences *)
  let typ_memo = T.Tbl.create 1024 in

  let rec t_typ (t:T.typ) =
    match t with
    | Prim _
    | Var _ -> t
    | _ -> fst (t_typ_note t)

  and t_typ_note t =
    match T.Tbl.find_opt typ_memo t with
    | Some r -> r
    | None ->
      let t' = t_typ' t in
      let r = (t', Note.{ def with typ = t' }) in
      T.Tbl.add typ_memo t r;
      r

  and t_typ' (t:T.typ) =
    match t with
    | Prim _
      | Var _ -> t
    | Con (c, ts) ->
      Con (t_con c, List.map t_typ ts)
    | Array t -> Array (t_typ t)
    | Tup ts -> Tup (List.map t_typ ts)
    | Func (s, c, tbs, ts1, ts2) ->
      let c' = match c with Promises -> Replies | _ -> c in
      Func (s, c', List.map t_bind tbs, List.map t_typ ts1, List.map t_typ ts2)
    | Opt t -> Opt (t_typ t)
    | Variant fs -> Variant (List.map t_field fs)
    | Async (Fut, _, t) -> t_async_fut (t_typ t) (* TBR exploit the index _ *)
    | Async (Cmp, _, t) -> t_async_cmp (t_typ t) (* TBR exploit the index _ *)
    | Obj (s, fs, tfs) -> Obj (s, List.map t_field fs, List.map t_typ_field tfs)
    | Mut t -> Mut (t_typ t)
    | Any -> Any
    | Non -> Non
    | Pre -> Pre
    | Named _ -> assert false (* removed by erase_typ_field *)
    | Weak t -> Weak (t_typ t)

  and t_bind tb =
    { tb with bound = t_typ tb.bound }

  and t_binds typbinds = List.map t_bind typbinds

  and t_kind k =
    match k with
    | Abs (typ_binds,typ) ->
      Abs (t_binds typ_binds, t_typ typ)
    | Def (typ_binds,typ) ->
      Def (t_binds typ_binds, t_typ typ)

  and t_con c =
    match Cons.kind c with
    | Def ([], Prim _) -> c
    | _ ->
      match  ConRenaming.find_opt c (!con_renaming) with
      | Some c' -> c'
      | None ->
        let clone = Cons.clone c (Abs ([], Pre)) in
        con_renaming := ConRenaming.add c clone (!con_renaming);
        (* Need to extend con_renaming before traversing the kind *)
        Type.set_kind clone (t_kind (Cons.kind c));
        clone

  and t_prim p = Ir.map_prim t_typ (fun id -> id) p

  and t_field {lab; typ; src} =
    { lab; typ = t_typ typ; src }

  and t_typ_field {lab; typ; src} =
    { lab; typ = t_con typ; src }
  in

  (* A note is never changed in place, only replaced, so the trivial
     expressions of one type can share one note *)
  let t_note (n : Note.t) =
    match n.Note.typ, n.Note.eff with
    | Var _, _ | _, Await -> Note.{ def with typ = t_typ n.typ; eff = n.eff }
    | t, Triv -> snd (t_typ_note t) in

  let rec t_exp (exp: exp) =
    { it = t_exp' exp;
      note = t_note exp.note;
      at = exp.at;
    }
  and t_exp' (exp:exp) =
    let exp' = exp.it in
    match exp' with
    | LitE _
    | VarE (_, _) -> exp'
    | AssignE (exp1, exp2) ->
      AssignE (t_lexp exp1, t_exp exp2)
    | PrimE (CPSAwait (AwaitFut short, cont_typ), [a; krb]) ->
      begin match cont_typ with
        | Func(_, _, [], _, []) ->
          (* unit answer type, from await in `async {}` *)
          (ensureNamed (t_exp krb) (fun vkrb ->
            let schedule = fresh_var "schedule" (Func(Local, Returns, [], [], [])) in
            let bail = fresh_var "bail" (Func(Local, Returns, [], [], [])) in
            switch_variantE (t_exp a -*- varE vkrb)
              [ ("suspend", wildP,
                  unitE()); (* suspend *)
                ("schedule", varP schedule,
                  (if short then (* resume immediately *)
                     varE schedule -*- unitE ()
                   else (* resume later *)
                     (* try await async (); schedule() catch e -> r(e) *)
                     let v = fresh_var "call" unit in
                     letE v
                       (selfcallE [] (ic_replyE [] (unitE())) (varE schedule) (projE (varE vkrb) 1)
                          ([] -->* (projE (varE vkrb) 2 -*- unitE ())))
                       (check_call_perform_status (varE v) (fun e -> projE (varE vkrb) 1 -*- e))));
                ("bail", varP bail,
                  (if short then (* bail out immediately *)
                     varE bail -*- unitE ()
                   else (* bail out later, even if the self-call can't be sent or is rejected *)
                     (* the cleanup is a no-op, so that `bail` runs exactly once *)
                     let v = fresh_var "call" unit in
                     let e = fresh_var "e" catch in
                     letE v
                       (selfcallE [] (ic_replyE [] (unitE())) (varE bail) (e --> (varE bail -*- unitE ()))
                          ([] -->* unitE ()))
                       (check_call_perform_status (varE v) (fun _ -> varE bail -*- unitE ()))))
              ]
              unit
          )).it
        | _ -> assert false
      end
    | PrimE (CPSAwait (AwaitCmp, cont_typ), [a; krb]) ->
      begin match cont_typ with
      | Func(_, _, [], _, []) ->
         (t_exp a -*- t_exp krb).it
      | _ -> assert false
      end
    | PrimE (CPSAsync (Fut, t), [exp1]) ->
      let t0 = t_typ t in
      let tb, t1 = match typ exp1 with
        | Func(_,_, [tb], [Func(_, _, [], [t1], []); _; _], []) ->
          tb, t_typ (T.open_ [t] t1)
        | t -> assert false in
      (* the self-call replies with a sequence *)
      let ts1 = T.as_seq t1 in
      let (async, nary_reply, reject, clean), def =
        new_nary_async_reply ts1
      in
      ( blockE [
          letP (tupP [varP async; varP nary_reply; varP reject; varP clean]) def;
          let ic_reply = (* flatten v, here and below? *)
            let v = fresh_var "v" t1 in
            [v] -->* ic_replyE ts1 (varE v) in
          let ic_reject =
            let e = fresh_var "e" catch in
            e --> ic_rejectE (errorMessageE (varE e)) in
          let ic_cleanup = varE (var "@cleanup" clean_contT) in
          let exp' = callE (t_exp exp1) [t0] (tupE [ic_reply; ic_reject; ic_cleanup]) in
          expD (selfcallE ts1 exp' (varE nary_reply) (varE reject) (varE clean))
        ]
        (varE async)
      ).it
    | PrimE (CPSAsync (Cmp, t), [exp1]) ->
      let t0 = t_typ t in
      let tb, t_ret, t_fail, t_clean = match typ exp1 with
        | Func(_,_, [tb], [t_ret; t_fail; t_clean], _ ) ->
          tb,
          t_typ (T.open_ [t] t_ret),
          t_typ (T.open_ [t] t_fail),
          t_typ (T.open_ [t] t_clean)
        | t -> assert false
      in
      let v_ret, v_fail, v_clean = fresh_var "v" t_ret, fresh_var "e" t_fail, fresh_var "c" t_clean in
      ([v_ret; v_fail; v_clean] -->* callE (t_exp exp1) [t0] (List.map varE [v_ret; v_fail; v_clean] |> tupE)).it
    | PrimE (CallPrim typs, [exp1; exp2]) when is_awaitable_func exp1 ->
      let ts1,ts2 =
        match typ exp1 with
        | Func (Shared _, Promises, tbs, ts1, ts2) ->
          List.map (fun t -> t_typ (T.open_ typs t)) ts1,
          List.map (fun t -> t_typ (T.open_ typs t)) ts2
        | _ -> assert false
      in
      let exp1' = t_exp exp1 in
      let exp2' = t_exp exp2 in
      let (async, nary_reply, reject, clean), def =
        new_nary_async_reply ts2
      in
      (blockE (
        letP (tupP [varP async; varP nary_reply; varP reject; varP clean]) def ::
        let_eta exp1' (fun v1 ->
          let_seq ts1 exp2' (fun vs ->
            [expD (ic_callE v1 (seqE (List.map varE vs)) (varE nary_reply) (varE reject) (varE clean))]
           )
          )
         )
         (varE async))
        .it
    | PrimE (OtherPrim "call_raw", [exp1; exp2; exp3]) ->
      let exp1' = t_exp exp1 in
      let exp2' = t_exp exp2 in
      let exp3' = t_exp exp3 in
      let (async, nary_reply, reject, clean), def = new_nary_async_reply [blob] in
      (blockE (
        letP (tupP [varP async; varP nary_reply; varP reject; varP clean]) def ::
          let_eta exp1' (fun v1 ->
          let_eta exp2' (fun v2 ->
          let_eta exp3' (fun v3 ->
            [expD (ic_call_rawE v1 v2 v3 (varE nary_reply) (varE reject) (varE clean)) ]
            )
          ))
         )
         (varE async))
        .it
    | PrimE (p, exps) ->
      PrimE (t_prim p, List.map t_exp exps)
    | BlockE b ->
      BlockE (t_block b)
    | IfE (exp1, exp2, exp3) ->
      IfE (t_exp exp1, t_exp exp2, t_exp exp3)
    | SwitchE (exp1, cases) ->
      let cases' = List.map (fun {it = {pat; exp}; at; note} ->
        { it = {pat = t_pat pat ; exp = t_exp exp}; at; note })
        cases
      in
      SwitchE (t_exp exp1, cases')
    | LoopE exp1 ->
      LoopE (t_exp exp1)
    | LabelE (id, typ, exp1) ->
      LabelE (id, t_typ typ, t_exp exp1)
    | AsyncE _
    | TryE _ -> assert false
    | DeclareE (id, typ, exp1) ->
      DeclareE (id, t_typ typ, t_exp exp1)
    | DefineE (id, mut ,exp1) ->
      DefineE (id, mut, t_exp exp1)
    | FuncE (x, s, c, typbinds, args, ret_tys, exp) ->
      begin
        match s with
        | Local ->
          FuncE (x, s, c, t_typ_binds typbinds, t_args args, List.map t_typ ret_tys, t_exp exp)
        | Shared s' ->
          begin
            match c, exp with
            | Promises, exp ->
              let ret_tys = List.map t_typ ret_tys in
              let args' = t_args args in
              let typbinds' = t_typ_binds typbinds in
              let t0, cps = match exp.it with
                | PrimE (CPSAsync (Type.Fut, t0), [cps]) -> t_typ t0, cps
                | _ -> assert false in
              let t1, contT = match typ cps with
                | Func (_, _,
                    [tb],
                    [Func(_, _, [], ts1, []) as contT; _; _],
                    []) ->
                  (t_typ (T.seq (List.map (T.open_ [t0]) ts1)),t_typ (T.open_ [t0] contT))
                | t -> assert false in
              let k =
                let v = fresh_var "v" t1 in
                [v] -->* ic_replyE ret_tys (varE v) in
              let r =
                let e = fresh_var "e" catch in
                e --> ic_rejectE (errorMessageE (varE e)) in
              let cl = varE (var "@cleanup" clean_contT) in
              let exp' = callE (t_exp cps) [t0] (tupE [k; r; cl]) in
              FuncE (x, Shared s', Replies, typbinds', args', ret_tys, exp')
            (* oneway, always with `ignore(async _)` body *)
            | Returns,
              { it = BlockE (
                  [ { it = LetD (
                      { it = WildP; _},
                      ({ it = PrimE (CPSAsync _, _); _} as exp)); _ }],
                  { it = PrimE (TupPrim, []); _ } );
                _ } ->
              let ret_tys = List.map t_typ ret_tys in
              let args' = t_args args in
              let typbinds' = t_typ_binds typbinds in
              let t0, cps = match exp.it with
                | PrimE (CPSAsync (Type.Fut, t0), [cps]) -> t_typ t0, cps (* TBR *)
                | _ -> assert false in
              let t1, contT = match typ cps with
                | Func (_, _,
                    [tb],
                    [Func(_, _, [], ts1, []) as contT; _; _],
                    []) ->
                  (t_typ (T.seq (List.map (T.open_ [t0]) ts1)),t_typ (T.open_ [t0] contT))
                | _ -> assert false in
              let k =
                let v = fresh_var "v" t1 in
                [v] -->* tupE [] in (* discard return *)
              let r =
                let e = fresh_var "e" catch in
                e --> tupE [] in
              let cl = varE (var "@cleanup" clean_contT) in
              let exp' = callE (t_exp cps) [t0] (tupE [k; r; cl]) in
              FuncE (x, Shared s', Returns, typbinds', args', ret_tys, exp')
            | (Returns | Replies), _ -> assert false
          end
      end
    | ActorE (ds, fs, {meta; preupgrade; postupgrade; heartbeat; timer; inspect; low_memory; stable_record; stable_type}, typ) ->
      ActorE (t_decs ds, t_fields fs,
        {meta;
         preupgrade = t_exp preupgrade;
         postupgrade = t_exp postupgrade;
         heartbeat = t_exp heartbeat;
         timer = t_exp timer;
         inspect = t_exp inspect;
         low_memory = t_exp low_memory;
         stable_record = t_exp stable_record;
         stable_type = {pre = t_typ stable_type.pre; post = t_typ stable_type.post};
        },
        t_typ typ)
    | NewObjE (sort, ids, t) ->
      NewObjE (sort, t_fields ids, t_typ t)
    | SelfCallE _ -> assert false

  and t_lexp lexp =
    { it = t_lexp' lexp.it;
      note = t_typ lexp.note;
      at = lexp.at;
    }
  and t_lexp' (lexp':lexp') =
    match lexp' with
    | VarLE _ -> lexp'
    | DotLE (exp1, id) ->
      DotLE (t_exp exp1, id)
    | IdxLE (exp1, exp2) ->
      IdxLE (t_exp exp1, t_exp exp2)

  and t_dec dec = { dec with it = t_dec' dec.it }

  and t_dec' dec' =
    match dec' with
    | LetD (pat,exp) -> LetD (t_pat pat,t_exp exp)
    | VarD (id, t, exp) -> VarD (id, t_typ t, t_exp exp)

  and t_decs decs = List.map t_dec decs

  and t_block (ds, exp) = (t_decs ds, t_exp exp)

  and t_fields fs =
    List.map (fun f -> { f with note = t_typ f.note }) fs

  and t_args as_ = List.map t_arg as_

  and t_arg a = { a with note = t_typ a.note }

  and t_pat pat =
    { pat with
      it = t_pat' pat.it;
      note = t_typ pat.note }

  and t_pat' pat =
    match pat with
    | WildP
    | LitP _
    | VarP _ ->
      pat
    | TupP pats ->
      TupP (List.map t_pat pats)
    | ObjP pfs ->
      ObjP (map_obj_pat t_pat pfs)
    | OptP pat1 ->
      OptP (t_pat pat1)
    | TagP (i, pat1) ->
      TagP (i, t_pat pat1)
    | AltP (pat1, pat2) ->
      AltP (t_pat pat1, t_pat pat2)
    | AndP (pat1, pat2) ->
      AndP (t_pat pat1, t_pat pat2)

  and t_typ_bind' tb =
    { tb with con = t_con tb.con; bound = t_typ tb.bound }

  and t_typ_bind typ_bind =
    { typ_bind with it = t_typ_bind' typ_bind.it }

  and t_typ_binds typbinds = List.map t_typ_bind typbinds

  and t_comp_unit = function
    | LibU _ -> raise (Invalid_argument "cannot compile library")
    | ProgU ds -> ProgU (t_decs ds)
    | ActorU (args_opt, ds, fs, {meta; preupgrade; postupgrade; heartbeat; timer; inspect; low_memory; stable_record; stable_type}, t) ->
      ActorU (Option.map t_args args_opt, t_decs ds, t_fields fs,
        { meta;
          preupgrade = t_exp preupgrade;
          postupgrade = t_exp postupgrade;
          heartbeat = t_exp heartbeat;
          timer = t_exp timer;
          inspect = t_exp inspect;
          low_memory = t_exp low_memory;
          stable_record = t_exp stable_record;
          stable_type = {
            pre = t_typ stable_type.pre;
            post = t_typ stable_type.post
          }
        },
        t_typ t)

  and t_prog (cu, flavor) = (t_comp_unit cu, { flavor with has_async_typ = false } )
in
  t_prog prog
