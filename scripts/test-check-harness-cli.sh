#!/usr/bin/env bash
# Tests docker/check-harness-cli.sh and docker/install-harness-cli.sh, and
# keeps them in sync with what launches the tools:
#   - every flag an entrypoint or delegate-task.sh passes a harness CLI is in
#     check-harness-cli.sh's required list for it, so the build-time check
#     covers it;
#   - every runner image installs its CLIs and uv through install-harness-cli.sh
#     with no version pin left behind, and each ADD fetches the registry
#     metadata of the package that is actually installed;
#   - the checker accepts a tool that lists every flag and rejects one that
#     lacks any, and the installer falls back to the known-good release when
#     the newest one fails the check.
# Stubs only; no network. Set REAL_CLI_DIR to a directory holding real claude,
# codex, gemini, opencode and agy binaries (and uv/uvx) to also check those.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK="$REPO_ROOT/docker/check-harness-cli.sh"
INSTALL="$REPO_ROOT/docker/install-harness-cli.sh"
D="$REPO_ROOT/docker"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fails=0
check() {
  local desc="$1"; shift
  if "$@"; then echo "ok   $desc"; else echo "FAIL $desc" >&2; fails=$((fails + 1)); fi
}

# flags_in TEXT: the option tokens (-x, --long) in TEXT, one per line.
flags_in() { grep -oE -- '(^|[[:space:](])-{1,2}[a-zA-Z][a-zA-Z0-9-]*' <<< "$1" | sed -E 's/^[[:space:](]+//' | sort -u; }

# launch_text TOOL: every line that launches TOOL from an entrypoint or from
# delegate-task.sh, plus the flag arrays those lines expand.
launch_text() {
  case "$1" in
    claude)
      grep -hE '^\s*exec claude ' "$D/entrypoint.sh"
      grep -hE '^(STREAM_JSON_ARGS|\s*PERMISSION_PROMPT_ARGS)=\(' "$D/entrypoint.sh" ;;
    codex)    grep -hE '^\s*exec codex ' "$D/entrypoint-codex.sh" ;;
    # gemini is run as a child (so the repository's config can be put back afterwards), not exec'd.
    gemini)   grep -hE '^\s*gemini --model ' "$D/entrypoint-gemini.sh" ;;
    antigravity)
      # agy is run as a child (so its conversation id can be captured), not exec'd.
      grep -hE '^\s*agy_args(\+)?=\(' "$D/entrypoint-antigravity.sh"
      grep -hE '^\s*agy "\$\{agy_args\[@\]\}"' "$D/entrypoint-antigravity.sh" ;;
    opencode) grep -hE '^\s*exec opencode ' "$D/entrypoint-opencode.sh" ;;
  esac
  grep -hE "^\s*$1\)\s+cmd=\(" "$D/delegate-task.sh"
  grep -hE '^\s*\[ -n "\$model" \] && m=\(' "$D/delegate-task.sh" | sed 's/.*m=(/m=(/'
}

# 1. Every flag passed is checked at build time.
for tool in claude codex gemini opencode antigravity; do
  text="$(launch_text "$tool")"
  check "$tool: launch lines found" [ "$(grep -c . <<< "$text")" -ge 2 ]
  listed="$("$CHECK" --list "$tool")"
  while IFS= read -r flag; do
    [ -n "$flag" ] || continue
    check "$tool: $flag is in the build-time check" grep -qxF -- "$flag" <<< "$listed"
  done < <(flags_in "$text")
done

