#!/usr/bin/env bash
# --full-migration-types types each migration in the stable signature as its
# transition between full stable states. A recorded migration matches a local
# one that makes the same transition from the recorded domain.
src=em-full-migration-types
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
build() { moc --enhanced-orthogonal-persistence --stable-types -c "$@"; }

build --enhanced-migration "$src/migrations" -o "$out/own.wasm" "$src/main.mo"
echo "--- default ---"
cat "$out/own.most"

build --full-migration-types --enhanced-migration "$src/migrations" -o "$out/full.wasm" "$src/main.mo"
echo "--- --full-migration-types ---"
cat "$out/full.most"

echo "--- full baseline ---"
build --enhanced-migration "$src/migrations" --stable-baseline "$out/full.most" \
  -o "$out/a.wasm" "$src/main.mo" && echo "whole chain: ok"
mkdir "$out/last"; cp "$src/migrations/20260301_000000.mo" "$out/last/"
build -A=M0254 --enhanced-migration "$out/last" --stable-baseline "$out/full.most" \
  -o "$out/b.wasm" "$src/main.mo" && echo "last migration only: ok"

echo "--- upgrade check between full signatures ---"
# count is wider in the actors than 20260101_000000 produces it
mkdir "$out/first-two"; cp "$src/migrations/20260101_000000.mo" "$src/migrations/20260201_000000.mo" "$out/first-two/"
build --full-migration-types --enhanced-migration "$out/first-two" -o "$out/v1.wasm" "$src/v1.mo" &&
moc --stable-compatible "$out/v1.most" "$out/full.most" && echo "adding a migration: compatible"

echo "--- recorded {} -> full state ---"
# from-empty.most records 20260201_000000 from {} to the full state after it;
# replaced/ makes that transition in one local migration
build --full-migration-types --enhanced-migration "$src/replaced/migrations" \
  --stable-baseline "$src/from-empty.most" -o "$out/replaced.wasm" "$src/main.mo" &&
diff "$src/from-empty.most" "$out/replaced.most" && echo "emits the recorded signature"
