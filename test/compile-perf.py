#!/usr/bin/env python3
"""Compares what two `moc` builds spend on compiling the same programs.

    test/compile-perf.py BASE_MOC [HEAD_MOC] [--only NAME]...

Prints a Markdown table with executed instructions, allocated memory, and peak
heap per program. With one `moc`, it prints absolute numbers.

Needs `MOTOKO_CORE` (set in the nix shell). Instructions are counted by
valgrind on Linux and by `/usr/bin/time -l` on macOS, not timed, so results
don't depend on the machine's load.
"""

import argparse
import os
import platform
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

# Name, unit, digits, and the increase in percent that counts as a regression.
# The peak heap depends on when collections happen, so it jumps by up to 20%
# on unrelated changes.
METRICS = [("Instructions", "B", 2, 1), ("Allocated", " MiB", 0, 1), ("Peak heap", " MiB", 0, 25)]

# The warnings make `moc` search for suggestions, which used to be slow. Without
# `-no-check-ir`, the default IR check would hide smaller changes.
FLAGS = ["-c", "-no-check-ir", "--stable-types", "--idl", "-W=M0223,M0236,M0237"]


def hello():
    """The fixed cost of every compile: the prelude and linking the runtime."""
    return {"main.mo": 'actor { public func hi() : async Text { "hi" } }'}


def core():
    """The cost of having `core` as the implicit package, which loads all of it."""
    return hello()


def app(entities=60):
    """A typical backend: per entity a types module, a library, and a mixin."""
    files, imports, body = {}, ['import Map "mo:core/Map";'], []
    for i in range(entities):
        files[f"types{i}.mo"] = f"""
module {{
  public type Status = {{ #draft; #open : {{ since : Int }}; #closed : {{ at : Int; reason : Text }}; #tag{i} }};
  public type Item = {{
    id : Nat; owner : Principal; title : Text; notes : [Text]; status : Status;
    createdAt : Int; updatedAt : ?Int; amount{i} : Nat;
  }};
  public type Input = {{ title : Text; notes : [Text]; amount{i} : Nat }};
  public type Error = {{ #notFound : Nat; #invalid : Text; #forbidden }};
  public type Result<T> = {{ #ok : T; #err : Error }}
}}"""
        files[f"lib{i}.mo"] = f"""
import Array "mo:core/Array";
import Int "mo:core/Int";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Text "mo:core/Text";
import Time "mo:core/Time";
import Types "types{i}";
module {{
  public type Items = Map.Map<Nat, Types.Item>;
  func validate(input : Types.Input) : Types.Result<Types.Input> {{
    let title = Text.trim(input.title, #char ' ');
    if title == "" {{ return #err(#invalid("title")) }};
    if input.amount{i} == 0 {{ return #err(#invalid("amount")) }};
    #ok({{ input with title }})
  }};
  public func create(items : Items, owner : Principal, input : Types.Input) : Types.Result<Types.Item> {{
    switch validate(input) {{
      case #err(e) {{ #err(e) }};
      case #ok(valid) {{
        let id = Map.size(items);
        let item : Types.Item = {{ valid with id; owner; status = #draft; createdAt = Time.now(); updatedAt = null }};
        Map.add(items, Nat.compare, id, item);
        #ok(item)
      }}
    }}
  }};
  public func find(items : Items, id : Nat) : ?Types.Item {{ items.get(id) }};
  public func search(items : Items, owner : Principal, term : Text) : [Types.Item] {{
    let mine = items.values().filter(func(item) {{ item.owner == owner and item.title.contains(#text term) }});
    mine.toArray().sort(func(a, b) {{ Int.compare(a.createdAt, b.createdAt) }})
  }};
  public func total(items : Items) : Nat {{
    var sum = 0;
    for item in items.values() {{
      switch item.status {{
        case #closed({{ at; reason }}) {{ if at > 0 and reason != "" {{ sum += item.amount{i} }} }};
        case #open({{ since }}) {{ if since > 0 {{ sum += 1 }} }};
        case _ {{}}
      }}
    }};
    sum
  }};
  public func close(items : Items, id : Nat, reason : Text) : Types.Result<()> {{
    let ?item = Map.get(items, Nat.compare, id) else return #err(#notFound(id));
    let status = #closed({{ at = Time.now(); reason }});
    items.add(id, {{ item with status; updatedAt = ?Time.now() }});
    #ok(())
  }};
  public func describe(old : Types.Item, new : Types.Item) : Text {{
    if old == new {{ "unchanged" }} else {{ debug_show new.status # " was " # debug_show old }}
  }};
  public func titles(items : Items) : [Text] {{
    Array.map<Types.Item, Text>(Iter.toArray(Map.values(items)), func(item) {{ Text.concat(Nat.toText(item.id), item.title) }})
  }}
}}"""
        files[f"api{i}.mo"] = f"""
import Principal "mo:core/Principal";
import Lib "lib{i}";
import Types "types{i}";
mixin(items : Lib.Items) {{
  public shared ({{ caller }}) func create{i}(input : Types.Input) : async Types.Result<Types.Item> {{
    if Principal.isAnonymous(caller) {{ return #err(#forbidden) }};
    Lib.create(items, caller, input)
  }};
  public query func find{i}(id : Nat) : async ?Types.Item {{ Lib.find(items, id) }};
  public query ({{ caller }}) func search{i}(term : Text) : async [Types.Item] {{ Lib.search(items, caller, term) }};
  public query func titles{i}() : async [Text] {{ Lib.titles(items) }};
  public shared ({{ caller }}) func close{i}(id : Nat, reason : Text) : async Types.Result<Nat> {{
    if Principal.isAnonymous(caller) {{ return #err(#forbidden) }};
    switch Lib.close(items, id, reason) {{
      case #ok {{ #ok(Lib.total(items)) }};
      case #err(e) {{ #err(e) }}
    }}
  }};
  public shared ({{ caller }}) func import{i}(inputs : [Types.Input], source : actor {{ check : Text -> async Bool }}) : async [Text] {{
    var report : [Text] = [];
    for input in inputs.values() {{
      try {{
        if await source.check(input.title) {{
          switch Lib.create(items, caller, input) {{
            case #ok(item) {{ report := [Lib.describe(item, {{ item with title = "" }})] }};
            case #err(e) {{ report := [debug_show e] }}
          }}
        }}
      }} catch _ {{ report := ["unreachable"] }}
    }};
    report
  }}
}}"""
        imports += [f'import Lib{i} "lib{i}";', f'import Api{i} "api{i}";', f'import Types{i} "types{i}";']
        body += [f"  let items{i} : Lib{i}.Items = Map.empty<Nat, Types{i}.Item>();", f"  include Api{i}(items{i});"]
    files["main.mo"] = "\n".join(imports + ["actor {"] + body).removesuffix(";") + "\n}"
    return files


