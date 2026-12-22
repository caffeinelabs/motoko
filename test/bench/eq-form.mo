// Benchmark: `==` / `!=` against a constructor form (`null`, `#tag`, `?v`, …).
// Such comparisons are decided by pattern matching, not by building the form
// and calling a generic equality function.
import { performanceCounter; rts_heap_size; debugPrint } = "mo:⛔";

actor {
  type Color = { #red; #green; #blue };
  type Shape = { #circle : Nat; #rect : (Nat, Nat); #dot };

  func counters() : (Int, Nat64) = (rts_heap_size(), performanceCounter(0));

  func bench(name : Text, test : Nat -> Bool) {
    let (m0, n0) = counters();
    var hits = 0;
    var i = 0;
    while i < 10_000 {
      if test(i) { hits += 1 };
      i += 1
    };
    let (m1, n1) = counters();
    debugPrint(debug_show { name; hits; heap_diff = m1 - m0; instr_diff = n1 - n0 })
  };

  transient let colors : [Color] = [#red, #green, #blue];
  transient let opts : [?Nat] = [null, ?1, ?2, ?3];
  transient let shapes : [Shape] = [#dot, #circle(1), #rect(1, 2), #rect(2, 2)];

  public func go() : async () {
    bench("isNull", func i = opts[i % 4] == null);
    bench("notNull", func i = opts[i % 4] != null);
    bench("isSome", func i = opts[i % 4] == ?(i % 3));
    bench("isTag", func i = colors[i % 3] == #red);
    bench("notTag", func i = #green != colors[i % 3]);
    bench("isShape", func i = shapes[i % 4] == #rect(i % 3, 2));
    bench("isPair", func i = (opts[i % 4], colors[i % 3]) == (null, #blue))
  }
};

//CALL ingress go 0x4449444C0000
