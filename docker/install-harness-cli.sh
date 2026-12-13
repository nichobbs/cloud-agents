#!/usr/bin/env bash
# install-harness-cli.sh: installs the newest release of a harness CLI or of uv
# that is at least HARNESS_CLI_MIN_AGE_DAYS old (default 7), verified with
# check-harness-cli.sh, falling back to the last release known to work when
# that release fails the check.
#
# Usage: install-harness-cli.sh [--prefix DIR] [--latest-json FILE] TOOL
#        install-harness-cli.sh --package TOOL | --fallback TOOL
#        install-harness-cli.sh --print-pin antigravity
#   TOOL           claude | codex | gemini | opencode | antigravity | uv
#   --prefix DIR   npm install prefix (default: npm's global prefix). Ignored
#                  for uv, which installs into UV_INSTALL_DIR. For antigravity
#                  the binary goes to DIR/bin/agy (default /usr/local/bin/agy).
#   --latest-json  the npm registry's `latest` metadata for the package (for
#                  uv, its installer script), which the Dockerfiles ADD so that
#                  Docker reruns the install layer when a new version is
#                  published. With HARNESS_CLI_MIN_AGE_DAYS=0 its version is
#                  installed directly; otherwise it only triggers the rerun.
#   --package / --fallback  print TOOL's package name / known-good version.
#   --print-pin antigravity  print a new docker/antigravity-cli.pin from the
#                  vendor's current manifests (the review step of a bump).
#   --verify-pin antigravity  download EVERY archive the pin names (all four
#                  platforms, not only this host's), check each SHA-512 and
#                  that it holds exactly one member named antigravity, and,
#                  where the vendor manifest still names the pinned version,
#                  that the manifest agrees. No image build, no root. A
#                  manifest that has moved on is reported, not an error: the
#                  pinned archives are what the images install.
#
# antigravity is the genuine Antigravity CLI (`agy`), a closed binary that is
# NOT on npm (the npm name `antigravity-cli` is a third-party placeholder:
# never install it). It is installed from the vendor's per-platform manifest
# at a PINNED version (docker/antigravity-cli.pin), not the newest release:
# the manifest carries no publish date, so the HARNESS_CLI_MIN_AGE_DAYS
# cool-down cannot apply, and a deliberate bump of the pin file (reviewed
# diff, image build, entrypoint tests) is the equivalent. The vendor's own
# install.sh is read, never executed: it ends by running `agy install`, which
# edits shell profiles. The SHA-512 of the download is always verified.
#
# Used by every runner image at build time and by delegate-task.sh for workers
# it installs on demand.
#
# Why a fallback rather than a failed build: Coolify builds all five runner
# images in one `docker compose build`, so one broken image would also block
# the API and frontend deploy (deploy/docker-compose.coolify.yml). A release
# that fails the check instead produces a loud warning and the known-good
# version. Bump a FALLBACK version once a newer release has passed the check.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check="$here/check-harness-cli.sh"
[ -x "$check" ] || check="$(command -v check-harness-cli.sh)"
prefix=""
latest_json=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --prefix) prefix="$2"; shift 2 ;;
    --latest-json) latest_json="$2"; shift 2 ;;
    *) break ;;
  esac
done
tool="${1:-}"

# package TOOL / fallback TOOL
package() {
  case "$1" in
    claude)   echo "@anthropic-ai/claude-code" ;;
    codex)    echo "@openai/codex" ;;
    gemini)   echo "@google/gemini-cli" ;;
    opencode) echo "opencode-ai" ;;
    uv)       echo "uv" ;;
    # antigravity is deliberately absent: it is not an npm package.
    *) return 1 ;;
  esac
}
# The antigravity pin file: `version X.Y.Z` and one `PLATFORM SHA512 URL` line
# per platform, all from the vendor's manifests (see --print-pin).
agy_pin_file() { echo "${AGY_PIN_FILE:-$here/antigravity-cli.pin}"; }
agy_pin_version() { awk '$1 == "version" {print $2; exit}' "$(agy_pin_file)"; }
fallback() {
  case "$1" in
    claude)   echo "2.1.304" ;;
    codex)    echo "0.145.0" ;;
    gemini)   echo "0.51.0" ;;
    opencode) echo "1.18.4" ;;
    uv)       echo "0.12.0" ;;
    antigravity) agy_pin_version ;;
  esac
}

case "$tool" in
  --package)  package "${2:-}"; exit ;;
  --fallback) fallback "${2:-}"; exit ;;
esac
AGY_MANIFEST_BASE_URL="${AGY_MANIFEST_BASE_URL:-https://antigravity-cli-auto-updater-974169037036.us-central1.run.app}"
AGY_PLATFORMS="linux_amd64 linux_arm64 linux_amd64_musl linux_arm64_musl"

