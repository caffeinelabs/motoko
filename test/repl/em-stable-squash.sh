#!/usr/bin/env bash
# --stable-squash replaces every chain entry up to a migration with one
# migration from {} to the stable state after it. A project squashed to match
# builds against that signature as its baseline and emits it unchanged.
src=em-stable-squash
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
flags="--enhanced-orthogonal-persistence --stable-types"

moc $flags --enhanced-migration "$src/migrations" -o "$out/full.wasm" -c "$src/main.mo"
echo "--- full.most ---"
cat "$out/full.most"

echo "--- squashed at 20260201_000000, before a pending migration ---"
moc --stable-squash "$out/full.most" 20260201_000000 -o "$out/squash.most"
cat "$out/squash.most"

echo "--- squashed at the last migration ---"
moc --stable-squash "$out/full.most" 20260301_000000

moc $flags --enhanced-migration "$src/squashed/migrations" \
  --stable-baseline "$out/squash.most" -o "$out/squashed.wasm" -c "$src/squashed/main.mo"
diff "$out/squash.most" "$out/squashed.most" && echo "squashed project emits the squashed signature"

echo "--- errors ---"
moc --stable-squash "$out/full.most" 20260401_000000 2>&1 | sed "s|$out/||"
echo "exit ${PIPESTATUS[0]}"
printf '// Version: 1.0.0\nactor {\n  stable x : Nat\n};\n' > "$out/v1.most"
moc --stable-squash "$out/v1.most" x 2>&1 | sed "s|$out/||"
echo "exit ${PIPESTATUS[0]}"
