#!/usr/bin/env bash
# Package KLayout + mroom + Qt5/Cap'n Proto runtimes into a portable tar.gz (RHEL 8 / Rocky 8).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN_DIR="${1:-$ROOT/klayout-src/bin-release}"
OUT_TAR="${2:-$ROOT/klayout-rocky8-bundle.tar.gz}"
BUNDLE_LABEL="${3:-Rocky Linux 8}"
CAPNP_ROOT="${CAPNP_ROOT:-}"

KLAYOUT_BIN="$BIN_DIR/klayout"
if [[ ! -x "$KLAYOUT_BIN" ]]; then
    echo "ERROR: klayout not found at $KLAYOUT_BIN (run build.sh first)"
    exit 1
fi

DIST="$ROOT/dist-bundle"
STAGE="$ROOT/.bundle-stage"
rm -rf "$DIST" "$STAGE"
mkdir -p "$STAGE" "$DIST"

cp -a "$BIN_DIR"/. "$STAGE/"

mkdir -p "$STAGE/lib"
bundle_capnp_libs() {
    local src="$1"
    [[ -n "$src" && -d "$src" ]] || return 1
    local n=0
    local f
    for f in "$src"/libkj*.so* "$src"/libcapnp*.so*; do
        [[ -e "$f" ]] || continue
        cp -a "$f" "$STAGE/lib/" || true
        n=$((n + 1))
    done
    [[ "$n" -gt 0 ]]
}

# mroom links Cap'n Proto (SONAME libcapnp-*-dev.so / libkj-*-dev.so). Must ship in lib/.
if [[ -n "$CAPNP_ROOT" ]]; then
    if bundle_capnp_libs "$CAPNP_ROOT/lib"; then
        echo "Bundled Cap'n Proto from CAPNP_ROOT=$CAPNP_ROOT"
    else
        echo "WARNING: CAPNP_ROOT=$CAPNP_ROOT has no libkj*/libcapnp* — will try ldd paths" >&2
    fi
fi

QMAKE="$(command -v qmake-qt5 2>/dev/null || command -v qmake)"
DEPLOY_LDPATH="${STAGE}:${STAGE}/db_plugins:${STAGE}/lay_plugins"
if [[ -n "${LD_LIBRARY_PATH:-}" ]]; then
    DEPLOY_LDPATH="${DEPLOY_LDPATH}:${LD_LIBRARY_PATH}"
fi
if [[ -n "$CAPNP_ROOT" && -d "$CAPNP_ROOT/lib" ]]; then
    DEPLOY_LDPATH="${CAPNP_ROOT}/lib:${DEPLOY_LDPATH}"
fi
DEPLOY_LDPATH="${DEPLOY_LDPATH}:/usr/lib64:/lib64:/usr/lib/x86_64-linux-gnu"
export LD_LIBRARY_PATH="${STAGE}/lib:${DEPLOY_LDPATH}"

patch_plugin_rpath() {
    local so="$1"
    [[ -f "$so" ]] || return 0
    command -v patchelf >/dev/null 2>&1 || return 0
    patchelf --set-rpath '$ORIGIN:$ORIGIN/..:$ORIGIN/../lib' "$so" || true
}

if command -v patchelf >/dev/null 2>&1; then
    patchelf --set-rpath '$ORIGIN:$ORIGIN/lib:$ORIGIN/db_plugins:$ORIGIN/lay_plugins' "$STAGE/klayout" || true
    patch_plugin_rpath "$STAGE/db_plugins/libmroom.so"
    patch_plugin_rpath "$STAGE/lay_plugins/libmroom_ui.so"
fi

