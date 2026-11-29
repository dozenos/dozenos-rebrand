#!/usr/bin/env bash
#
# Test for ../release/build-linux-kernel-with-vpp.sh. python3, sudo, apt-get
# and apt-cache are PATH stubs; dpkg-deb and make-ephemeral-apt-repo.sh are
# real. Network-free. No `set -e`: the runner tallies pass/fail itself.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TOOLKIT=$(dirname "$HERE")
SCRIPT="$TOOLKIT/release/build-linux-kernel-with-vpp.sh"

pass=0
fail=0
ok()  { printf '  PASS: %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL: %s\n' "$1"; fail=$((fail + 1)); }

for tool in dpkg-deb dpkg-scanpackages apt-ftparchive; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "SKIP: $tool not available"
    exit 0
  fi
done

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
VPP_VERSION="25.10.0-65~dozenos20261019233412.0bfffcb0f"
VYOS_VERSION="25.10.0-65~vyos20261019233412.341253713"
ARCH=$(dpkg --print-architecture)

STUBS="$WORK/stubs"
mkdir -p "$STUBS"
cat > "$STUBS/python3" <<'EOF'
#!/usr/bin/env bash
mkdeb() {
  local d; d=$(mktemp -d)
  mkdir -p "$d/DEBIAN"
  printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: t <t@example.invalid>\nDescription: t\n' \
    "$1" "$2" "$FAKE_ARCH" > "$d/DEBIAN/control"
  dpkg-deb --build "$d" "$3/${1}_${2}_${FAKE_ARCH}.deb" >/dev/null
  rm -rf "$d"
}
case "$(basename "$PWD")" in
  vpp)
    [ -n "${FAKE_VPP_FAIL:-}" ] && { echo "Failed to build package vpp: boom"; exit 0; }
    mkdir -p vpp/build-root
    for p in vpp vpp-dev libvppinfra libvppinfra-dev python3-vpp-api; do
      [ "$p" = "${FAKE_VPP_SKIP:-}" ] && continue
      mkdeb "$p" "$FAKE_VPP_VERSION" .
    done
    cp ./*.deb vpp/build-root/
    ;;
  linux-kernel)
    mkdeb linux-image-test 6.18.65-1 .
    mkdir -p vpp-sysroot/debs
    cp ../vpp/vpp-dev_*.deb vpp-sysroot/debs/
    ;;
esac
EOF
cat > "$STUBS/sudo" <<'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
cat > "$STUBS/apt-get" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$STUBS/apt-cache" <<'EOF'
#!/usr/bin/env bash
pkg="$2"
if [ -n "${FAKE_CANDIDATE_OVERRIDE:-}" ] && [ "$pkg" = "vpp-dev" ]; then
  cand="$FAKE_CANDIDATE_OVERRIDE"
elif grep -qsF packages.vyos.net "$DOZENOS_APT_SOURCES_DIR"/*.list; then
  cand="$FAKE_VYOS_VERSION"
elif grep -qsF "file:" "$DOZENOS_APT_SOURCES_DIR/dozenos-vpp.list"; then
  cand="$FAKE_VPP_VERSION"
else
  cand=""
fi
printf '%s:\n  Installed: (none)\n  Candidate: %s\n' "$pkg" "$cand"
EOF
chmod +x "$STUBS"/*

# run_case <label> [VAR=value ...]: prints "<exit> <out-file>"
run_case() {
  local label="$1"; shift
  local root="$WORK/$label"
  rm -rf "$root"
  mkdir -p "$root/scripts/package-build/vpp" "$root/scripts/package-build/linux-kernel" \
    "$root/apt/sources.list.d"
  echo "deb https://packages.vyos.net/repositories/rolling rolling main" > "$root/apt/sources.list.d/vyos-dev.list"
  echo "deb http://deb.debian.org/debian bookworm main" > "$root/apt/sources.list.d/debian.list"
  [ -n "${SEED_SOURCES_LIST:-}" ] && echo "$SEED_SOURCES_LIST" > "$root/apt/sources.list"
  (cd "$root" && env PATH="$STUBS:$PATH" FAKE_ARCH="$ARCH" FAKE_VPP_VERSION="$VPP_VERSION" \
     FAKE_VYOS_VERSION="$VYOS_VERSION" \
     DOZENOS_APT_SOURCES_DIR="$root/apt/sources.list.d" DOZENOS_VPP_WORK="$root/work" \
     "$@" "$SCRIPT" >"$root/out.log" 2>&1)
  echo "$? $root"
}

echo "== success path =="
read -r rc root < <(run_case ok)
if [ "$rc" -eq 0 ]; then ok "exits 0"; else bad "exits $rc: $(tail -3 "$root/out.log")"; fi
if grep -q "^deb \[trusted=yes\] file:$root/work/repo rolling main$" "$root/apt/sources.list.d/dozenos-vpp.list"; then
  ok "local apt source written"
else
  bad "local apt source line missing: $(cat "$root/apt/sources.list.d/dozenos-vpp.list" 2>/dev/null)"
fi
if [ ! -e "$root/apt/sources.list.d/vyos-dev.list" ] && [ -e "$root/apt/sources.list.d/vyos-dev.list.disabled" ] \
   && [ -e "$root/apt/sources.list.d/debian.list" ]; then
  ok "packages.vyos.net source disabled, other sources kept"
else
  bad "apt sources after run: $(ls "$root/apt/sources.list.d")"
fi
if dpkg --compare-versions "$VYOS_VERSION" gt "$VPP_VERSION"; then
  ok "fixture keeps the real order: upstream ~vyos sorts above local ~dozenos"
else
  bad "fixture version order changed"
fi
n=$(find "$root/scripts/package-build/linux-kernel" -maxdepth 1 -name 'vpp-dev_*.deb' | wc -l)
if [ "$n" -eq 1 ]; then ok "vpp-dev shipped exactly once in linux-kernel/"; else bad "vpp-dev count in linux-kernel/: $n"; fi
n=$(find "$root/scripts/package-build/linux-kernel" -maxdepth 1 -name '*.deb' | wc -l)
if [ "$n" -eq 6 ]; then ok "linux-kernel/ holds kernel + 5 vpp .debs"; else bad "linux-kernel/ top-level .deb count: $n"; fi

echo "== Candidate mismatch =="
read -r rc root < <(run_case mismatch FAKE_CANDIDATE_OVERRIDE="25.10.0-66~vyos20261201000000.abcdef012")
if [ "$rc" -ne 0 ]; then ok "fails"; else bad "did not fail"; fi
if grep -qF "E: build-linux-kernel-with-vpp: vpp-dev apt Candidate is '25.10.0-66~vyos20261201000000.abcdef012', local build is '$VPP_VERSION'" "$root/out.log"; then
  ok "error shows both versions"
else
  bad "missing two-version error: $(grep '^E:' "$root/out.log")"
fi
if find "$root/scripts/package-build/linux-kernel" -name 'linux-image-*' | grep -q .; then
  bad "linux-kernel was built after a mismatch"
else
  ok "linux-kernel not built after a mismatch"
fi

echo "== packages.vyos.net in sources.list =="
read -r rc root < <(SEED_SOURCES_LIST="deb https://packages.vyos.net/repositories/rolling rolling main" run_case srclist)
if [ "$rc" -ne 0 ] && grep -qF "sources.list names packages.vyos.net -- cannot disable it safely" "$root/out.log"; then
  ok "fails when sources.list names packages.vyos.net"
else
  bad "rc=$rc: $(grep '^E:' "$root/out.log")"
fi

echo "== missing local .deb =="
read -r rc root < <(run_case missing FAKE_VPP_SKIP=libvppinfra-dev)
if [ "$rc" -ne 0 ] && grep -qF "expected exactly one locally built libvppinfra-dev_*.deb" "$root/out.log"; then
  ok "fails on a missing libvppinfra-dev"
else
  bad "rc=$rc: $(grep '^E:' "$root/out.log")"
fi

echo "== vpp build failure =="
read -r rc root < <(run_case vppfail FAKE_VPP_FAIL=1)
if [ "$rc" -ne 0 ] && grep -qF "vpp build failed" "$root/out.log"; then
  ok "fails on 'Failed to build package' from the vpp build"
else
  bad "rc=$rc: $(grep '^E:' "$root/out.log")"
fi

if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck "${BASH_SOURCE[0]}" "$SCRIPT"; then ok "shellcheck-clean"; else bad "shellcheck findings"; fi
fi

echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