# 2. Images install through install-harness-cli.sh, unpinned and consistent.
images="Dockerfile Dockerfile.codex Dockerfile.gemini Dockerfile.opencode Dockerfile.antigravity"
for img in $images; do
  f="$D/$img"
  check "$img: ships the checker and installer" grep -qxF 'COPY docker/check-harness-cli.sh docker/install-harness-cli.sh /usr/local/bin/' "$f"
  check "$img: no pinned npm CLI install" bash -c '! grep -qE "npm install -g [^ ]*@[0-9]" "$0"' "$f"
  check "$img: no pinned uv installer" bash -c '! grep -qE "astral\.sh/uv/[0-9]" "$0"' "$f"
  check "$img: uv through the installer" grep -qF 'install-harness-cli.sh --latest-json /tmp/cli-latest/uv-install.sh uv' "$f"
  check "$img: uv ADD is the unversioned installer" grep -qxF 'ADD https://astral.sh/uv/install.sh /tmp/cli-latest/uv-install.sh' "$f"
  while read -r tool; do
    pkg="$("$INSTALL" --package "$tool")"
    check "$img: $tool ADD fetches $pkg's latest" grep -qxF "ADD https://registry.npmjs.org/$pkg/latest /tmp/cli-latest/$tool.json" "$f"
  done < <(grep -oE 'install-harness-cli\.sh --latest-json /tmp/cli-latest/[a-z]+\.json [a-z]+' "$f" | awk '{print $NF}' | grep -vx uv)
done
for pair in "Dockerfile claude" "Dockerfile opencode" "Dockerfile.codex codex" "Dockerfile.gemini gemini" \
            "Dockerfile.opencode opencode"; do
  set -- $pair
  check "$1 installs $2" grep -qE "install-harness-cli\.sh --latest-json /tmp/cli-latest/$2\.json $2( |$)" "$D/$1"
done
# The genuine Antigravity CLI: pinned, from the vendor manifest, never npm, never the gemini binary.
AG="$D/Dockerfile.antigravity"
check "antigravity image: installs the genuine CLI through the installer" grep -qxF 'RUN install-harness-cli.sh antigravity' "$AG"
check "antigravity image: ships the pin file next to the installer" grep -qxF 'COPY docker/antigravity-cli.pin /usr/local/bin/antigravity-cli.pin' "$AG"
check "antigravity image: no gemini-cli install"      bash -c '! grep -vE "^\s*#" "$0" | grep -q "gemini-cli\|install-harness-cli.sh.* gemini"' "$AG"
check "antigravity image: agy is not a link to gemini" bash -c '! grep -vE "^\s*#" "$0" | grep -qE "ln -sf.*agy|command -v gemini"' "$AG"
check "antigravity image: the self-updater is off"    grep -qxF 'ENV AGY_CLI_DISABLE_AUTO_UPDATE=true' "$AG"
check "antigravity image: ships the repo config guard" grep -qxF 'COPY docker/repo-agy-trust.sh /usr/local/bin/repo-agy-trust.sh' "$AG"
check "the gemini image does not install agy"         bash -c '! grep -q "antigravity" "$0"' "$D/Dockerfile.gemini"
check "nothing installs the npm package antigravity-cli" bash -c '! grep -rnE "(npm|npx|pnpm|yarn)[^#]*antigravity-cli|\"antigravity-cli\"" "$0/docker" "$0/scripts" --include=*.sh --include=Dockerfile* --include=*.json --include=*.yml | grep -v "^[^:]*:[0-9]*:\s*#" | grep -v "test-check-harness-cli.sh"' "$REPO_ROOT"
check "delegate-task installs through the installer" grep -q 'install-harness-cli.sh" --prefix' "$D/delegate-task.sh"
check "delegate-task keeps no version pins" bash -c '! grep -qE "@(anthropic-ai/claude-code|openai/codex|google/gemini-cli)@[0-9]|opencode-ai@[0-9]" "$0"' "$D/delegate-task.sh"

# 3. The checker against stubs.
mkdir -p "$WORK/bin"
# stub TOOL [FLAG-TO-DROP]: a CLI whose help lists TOOL's required flags.
stub() {
  local tool="$1" drop="${2:-}" dir="$WORK/stub-$1-${2:-all}"
  mkdir -p "$dir"
  {
    echo '#!/usr/bin/env bash'
    echo 'case " $* " in *" --version "*) echo "9.9.9"; exit 0 ;; esac'
    echo "cat <<'HELP'"
    echo "Usage: $tool [options]"
    "$CHECK" --list "$tool" | grep -vxF -- "${drop:-@none@}" | sed 's/^/  /; s/$/  some description/'
    echo '  stream-json json'
    echo HELP
    # The hidden flag lives in the program text, as in the real binary.
    [ "$drop" = --permission-prompt-tool ] || echo '# --permission-prompt-tool'
  } > "$dir/$tool"
  chmod +x "$dir/$tool"
  echo "$dir/$tool"
}
for tool in claude codex gemini opencode antigravity; do
  check "checker: complete $tool passes" "$CHECK" --bin "$(stub "$tool")" "$tool"
