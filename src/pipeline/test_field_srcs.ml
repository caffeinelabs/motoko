(** Maintenance note:
    Update of the expected values could be done via [dune runtest --auto-promote].
*)

open Source

module Sexpr_set = Set.Make (struct
  type t = Wasm.Sexpr.sexpr

  let compare =
    let open Wasm.Sexpr in
    let rec compare_sexprs a b = List.compare compare_sexpr a b
    and compare_sexpr a b =
      match a, b with
      | Atom n1, Atom n2 -> String.compare n1 n2
      | Node (n1, as1), Node (n2, as2) ->
        (match String.compare n1 n2 with
        | 0 -> compare_sexprs as1 as2
        | o -> o)
      | Atom _, Node _ -> -1
      | Node _, Atom _ -> +1
    in
    compare_sexpr
end)

let rec remove_srcs =
  let open Wasm.Sexpr in
  let is_not_src = function
    | Atom _ -> true
    | Node (name, _) -> name <> "@@"
  in
  function
  | Atom _ as atom -> atom
  | Node (name, args) ->
    Node (name, List.(filter is_not_src args |> map remove_srcs))

let gather_let_srcs sexpr =
  let open Wasm.Sexpr in
  let srcs_of_labs name args =
    match name, args with
    | "Obj", Atom "Object" :: fields ->
      List.find_map
        (function
          | Node (lab, _typ :: _depr :: _region :: srcs) -> Some (lab, srcs)
          | _ -> None)
        fields
    | _, _ -> None
  in
  let rec go acc = function
    | Atom _ -> acc
    | Node (name, args) ->
      List.fold_left
        (fun acc arg ->
          let acc =
            match srcs_of_labs name args with
            | None -> acc
            | Some (lab, srcs) -> Sexpr_set.add (Node (lab, srcs)) acc
          in
          go acc arg)
        acc
        args
  in
  Sexpr_set.(go empty sexpr |> to_seq) |> List.of_seq

let arrange filename srcs_tbl : (module Mo_def.Arrange.S) =
  (module
    (Mo_def.Arrange.Make (struct
      let include_sources = false
      let include_type_rep = Mo_def.Arrange.With_type_rep (Some srcs_tbl)
      let include_types = true
      let include_parenthetical = false
      let include_docs = None
      let main_file = Some filename
    end)))

let show_msgs msgs = String.concat "\n" (List.map Diag.string_of_message msgs)

let show (result : (Mo_def.Syntax.prog * Mo_types.Field_sources.srcs_map) Diag.result) : unit =
  match result with
  | Error msgs -> Format.printf "Diagnostics:\n%s\n" (show_msgs msgs)
  | Ok ((prog, srcs), msgs) ->
    let filename = prog.note.Mo_def.Syntax.filename in
    let module Arrange = (val arrange filename srcs) in
    Format.printf "Ok:\n";
    Format.printf "Collected sources:\n";
    List.iter
      (fun srcs -> Format.printf "%s" (Wasm.Sexpr.to_string 80 srcs))
      (Arrange.prog prog |> gather_let_srcs);
    Format.printf "Sources table:\n";
    Seq.iter
      (fun (define, origins) ->
        Format.printf "%s:" (string_of_region define);
        Seq.iter
          (fun origin -> Format.printf " %s" (string_of_region origin))
          (Region_set.to_seq origins);
        Format.printf "\n")
      (Mo_types.Field_sources.Srcs_map.to_seq srcs);
    match msgs with
    | [] -> ()
    | _ :: _ -> Format.printf "With diagnostics:\n%s\n" (show_msgs msgs)

let run_get_sources_test source =
  let open Diag.Syntax in
  let infer_prog prog senv async_cap : Mo_types.Field_sources.srcs_map Diag.result =
    let filename = prog.Source.note.Mo_def.Syntax.filename in
    let* _typ, sscope =
      Mo_types.Cons.with_scope filename (fun () ->
        Mo_frontend.Typing.infer_prog
          ~stable_baseline_sig:None
          senv
          None
          async_cap
          prog)
    in
    Diag.return sscope.fld_src_env
  in
  let filename = "test-field-srcs.mo" in
  Fun.protect
    (fun () ->
      Mo_config.Flags.typechecker_combine_srcs := true;
      show begin
        let* prog, _name = Pipeline.parse_string filename source in
        let async_cap = Mo_types.Async_cap.initial_cap () in
        let* srcs = infer_prog prog Pipeline.initial_stat_env async_cap in
        Diag.return (prog, srcs)
      end)
    ~finally:(fun () -> Mo_config.Flags.typechecker_combine_srcs := false)

