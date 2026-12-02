# Bumping pocket-ic-server

This skill guides you through bumping the `pocket-ic-server` binary used in
Motoko's test suite. The binary is downloaded directly from dfinity/ic GitHub
releases — it is NOT tracked via a flake input.

## File to Change

`nix/pocket-ic.nix` — update `releaseTag` and `sha256Map`.

## Step-by-Step

### 1. Pick a release tag

Browse https://github.com/dfinity/ic/releases and pick a release tagged
`release-YYYY-MM-DD_HH-MM-base`. Update `releaseTag` in `nix/pocket-ic.nix`.

```sh
gh release list --repo dfinity/ic --limit 20 | grep -- '-base'
```
Skip the `-enable-heap-limits`/`-raised-heap-limits`/`-hotfix` variants
published alongside a `-base` tag.

### 2. Get the SHA256 hashes

**Default — via `nix-prefetch-url`:**
```sh
for name in pocket-ic-x86_64-linux pocket-ic-arm64-linux pocket-ic-x86_64-darwin pocket-ic-arm64-darwin; do
  base32=$(nix-prefetch-url "https://github.com/dfinity/ic/releases/download/<tag>/${name}.gz" 2>/dev/null)
  hex=$(nix hash to-base16 --type sha256 "$base32")
  echo "$name: $hex"
done
```

**Optional cross-check — `SHA256SUMS` if the release ships one:**
```sh
curl -sL "https://github.com/dfinity/ic/releases/download/<tag>/SHA256SUMS" | grep "pocket-ic"
```
Recent `release-*-base` tags **do not publish `SHA256SUMS`** (the URL 404s), so
do not block on this — `nix-prefetch-url` alone is authoritative because nix
will reject any tampered download at build time anyway.

### 3. Update `nix/pocket-ic.nix`

```nix
releaseTag = "release-YYYY-MM-DD_HH-MM-base";
sha256Map = {
  "pocket-ic-x86_64-linux" = "sha256:<hex>";
  "pocket-ic-arm64-linux"  = "sha256:<hex>";
  "pocket-ic-x86_64-darwin" = "sha256:<hex>";
  "pocket-ic-arm64-darwin"  = "sha256:<hex>";
};
```

### 4. Test locally (optional)
```sh
nix build .#pocket-ic-server
```

### 5. Bump the `test-runner` Rust crate

The `test-runner/Cargo.toml` pins the `pocket-ic` Rust crate to the same
release tag. Update it to match:

```toml
pocket-ic = { git = "https://github.com/dfinity/ic", tag = "release-YYYY-MM-DD_HH-MM-base", package = "pocket-ic" }
```

Then regenerate the lockfile:
```sh
cd test-runner && cargo update -p pocket-ic
```

Run **plain `cargo`**, not `nix develop --command cargo …` — the nix
development shell runs offline-sandboxed and `cargo update` cannot reach
crates.io / GitHub from inside it.

Then `cargo check` (plain `cargo` again). After a major version jump of the
crate, expect API fallout. For example, pocket-ic 16 takes the
`CanisterSettings` of a newer `ic-management-canister-types` than the one
`test-runner` depended on directly; the fix was to import the type that
`pocket_ic` re-exports (`use pocket_ic::CanisterSettings;`) and drop the
direct dependency. Prefer such re-exports over pinning the same crates
separately.

### 6. Fix the `flake.nix` output hash

`flake.nix` contains a `test-runner-cargo-lock` block that pins the
`pocket-ic-<version>` crate hash. The crate version usually stays the same
across consecutive `release-*-base` tags (e.g. 13.0.0 → 13.0.0); only the
underlying git commit moves, so the **hash always changes**. Occasionally
the version itself bumps (e.g. 12.0.0 → 13.0.0) — read the current value
from `test-runner/Cargo.lock` (the `version` field under
`name = "pocket-ic"`) and update both the key and the hash in `flake.nix`:

```nix
test-runner-cargo-lock = {
  lockFile = ./test-runner/Cargo.lock;
  outputHashes = {
    "pocket-ic-X.Y.Z" = "sha256-<base64>";
  };
};
```

To obtain the correct hash, either:
- Set a dummy hash (`sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=`),
  run `nix build`, and paste the `got:` value back in; or
- Let the first `nix build` failure tell you the expected hash.

### 7. Build `test-runner` with nix (not optional)
```sh
nix build --no-link .#pocket-ic-server .#test-runner
```
`cargo check` passing is not enough: the nix build vendors the crates and
runs nixpkgs' cargo setup hook, which forces system libraries for `-sys`
crates. A new native dependency fails here even though plain `cargo`
built it from source. Example: pocket-ic 16 pulls in rustls with
`aws-lc-rs`, and the hook sets `AWS_LC_SYS_USE_SYSTEM=1`, so `aws-lc-sys`
panics with "requires a system-installed AWS-LC". The fix is to mirror
nixpkgs' `default-crate-overrides.nix` entry for the crate in the
`test-runner` derivation of `flake.nix` (here `pkgs.aws-lc` in
`buildInputs`, `pkgs.pkg-config` in `nativeBuildInputs`).

### 8. Commit (separate commits keep the history readable)
```
bump `pocket-ic`            ← nix/pocket-ic.nix only
bump dependencies           ← test-runner/Cargo.toml + Cargo.lock (+ src fixes)
fix hash in flake           ← flake.nix outputHashes
build: …                    ← flake.nix build inputs, if step 7 needed any
```

### 9. Re-accept changed test expectations
A new server can change what `run-drun` tests print, without any compiler
change. Past bumps moved the trap-message documentation URL and raised the
default cycle balance (1000T → 1100T). Let CI run on the PR, then
re-accept the affected `.ok` files (e.g. `test-runner -b -a test/run-drun`
in `nix develop`) in a separate `accept: pocket-ic N …` commit that says
what changed.

## Notes
- Pocket-ic releases weekly; not every release is stable. Prefer releases that
  have been out for at least a week with no reported breakage.
- The server binary version and the Rust crate version must be kept in sync —
  both are pinned to the same `releaseTag`.
- The four binary names map to Nix systems:
  - `x86_64-linux` → `pocket-ic-x86_64-linux`
  - `aarch64-linux` → `pocket-ic-arm64-linux`
  - `x86_64-darwin` → `pocket-ic-x86_64-darwin`
  - `aarch64-darwin` → `pocket-ic-arm64-darwin`