done
check "checker: antigravity missing --conversation fails" bash -c '! "$0" --bin "$1" antigravity 2>/dev/null' "$CHECK" "$(stub antigravity --conversation)"
check "checker: antigravity is found as agy on PATH" bash -c 'mkdir -p "$1/agybin"; cp "$2" "$1/agybin/agy"; PATH="$1/agybin:$PATH" "$0" antigravity > /dev/null' "$CHECK" "$WORK" "$(stub antigravity)"
out="$("$CHECK" --bin "$(stub codex --ephemeral)" codex 2>&1)" && rc=0 || rc=$?
check "checker: missing flag fails"             [ "$rc" -ne 0 ]
check "checker: ...and names the flag"          grep -q -- '--ephemeral' <<< "$out"
out="$("$CHECK" --bin "$(stub claude --permission-prompt-tool)" claude 2>&1)" && rc=0 || rc=$?
check "checker: missing hidden flag fails"      [ "$rc" -ne 0 ]
check "checker: an absent tool fails"           bash -c '! PATH=/usr/bin:/bin "$0" opencode 2>/dev/null' "$CHECK"
rc=0; "$CHECK" nosuchtool 2>/dev/null || rc=$?
check "checker: unknown tool is a usage error"  [ "$rc" -eq 2 ]
# uv: needs the `tool` subcommand and a working uvx beside it.
mkdir -p "$WORK/uv"
printf '#!/usr/bin/env bash\ncase "$1" in --version) echo "uv 9.9";; *) printf "Commands:\\n  run   Run\\n  tool  Tools\\n";; esac\n' > "$WORK/uv/uv"
chmod +x "$WORK/uv/uv"
check "checker: uv without uvx fails"           bash -c '! "$0" --bin "$1" uv 2>/dev/null' "$CHECK" "$WORK/uv/uv"
printf '#!/usr/bin/env bash\necho "uvx 9.9"\n' > "$WORK/uv/uvx"; chmod +x "$WORK/uv/uvx"
check "checker: uv with tool and uvx passes"    "$CHECK" --bin "$WORK/uv/uv" uv

# 4. The installer against a stub npm.
mkdir -p "$WORK/npm"
cat > "$WORK/npm/npm" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$WORK/npm.args"
if [ "\$1" = view ]; then
  case "\$3" in
    time) jq -n --slurpfile t "$WORK/times.json" --slurpfile v "$WORK/versions.json" '{time: \$t[0], versions: \$v[0]}' ;;
    dist-tags.latest) cat "$WORK/dist-latest" ;;
  esac
  exit 0
fi
prefix=""; pkg=""
while [ \$# -gt 0 ]; do case "\$1" in --prefix) prefix="\$2"; shift 2 ;; install|-g) shift ;; *) pkg="\$1"; shift ;; esac; done
mkdir -p "\$prefix/bin"
case "\$pkg" in
  *@broken|*@9.9.9-broken|*@\$(cat "$WORK/broken-version" 2>/dev/null)) cp "$(stub codex --json)" "\$prefix/bin/codex" ;;
  *@fail) exit 1 ;;
  *) cp "$(stub codex)" "\$prefix/bin/codex" ;;