def scope(functions=500):
    """One actor with many names in scope, and nested blocks in each function."""
    body = []
    for i in range(functions):
        body.append(f"""
  var state{i} = {i};
  let limit{i} = {i} * 2 + 1;
  func step{i}(x : Nat) : Nat {{
    var acc = x + state{i};
    label outer while acc > limit{i} {{
      let half = acc / 2;
      if half > {i} {{
        let rest = acc - half;
        let pick = func(y : Nat) : Nat {{ if y > rest {{ y + half }} else {{ {f"step{i - 1}(rest)" if i else "rest"} }} }};
        acc := if pick(half) > limit{i} {{ half }} else {{ rest - 1 }}
      }} else {{ break outer }}
    }};
    state{i} := acc;
    acc
  }};""")
    return {"main.mo": "actor {" + "".join(body) + f"\n  public func run() : async Nat {{ step{functions - 1}(7) }}\n}}"}


def types(count=60):
    """Subtyping, `and`/`or`, and joins of large recursive record types."""
    decls, funcs = [], []
    for i in range(count):
        fields = " ".join(f"f{j} : {['Nat', 'Text', '?Int', '[Bool]'][j % 4]};" for j in range(20))
        prev = f"T{i - 1}<X>" if i % 6 else "X"
        decls.append(f"""
  type T{i}<X> = {{ {fields} self : ?T{i}<X>; prev : ?{prev}; only{i} : X; }};""")
        decls.append(f"""
  type V{i}<X> = {{ #leaf : X; #node : (V{i}<X>, V{i}<X>); #rec : T{i}<X>; #only{i} }};""")
        k = (i * 7 + 3) % count
        funcs.append(f"""
  public func join{i}(b : Bool, x : T{i}<Nat>, y : T{k}<Nat>) : (T{i}<Nat> or T{k}<Nat>) {{ if b {{ x }} else {{ y }} }};
  public func meet{i}(x : T{i}<Nat> and T{k}<Int>) : (T{i}<Int>, T{k}<Int>) {{ (x, x) }};
  public func widen{i}(v : V{i}<Nat>) : (V{i}<Int> or V{k}<Int>) {{ v }};""")
    return {"lib.mo": "module {" + "".join(decls + funcs).removesuffix(";") + "\n}",
            "main.mo": 'import _ "lib";\nactor {}'}


def migrations(steps=40):
    """A migration chain where every step adds stable variables."""
    files, fields = {}, []
    ty = "{{ var count{0} : Nat; label{0} : Text; rows{0} : [{{ id : Nat; tags : [Text]; at{0} : ?Int }}] }}"
    for i in range(steps):
        files[f"migrations/{i:04}.mo"] = f"""
module {{
  public func migration({"{}" if i == 0 else f"old : {{ var count{i - 1} : Nat }}"}) : {ty.format(i)[:-1]}{"" if i == 0 else f"; var count{i - 1} : Nat"} }} {{
    {{ var count{i} = {i}; label{i} = "step{i}"; rows{i} = []{"" if i == 0 else f"; var count{i - 1} = old.count{i - 1}"} }}
  }}
}}"""
        fields += [f"  var count{i} : Nat;", f"  let label{i} : Text;", f"  let rows{i} : [{{ id : Nat; tags : [Text]; at{i} : ?Int }}];",
                   f"  public query func get{i}() : async (Nat, Text, Nat) {{ (count{i}, label{i}, rows{i}.size()) }};"]
    files["main.mo"] = "actor {\n" + "\n".join(fields).removesuffix(";") + "\n}"
    return files