agy_platform() {
  if [ -n "${AGY_PLATFORM:-}" ]; then echo "$AGY_PLATFORM"; return; fi
  [ "$(uname -s)" = Linux ] || { echo "install-harness-cli: antigravity: Linux only here, not $(uname -s)" >&2; return 1; }
  local arch libc=""
  case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) echo "install-harness-cli: antigravity: unsupported architecture $(uname -m)" >&2; return 1 ;;
  esac
  # The same musl test as the vendor's install.sh.
  if [ -f /lib/libc.musl-x86_64.so.1 ] || [ -f /lib/libc.musl-aarch64.so.1 ] || ldd /bin/ls 2>&1 | grep -q musl; then
    libc=_musl
  fi
  echo "linux_${arch}${libc}"
}

# agy_fetch URL [OUT]: a bounded, retried download (stdout when OUT is omitted).
agy_fetch() {
  local url="$1" out="${2:-}"
  if [ -n "$out" ]; then
    curl -fsSL --connect-timeout 10 --max-time 600 --retry 3 --retry-delay 3 -o "$out" "$url"
  else
    curl -fsSL --connect-timeout 10 --max-time 60 --retry 3 --retry-delay 3 "$url"
  fi
}

# agy_manifest PLATFORM: the vendor manifest JSON, only when it is well formed
# and names a download under the vendor's own storage path. Fails otherwise.
agy_manifest() {
  local json
  json="$(agy_fetch "$AGY_MANIFEST_BASE_URL/manifests/$1.json")" || return 1
  jq -e --arg files "${AGY_ALLOW_FILE_URLS:-0}" \
    '(.version | type == "string" and test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
     and (.sha512 | type == "string" and test("^[0-9a-f]{128}$"))
     and (.url | type == "string"
          and (startswith("https://storage.googleapis.com/antigravity-public/")
               or ($files == "1" and startswith("file://"))))' \
    <<< "$json" > /dev/null || return 1
  printf '%s\n' "$json"
}

if [ "${1:-}" = --print-pin ]; then
  [ "${2:-}" = antigravity ] || { echo "usage: install-harness-cli.sh --print-pin antigravity" >&2; exit 2; }
  version=""; lines=""
  for platform in $AGY_PLATFORMS; do
    m="$(agy_manifest "$platform")" || { echo "install-harness-cli: no valid manifest for $platform" >&2; exit 1; }
    v="$(jq -r .version <<< "$m")"
    [ -z "$version" ] || [ "$version" = "$v" ] || { echo "install-harness-cli: platforms disagree on the version ($version, $v)" >&2; exit 1; }
    version="$v"
    lines="$lines$platform $(jq -r '.sha512 + " " + .url' <<< "$m")"$'\n'
  done
  printf 'version %s\n%s' "$version" "$lines"
  exit 0
fi

if [ "${1:-}" = --verify-pin ]; then
  [ "${2:-}" = antigravity ] || { echo "usage: install-harness-cli.sh --verify-pin antigravity" >&2; exit 2; }
  pin="$(agy_pin_file)"
  [ -f "$pin" ] || { echo "install-harness-cli: antigravity: pin file $pin not found" >&2; exit 1; }
  pv="$(agy_pin_version)"
  vdir="$(mktemp -d)"; bad=0
  for platform in $AGY_PLATFORMS; do
    want_sha=""; want_url=""
    read -r want_sha want_url < <(awk -v p="$platform" '$1 == p {print $2, $3; exit}' "$pin") || true
    if [ -z "${want_sha:-}" ] || [ -z "${want_url:-}" ]; then
      echo "verify-pin: $platform: no pin line" >&2; bad=1; continue
    fi
    if ! agy_fetch "$want_url" "$vdir/$platform.tgz"; then
      echo "verify-pin: $platform: download failed ($want_url)" >&2; bad=1; continue
    fi
    got="$(sha512sum "$vdir/$platform.tgz" | cut -d' ' -f1)"
    if [ "$got" != "$want_sha" ]; then
      echo "verify-pin: $platform: SHA-512 MISMATCH (pin $want_sha, download $got)" >&2; bad=1; continue
    fi
    if [ "$(tar -tzf "$vdir/$platform.tgz" | sed 's#^\./##')" != antigravity ]; then
      echo "verify-pin: $platform: archive does not hold exactly one file named antigravity" >&2; bad=1; continue
    fi
    echo "verify-pin: $platform: download matches the pin ($pv)"
    if m="$(agy_manifest "$platform" 2> /dev/null)"; then
      mv="$(jq -r .version <<< "$m")"
      if [ "$mv" != "$pv" ]; then
        echo "verify-pin: $platform: vendor manifest is at $mv (pin $pv); pinned archive still verified"
      elif [ "$(jq -r .sha512 <<< "$m")" != "$want_sha" ] || [ "$(jq -r .url <<< "$m")" != "$want_url" ]; then
        echo "verify-pin: $platform: manifest names $pv with a different download or SHA-512" >&2; bad=1
      else
        echo "verify-pin: $platform: manifest agrees"
      fi
    else
      echo "verify-pin: $platform: WARNING: vendor manifest unreadable; the download check above still holds"
    fi
    rm -f "$vdir/$platform.tgz"
  done
  rm -rf "$vdir"
  exit "$bad"
