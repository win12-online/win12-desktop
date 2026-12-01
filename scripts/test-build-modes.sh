#!/usr/bin/env bash
#
# test-build-modes.sh
#
# Check that debian/rules picks the right Cargo mode from the source tree:
#
#   vendor/ present and non-empty -> --offline with a generated
#                                    .cargo/config.toml pointing at vendor/
#   vendor/ absent or empty       -> plain online build from crates.io
#   front end empty               -> hard error, never an empty package
#
# `cargo` is replaced by a stub, so this test needs no network, no Rust
# toolchain and no pre-vendored tree; it only exercises the make logic that
# decides how to build. It is run by .github/workflows/ppa.yml.
#
# Usage:
#   scripts/test-build-modes.sh [path-to-debian-rules]
#
# The script exits non-zero on the first failed expectation.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RULES="${1:-$ROOT_DIR/debian/rules}"

if [[ ! -f "$RULES" ]]; then
  echo "error: debian/rules not found: $RULES" >&2
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

STUB_BIN="$WORK/bin"
SRC="$WORK/source"
mkdir -p "$STUB_BIN" "$SRC/debian" "$SRC/tauri/src/lang" "$SRC/tauri/src-tauri"

# The stub records how cargo was called and produces the binary that
# debian/rules later installs, so override_dh_auto_build can run to completion.
cat > "$STUB_BIN/cargo" <<'STUB'
#!/usr/bin/env bash
printf 'args: %s\n' "$*" >> "$CARGO_CALLS"
printf 'net-offline: %s\n' "${CARGO_NET_OFFLINE-<unset>}" >> "$CARGO_CALLS"
mkdir -p target/release
: > target/release/win12-desktop
chmod +x target/release/win12-desktop
STUB
chmod +x "$STUB_BIN/cargo"

cp "$RULES" "$SRC/debian/rules"
: > "$SRC/tauri/src/index.html"
: > "$SRC/tauri/src/lang/lang_en.properties"

export CARGO_CALLS="$WORK/cargo-calls.log"
export PATH="$STUB_BIN:$PATH"

# run_build: invoke the build target in the fixture tree, capturing output.
run_build() {
  ( cd "$SRC" && make -f debian/rules override_dh_auto_build ) >"$WORK/out.log" 2>&1
}

fail() {
  echo "FAIL: $*" >&2
  sed 's/^/    /' "$WORK/out.log" >&2
  exit 1
}

echo "==> Case 1: no vendor tree builds online"
: > "$CARGO_CALLS"
run_build || fail "the online build was expected to succeed without a vendor tree"
grep -q 'args: build --release --locked$' "$CARGO_CALLS" \
  || fail "expected 'cargo build --release --locked' (no --offline)"
grep -q '^net-offline: false$' "$CARGO_CALLS" \
  || fail "expected CARGO_NET_OFFLINE=false for the online build"
[[ ! -e "$SRC/tauri/src-tauri/.cargo/config.toml" ]] \
  || fail "the online build must not leave a vendored Cargo config behind"

echo "==> Case 2: a populated vendor tree builds offline"
mkdir -p "$SRC/tauri/src-tauri/vendor/serde-1.0.0"
printf '{}\n' > "$SRC/tauri/src-tauri/vendor/serde-1.0.0/.cargo-checksum.json"
: > "$CARGO_CALLS"
run_build || fail "the vendored build was expected to succeed"
grep -q 'args: build --release --locked --offline$' "$CARGO_CALLS" \
  || fail "expected 'cargo build --release --locked --offline'"
grep -q '^net-offline: true$' "$CARGO_CALLS" \
  || fail "expected CARGO_NET_OFFLINE=true for the vendored build"
grep -q 'replace-with = "vendored-sources"' "$SRC/tauri/src-tauri/.cargo/config.toml" \
  || fail "the vendored build must generate a crates-io replacement config"

echo "==> Case 3: an empty vendor directory falls back to online"
rm -rf "$SRC/tauri/src-tauri/vendor/serde-1.0.0"
: > "$CARGO_CALLS"
run_build || fail "an empty vendor tree must fall back to the online build"
grep -q 'args: build --release --locked$' "$CARGO_CALLS" \
  || fail "expected the online command for an empty vendor tree"
[[ ! -e "$SRC/tauri/src-tauri/.cargo/config.toml" ]] \
  || fail "a stale vendored config must be removed when falling back to online"

echo "==> Case 4: an empty front end stops the build"
rm -rf "${SRC:?}/tauri/src"/* "${SRC:?}/tauri/src/lang"/*
: > "$CARGO_CALLS"
if run_build; then
  fail "an empty tauri/src must fail the build"
fi
grep -q 'tauri/src is empty' "$WORK/out.log" \
  || fail "the error must name the empty directory"
grep -q 'git submodule update --init --recursive' "$WORK/out.log" \
  || fail "the error must say how to populate the submodules"
[[ ! -s "$CARGO_CALLS" ]] \
  || fail "cargo must not run when the front end is missing"

echo "==> Case 5: an empty nested locale submodule stops the build"
: > "$SRC/tauri/src/index.html"
: > "$CARGO_CALLS"
if run_build; then
  fail "an empty tauri/src/lang must fail the build"
fi
grep -q 'tauri/src/lang is empty' "$WORK/out.log" \
  || fail "the error must name the empty nested submodule"
[[ ! -s "$CARGO_CALLS" ]] \
  || fail "cargo must not run when the locale submodule is missing"

echo "==> All build-mode checks passed"