esac
STUB
chmod +x "$WORK/npm/npm"
# The cool-down is covered separately below; these cases take the newest.
inst() { PATH="$WORK/npm:$PATH" HARNESS_CLI_MIN_AGE_DAYS=0 "$INSTALL" "$@" > "$WORK/inst.out" 2>&1; }
rm -f "$WORK/npm.args"
check "installer: newest release passing is kept" inst --prefix "$WORK/p1" codex
check "installer: ...installed @latest"         grep -q '@openai/codex@latest' "$WORK/npm.args"
check "installer: ...no fallback"               bash -c '! grep -q "@$1" "$0"' "$WORK/npm.args" "$("$INSTALL" --fallback codex)"
echo '{"version":"1.2.3"}' > "$WORK/latest.json"
rm -f "$WORK/npm.args"
check "installer: --latest-json pins that build" inst --prefix "$WORK/p2" --latest-json "$WORK/latest.json" codex
check "installer: ...to the metadata's version" grep -q '@openai/codex@1.2.3' "$WORK/npm.args"
echo '{"version":"9.9.9-broken"}' > "$WORK/latest.json"
rm -f "$WORK/npm.args"
check "installer: failing newest falls back"    inst --prefix "$WORK/p3" --latest-json "$WORK/latest.json" codex
check "installer: ...to the known-good version" grep -q "@openai/codex@$("$INSTALL" --fallback codex)" "$WORK/npm.args"
check "installer: ...with a warning"            grep -q WARNING "$WORK/inst.out"
mkdir -p "$WORK/npmfail"; printf '#!/usr/bin/env bash\nexit 1\n' > "$WORK/npmfail/npm"; chmod +x "$WORK/npmfail/npm"
check "installer: both failing fails"           bash -c '! PATH="$1:$PATH" HARNESS_CLI_MIN_AGE_DAYS=0 "$0" --prefix "$2" codex >/dev/null 2>&1' "$INSTALL" "$WORK/npmfail" "$WORK/p4"
rc=0; "$INSTALL" nosuchtool 2>/dev/null || rc=$?
check "installer: unknown tool is a usage error" [ "$rc" -eq 2 ]

# The cool-down: the newest stable release at least HARNESS_CLI_MIN_AGE_DAYS
# old, never above the registry's `latest` tag.
ago() { date -u -d "@$(( $(date +%s) - $1 * 86400 ))" +%Y-%m-%dT%H:%M:%S.000Z; }
cat > "$WORK/times.json" <<JSON
{"created": "$(ago 400)", "modified": "$(ago 1)",
 "1.9.0": "$(ago 300)", "1.10.0": "$(ago 20)", "1.10.1": "$(ago 8)",
 "1.11.0-alpha.1": "$(ago 10)", "1.10.2-linux-x64": "$(ago 9)",
 "1.11.0": "$(ago 2)", "9.0.0": "$(ago 30)", "1.10.5": "$(ago 9)"}
