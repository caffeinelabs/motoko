#!/usr/bin/env bash
# --stable-squash replaces every chain entry up to a migration with one
# migration from {} to the stable state after it. A project whose migration
# files are squashed to match builds against that signature as its baseline.
src=em-stable-squash
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
flags="--enhanced-orthogonal-persistence --stable-types"

moc $flags --enhanced-migration "$src/migrations" -o "$out/full.wasm" -c "$src/main.mo"
echo "--- full.most ---"
cat "$out/full.most"

for at in 20260201_000000 20260301_000000; do
  echo "--- squashed at $at ---"
  moc --stable-squash "$out/full.most" $at -o "$out/$at.most"
  cat "$out/$at.most"
  # squashing a squashed signature again changes nothing, type names included
  moc --stable-squash "$out/$at.most" $at | diff - "$out/$at.most" && echo "squashing again: unchanged"
done

for project in squashed:20260201_000000 squashed-last:20260301_000000; do
  dir=${project%%:*}; at=${project##*:}
  moc $flags --enhanced-migration "$src/$dir/migrations" \
    --stable-baseline "$out/$at.most" -o "$out/$dir.wasm" -c "$src/$dir/main.mo" &&
  moc --stable-compatible "$out/$at.most" "$out/$dir.most" &&
  echo "$dir builds against the signature squashed at $at"
done

echo "--- a type parameter never spells another type name ---"
cat > "$out/names.most" <<'MOST'
// Version: 4.0.0
type T = Nat;
type T_1 = Text;
type Box<T> = {v : T; tag : T_1};
{ "a" : {} -> {x : Box<Int>; y : T} }
actor { stable x : Box<Int>; stable y : T };
MOST
moc --stable-squash "$out/names.most" a

echo "--- errors ---"
moc --stable-squash "$out/full.most" 20260401_000000 2>&1 | sed "s|$out/||"
echo "exit ${PIPESTATUS[0]}"
printf '// Version: 1.0.0\nactor {\n  stable x : Nat\n};\n' > "$out/v1.most"
moc --stable-squash "$out/v1.most" x 2>&1 | sed "s|$out/||"
echo "exit ${PIPESTATUS[0]}"