bundle_ldd() {
    echo "Bundling Qt/runtime/Python dependencies via ldd."
    mkdir -p "$STAGE/lib"
    copy_deps() {
        local bin="$1" include_system_python="${2:-0}"
        local lib
        while IFS= read -r lib; do
            [[ -n "$lib" && -f "$lib" ]] || continue
            # System libs stay on the host — except python/capnp/kj/crypto that mroom/pya need.
            if [[ "$include_system_python" != "1" ]]; then
                case "$lib" in
                    /lib/*|/lib64/*|/usr/lib/*|/usr/lib64/*)
                        case "$(basename "$lib")" in
                            # Door#9 libpython; Door#20 libruby (ubuntu24 → 26.04 hosts).
                            libpython*|libruby*|libcapnp*|libkj*|libcrypto.so*) ;;
                            *) continue ;;
                        esac
                        ;;
                esac
            fi
            cp -Ln "$lib" "$STAGE/lib/" 2>/dev/null || cp -L "$lib" "$STAGE/lib/" || true
        done < <(ldd "$bin" 2>/dev/null | awk '/=>/ {print $3}' || true)
    }
    copy_deps "$STAGE/klayout"
    copy_deps "$STAGE/db_plugins/libmroom.so"
    copy_deps "$STAGE/lay_plugins/libmroom_ui.so"
    # Explicitly ship every libpython KLayout links (pya interpreter).
    local py
    while IFS= read -r py; do
        [[ -n "$py" && -f "$py" ]] || continue
        cp -Ln "$py" "$STAGE/lib/" 2>/dev/null || cp -L "$py" "$STAGE/lib/" || true
        echo "Bundled Python: $(basename "$py")"
    done < <(ldd "$STAGE/klayout" 2>/dev/null | awk '/libpython/ {print $3}' || true)
    # Explicitly ship libruby (rba / IHP DRC-LVS). Hosts like Ubuntu 26.04 only
    # ship Ruby 3.3 while the ubuntu24 build links libruby-3.2 (Door#20).
    local rb
    while IFS= read -r rb; do
        [[ -n "$rb" && -f "$rb" ]] || continue
        cp -Ln "$rb" "$STAGE/lib/" 2>/dev/null || cp -L "$rb" "$STAGE/lib/" || true
        # Also copy SONAME siblings next to the resolved file (libdir).
        local rbdir rbbase
        rbdir="$(dirname "$rb")"
        rbbase="$(basename "$rb" | sed -E 's/\.so\..*$/.so/')"
        local sib
        for sib in "$rbdir"/"${rbbase}"*; do
            [[ -e "$sib" ]] || continue
            cp -Ln "$sib" "$STAGE/lib/" 2>/dev/null || cp -L "$sib" "$STAGE/lib/" || true
        done
        echo "Bundled Ruby: $(basename "$rb")"
    done < <(ldd "$STAGE/klayout" 2>/dev/null | awk '/libruby/ {print $3}' || true)
    # Cap'n Proto: also chase unresolved sonames via ldconfig / CAPNP_ROOT.
    local miss
    while IFS= read -r miss; do
        [[ -n "$miss" ]] || continue
        local hit=""
        if [[ -n "$CAPNP_ROOT" && -e "$CAPNP_ROOT/lib/$miss" ]]; then
            hit="$CAPNP_ROOT/lib/$miss"
        else
            hit="$(ldconfig -p 2>/dev/null | awk -v n="$miss" '$1 == n {print $NF; exit}')"
        fi
        if [[ -n "$hit" && -f "$hit" ]]; then
            cp -Ln "$hit" "$STAGE/lib/" 2>/dev/null || cp -L "$hit" "$STAGE/lib/" || true
            echo "Bundled Cap'n Proto dep: $(basename "$hit")"
        fi
    done < <(ldd "$STAGE/db_plugins/libmroom.so" 2>/dev/null | awk '/not found/ {print $1}' || true)
    QT_PLUGINS="$(qmake -query QT_INSTALL_PLUGINS 2>/dev/null || true)"
    if [[ -n "$QT_PLUGINS" && -d "$QT_PLUGINS" ]]; then
        cp -a "$QT_PLUGINS" "$STAGE/"
    fi
}

if [[ "${BUNDLE_SKIP_LINUXDEPLOYQT:-}" == "1" ]]; then
    bundle_ldd
elif command -v linuxdeployqt >/dev/null 2>&1; then
    if ! linuxdeployqt "$STAGE/klayout" -qmake="$QMAKE" -bundle-non-qt-libs -always-overwrite; then
        echo "linuxdeployqt failed; falling back to ldd bundling." >&2
        bundle_ldd
    fi
else
    echo "WARNING: linuxdeployqt not found; copying dependencies via ldd."
    bundle_ldd
fi

cp -a "$STAGE"/. "$DIST/"

if command -v patchelf >/dev/null 2>&1; then
    patchelf --set-rpath '$ORIGIN:$ORIGIN/lib:$ORIGIN/db_plugins:$ORIGIN/lay_plugins' "$DIST/klayout" || true
    patch_plugin_rpath "$DIST/db_plugins/libmroom.so"
    patch_plugin_rpath "$DIST/lay_plugins/libmroom_ui.so"
fi

# Fail the package step if mroom still cannot resolve Cap'n Proto — Door hosts
# will otherwise show "Unable to load plugin: libmroom.so".
if [[ -f "$DIST/db_plugins/libmroom.so" ]]; then
    export LD_LIBRARY_PATH="$DIST:$DIST/lib:$DIST/db_plugins:$DIST/lay_plugins${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    missing="$(ldd "$DIST/db_plugins/libmroom.so" 2>/dev/null | awk '/not found/ {print $1}' || true)"
    if [[ -n "$missing" ]]; then
        echo "ERROR: libmroom.so has unresolved deps after packaging:" >&2
        echo "$missing" >&2
        echo "CAPNP_ROOT=${CAPNP_ROOT:-<unset>}" >&2
        ls -la "${CAPNP_ROOT:-/nonexistent}/lib" 2>&1 | head -40 >&2 || true
        exit 1
    fi
    echo "OK: libmroom.so dependencies resolved in bundle"
fi

# Ship the matching CPython stdlib (Door#9). libpython alone is not enough when
# the host has a different Python (e.g. Ubuntu 26.04 with 3.14 vs ubuntu24's 3.12).
bundle_python_home() {
    local libpy ver pybin stdlib dest platlibdir
    libpy="$(ldd "$DIST/klayout" 2>/dev/null | awk '/libpython/ {print $3; exit}' || true)"
    [[ -n "$libpy" && -f "$libpy" ]] || {
        echo "WARNING: no libpython linked — skipping PYTHONHOME bundle" >&2
        return 0
    }
    ver="$(basename "$libpy" | sed -n 's/^libpython\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')"
    [[ -n "$ver" ]] || {
        echo "WARNING: cannot parse Python version from $libpy" >&2
        return 0
    }
    pybin="python${ver}"
    command -v "$pybin" >/dev/null 2>&1 || pybin="python3"
    stdlib="$("$pybin" -c 'import sysconfig; print(sysconfig.get_path("stdlib"))' 2>/dev/null || true)"
    [[ -n "$stdlib" && -d "$stdlib" ]] || {
        echo "ERROR: cannot locate Python ${ver} stdlib (tried $pybin)" >&2
        return 1
    }
    # RHEL/Rocky libpython is built with platlibdir=lib64. PYTHONHOME=$prefix then
    # looks for $prefix/lib64/pythonX.Y — copying into lib/ alone yields
    # "No module named 'encodings'" even when encodings/ exists under lib/.
    platlibdir="$("$pybin" -c 'import sysconfig; print(sysconfig.get_config_var("platlibdir") or "lib")' 2>/dev/null || true)"
    [[ -n "$platlibdir" ]] || platlibdir="lib"
    if [[ "$stdlib" == */lib64/* ]]; then
        platlibdir="lib64"
    fi
    dest="$DIST/python/${platlibdir}/python${ver}"
    mkdir -p "$dest"
    if command -v rsync >/dev/null 2>&1; then
        rsync -a \
            --exclude='__pycache__' --exclude='*/__pycache__' \
            --exclude='test' --exclude='tests' --exclude='idle_test' \
            --exclude='config-*-tests' \
            "$stdlib/" "$dest/"
    else
        cp -a "$stdlib"/. "$dest/"
        find "$dest" -type d \( -name __pycache__ -o -name test -o -name tests -o -name idle_test \) -prune -exec rm -rf {} + 2>/dev/null || true
    fi
    [[ -d "$dest/encodings" ]] || {
        echo "ERROR: bundled Python home missing encodings/ at $dest" >&2
        return 1
    }
    # Also mirror under lib/ when platlibdir is lib64 so generic layout probes still work.
    if [[ "$platlibdir" != "lib" ]]; then
        mkdir -p "$DIST/python/lib"
        if [[ ! -e "$DIST/python/lib/python${ver}" ]]; then
            ln -s "../${platlibdir}/python${ver}" "$DIST/python/lib/python${ver}" \
              || cp -a "$dest" "$DIST/python/lib/python${ver}"
        fi
    fi
    echo "Bundled PYTHONHOME -> $DIST/python (${platlibdir}/python${ver} from $stdlib)"

    # Door #33: SG13G2 PCell Tcl callbacks need tkinter (_tkinter + Tcl/Tk).
    # Ubuntu packages tkinter separately (python3-tk); Rocky often has it with python3.
    local tk_ok=0
    if "$pybin" -c 'import tkinter, _tkinter; tkinter.Tcl()' >/dev/null 2>&1; then
      tk_ok=1
    fi
    if [[ "$tk_ok" -eq 1 ]]; then
      # Ensure tkinter package tree is present under the bundled stdlib (rsync may
      # already have copied it when present on the build host).
      if [[ ! -d "$dest/tkinter" ]]; then
        local tk_src
        tk_src="$("$pybin" -c 'import tkinter, pathlib; print(pathlib.Path(tkinter.__file__).parent)' 2>/dev/null || true)"
        if [[ -n "$tk_src" && -d "$tk_src" ]]; then
          mkdir -p "$dest/tkinter"
          if command -v rsync >/dev/null 2>&1; then
            rsync -a --exclude='__pycache__' "$tk_src/" "$dest/tkinter/"
          else
            cp -a "$tk_src"/. "$dest/tkinter/"
          fi
        fi
      fi
      # Shared libs: _tkinter*.so + libtcl/libtk (and versioned SONAMEs).
      local so
      while IFS= read -r so; do
        [[ -n "$so" && -f "$so" ]] || continue
        cp -Ln "$so" "$DIST/lib/" 2>/dev/null || cp -L "$so" "$DIST/lib/" || true
        echo "Bundled Tcl/Tk Python: $(basename "$so")"
      done < <("$pybin" - <<'PY' 2>/dev/null || true
import _tkinter, pathlib, sysconfig, glob, os
lib = pathlib.Path(sysconfig.get_config_var("LIBDIR") or "")
cands = []
try:
    cands.append(_tkinter.__file__)
except Exception:
    pass
for pat in ("_tkinter*.so*", "libtcl*.so*", "libtk*.so*", "libTix*.so*", "libBLT*.so*"):
    cands.extend(glob.glob(str(lib / pat)))
    cands.extend(glob.glob(f"/usr/lib/x86_64-linux-gnu/{pat}"))
    cands.extend(glob.glob(f"/usr/lib64/{pat}"))
for c in cands:
    if c and os.path.isfile(c):
        print(c)
PY
)
      # Tcl/Tk script libraries (init.tcl etc.) — required like Door#16.
      local tcl_root tk_root
      tcl_root="$("$pybin" -c 'import tkinter; print(tkinter.Tcl().eval("info library"))' 2>/dev/null || true)"
      tk_root="$("$pybin" -c 'import tkinter; t=tkinter.Tk(useTk=False); print(t.eval("set tk_library"))' 2>/dev/null || true)"
      if [[ -z "$tk_root" || ! -d "$tk_root" ]]; then
        tk_root="$("$pybin" -c 'import tkinter; print(getattr(tkinter,"TK_LIBRARY",""))' 2>/dev/null || true)"
      fi
      if [[ -n "$tcl_root" && -d "$tcl_root" ]]; then
        mkdir -p "$DIST/tcl/lib"
        local tcl_dest="$DIST/tcl/lib/$(basename "$tcl_root")"
        rm -rf "$tcl_dest"
        if command -v rsync >/dev/null 2>&1; then
          mkdir -p "$tcl_dest"
          rsync -a "$tcl_root/" "$tcl_dest/"
        else
          cp -a "$tcl_root" "$tcl_dest"
        fi
        echo "Bundled Tcl library -> $tcl_dest"
      fi
      # Door #43: Ubuntu _tkinter also needs libBLT (tk8.6-blt2.5). Copy every
      # non-base ldd dependency so a host without BLT can still import tkinter.
      local tkso dep
      shopt -s nullglob
      for tkso in "$DIST/lib"/_tkinter*.so* "$dest"/lib-dynload/_tkinter*.so*; do
        [[ -f "$tkso" ]] || continue
        while IFS= read -r dep; do
          [[ -n "$dep" && -f "$dep" ]] || continue
          case "$(basename "$dep")" in
            ld-linux*|libc.so*|libm.so*|libdl.so*|libpthread.so*|librt.so*|libresolv.so*|libutil.so*|libanl.so*|libgcc_s.so*|libstdc++.so*|libnsl.so*)
              continue
              ;;
          esac
          cp -Ln "$dep" "$DIST/lib/" 2>/dev/null || cp -L "$dep" "$DIST/lib/" || true
          echo "Bundled tkinter dep: $(basename "$dep")"
        done < <(ldd "$tkso" 2>/dev/null | awk '/=>/ {print $3}' || true)
      done
      shopt -u nullglob
      tkso="$(ls "$DIST/lib"/_tkinter*.so* "$dest"/lib-dynload/_tkinter*.so* 2>/dev/null | head -n1 || true)"
      if [[ -n "$tkso" && -f "$tkso" ]]; then
        # Host ld.so still searches /usr/lib, so "not found" is not enough:
        # require libBLT in the bundle whenever _tkinter links it (Door #43).
        if ldd "$tkso" 2>/dev/null | grep -q 'libBLT'; then
          if ! ls "$DIST/lib"/libBLT*.so* >/dev/null 2>&1; then
            echo "ERROR: _tkinter needs libBLT but bundle lib/ has none (Door #43)" >&2
            ldd "$tkso" >&2 || true
            exit 1
          fi
          echo "OK: bundled libBLT for _tkinter (Door #43)"
        fi
      fi
      if [[ -n "$tk_root" && -d "$tk_root" ]]; then
        mkdir -p "$DIST/tcl/lib"
        local tk_dest="$DIST/tcl/lib/$(basename "$tk_root")"
        rm -rf "$tk_dest"
        if command -v rsync >/dev/null 2>&1; then
          mkdir -p "$tk_dest"
          rsync -a "$tk_root/" "$tk_dest/"
        else
          cp -a "$tk_root" "$tk_dest"
        fi
        echo "Bundled Tk library -> $tk_dest"
      fi
    else
      echo "WARNING: build host cannot 'import tkinter' — install python3-tk (Door #33)." >&2
      echo "WARNING: SG13G2 dependent PCell parameters (cmim C→w/l) will not update in the bundle." >&2
    fi

    # Optional: psutil for PDK process detection (Door #33). Prefer env KLAYOUT=1 instead.
    if "$pybin" -c 'import psutil' >/dev/null 2>&1; then
      local psutil_src site_dest
      psutil_src="$("$pybin" -c 'import psutil, pathlib; print(pathlib.Path(psutil.__file__).parent)' 2>/dev/null || true)"
      if [[ -n "$psutil_src" && -d "$psutil_src" ]]; then
        site_dest="$dest/site-packages"
        mkdir -p "$site_dest"
        if command -v rsync >/dev/null 2>&1; then
          rsync -a --exclude='__pycache__' "$psutil_src" "$site_dest/"
        else
          cp -a "$psutil_src" "$site_dest/"
        fi
        echo "Bundled psutil -> $site_dest/psutil"
      fi
    else
      echo "NOTE: psutil not on build host — klayout-run.sh sets KLAYOUT=1 for PDK PCells (Door #33)."
    fi
}
bundle_python_home

