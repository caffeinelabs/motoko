(* A list of all error codes used in the compiler. The second field in
   each tuple represents a possible long-form description of the
   error. *)
let error_codes : (string * string option) list =
  [
    "M0000", None; (* Internal compiler error *)
    "M0001", None; (* Parsing errors *)
    "M0002", None; (* Lexer errors *)
    "M0003", Some([%blob "lang_utils/error_codes/M0003.md"]); (* Self-import *)
    "M0004", None; (* IDL file doesn't define a service *)
    "M0006", None; (* Failed to parse import URL *)
    "M0007", None; (* Failed to parse actor alias *)
    "M0008", None; (* Actor import without IDL path *)
    "M0009", None; (* File not found for import *)
    "M0010", None; (* Imported package was not defined *)
    "M0011", None; (* Imported canister alias was not defined *)
    "M0012", None; (* File for package does not exist *)
    "M0013", None; (* Tried to map the prim package *)
    "M0014", None; (* Non-static expression in library or module *)
    "M0015", None; (* Non-trivial pattern in static expression *)
    "M0016", None; (* Usage before definition *)
    "M0017", None; (* Duplicate binding in pattern *)
    "M0018", None; (* Duplicate name in type *)
    "M0019", None; (* Colliding hashes in type *)
    "M0020", None; (* Unresolved import *)
    "M0021", None; (* Cannot infer type of forward import *)
    "M0022", None; (* Imported file not loaded *)
    "M0023", None; (* Path expression is not a module, object, or actor *)
    "M0024", None; (* Cannot infer type of forward variable *)
    "M0025", None; (* Unavailable variable *)
    "M0026", None; (* Unbound variable *)
    "M0027", None; (* Cannot infer type of forward field reference *)
    "M0028", None; (* Field does not exist in type *)
    "M0029", None; (* Unbound type *)
    "M0030", None; (* Type field does not exist in type *)
    "M0031", None; (* Shared function has non-shared parameter type *)
    "M0032", None; (* Shared function has non-shared return type *)
    "M0033", None; (* Async has non-shared content type *)
    "M0034", None; (* Shared constructor has non-shared parameter type *)
    "M0035", None; (* Invalid return type for shared function *)
    "M0036", None; (* Invalid return type for shared query function *)
    "M0037", Some([%blob "lang_utils/error_codes/M0037.md"]); (* Misplaced async expression *)
    "M0038", None; (* Misplaced await *)
    "M0039", None; (* Misplaced try/throw/catch *)
    "M0040", None; (* Unknown primitive type *)
    "M0041", None; (* Shared function has non-async result type *)
    "M0042", None; (* Actor field must have shared function type *)
    "M0043", None; (* Type parameter has cyclic bounds *)
    "M0044", None; (* Duplicate name in type parameter list *)
    "M0045", None; (* Wrong number of type arguments *)
    "M0046", None; (* Type argument does not match parameter bound *)
    "M0047", None; (* Send capability required *)
    "M0048", None; (* Literal out of range *)
    "M0049", None; (* String literal is not valid utf8 *)
    "M0050", None; (* Literal does not have expected type *)
    "M0051", None; (* Duplicate definition in block *)
    (* "M0052" DEFUNCT Duplicate definition in object *)
    "M0053", None; (* Cannot infer expression in class using forward type reference *)
    "M0054", None; (* Cannot infer type of primitive *)
    "M0055", None; (* Cannot infer type of forward variable *)
    "M0056", None; (* Variable is not available in compiled code *)
    "M0057", None; (* Unbound variable *)
    "M0058", None; (* No type can be inferred for actor reference *)
    "M0059", None; (* Operator is not defined for operand type *)
    "M0060", None; (* Operator is not defined for operand types *)
    "M0063", None; (* Show is not defined for operand type *)
    "M0064", None; (* Misplaced '!' without enclosing do block *)
    "M0065", None; (* Expected option type (before '!' or '??') *)
    "M0066", None; (* Tuple projection is out of bounds *)
    "M0067", None; (* Expected tuple type *)
    "M0068", None; (* Actors are not supported *)
    "M0069", None; (* Non-toplevel actor *)
    "M0070", None; (* Expected object type *)
    "M0071", None; (* Cannot infer type of forward field reference *)
    "M0072", None; (* Field does not exist in type *)
    "M0073", None; (* Expected mutable assignment target *)
    "M0075", None; (* Expected array type *)
    "M0076", None; (* Shared functions are not supported *)
    "M0077", None; (* Shared function is only allowed as a public field of an actor *)
    "M0078", None; (* Shared function with () result type has unexpected body. Retired: such bodies are now implicitly `ignore async` *)
    "M0079", None; (* Shared function with async result type has non-async body. Retired: such bodies are now implicitly `async` *)
    (* "M0080" DEFUNCT Local class type is contained in inferred block type *)
    "M0082", None; (* Expected iterable type *)
    "M0083", None; (* Unbound label *)
    "M0084", None; (* Cannot infer return type *)
    "M0085", None; (* Misplaced return *)
    "M0086", None; (* Async expressions are not supported *)
    "M0087", None; (* Ill-scoped await *)
    "M0088", None; (* Expected async type *)
    "M0090", None; (* Actor reference must have an actor type *)
    "M0091", None; (* Mutable array expression cannot produce expected type *)
    "M0092", None; (* Async cannot produce scope *)
    "M0093", None; (* Bases of record extensions must be objects or modules *)
    "M0094", None; (* Shared functions does not match shared function type *)
    "M0095", None; (* Function return type does not match expected return type *)
    "M0096", None; (* Expression can't produce expected type *)
    "M0097", None; (* Expected function type *)
    "M0098", None; (* Cannot instantiate function type *)
    "M0099", None; (* Shared function argument contains abstract type *)
    "M0100", None; (* Shared function call result contains abstract type *)
    "M0102", None; (* Cannot infer type of wildcard *)
    "M0103", None; (* Cannot infer type of variable *)
    (* "M0104" DEFUNCT Pattern branches have incompatible types *)
    (* "M0105" DEFUNCT Variables are not allowed in pattern alternatives *)
    "M0106", None; (* Shared function cannot take a context pattern *)
    "M0107", None; (* Non-actor class cannot take a context pattern *)
    "M0108", None; (* Actor class cannot take a context pattern *)
    "M0109", None; (* Class cannot be a query *)
    "M0110", None; (* Literal pattern cannot consume type *)
    "M0111", None; (* Operator pattern cannot consume type *)
    "M0112", None; (* Tuple pattern cannot consume type *)
    "M0113", None; (* Object pattern cannot consume type *)
    (* "M0114" DEFUNCT Object pattern cannot consume values from actor type *)
    "M0115", None; (* Option pattern cannot consume type *)
    "M0116", None; (* Variant pattern cannot consume type *)
    "M0117", None; (* Pattern cannot consume type *)
    "M0118", None; (* Tuple pattern size mismatch *)
    "M0119", None; (* Object field is not contained in type *)
    "M0120", None; (* Cannot pattern match mutable field *)
    "M0121", None; (* Duplicate field in object pattern *)
    "M0122", None; (* Colliding hashes in object type *)
    (* "M0123" DEFUNCT Local class type contained in object or actor type *)
    "M0124", None; (* Public actor field has non-shared type *)
    "M0125", None; (* Public actor field needs to be a manifest function *)
    "M0126", None; (* Shared function cannot be private *)
    "M0127", None; (* System function with wrong type *)
    "M0129", None; (* Unexpected system method name *)
    "M0130", None; (* Misplaced system visibility *)
    "M0131", None; (* Expected stable type *)
    "M0132", None; (* Misplaced stability declaration *)
    "M0133", None; (* Misplaced stability modifier *)
    "M0134", None; (* Class body type mismatch *)
    "M0135", None; (* Actor class has non-async return type. Retired: such classes are now rejected with M0193 *)
    "M0136", None; (* Empty block type mismatch *)
    "M0137", Some([%blob "lang_utils/error_codes/M0137.md"]); (* Type definition references type parameter from outer scope *)
    "M0138", None; (* Actor classes are not supported *)
    "M0139", None; (* Inner actor classes are not supported *)
    "M0140", None; (* Actor classes with type parameters are not supported *)
    "M0141", Some([%blob "lang_utils/error_codes/M0141.md"]); (* An actor or actor class must be the only non-imported declaration in a program *)
    "M0142", None; (* An imported library should be a module or named actor class *)
    "M0143", None; (* Imported actor class cannot be anonymous *)
    "M0144", None; (* Expected a module or actor class *)
    (* "M0147" DEFUNCT Object syntax is deprecated in this position *)
    (* "M0148" DEFUNCT Block syntax is deprecated in this position *)
    "M0149", Some([%blob "lang_utils/error_codes/M0149.md"]); (* Expected mutable 'var' field, found immutable field *)
    "M0150", Some([%blob "lang_utils/error_codes/M0150.md"]); (* Expected immutable field, found mutable 'var' field *)
    "M0151", Some([%blob "lang_utils/error_codes/M0151.md"]); (* missing field in object literal *)
    (* "M0152" DEFUNCT Word field deprecation *)
    "M0153", Some([%blob "lang_utils/error_codes/M0153.md"]); (* IDL types not expressible in Motoko *)
    "M0156", Some([%blob "lang_utils/error_codes/M0156.md"]); (* block contains expansive type definitions *)
    "M0157", Some([%blob "lang_utils/error_codes/M0157.md"]); (* block contains non-productive type definitions *)
    "M0158", Some([%blob "lang_utils/error_codes/M0158.md"]); (* a public class cannot be anonymous, please provide a name *)
    (* "M0159" DEFUNCT Word deprecation *)
    "M0160", None; (* Candid method name is not a valid Motoko identifier *)
    (* "M0161" DEFUNCT Candid float32 type cannot be imported as a Motoko type *)
    "M0162", None; (* Candid service constructor type not supported as Motoko type *)
    (* "M0163" DEFUNCT Cannot import a Candid service constructor *)
    "M0164", None; (* Unknown record or variant label in textual representation *)
    "M0165", None; (* Odd expected type *)
    "M0168", None; (* Type union or intersection on forward types *)
    "M0169", None; (* Stable variable from the previous version is implicitly discarded by the new version. This may cause data loss. *)
    "M0170", None; (* Stable variable must subtype *)
    (* "M0171" DEFUNCT Stable variable changing mutability *)
    "M0172", None; (* to_candid produces Blob, not -- *)
    "M0173", None; (* to_candid arg must have shared type, not -- *)
    "M0174", None; (* from_candid produces an optional shared, not -- *)
    "M0175", None; (* to_candid argument must have shared type, not -- *)
    "M0176", None; (* from_candid requires known type from context *)
    "M0177", None; (* Bases of record extensions must not have common fields that are not overwritten *)
    "M0178", None; (* Bases of record extensions must be either objects or modules *)
    "M0179", None; (* Mutable (var) fields from bases must be overwritten explicitly. DEFUNCT: record-update now shallow-copies var fields, so this is never emitted. It must stay registered while test/check-error-codes.py lists it in known_untested_codes, which requires the code to be present. *)
    "M0180", None; (* Shared function has unexpected type parameters *)
    "M0181", None; (* Verification mode assertions not allowed *)
    "M0182", None; (* Timer defined by user when -no-timer flag is specified *)
    "M0183", None; (* Incompatible async sorts *)
    "M0184", None; (* Cannot infer or-pattern, please use an annotation *)
    "M0185", Some([%blob "lang_utils/error_codes/M0185.md"]); (* Candid service constructor imported as the service it creates *)
    "M0186", None; (* Send capability required (calling composite from non-composite) *)
    "M0187", None; (* Send capability required (calling shared or local async from composite) *)
    "M0188", None; (* Send capability required (calling shared or local async from query) *)
    "M0189", None; (* Different set of bindings in pattern alternatives *)
    "M0192", None; (* Object/Actor/Module body type mismatch *)
    "M0193", None; (* Actor class result type is not `async` *)
    "M0197", Some([%blob "lang_utils/error_codes/M0197.md"]); (* `system` capability required *)
    "M0199", None; (* Deprecated experimental stable memory *)
    "M0200", Some([%blob "lang_utils/error_codes/M0200.md"]); (* Cannot determine subtyping or equality *)
    "M0201", None; (* Migration produces/consumes non-stable object *)
    "M0202", None; (* Migration produces/consume non-object type *)
    "M0203", None; (* Migration expression is not a function *)
    "M0204", None; (* Migration produces field of wrong type *)
    "M0205", None; (* Migration produces unexpected field *)
    "M0208", None; (* Missing field migration*)
    "M0209", None; (* Misplaced migration expression on module/object *)
    "M0213", None; (* Parenthetical note on shared functions is disallowed. Retired: an explicit `async` body is rejected with M0277 *)
    "M0214", None; (* Expected type of field in parenthetical note differs from inferred *)
    "M0216", None; (* Stable variable must stable subtype *)
    "M0221", None; (* Failed to determine type for type pattern field *)
    "M0224", None; (* Overlapping dot resolution *)
    "M0225", None; (* A mixin cannot be used as an entry point *)
    "M0226", None; (* Unknown mixin inclusion *)
    "M0227", None; (* Non-actor include *)
    "M0228", None; (* Only top-level mixins *)
    "M0229", None; (* Non-var pattern for mixin import *)
    "M0230", None; (* Cannot determine implicit argument *)
    "M0231", None; (* Ambiguous implicit argument *)
    "M0232", None; (* Cannot infer type of implicit argument *)
    "M0233", None; (* Wrong number of arguments *)
    "M0234", None; (* Field exists but is not a function *)
    "M0238", None; (* Misplaced break or continue *)
    "M0245", None; (* Cannot find best common type (Inconsistent type) *)
    "M0250", None; (* Variables without initializers only allowed in actors with --enhanced-migration flag *)
    "M0251", None; (* Enhanced migration chain validation error (bad migration type, chain broken, output mismatch) *)
    "M0252", None; (* Cannot combine (with migration = ...) with --enhanced-migration *)
    "M0253", None; (* Inconsistent multi-migration signature *)
    "M0255", None; (* Upgrading enhanced migration with non-enhanced migration *)
    "M0256", None; (* Enhanced migration directory does not exist *)
    "M0257", None; (* Misplaced uninitialized dec *)
    "M0258", None; (* Uninitialized `let` with non <id> : <typ> pattern *)
    "M0259", None; (* Uninitialized dec requires type annotation *)
    "M0260", None; (* `and`-pattern binds the same variable in both legs *)
    "M0261", None; (* Cannot infer and-pattern, please use an annotation *)
    "M0262", None; (* `and`-pattern legs have incompatible inferred types *)
    "M0263", None; (* Migration function requires a stable variable that the previous version does not provide *)
    "M0264", None; (* mixin include requires system capability *)
    "M0267", None; (* Initial actor or chain resume point requires field; the baseline does not explain it (e.g. added with no migration) *)
    "M0272", Some([%blob "lang_utils/error_codes/M0272.md"]); (* Record literal in block position *)
    "M0273", Some([%blob "lang_utils/error_codes/M0273.md"]); (* Block not allowed in this position, use do { ... } *)
    "M0274", Some([%blob "lang_utils/error_codes/M0274.md"]); (* Reserved keyword used as an identifier *)
    "M0275", Some([%blob "lang_utils/error_codes/M0275.md"]); (* Unparenthesized head requires braced branches/body *)
    "M0277", Some([%blob "lang_utils/error_codes/M0277.md"]); (* Function body spells out the implicit `async` *)
    "M0279", Some([%blob "lang_utils/error_codes/M0279.md"]); (* Native table key or row type not accepted *)
    "M0280", Some([%blob "lang_utils/error_codes/M0280.md"]); (* Native tables need the native compiler *)
    "M0281", Some([%blob "lang_utils/error_codes/M0281.md"]); (* Native table built outside a stable field's initializer or an enhanced-migration function *)
    "M0282", Some([%blob "lang_utils/error_codes/M0282.md"]); (* Native table inside the value of an actor field *)
    "M0283", Some([%blob "lang_utils/error_codes/M0283.md"]); (* Use of a migration module's migration function *)
  ]

(** Message codes that can be both used as warnings and errors *)
let warning_codes = [
  "M0005", None, "Case mismatch between import and filename";
  "M0061", None, "Comparing abstract type to itself at supertype";
  "M0062", None, "Comparing incompatible type at common supertype";
  "M0074", None, "Array elements have inconsistent types";
  "M0081", None, "If branches have inconsistent types";
  "M0089", None, "Redundant ignore";
  "M0101", None, "Switch with inconsistent branch types";
  "M0128", None, "Function with system function name but wrong visibility";
  "M0145", None, "Pattern does not cover value"; (* Warn or Error *)
  "M0146", None, "Pattern is never matched";
  "M0154", Some([%blob "lang_utils/error_codes/M0154.md"]), "Deprecation annotation";
  "M0155", Some([%blob "lang_utils/error_codes/M0155.md"]), "Inferred type Nat for subtraction";
  "M0166", None, "Type intersection results in empty type `None`";
  "M0167", None, "Type union results in top type `Any`";
  "M0190", None, "Types inconsistent for alternative pattern variables, losing information";
  "M0191", None, "Code requires Wasm features ... to execute";
  "M0194", Some([%blob "lang_utils/error_codes/M0194.md"]), "Unused identifier warning";
  "M0195", Some([%blob "lang_utils/error_codes/M0195.md"]), "warn that `system` capability is implicitly supplied";
  "M0196", Some([%blob "lang_utils/error_codes/M0196.md"]), "The `system` capability is not required by this function";
  "M0198", Some([%blob "lang_utils/error_codes/M0198.md"]), "Unused field pattern warning";
  "M0206", None, "Migration consumes, but does not produce, a declared field";
  "M0207", None, "Migration consumes, but does not produce, an un-declared field";
  "M0210", None, "Parenthetical note must be applied to a message send";
  "M0211", None, "Parenthetical note has no attributes";
  "M0212", Some([%blob "lang_utils/error_codes/M0212.md"]), "Unrecognised attribute in parenthetical note";
  "M0215", None, "Field is lost in record used at supertype";
  "M0217", None, "Redundant `persistent`";
  "M0218", None, "Redundant `stable`";
  "M0222", None, "Ignored `async*`";
  "M0223", None, "Redundant type instantiation";
  "M0235", None, "Deprecate for caffeine";
  "M0236", None, "Suggest contextual dot notation";
  "M0237", None, "Suggest redundant explicit arguments";
  "M0239", None, "Avoid binding a unit `()` result";
  "M0240", None, "Unused identifier in shared pattern warning";
  "M0241", None, "Unused field in shared pattern warning";
  "M0242", None, "Implicit oneway declaration";
  "M0243", None, "Unreachable else in let-else";
  "M0244", None, "Mutable variable is never reassigned";
  "M0254", None, "Initial actor requires field";
  "M0265", None, "The `system` capability is not required by this mixin";
  "M0266", None, "floating-point literal has more precision than its type can represent";
  "M0268", None, "Migration directory disagrees with the deployed history recorded by the stable baseline";
  "M0269", None, "Deprecate `.vals()` in favor of `.values()`";
  "M0270", None, "Deprecate `system func preupgrade`/`postupgrade`";
  "M0276", Some([%blob "lang_utils/error_codes/M0276.md"]), "Comparison at a type with a single value";
  "M0278", None, "File in the migration directory is not a migration module";
]

let try_find_explanation code =
  match List.find_opt (fun (c, _) -> String.equal c code) error_codes with
  | None ->
    List.find_opt (fun (c, _, _) -> String.equal c code) warning_codes
    |> Option.map (fun (c, e, _ ) -> (c, e))
  | o -> o