JSON
# 1.10.5 has a publish time but was unpublished: npm no longer lists it.
jq '[keys[] | select(. != "created" and . != "modified" and . != "1.10.5")]' "$WORK/times.json" > "$WORK/versions.json"
echo "1.11.0" > "$WORK/dist-latest"
cool() { PATH="$WORK/npm:$PATH" HARNESS_CLI_MIN_AGE_DAYS="$1" "$INSTALL" --prefix "$WORK/c$1" codex > "$WORK/inst.out" 2>&1; }
rm -f "$WORK/npm.args"
check "cool-down: installs"                     cool 7
check "cool-down: newest release 7+ days old"   grep -q '@openai/codex@1.10.1$' "$WORK/npm.args"
check "cool-down: ...skipping an unpublished one" bash -c '! grep -q "@openai/codex@1.10.5" "$0"' "$WORK/npm.args"
check "cool-down: ...compared as versions"      bash -c '! grep -q "@openai/codex@1.9.0" "$0"' "$WORK/npm.args"
check "cool-down: ...says what it skipped"      grep -q 'newest release 1.11.0; trying the newest at least 7 days old: 1.10.1 1.10.0 1.9.0' "$WORK/inst.out"
# A chosen release that fails its check is followed by the next settled one.
echo 1.10.1 > "$WORK/broken-version"
rm -f "$WORK/npm.args"
check "cool-down: failing choice tries the next" cool 7
check "cool-down: ...which is 1.10.0"            grep -q '@openai/codex@1.10.0$' "$WORK/npm.args"
check "cool-down: ...not the known-good"         bash -c '! grep -q "@$1" "$0"' "$WORK/npm.args" "$("$INSTALL" --fallback codex)"
rm -f "$WORK/broken-version"
rm -f "$WORK/npm.args"
check "cool-down: a longer window"              cool 15
check "cool-down: ...goes further back"         grep -q '@openai/codex@1.10.0$' "$WORK/npm.args"
check "cool-down: never above latest's tag"     bash -c '! grep -q "@openai/codex@9.0.0" "$0"' "$WORK/npm.args"
rm -f "$WORK/npm.args"
check "cool-down: nothing old enough"           cool 1000
check "cool-down: ...falls back to known-good"  grep -q "@openai/codex@$("$INSTALL" --fallback codex)" "$WORK/npm.args"
check "cool-down: ...with a warning"            grep -q 'WARNING: could not find' "$WORK/inst.out"
echo '{}' > "$WORK/times.json"; echo '[]' > "$WORK/versions.json"
rm -f "$WORK/npm.args"
check "cool-down: registry gives no times"      cool 7
check "cool-down: ...falls back to known-good"  grep -q "@openai/codex@$("$INSTALL" --fallback codex)" "$WORK/npm.args"
# uv's cool-down reads PyPI: yanked and file-less releases don't count.
mkdir -p "$WORK/curlbin" "$WORK/uvdir" "$WORK/uvstub"
printf '#!/bin/sh\ncase "$1" in --version) echo "uv 9.9" ;; *) printf "Commands:\\n  tool  Tools\\n" ;; esac\n' > "$WORK/uvstub/uv"
printf '#!/bin/sh\necho "uvx 9.9"\n' > "$WORK/uvstub/uvx"
chmod +x "$WORK/uvstub/uv" "$WORK/uvstub/uvx"
cat > "$WORK/pypi.json" <<JSON
{"info": {"version": "0.13.4"},
 "releases": {
   "0.13.4": [{"upload_time_iso_8601": "$(ago 2)", "yanked": false}],
   "0.14.0a1": [{"upload_time_iso_8601": "$(ago 9)", "yanked": false}],
   "0.13.3": [{"upload_time_iso_8601": "$(ago 10)", "yanked": true}, {"upload_time_iso_8601": "$(ago 10)", "yanked": true}],
   "0.13.2": [{"upload_time_iso_8601": "$(ago 11)", "yanked": true}, {"upload_time_iso_8601": "$(ago 11)", "yanked": false}],
   "0.13.10": [],
   "0.13.1": [{"upload_time_iso_8601": "$(ago 12)", "yanked": false}]}}
JSON
cat > "$WORK/curlbin/curl" <<STUB
#!/usr/bin/env bash
url="\${@: -1}"
echo "\$url" >> "$WORK/curl.urls"
case "\$url" in
  https://pypi.org/pypi/uv/json) cat "$WORK/pypi.json" ;;
  https://astral.sh/uv/*/install.sh) printf 'cp "%s/uv" "%s/uvx" "\$UV_INSTALL_DIR/"\n' "$WORK/uvstub" "$WORK/uvstub" ;;
  *) exit 22 ;;
esac
STUB
chmod +x "$WORK/curlbin/curl"
rm -f "$WORK/curl.urls"
check "cool-down: uv installs"                  env PATH="$WORK/curlbin:$PATH" UV_INSTALL_DIR="$WORK/uvdir" HARNESS_CLI_MIN_AGE_DAYS=7 "$INSTALL" uv
check "cool-down: uv skips yanked and empty releases" grep -qx 'https://astral.sh/uv/0.13.2/install.sh' "$WORK/curl.urls"
check "cool-down: ...and pre-releases"          bash -c '! grep -q "0.14.0a1" "$0"' "$WORK/curl.urls"