# Ship Ruby stdlib matching linked libruby (Door#20). libruby alone starts
# KLayout; DRC/LVS / Macro.run need rubylibdir + rubyarchdir on RUBYLIB.
bundle_ruby_home() {
    local librb ver major minor rubylib rubyarch dest_lib dest_arch
    librb="$(ldd "$DIST/klayout" 2>/dev/null | awk '/libruby/ {print $3; exit}' || true)"
    if [[ -z "$librb" || ! -f "$librb" ]]; then
        # After copy into DIST/lib, ldd may resolve there.
        librb="$(ls "$DIST/lib"/libruby*.so* 2>/dev/null | head -n1 || true)"
    fi
    [[ -n "$librb" && -f "$librb" ]] || {
        echo "WARNING: no libruby linked — skipping Ruby stdlib bundle" >&2
        return 0
    }
    # libruby-3.2.so.3.2.3 / libruby.so.3.2.0 → 3.2
    ver="$(basename "$librb" | sed -nE 's/^libruby-?([0-9]+\.[0-9]+).*/\1/p')"
    [[ -n "$ver" ]] || ver="$(basename "$librb" | sed -nE 's/^libruby\.so\.([0-9]+\.[0-9]+).*/\1/p')"
    [[ -n "$ver" ]] || {
        echo "WARNING: cannot parse Ruby version from $librb" >&2
        return 0
    }
    major="${ver%%.*}"
    minor="${ver#*.}"
    minor="${minor%%.*}"
    rubylib=""
    rubyarch=""
    if command -v "ruby${major}.${minor}" >/dev/null 2>&1; then
        rubylib="$("ruby${major}.${minor}" -rrbconfig -e 'print RbConfig::CONFIG["rubylibdir"]' 2>/dev/null || true)"
        rubyarch="$("ruby${major}.${minor}" -rrbconfig -e 'print RbConfig::CONFIG["rubyarchdir"]' 2>/dev/null || true)"
    fi
    if [[ -z "$rubylib" ]] && command -v ruby >/dev/null 2>&1; then
        rubylib="$(ruby -rrbconfig -e 'print RbConfig::CONFIG["rubylibdir"]' 2>/dev/null || true)"
        rubyarch="$(ruby -rrbconfig -e 'print RbConfig::CONFIG["rubyarchdir"]' 2>/dev/null || true)"
    fi
    [[ -n "$rubylib" && -d "$rubylib" ]] || {
        for cand in \
            "/usr/lib/ruby/${ver}.0" \
            "/usr/lib/ruby/${ver}" \
            "/usr/lib64/ruby/${ver}.0"; do
            if [[ -d "$cand" ]]; then
                rubylib="$cand"
                break
            fi
        done
    }
    [[ -n "$rubyarch" && -d "$rubyarch" ]] || {
        for cand in \
            "/usr/lib/x86_64-linux-gnu/ruby/${ver}.0" \
            "/usr/lib64/ruby/${ver}.0" \
            "/usr/lib/ruby/${ver}.0/x86_64-linux"; do
            if [[ -d "$cand" ]]; then
                rubyarch="$cand"
                break
            fi
        done
    }
    [[ -n "$rubylib" && -d "$rubylib" ]] || {
        echo "WARNING: Ruby ${ver} stdlib not found — macros may need host Ruby" >&2
        return 0
    }
    dest_lib="$DIST/ruby/lib/ruby/$(basename "$rubylib")"
    mkdir -p "$(dirname "$dest_lib")"
    rm -rf "$dest_lib"
    if command -v rsync >/dev/null 2>&1; then
        mkdir -p "$dest_lib"
        rsync -a "$rubylib/" "$dest_lib/"
    else
        cp -a "$rubylib" "$dest_lib"
    fi
    if [[ -n "$rubyarch" && -d "$rubyarch" ]]; then
        # Ubuntu: /usr/lib/x86_64-linux-gnu/ruby/3.2.0 → ruby/lib/x86_64-linux-gnu/ruby/3.2.0
        local triplet
        triplet="$(basename "$(dirname "$(dirname "$rubyarch")")")"
        dest_arch="$DIST/ruby/lib/${triplet}/ruby/$(basename "$rubyarch")"
        mkdir -p "$(dirname "$dest_arch")"
        rm -rf "$dest_arch"
        if command -v rsync >/dev/null 2>&1; then
            mkdir -p "$dest_arch"
            rsync -a "$rubyarch/" "$dest_arch/"
        else
            cp -a "$rubyarch" "$dest_arch"
        fi
        echo "Bundled Ruby archlib -> $dest_arch"
    fi
    # Ensure libruby is under DIST/lib even if linuxdeployqt skipped it.
    cp -Ln "$librb" "$DIST/lib/" 2>/dev/null || cp -L "$librb" "$DIST/lib/" || true
    local rbdir rbbase sib
    rbdir="$(dirname "$librb")"
    rbbase="$(basename "$librb" | sed -E 's/\.so\..*$/.so/')"
    for sib in "$rbdir"/"${rbbase}"*; do
        [[ -e "$sib" ]] || continue
        cp -Ln "$sib" "$DIST/lib/" 2>/dev/null || cp -L "$sib" "$DIST/lib/" || true
    done
    echo "Bundled Ruby home -> $DIST/ruby (stdlib from $rubylib)"
}
bundle_ruby_home

