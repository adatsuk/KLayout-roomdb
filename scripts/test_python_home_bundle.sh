#!/usr/bin/env bash
# Door#9 unit checks (no full KLayout build required).
# After packaging, CI also runs verify_klayout_python_home.sh on the real bundle.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/scripts/package_klayout_linux_bundle.sh"
VERIFY="$ROOT/scripts/verify_klayout_python_home.sh"
fail=0

ok() { echo "OK: $*"; }
bad() { echo "FAIL: $*" >&2; fail=1; }

[[ -f "$PKG" ]] || bad "missing $PKG"
[[ -f "$VERIFY" ]] || bad "missing $VERIFY"
grep -q 'bundle_python_home' "$PKG" || bad "package script missing bundle_python_home"
grep -q 'KLAYOUT_PYTHONHOME' "$PKG" || bad "package script missing KLAYOUT_PYTHONHOME"
grep -q 'verify_klayout_python_home' "$PKG" || bad "package script must call verify_klayout_python_home.sh"
grep -q 'encodings' "$VERIFY" || bad "verify script should check encodings"
grep -q 'libBLT' "$PKG" || bad "package script missing libBLT bundle (Door #43)"
grep -q 'Door #43' "$VERIFY" || bad "verify script missing Door #43 PYTHONHOME/libBLT checks"
grep -q 'saved_pythonhome' "$ROOT/klayout-src/src/pya/pya/pya.cc" || bad "pya.cc must restore PYTHONHOME after init (Door #43)"
grep -q 'PyImport_ImportModule ("os")' "$ROOT/klayout-src/src/pya/pya/pya.cc" || bad "pya.cc must restore PYTHONHOME through os.environ (Door #43)"
if grep -q 'capture_output' "$VERIFY"; then
  bad "Door #43 smoke must stay compatible with Rocky Python 3.6"
fi
grep -q 'universal_newlines=True' "$VERIFY" || bad "Door #43 smoke must capture child python3 output on Python 3.6"
if grep -Eq 'import tkinte$|platlibdi$|_tkinte$' "$PKG" "$VERIFY"; then
  bad "Door #46: restore trailing r in tkinter/platlibdir names"
fi
grep -q 'local libpy ver pybin stdlib dest platlibdir' "$PKG" || bad "package script must keep platlibdir local (Door #46)"
grep -A1 '^[[:space:]]*import tkinter$' "$PKG" | grep -q 'tkinter.Tcl()' || bad "bundle tkinter smoke must import tkinter (Door #33/#46)"

# --- Simulate stdlib layout the packager must produce ---
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Fake "build host" stdlib with encodings (what Volker's host lacked).
FAKE_STDLIB="$TMP/host-stdlib"
mkdir -p "$FAKE_STDLIB/encodings"
printf '# fake encodings\n' >"$FAKE_STDLIB/encodings/__init__.py"
printf 'print("codec-ok")\n' >"$FAKE_STDLIB/encodings/utf_8.py"

# Same copy rules as bundle_python_home (rsync/cp + encodings required).
# Cover both platlibdir=lib (Ubuntu) and lib64 (Rocky/RHEL).
VER="3.12"
for plat in lib lib64; do
  DEST="$TMP/bundle/python/${plat}/python${VER}"
  mkdir -p "$DEST"
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --exclude='__pycache__' --exclude='test' --exclude='tests' "$FAKE_STDLIB/" "$DEST/"
  else
    cp -a "$FAKE_STDLIB"/. "$DEST/"
  fi
  [[ -d "$DEST/encodings" ]] || bad "simulated bundle missing encodings/ under ${plat}/"
done
ok "simulated PYTHONHOME layout lib+lib64/python${VER}"

# Minimal klayout-run.sh matching the packaged launcher contract.
cat >"$TMP/bundle/klayout-run.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -d "$DIR/python" ]]; then
  export KLAYOUT_PYTHONHOME="$DIR/python"
fi
# No real klayout binary in this unit test — verify script should fail the
# executable check unless we stub one. Stub a no-op that accepts -b -r.
exec "$DIR/klayout" "$@"
EOF
chmod +x "$TMP/bundle/klayout-run.sh"

# Stub klayout: succeed only if KLAYOUT_PYTHONHOME has encodings (Door#9).
cat >"$TMP/bundle/klayout" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# Parse -r <script> like klayout.
script=""
prev=""
for a in "$@"; do
  if [[ "$prev" == "-r" || "$prev" == "-rr" ]]; then
    script="$a"
  fi
  prev="$a"
done
home="${KLAYOUT_PYTHONHOME:-}"
enc=""
if [[ -n "$home" ]]; then
  shopt -s nullglob
  for d in \
    "$home"/lib64/python[0-9]*.[0-9]*/encodings \
    "$home"/lib/python[0-9]*.[0-9]*/encodings
  do
    [[ -d "$d" ]] || continue
    enc="$d"
    break
  done
  shopt -u nullglob
fi
if [[ -z "$enc" ]]; then
  # Mimic Volker's Ubuntu 26.04 failure shape.
  echo "Could not find platform independent libraries <prefix>" >&2
  echo "Fatal Python error: init_fs_encoding: failed to get the Python codec of the filesystem encoding" >&2
  echo "ModuleNotFoundError: No module named 'encodings'" >&2
  exit 1
fi
if [[ -n "$script" ]]; then
  # Prove the bundle path was selected (no host python3 — Rocky CI runs this
  # before deps install, so keep the stub pure shell).
  echo "klayout-python-home-ok $home"
fi
exit 0
EOF
chmod +x "$TMP/bundle/klayout"

# Without PYTHONHOME layout → stub must fail (documents the bug).
rm -rf "$TMP/bundle-broken"
mkdir -p "$TMP/bundle-broken"
cp "$TMP/bundle/klayout" "$TMP/bundle-broken/klayout"
cat >"$TMP/bundle-broken/klayout-run.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Intentionally no KLAYOUT_PYTHONHOME (old bundles).
exec "$DIR/klayout" "$@"
EOF
chmod +x "$TMP/bundle-broken/klayout-run.sh"
smoke="$(mktemp --suffix=.py)"
printf 'print(1)\n' >"$smoke"
if "$TMP/bundle-broken/klayout-run.sh" -b -r "$smoke" >/dev/null 2>&1; then
  bad "broken bundle unexpectedly ran a script (expected encodings failure)"
else
  ok "broken bundle fails without stdlib (Door#9 regression shape)"
fi

# Full verify on the good simulated bundle.
if bash "$VERIFY" "$TMP/bundle"; then
  ok "verify_klayout_python_home.sh accepts simulated bundle"
else
  bad "verify_klayout_python_home.sh rejected simulated bundle"
fi

# verify must reject a tree without python/
if bash "$VERIFY" "$TMP/bundle-broken" >/dev/null 2>&1; then
  bad "verify unexpectedly accepted bundle without python/"
else
  ok "verify rejects bundle without python/ stdlib"
fi
rm -f "$smoke"

[[ "$fail" -eq 0 ]]
echo "All Door#9 unit checks passed"