rc=0; HARNESS_CLI_MIN_AGE_DAYS=soon "$INSTALL" codex 2>/dev/null || rc=$?
check "cool-down: a bad setting is a usage error" [ "$rc" -eq 2 ]
for img in $images; do
  check "$img: cool-down default is set"        grep -qxF 'ARG HARNESS_CLI_MIN_AGE_DAYS=7' "$D/$img"
done
check "delegate-task passes the cool-down on"   grep -q '"HARNESS_CLI_MIN_AGE_DAYS=${HARNESS_CLI_MIN_AGE_DAYS:-7}"' "$D/delegate-task.sh"

# 4b. The genuine Antigravity CLI: manifest-based, pinned, SHA-512 verified. Local file:// "vendor" only.
export AGY_ALLOW_FILE_URLS=1
AGYW="$WORK/agy"; mkdir -p "$AGYW/mf/manifests" "$AGYW/dl"
agy_tarball() {  # agy_tarball NAME [extra member]: a tarball whose one member is a stub antigravity binary
  local name="$1" extra="${2:-}" t="$AGYW/build-$1"
  rm -rf "$t"; mkdir -p "$t"; cp "$(stub antigravity)" "$t/antigravity"
  [ -z "$extra" ] || echo x > "$t/$extra"
  tar -czf "$AGYW/dl/$name.tgz" -C "$t" antigravity ${extra:+"$extra"}
}
agy_pin() {  # agy_pin FILE VERSION TARBALL-NAME [SHA-OVERRIDE]
  local sha; sha="${4:-$(sha512sum "$AGYW/dl/$3.tgz" | cut -d' ' -f1)}"
  { echo "version $2"; for p in linux_amd64 linux_arm64 linux_amd64_musl linux_arm64_musl; do echo "$p $sha file://$AGYW/dl/$3.tgz"; done; } > "$1"
}
agy_manifest() {  # agy_manifest VERSION TARBALL-NAME [SHA-OVERRIDE]: the vendor manifests for every platform
  local sha; sha="${3:-$(sha512sum "$AGYW/dl/$2.tgz" | cut -d' ' -f1)}"
  for p in linux_amd64 linux_arm64 linux_amd64_musl linux_arm64_musl; do
    jq -n --arg v "$1" --arg u "file://$AGYW/dl/$2.tgz" --arg s "$sha" '{version: $v, url: $u, sha512: $s}' > "$AGYW/mf/manifests/$p.json"
  done
}
agy_install() {  # agy_install PINFILE PREFIX: PATH has no npm, and the cool-down setting must not matter
  AGY_PIN_FILE="$1" AGY_PLATFORM=linux_amd64 AGY_MANIFEST_BASE_URL="file://$AGYW/mf" HARNESS_CLI_MIN_AGE_DAYS=1000 \
    PATH="/usr/bin:/bin" "$INSTALL" --prefix "$2" antigravity > "$AGYW/out" 2>&1
}
# reject PIN PREFIX: the install fails and leaves no agy behind.
reject() { ! agy_install "$1" "$2" && [ ! -e "$2/bin/agy" ]; }
agy_tarball good
agy_pin "$AGYW/good.pin" 1.5.29 good
agy_manifest 1.5.29 good
check "agy: pinned install from the manifest"         agy_install "$AGYW/good.pin" "$AGYW/p1"
check "agy: ...puts an executable agy in PREFIX/bin"  test -x "$AGYW/p1/bin/agy"
check "agy: ...and it passes the flag check"          grep -q 'check-harness-cli: antigravity 9.9.9 ok' "$AGYW/out"
check "agy: ...with no warning when the manifest agrees" bash -c '! grep -q WARNING "$0"' "$AGYW/out"
check "agy: --fallback is the pinned version"         bash -c '[ "$(AGY_PIN_FILE="$1" "$0" --fallback antigravity)" = 1.5.29 ]' "$INSTALL" "$AGYW/good.pin"
check "agy: the committed pin file names its version" bash -c '[ "$("$0" --fallback antigravity)" = "$(awk "\$1 == \"version\" {print \$2}" "$1")" ]' "$INSTALL" "$D/antigravity-cli.pin"
# the manifest moved on: the pin still installs, with a note to bump deliberately
agy_manifest 1.6.0 good
check "agy: a newer manifest still installs the pin"  agy_install "$AGYW/good.pin" "$AGYW/p2"
check "agy: ...and says to bump deliberately"         grep -q 'installing the pinned 1.5.29' "$AGYW/out"
# the manifest names our version with different bytes: refuse
agy_manifest 1.5.29 good "$(printf 'c%.0s' $(seq 128))"
check "agy: same version, different SHA-512 in the manifest is refused" reject "$AGYW/good.pin" "$AGYW/p3"
rm -rf "$AGYW/p3"
agy_manifest 1.5.29 good "$(printf 'a%.0s' $(seq 128))"
check "agy: ...nothing is installed"                  reject "$AGYW/good.pin" "$AGYW/p3"
# no manifest at all: a warning, the pin installs
rm -rf "$AGYW/mf/manifests"
check "agy: an unreachable manifest falls back to the pin" agy_install "$AGYW/good.pin" "$AGYW/p4"
check "agy: ...with a warning"                        grep -q 'WARNING: could not read the vendor manifest' "$AGYW/out"
mkdir -p "$AGYW/mf/manifests"; agy_manifest 1.5.29 good
# the download does not match the pin
agy_pin "$AGYW/badsha.pin" 1.5.29 good "$(printf 'b%.0s' $(seq 128))"
agy_manifest 1.5.29 good "$(printf 'b%.0s' $(seq 128))"
check "agy: a download that fails its SHA-512 is refused" reject "$AGYW/badsha.pin" "$AGYW/p5"
check "agy: ...and says so"                           grep -q 'SHA-512 of the download does not match' "$AGYW/out"
# an archive with anything besides the one binary
agy_tarball extra extra-file
agy_pin "$AGYW/extra.pin" 1.5.29 extra
agy_manifest 1.5.29 extra
check "agy: an archive with extra members is refused" reject "$AGYW/extra.pin" "$AGYW/p6"
# a binary that no longer accepts the entrypoint's flags fails the build (no silent fallback)
t="$AGYW/build-noflag"; mkdir -p "$t"; cp "$(stub antigravity --settings)" "$t/antigravity"; tar -czf "$AGYW/dl/noflag.tgz" -C "$t" antigravity
agy_pin "$AGYW/noflag.pin" 1.5.29 noflag
agy_manifest 1.5.29 noflag
noflag_fails() { ! agy_install "$AGYW/noflag.pin" "$AGYW/p7"; }
check "agy: a binary missing a required flag fails the install" noflag_fails
check "agy: ...naming the flag"                       grep -q -- '--settings' "$AGYW/out"
# a platform with no pin
grep -v '^linux_amd64 ' "$AGYW/good.pin" > "$AGYW/nopin.pin"
check "agy: a platform without a pin is refused"      reject "$AGYW/nopin.pin" "$AGYW/p8"
# the bump helper
agy_manifest 1.5.29 good
bump="$(AGY_MANIFEST_BASE_URL="file://$AGYW/mf" "$INSTALL" --print-pin antigravity)"
check "agy: --print-pin prints a version line and four platforms" [ "$(grep -c . <<< "$bump")" -eq 5 ] && head -1 <<< "$bump" | grep -qx 'version 1.5.29'
printf '%s\n' "$bump" > "$AGYW/bump.pin"
check "agy: --print-pin output installs"              agy_install "$AGYW/bump.pin" "$AGYW/p9"
jq '.version = "1.5.30"' "$AGYW/mf/manifests/linux_arm64.json" > "$AGYW/x.json"; mv "$AGYW/x.json" "$AGYW/mf/manifests/linux_arm64.json"
check "agy: --print-pin refuses platforms that disagree" bash -c '! AGY_MANIFEST_BASE_URL="file://$1/mf" "$0" --print-pin antigravity > /dev/null 2>&1' "$INSTALL" "$AGYW"
# --verify-pin: every platform's archive is downloaded and hashed, no build needed
agy_manifest 1.5.29 good
verify_pin() { AGY_PIN_FILE="$1" AGY_MANIFEST_BASE_URL="file://$AGYW/mf" PATH="/usr/bin:/bin" "$INSTALL" --verify-pin antigravity > "$AGYW/out" 2>&1; }
check "agy: --verify-pin passes a good pin"           verify_pin "$AGYW/good.pin"
check "agy: ...and checks all four platforms"         bash -c '[ "$(grep -c "download matches the pin" "$0")" -eq 4 ]' "$AGYW/out"
agy_manifest 1.6.0 good
check "agy: --verify-pin passes when the vendor has moved on" verify_pin "$AGYW/good.pin"
check "agy: ...and reports it"                        grep -q 'vendor manifest is at 1.6.0' "$AGYW/out"
agy_pin "$AGYW/vp-bad.pin" 1.5.29 good
sed -i 's/^linux_arm64_musl [0-9a-f]\{128\}/linux_arm64_musl '"$(printf 'd%.0s' $(seq 128))"'/' "$AGYW/vp-bad.pin"
vp_rejects() { ! verify_pin "$AGYW/vp-bad.pin"; }
check "agy: --verify-pin fails when ONE musl hash is wrong" vp_rejects
check "agy: ...naming the platform"                   grep -q 'linux_arm64_musl: SHA-512 MISMATCH' "$AGYW/out"
agy_manifest 1.5.29 good "$(printf 'c%.0s' $(seq 128))"
vp_manifest_rejects() { ! verify_pin "$AGYW/good.pin"; }
check "agy: --verify-pin fails when the manifest disagrees at the pinned version" vp_manifest_rejects
agy_manifest 1.5.29 good
check "agy: the committed pin names a hash and URL for every platform" bash -c 'for p in linux_amd64 linux_arm64 linux_amd64_musl linux_arm64_musl; do awk -v p="$p" "\$1==p && \$2 ~ /^[0-9a-f]{128}\$/ && \$3 ~ /^https:\\/\\/storage.googleapis.com\\/antigravity-public\\// {f=1} END{exit !f}" "$0" || exit 1; done' "$D/antigravity-cli.pin"