PROGRAMS = {"hello": hello, "core": core, "app": app, "scope": scope, "types": types, "migrations": migrations}


def measure(moc, source):
    """Returns one value per metric, or `None` if `moc` rejects the program."""
    with tempfile.TemporaryDirectory() as out:
        # Relative paths, so that both compilers see identical arguments.
        args = [moc, *FLAGS]
        if source.name in ("core", "app"):
            args += ["--package", "core", os.environ["MOTOKO_CORE"], "--implicit-package", "core"]
        if (source / "migrations").is_dir():
            args += ["--enhanced-migration", "migrations"]
        args += ["main.mo", "-o", f"{out}/main.wasm"]
        if platform.system() == "Darwin":
            counter, pattern = ["/usr/bin/time", "-l"], r"(\d+)\s+instructions retired"
        else:
            counter = ["valgrind", "--tool=cachegrind", "--cache-sim=no", f"--cachegrind-out-file={out}/cg"]
            pattern = r"I\s+refs:\s+([\d,]+)"
        # `make -C src moc` doesn't embed the runtime, as the nix build does: use its checkout's.
        rts = Path(moc).parent.parent / "rts"
        env = {"MOC_RELEASE_RTS": f"{rts}/mo-rts.wasm", "MOC_DEBUG_RTS": f"{rts}/mo-rts-debug.wasm",
               **os.environ, "OCAMLRUNPARAM": "v=0x400"}  # print GC statistics at exit
        run = subprocess.run(counter + args, cwd=source, env=env, capture_output=True, text=True)
    if run.returncode != 0:
        errors = [line for line in run.stderr.splitlines() if "error" in line] or [run.stderr[-2000:]]
        print(f"{moc} failed on {source.name}:", *errors[:5], sep="\n", file=sys.stderr)
        return None

    def number(regex):
        return float(re.search(regex, run.stderr).group(1).replace(",", ""))

    mib = 8 / 2**20
    allocated = number(r"minor_words: ([\d.]+)") + number(r"major_words: ([\d.]+)") - number(r"promoted_words: ([\d.]+)")
    return number(pattern) / 1e9, allocated * mib, number(r"top_heap_words: (\d+)") * mib


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("mocs", nargs="+", metavar="MOC", help="base `moc`, then optionally head `moc`")
    parser.add_argument("--only", action="append", choices=PROGRAMS, help="measure only this program")
    args = parser.parse_args()
    if len(args.mocs) > 2:
        parser.error("pass at most two compilers")
    if "MOTOKO_CORE" not in os.environ:
        parser.error("MOTOKO_CORE is not set; run this in `nix develop`")
    mocs = [os.path.abspath(moc) for moc in args.mocs]
    for moc in mocs:
        if not os.access(moc, os.X_OK):
            parser.error(f"{moc} is not an executable")
    names = args.only or list(PROGRAMS)

    with tempfile.TemporaryDirectory() as root:
        for name in names:
            for path, text in PROGRAMS[name]().items():
                file = Path(root, name, path)
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text(text)
        with ThreadPoolExecutor(os.cpu_count()) as pool:
            results = {(name, moc): pool.submit(measure, moc, Path(root, name)) for name in names for moc in mocs}
            results = {key: future.result() for key, future in results.items()}

    print("| Program | " + " | ".join(metric[0] for metric in METRICS) + " |\n|---|" + "---|" * len(METRICS))
    regressed = []
    for name in names:
        runs = [results[name, moc] for moc in mocs]
        if None in runs:
            broken = [side for side, run in zip(("base", "head"), runs) if run is None]
            print(f"| `{name}` | ⚠️ {' and '.join(broken)} can't compile it" + " |" * len(METRICS))
            continue
        cells = []
        for (_, unit, digits, limit), *values in zip(METRICS, *runs):
            cell = " → ".join(f"{v:,.{digits}f}" for v in values) + unit
            if len(values) == 2:
                change = (values[1] / values[0] - 1) * 100
                cell += f" ({change:+.1f}%)"
                if change > limit:
                    cell += " ⚠️"
                    regressed.append(f"`{name}`")
            cells.append(cell)
        print(f"| `{name}` | " + " | ".join(cells) + " |")
    if regressed:
        print(f"\n⚠️ Compiling {', '.join(dict.fromkeys(regressed))} got more expensive. "
              "Fix the regression, or justify it in the PR description.")


if __name__ == "__main__":
    main()
