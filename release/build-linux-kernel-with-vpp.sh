#!/usr/bin/env bash
# build-linux-kernel-with-vpp.sh -- build the linux-kernel unit, vpp included.
# Runs inside the package-build container, from the dozenos-build root.
#
# Upstream builds accel-ppp-ng (a linux-kernel block) against the vpp-dev in
# its APT repository (build-accel-ppp-ng.sh, apt Candidate). DozenOS has no
# such repository, so this script:
#   1. builds the vpp recipe,
#   2. serves those .debs as a local apt source and disables every apt
#      source that names packages.vyos.net (its vpp sorts higher:
#      ~vyos > ~dozenos),
#   3. fails unless apt resolves every vpp package build-accel-ppp-ng.sh
#      downloads to exactly that build,
#   4. builds the kernel family,
#   5. ships the vpp .debs once, in the linux-kernel output dir.
#
# Usage: build-linux-kernel-with-vpp.sh
set -euo pipefail

VPP_PACKAGES=(vpp vpp-dev libvppinfra libvppinfra-dev)
APT_SOURCES_DIR="${DOZENOS_APT_SOURCES_DIR:-/etc/apt/sources.list.d}"
SOURCES_LIST="$APT_SOURCES_DIR/dozenos-vpp.list"
UPSTREAM_REPO_HOST=packages.vyos.net
WORK="${DOZENOS_VPP_WORK:-/tmp/dozenos-vpp}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB=scripts/package-build

die() { echo "E: build-linux-kernel-with-vpp: $*" >&2; exit 1; }

[ $# -eq 0 ] || die "usage: build-linux-kernel-with-vpp.sh (no arguments)"
[ -d "$PB/vpp" ] && [ -d "$PB/linux-kernel" ] \
  || die "run from the dozenos-build root ($PB/vpp and $PB/linux-kernel missing)"

# build.py prints "Failed to build package" for a failed block and still
# exits 0, so the log is scanned as well as the exit status.
run_build() {
  local dir="$1" log status
  log="$(mktemp)"
  set +e
  (cd "$PB/$dir" && python3 build.py) 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}
  set -e
  if grep -qE 'Failed to build package [^ ]+: |Error copying packages: ' "$log"; then
    rm -f "$log"
    die "$dir build failed (see the 'Failed to build package' line above)"
  fi
  rm -f "$log"
  [ "$status" -eq 0 ] || die "$dir build.py exited with status $status"
}

echo "I: build-linux-kernel-with-vpp: step 1/5 -- build vpp"
run_build vpp

rm -rf "$WORK"
mkdir -p "$WORK/debs"
find "$PB/vpp" -maxdepth 1 -type f -name '*.deb' -exec cp -t "$WORK/debs" {} +

declare -A want
for p in "${VPP_PACKAGES[@]}"; do
  mapfile -t found < <(find "$WORK/debs" -maxdepth 1 -type f -name "${p}_*.deb" | sort)
  [ "${#found[@]}" -eq 1 ] \
    || die "expected exactly one locally built ${p}_*.deb in $PB/vpp, found ${#found[@]}"
  want[$p]="$(dpkg-deb -f "${found[0]}" Version)"
  [ -n "${want[$p]}" ] || die "cannot read the Version of ${found[0]}"
done

echo "I: build-linux-kernel-with-vpp: step 2/5 -- local apt source for the vpp .debs"
"$HERE/make-ephemeral-apt-repo.sh" "$WORK/debs" "$WORK/repo" \
  --arch "$(dpkg --print-architecture)" >/dev/null
while IFS= read -r src; do
  echo "I: build-linux-kernel-with-vpp: disabling apt source $src ($UPSTREAM_REPO_HOST)"
  sudo mv "$src" "$src.disabled"
done < <(grep -lF "$UPSTREAM_REPO_HOST" "$APT_SOURCES_DIR"/*.list "$APT_SOURCES_DIR"/*.sources 2>/dev/null || true)
if grep -sF "$UPSTREAM_REPO_HOST" "$(dirname "$APT_SOURCES_DIR")/sources.list" | grep -qv '^[[:space:]]*#'; then
  die "$(dirname "$APT_SOURCES_DIR")/sources.list names $UPSTREAM_REPO_HOST -- cannot disable it safely"
fi
printf 'deb [trusted=yes] file:%s rolling main\n' "$WORK/repo" | sudo tee "$SOURCES_LIST" >/dev/null
sudo apt-get update

echo "I: build-linux-kernel-with-vpp: step 3/5 -- apt Candidate check"
mismatch=0
for p in "${VPP_PACKAGES[@]}"; do
  candidate="$(apt-cache policy "$p" | awk '/Candidate:/ {print $2}')"
  if [ "$candidate" = "${want[$p]}" ]; then
    echo "I: build-linux-kernel-with-vpp: $p Candidate ${want[$p]} is the local build"
  else
    echo "E: build-linux-kernel-with-vpp: $p apt Candidate is '${candidate:-(none)}', local build is '${want[$p]}'" >&2
    mismatch=1
  fi
done
[ "$mismatch" -eq 0 ] \
  || die "apt does not resolve the vpp packages to the local build -- refusing to build accel-ppp-ng against another vpp"

echo "I: build-linux-kernel-with-vpp: step 4/5 -- build linux-kernel"
run_build linux-kernel

echo "I: build-linux-kernel-with-vpp: step 5/5 -- ship the vpp .debs with linux-kernel"
for deb in "$WORK"/debs/*.deb; do
  dest="$PB/linux-kernel/$(basename "$deb")"
  [ ! -e "$dest" ] || die "$dest already exists -- refusing to ship a second copy of it"
  cp "$deb" "$dest"
done