unset AGY_ALLOW_FILE_URLS
# The committed pin file itself.
PINF="$D/antigravity-cli.pin"
check "pin file: has a version"                       grep -qE '^version [0-9]+\.[0-9]+\.[0-9]+$' "$PINF"
for p in linux_amd64 linux_arm64 linux_amd64_musl linux_arm64_musl; do
  check "pin file: $p has a SHA-512 and a vendor URL" grep -qE "^$p [0-9a-f]{128} https://storage\.googleapis\.com/antigravity-public/antigravity-cli/[0-9.]+-[0-9]+/[a-z0-9-]+/[a-z0-9_]+\.tar\.gz$" "$PINF"
done
check "pin file: every URL carries the pinned version" bash -c 'v="$(awk "\$1 == \"version\" {print \$2}" "$0")"; [ "$(grep -c "antigravity-cli/$v-" "$0")" -ge 4 ]' "$PINF"
check "agy: a bad --print-pin target is a usage error" bash -c '"$0" --print-pin gemini 2>/dev/null; [ $? -eq 2 ]' "$INSTALL"

# 5. Real CLIs, when provided.
if [ -n "${REAL_CLI_DIR:-}" ]; then
  for tool in claude codex gemini opencode uv; do
    [ -x "$REAL_CLI_DIR/$tool" ] && check "real $tool passes the check" "$CHECK" --bin "$REAL_CLI_DIR/$tool" "$tool"
  done
  [ -x "$REAL_CLI_DIR/agy" ] && check "real agy passes the check" "$CHECK" --bin "$REAL_CLI_DIR/agy" antigravity
fi

if [ "$fails" -gt 0 ]; then
  echo "test-check-harness-cli: $fails check(s) failed" >&2
  exit 1
fi
echo "test-check-harness-cli: all checks passed"