cat >"$DIST/klayout-run.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# Resolve symlinks so DIR is the real bundle even when invoked via <prefix>/bin/klayout.
_src="${BASH_SOURCE[0]}"
while [[ -L "$_src" ]]; do
  _dir="$(cd -P "$(dirname "$_src")" && pwd)"
  _src="$(readlink "$_src")"
  [[ "$_src" != /* ]] && _src="$_dir/$_src"
done
DIR="$(cd -P "$(dirname "$_src")" && pwd)"
# $DIR first: libklayout_*.so and plugins live next to the binary, not only in lib/.
export LD_LIBRARY_PATH="$DIR:$DIR/lib:$DIR/db_plugins:$DIR/lay_plugins${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export QT_PLUGIN_PATH="$DIR/plugins${QT_PLUGIN_PATH:+:$QT_PLUGIN_PATH}"
# Bundled CPython stdlib (libpython alone is not enough on hosts with another Python).
if [[ -d "$DIR/python" ]]; then
  export KLAYOUT_PYTHONHOME="$DIR/python"
fi
# pymod/pya is required for `import pya` (Door -rr macros).
if [[ -d "$DIR/pymod" ]]; then
  export PYTHONPATH="$DIR/pymod${PYTHONPATH:+:$PYTHONPATH}"
fi
# Bundled Ruby stdlib for rba / IHP DRC-LVS (Door#20). Prefer bundle over host.
if [[ -z "${RUBYLIB:-}" && -d "$DIR/ruby/lib" ]]; then
  _rl=""
  for _d in "$DIR/ruby/lib/ruby"/[0-9]* "$DIR/ruby/lib"/*/ruby/[0-9]*; do
    [[ -d "$_d" ]] || continue
    _rl="${_rl:+$_rl:}$_d"
  done
  [[ -n "$_rl" ]] && export RUBYLIB="$_rl"
  unset _rl _d
fi
# Door #33: PDK PCells treat KLAYOUT=1 as "running under KLayout" (avoids needing psutil).
export KLAYOUT="${KLAYOUT:-1}"
# Tcl/Tk script dirs for bundled tkinter (Door #33).
if [[ -d "$DIR/tcl/lib" ]]; then
  for _tcl in "$DIR/tcl/lib"/tcl[0-9]*; do
    [[ -d "$_tcl" ]] || continue
    export TCL_LIBRARY="$_tcl"
    break
  done
  for _tk in "$DIR/tcl/lib"/tk[0-9]*; do
    [[ -d "$_tk" ]] || continue
    export TK_LIBRARY="$_tk"
    break
  done
  unset _tcl _tk
fi
cd "$DIR"
exec "$DIR/klayout" "$@"
EOF
chmod +x "$DIST/klayout-run.sh"

# Door#9: require encodings/ + live `klayout -b -r` via KLAYOUT_PYTHONHOME.
bash "$(dirname "$0")/verify_klayout_python_home.sh" "$DIST"

# Door #33: soft-check tkinter (warn only — CI hosts without python3-tk still package).
if [[ -x "$DIST/klayout-run.sh" ]]; then
  _tk_smoke="$(mktemp --suffix=.py)"
  cat >"$_tk_smoke" <<'PY'
import sys
try:
    import tkinter
    tkinter.Tcl()
    print("tkinter-ok")
except Exception as e:
    print("tkinter-missing:", e)
    sys.exit(0)  # soft: packaging may warn above
PY
  if env -u PYTHONHOME KLAYOUT=1 "$DIST/klayout-run.sh" -b -r "$_tk_smoke" 2>/dev/null | grep -q 'tkinter-ok'; then
    echo "OK: bundled tkinter imports in klayout-run.sh (Door #33)"
  else
    echo "WARNING: tkinter not available in bundle smoke (install python3-tk on build host — Door #33)" >&2
  fi
  # Door #43: host BLT must not hide a missing bundle libBLT; PYTHONHOME must
  # not leak into child python3 (Ubuntu 26.04 host Python != bundle 3.12).
  if ls "$DIST/lib"/_tkinter*.so* >/dev/null 2>&1 || ls "$DIST"/python/*/python*/lib-dynload/_tkinter*.so* >/dev/null 2>&1; then
    _tkso="$(ls "$DIST/lib"/_tkinter*.so* "$DIST"/python/*/python*/lib-dynload/_tkinter*.so* 2>/dev/null | head -n1 || true)"
    if [[ -n "$_tkso" ]] && ldd "$_tkso" 2>/dev/null | grep -q 'libBLT'; then
      if ! ls "$DIST/lib"/libBLT*.so* >/dev/null 2>&1; then
        echo "ERROR: bundled _tkinter needs libBLT in lib/ (Door #43)" >&2
        exit 1
      fi
    fi
  fi
  rm -f "$_tk_smoke"
fi

# Door#20: libruby must be in the bundle (ubuntu24 artifact on Ubuntu 26.04).
if ldd "$DIST/klayout" 2>/dev/null | grep -q libruby; then
  if ! ls "$DIST/lib"/libruby*.so* >/dev/null 2>&1; then
    echo "ERROR: klayout links libruby but bundle lib/ has no libruby*.so* (Door#20)" >&2
    ldd "$DIST/klayout" 2>/dev/null | grep libruby >&2 || true
    exit 1
  fi
  echo "OK: bundled libruby present under lib/"
fi

cat >"$DIST/BUNDLE.txt" <<EOF
KLayout + ROOM (mroom) portable bundle ($BUNDLE_LABEL)
Built: $(date -u +%Y-%m-%dT%H:%M:%SZ)

Run: ./klayout-run.sh [file.layout.room]

Requires: Linux x86_64 with glibc 2.28+ (RHEL 8 / Rocky Linux 8 / AlmaLinux 8).
Includes mroom streamer for .room / *.layout.room files.
Includes Python (pya) for Door macros (-rr); pymod/ is on PYTHONPATH.
Includes a portable CPython stdlib under python/ (KLAYOUT_PYTHONHOME) so scripts
work on hosts whose system Python version differs (e.g. Ubuntu 26.04).
Includes libruby + Ruby stdlib under ruby/ (RUBYLIB) so DRC/LVS macros work on
hosts whose system Ruby SONAME differs (e.g. Ubuntu 26.04 with Ruby 3.3).
Sets KLAYOUT=1 for SG13G2 PCells; bundles tkinter/Tcl/Tk/BLT when the build host
has python3-tk (Door #33/#43 — dependent PCell parameters such as cmim C→w/l).
EOF

rm -rf "$STAGE"
tar -C "$ROOT" -czf "$OUT_TAR" "$(basename "$DIST")"
echo "Created $OUT_TAR"