fi

install_antigravity() {
  local pin platform want_version want_sha want_url m="" mv="" ms="" mu=""
  pin="$(agy_pin_file)"
  [ -f "$pin" ] || { echo "install-harness-cli: antigravity: pin file $pin not found" >&2; return 1; }
  platform="$(agy_platform)" || return 1
  want_version="$(agy_pin_version)"
  read -r want_sha want_url < <(awk -v p="$platform" '$1 == p {print $2, $3; exit}' "$pin") || true
  if [ -z "${want_version:-}" ] || [ -z "${want_sha:-}" ] || [ -z "${want_url:-}" ]; then
    echo "install-harness-cli: antigravity: $pin has no pin for $platform" >&2; return 1
  fi
  # The vendor manifest is advisory for a pinned install: it tells us whether
  # the vendor has moved on, and whether it changed bytes under our version.
  if m="$(agy_manifest "$platform" 2> /dev/null)"; then
    mv="$(jq -r .version <<< "$m")"; ms="$(jq -r .sha512 <<< "$m")"; mu="$(jq -r .url <<< "$m")"
    if [ "$mv" = "$want_version" ]; then
      if [ "$ms" != "$want_sha" ] || [ "$mu" != "$want_url" ]; then
        echo "install-harness-cli: antigravity: the vendor manifest names $mv with a different download or SHA-512 than the pin; refusing. Review it and bump deliberately (--print-pin antigravity)." >&2
        return 1
      fi
    else
      echo "install-harness-cli: antigravity: the vendor manifest is at $mv; installing the pinned $want_version (bump docker/antigravity-cli.pin deliberately)" >&2
    fi
  else
    echo "install-harness-cli: WARNING: could not read the vendor manifest for $platform; installing the pinned $want_version" >&2
  fi
  local dir dest
  dir="$(mktemp -d)"
  dest="${prefix:-/usr/local}/bin"
  echo "install-harness-cli: antigravity $want_version ($platform)" >&2
  agy_fetch "$want_url" "$dir/agy.tar.gz" || { rm -rf "$dir"; echo "install-harness-cli: antigravity: download failed" >&2; return 1; }
  if [ "$(sha512sum "$dir/agy.tar.gz" | cut -d' ' -f1)" != "$want_sha" ]; then
    rm -rf "$dir"
    echo "install-harness-cli: antigravity: SHA-512 of the download does not match the pin; aborting" >&2
    return 1
  fi
  # Only a single member named `antigravity` is ever extracted.
  if [ "$(tar -tzf "$dir/agy.tar.gz" | sed 's#^\./##')" != antigravity ]; then
    rm -rf "$dir"
    echo "install-harness-cli: antigravity: the archive does not hold exactly one file named antigravity" >&2
    return 1
  fi
  tar -xzf "$dir/agy.tar.gz" -C "$dir" antigravity
  mkdir -p "$dest"
  install -m 755 "$dir/antigravity" "$dest/agy"
  rm -rf "$dir"
  "$check" --bin "$dest/agy" antigravity
}

if [ "$tool" = antigravity ]; then
  install_antigravity
  exit $?
fi
pkg="$(package "$tool")" || { echo "usage: install-harness-cli.sh [--prefix DIR] [--latest-json FILE] TOOL" >&2; exit 2; }

# retry CMD...: three attempts, five seconds apart (transient registry errors).
retry() {
  local n=0
  until "$@"; do
    n=$((n + 1))
    [ "$n" -lt 3 ] || return 1
    echo "install-harness-cli: '$*' failed (attempt $n/3), retrying in 5s..." >&2
    sleep 5
  done
}

npm_install() {
  if [ -n "$prefix" ]; then
    retry npm install -g --prefix "$prefix" "$pkg@$1"
  else
    retry npm install -g "$pkg@$1"
  fi
}

bin_path() {
  if [ "$tool" = uv ]; then
    echo "${UV_INSTALL_DIR:-$HOME/.local/bin}/uv"
  elif [ -n "$prefix" ]; then
    echo "$prefix/bin/$tool"
  else
    echo "$(npm prefix -g)/bin/$tool"
  fi
}