let%expect_test "" =
  let s = {|actor {
  class Class1() = self {
    public func meth(_ : Int) : Nat {
      return 1
    }
  };

  class Class2() = self {
    public func meth(_ : Nat) : Int {
      return 2
    }
  };

  public func test() : async Int {
    let c1 : Class2 = Class1();
    return c1.meth(42)
  }
}
|}
  in
  run_get_sources_test s;
  [%expect {|
    Ok:
    Collected sources:
    Sources table:
    test-field-srcs.mo:2.9-2.15: test-field-srcs.mo:2.9-2.15
    test-field-srcs.mo:3.17-3.21: test-field-srcs.mo:3.17-3.21
    test-field-srcs.mo:8.9-8.15: test-field-srcs.mo:8.9-8.15
    test-field-srcs.mo:9.17-9.21: test-field-srcs.mo:3.17-3.21 test-field-srcs.mo:9.17-9.21
    test-field-srcs.mo:14.15-14.19: test-field-srcs.mo:14.15-14.19 |}]

(* Each field of a record passed to a module function is linked to the same
   field of the parameter's type, whether or not the function's first
   parameter is named `self`. *)
let%expect_test "record arguments of module functions" =
  let s = {|actor {
  module M {
    public type R = { a : Nat; b : Text };
    public func plain(r : { a : Nat; b : Text }) : Nat { r.a };
    public func pair(r : { a : Nat; b : Text }, n : Nat) : Nat { r.a + n };
    public func named(r : R) : Nat { r.a };
    public func generic<T>(r : { a : T }) : T { r.a };
    public func size(self : { a : Nat; b : Text }) : Nat { self.a };
    public module N {
      public func plain(r : { c : Int }) : Int { r.c };
      public func size(self : { c : Int }) : Int { self.c }
    }
  };

  public query func run() : async Int {
    let r = { a = 1; b = "x" };
    let s = { c = -2 };
    let t = { a = true };
    ignore M.generic(t);
    M.plain(r) + M.pair(r, 3) + M.named(r) + M.size(r) + M.N.plain(s) + M.N.size(s)
  }
}
|}
  in
  run_get_sources_test s;
  [%expect {|
    Ok:
    Collected sources:
    Sources table:
    test-field-srcs.mo:2.10-2.11: test-field-srcs.mo:2.10-2.11
    test-field-srcs.mo:3.17-3.18: test-field-srcs.mo:3.17-3.18
    test-field-srcs.mo:3.23-3.24: test-field-srcs.mo:3.23-3.24 test-field-srcs.mo:4.29-4.30 test-field-srcs.mo:5.28-5.29 test-field-srcs.mo:16.15-16.16
    test-field-srcs.mo:3.32-3.33: test-field-srcs.mo:3.32-3.33 test-field-srcs.mo:4.38-4.39 test-field-srcs.mo:5.37-5.38 test-field-srcs.mo:16.22-16.23
    test-field-srcs.mo:4.17-4.22: test-field-srcs.mo:4.17-4.22
    test-field-srcs.mo:4.29-4.30: test-field-srcs.mo:4.29-4.30 test-field-srcs.mo:16.15-16.16
    test-field-srcs.mo:4.38-4.39: test-field-srcs.mo:4.38-4.39 test-field-srcs.mo:16.22-16.23
    test-field-srcs.mo:5.17-5.21: test-field-srcs.mo:5.17-5.21
    test-field-srcs.mo:5.28-5.29: test-field-srcs.mo:4.29-4.30 test-field-srcs.mo:5.28-5.29 test-field-srcs.mo:16.15-16.16
    test-field-srcs.mo:5.37-5.38: test-field-srcs.mo:4.38-4.39 test-field-srcs.mo:5.37-5.38 test-field-srcs.mo:16.22-16.23
    test-field-srcs.mo:6.17-6.22: test-field-srcs.mo:6.17-6.22
    test-field-srcs.mo:7.17-7.24: test-field-srcs.mo:7.17-7.24
    test-field-srcs.mo:7.34-7.35: test-field-srcs.mo:7.34-7.35 test-field-srcs.mo:18.15-18.16
    test-field-srcs.mo:8.17-8.21: test-field-srcs.mo:8.17-8.21
    test-field-srcs.mo:8.31-8.32: test-field-srcs.mo:3.23-3.24 test-field-srcs.mo:4.29-4.30 test-field-srcs.mo:5.28-5.29 test-field-srcs.mo:8.31-8.32 test-field-srcs.mo:16.15-16.16
    test-field-srcs.mo:8.40-8.41: test-field-srcs.mo:3.32-3.33 test-field-srcs.mo:4.38-4.39 test-field-srcs.mo:5.37-5.38 test-field-srcs.mo:8.40-8.41 test-field-srcs.mo:16.22-16.23
    test-field-srcs.mo:9.19-9.20: test-field-srcs.mo:9.19-9.20
    test-field-srcs.mo:10.19-10.24: test-field-srcs.mo:10.19-10.24
    test-field-srcs.mo:10.31-10.32: test-field-srcs.mo:10.31-10.32 test-field-srcs.mo:17.15-17.16
    test-field-srcs.mo:11.19-11.23: test-field-srcs.mo:11.19-11.23
    test-field-srcs.mo:11.33-11.34: test-field-srcs.mo:10.31-10.32 test-field-srcs.mo:11.33-11.34 test-field-srcs.mo:17.15-17.16
    test-field-srcs.mo:15.21-15.24: test-field-srcs.mo:15.21-15.24
    test-field-srcs.mo:16.15-16.16: test-field-srcs.mo:3.23-3.24 test-field-srcs.mo:4.29-4.30 test-field-srcs.mo:5.28-5.29 test-field-srcs.mo:8.31-8.32 test-field-srcs.mo:16.15-16.16
    test-field-srcs.mo:16.22-16.23: test-field-srcs.mo:3.32-3.33 test-field-srcs.mo:4.38-4.39 test-field-srcs.mo:5.37-5.38 test-field-srcs.mo:8.40-8.41 test-field-srcs.mo:16.22-16.23
    test-field-srcs.mo:17.15-17.16: test-field-srcs.mo:10.31-10.32 test-field-srcs.mo:11.33-11.34 test-field-srcs.mo:17.15-17.16
    test-field-srcs.mo:18.15-18.16: test-field-srcs.mo:7.34-7.35 test-field-srcs.mo:18.15-18.16
    |}]

