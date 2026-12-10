import Prim "mo:⛔";

assert (Prim.encodeUtf8 ("FooBär☃") == ("FooBär☃" : Blob));
assert (Prim.encodeUtf8 ("Foo" # "Bär" # "☃") == ("FooBär☃" : Blob));

assert (Prim.decodeUtf8 ("FooBär☃" : Blob) == ?"FooBär☃");
assert (Prim.decodeUtf8 ("\FF" : Blob) == null);
assert (Prim.decodeUtf8 ("\D8\00t d" : Blob) == null);

// `decodeUtf8` and `principalOfBlob` on blobs from `encodeUtf8`, of a literal and of a runtime-built text
var t = "";
for c in "FooBär☃".chars() { t #= Prim.charToText(c) };
assert Prim.decodeUtf8(Prim.encodeUtf8("FooBär☃")) == ?"FooBär☃";
assert Prim.decodeUtf8(Prim.encodeUtf8(t)) == ?t;
assert Prim.blobOfPrincipal(Prim.principalOfBlob(Prim.encodeUtf8(t))) == Prim.encodeUtf8(t)