uv_install() {
  if [ "$1" = latest ] && [ -n "$latest_json" ]; then
    sh "$latest_json"
  elif [ "$1" = latest ]; then
    curl -LsSf --connect-timeout 10 --max-time 120 --retry 3 --retry-delay 3 https://astral.sh/uv/install.sh | sh
  else
    curl -LsSf --connect-timeout 10 --max-time 120 --retry 3 --retry-delay 3 "https://astral.sh/uv/$1/install.sh" | sh
  fi
}

install_version() {
  if [ "$tool" = uv ]; then uv_install "$1"; else npm_install "$1"; fi
}

# The cool-down: take the newest stable release published at least
# HARNESS_CLI_MIN_AGE_DAYS days ago (default 7). A compromised release is
# usually caught and pulled within days, so this keeps the images close to
# current without installing a release on the day it ships. 0 takes the
# newest release.
min_age="${HARNESS_CLI_MIN_AGE_DAYS:-7}"
if ! [[ "$min_age" =~ ^[0-9]+$ ]]; then
  echo "install-harness-cli: HARNESS_CLI_MIN_AGE_DAYS must be a whole number of days, not '$min_age'" >&2
  exit 2
fi

# settled_versions CUTOFF NEWEST: reads {"x.y.z": "publish time", ...} on stdin
# and prints, highest first, the three highest x.y.z published before CUTOFF
# and no higher than NEWEST (the `latest` tag, so a release kept off it, such
# as a pre-release line, is never chosen). Pre-releases are skipped.
settled_versions() {
  jq -r --arg cutoff "$1" --arg newest "$2" '
    def num: split(".") | map(tonumber);
    def stable: test("^[0-9]+\\.[0-9]+\\.[0-9]+$");
    (if ($newest | stable) then ($newest | num) else null end) as $max
    | [ to_entries[]
        | select((.key | stable) and (.value | type == "string") and .value < $cutoff)
        | .key | num
        | select($max == null or . <= $max) ]
    | sort | reverse | .[:3][] | map(tostring) | join(".")'
}

# release_times / newest_release: the publish time of every release that can
# still be installed, and the release the registry currently calls latest.
# npm keeps publish times for unpublished versions, so only versions it still
# lists count; on PyPI a release whose files are all yanked doesn't count.
release_times() {
  if [ "$tool" = uv ]; then
    curl -fsS --connect-timeout 10 --max-time 120 --retry 3 --retry-delay 3 https://pypi.org/pypi/uv/json \
      | jq '.releases | with_entries(.value |= map(select(.yanked != true)) | select(.value | length > 0)
                                     | .value |= (map(.upload_time_iso_8601) | min))'
  else
    retry npm view "$pkg" time versions --json \
      | jq '(.versions | if type == "array" then . else [.] end) as $listed
            | .time | with_entries(select(.key as $k | $listed | index($k)))'
  fi
}
newest_release() {
  if [ "$tool" = uv ]; then
    curl -fsS --connect-timeout 10 --max-time 120 --retry 3 --retry-delay 3 https://pypi.org/pypi/uv/json | jq -r '.info.version'
  else
    retry npm view "$pkg" dist-tags.latest
  fi
}

# candidates: the versions to try, best first.
if [ "$min_age" -eq 0 ]; then
  candidates="latest"
  if [ "$tool" != uv ] && [ -n "$latest_json" ]; then
    candidates="$(jq -r '.version // empty' "$latest_json" 2>/dev/null || true)"
    [ -n "$candidates" ] || candidates="latest"
  fi
else
  cutoff="$(date -u -d "@$(( $(date +%s) - min_age * 86400 ))" +%Y-%m-%dT%H:%M:%SZ)"
  newest="$(newest_release 2>/dev/null || true)"
  candidates="$(release_times 2>/dev/null | settled_versions "$cutoff" "$newest" 2>/dev/null || true)"
  if [ -n "$candidates" ]; then
    echo "install-harness-cli: $pkg: newest release $newest; trying the newest at least $min_age days old: $(echo $candidates)" >&2
  else
    echo "install-harness-cli: WARNING: could not find a $pkg release at least $min_age days old" >&2
  fi
fi

# A candidate that fails to install or fails its check is followed by the next
# one, so one bad release doesn't drop all the way to the known-good fallback.
for version in $candidates; do
  if install_version "$version" && "$check" --bin "$(bin_path)" "$tool"; then
    exit 0
  fi
  echo "install-harness-cli: WARNING: $pkg@$version failed to install or failed its check" >&2
done

fb="$(fallback "$tool")"
echo "install-harness-cli: WARNING: installing the known-good $pkg@$fb" >&2
install_version "$fb"
"$check" --bin "$(bin_path)" "$tool"