let run_compare_typed_asts_test filename =
  let open Diag.Syntax in
  let load_prog () =
    let* _libs, progs, _cache =
      Mo_types.Cons.with_scope filename (fun () ->
        Pipeline.load_progs_cached
          ~check_actors:false
          Pipeline.parse_file
          [filename]
          Pipeline.initial_stat_env
          Mo_types.Type.Env.empty)
    in
    let prog, _deps, sscope, _senv = List.hd progs in
    Diag.return (prog, sscope.fld_src_env)
  in
  (* Ensure turning sources on will not change the AST. *)
  let* prog_no_combine, srcs_no_combine = load_prog () in
  let* prog_combine, srcs_combine =
    Fun.protect
      (fun () ->
        Mo_config.Flags.typechecker_combine_srcs := true;
        load_prog ())
      ~finally:(fun () -> Mo_config.Flags.typechecker_combine_srcs := false)
  in
  let module Arrange_no_combine = (val arrange filename srcs_no_combine) in
  let module Arrange_combine = (val arrange filename srcs_combine) in
  (* AST should match (modulo the field sources). *)
  let sexpr_prog_no_combine = Arrange_no_combine.prog prog_no_combine |> remove_srcs in
  let sexpr_prog_combine = Arrange_combine.prog prog_combine |> remove_srcs in
  if sexpr_prog_no_combine <> sexpr_prog_combine then
    failwith
      (Format.sprintf
        "Testing %s failed with an AST mismatch:\nAST 1:\n%sAST 2:\n%s\n%!"
        filename
        (Wasm.Sexpr.to_string 80 sexpr_prog_no_combine)
        (Wasm.Sexpr.to_string 80 sexpr_prog_combine));
  Diag.return ()

let get_mo_files_from_dir dir =
  let files = Sys.readdir dir in
  List.filter_map
    (fun file ->
      if Filename.extension file = ".mo"
      then Some (Filename.concat dir file)
      else None)
    (Array.to_list files)

let run_compare_typed_asts_tests_on_dir dir =
  let run_files = get_mo_files_from_dir dir in
  List.iter (fun file -> run_compare_typed_asts_test file |> ignore) run_files

let%test_unit "ASTs in test match with and without combining sources" =
  List.iter
    run_compare_typed_asts_tests_on_dir
    ["run"; "run-drun"; "perf"; "bench"]

(* The least upper bound of two object types links each field they share. *)
let%expect_test "least upper bound of object types" =
  let s = {|actor {
  public query func run(b : Bool) : async Nat {
    let r = if b { { a = 1; c = 2 } } else { { a = 3 } };
    r.a
  }
}
|}
  in
  run_get_sources_test s;
  [%expect {|
    Ok:
    Collected sources:
    Sources table:
    test-field-srcs.mo:2.21-2.24: test-field-srcs.mo:2.21-2.24
    test-field-srcs.mo:3.22-3.23: test-field-srcs.mo:3.22-3.23 test-field-srcs.mo:3.48-3.49
    test-field-srcs.mo:3.29-3.30: test-field-srcs.mo:3.29-3.30
    test-field-srcs.mo:3.48-3.49: test-field-srcs.mo:3.22-3.23 test-field-srcs.mo:3.48-3.49
    |}]
