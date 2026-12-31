#!/bin/sh
# Offline test of docker/ingress-registry.sh (docs/ingress-registry.md): the managed ~/.npmrc block is written
# for a key, rewritten (never duplicated), removed when the key is gone, kept out of the way of the user's own
# lines, mode 600, and a key with a newline or space is refused without writing it.
set -u
cd "$(dirname "$0")/.."
SCRIPT=docker/ingress-registry.sh
[ -f "$SCRIPT" ] || { echo "test-ingress-registry: $SCRIPT not found" >&2; exit 1; }
fails=0
ok()  { echo "ok: $1"; }
bad() { echo "FAIL: $1" >&2; fails=$((fails + 1)); }

new_home() { d=$(mktemp -d); echo "$d"; }
run() { # run HOME REGISTRY KEY
    HOME="$1" CLOUD_AGENTS_INGRESS_REGISTRY="$2" CLOUD_AGENTS_INGRESS_KEY="$3" sh "$SCRIPT" 2>"$1/stderr"
}

H=$(new_home)
run "$H" "http://ingress:4873/" "tmk_abc_secret" && ok "runs with a key" || bad "runs with a key"
grep -q '^//ingress:4873/:_authToken=tmk_abc_secret$' "$H/.npmrc" && ok "token scoped to the registry host" || bad "token scoped to the registry host"
grep -q '^registry=http://ingress:4873/$' "$H/.npmrc" && ok "registry line" || bad "registry line"
[ "$(stat -c %a "$H/.npmrc")" = "600" ] && ok "mode 600" || bad "mode 600"
grep -q 'tmk_abc_secret' "$H/stderr" && bad "the key is not printed" || ok "the key is not printed"

run "$H" "http://ingress:4873" "tmk_new" >/dev/null
[ "$(grep -c 'BEGIN cloud-agents ingress registry' "$H/.npmrc")" = "1" ] && ok "block not duplicated on a second run" || bad "block not duplicated"
grep -q 'tmk_abc_secret' "$H/.npmrc" && bad "old key replaced" || ok "old key replaced"
grep -q '^//ingress:4873/:_authToken=tmk_new$' "$H/.npmrc" && ok "registry without trailing slash is normalised" || bad "registry without trailing slash is normalised"

printf 'save-exact=true\n' > "$H/.npmrc.user"
{ cat "$H/.npmrc.user"; cat "$H/.npmrc"; } > "$H/.npmrc.mixed" && mv "$H/.npmrc.mixed" "$H/.npmrc"
run "$H" "" "" >/dev/null
grep -q '_authToken' "$H/.npmrc" && bad "block removed when the key is gone" || ok "block removed when the key is gone"
grep -q '^save-exact=true$' "$H/.npmrc" && ok "the user's own lines are kept" || bad "the user's own lines are kept"

H2=$(new_home)
run "$H2" "" "" >/dev/null
[ -e "$H2/.npmrc" ] && bad "no key and no file: nothing created" || ok "no key and no file: nothing created"

H3=$(new_home)
if run "$H3" "http://ingress:4873/" "$(printf 'bad\nkey')"; then bad "newline in key refused"; else ok "newline in key refused"; fi
[ -e "$H3/.npmrc" ] && bad "nothing written for a bad key" || ok "nothing written for a bad key"
if run "$H3" "http://ingress:4873/" "has space"; then bad "space in key refused"; else ok "space in key refused"; fi
if run "$H3" "ftp://ingress/" "k"; then bad "non-http registry refused"; else ok "non-http registry refused"; fi

rm -rf "$H" "$H2" "$H3"
# deploy/egress/start.sh must switch CLOUD_AGENTS_NPM_PROXY_ONLY the way the API does
# (CloudAgents.IngressRegistry.npmProxyOnlyFrom, tests/ingress_registry_tests.l): blank and 0 are off.
T=$(mktemp -d)
sed "s|/run/egress-npm-deny.conf|$T/rules|; s|/run/egress-|$T/|g; /^chown /d; /^exec squid/d" deploy/egress/start.sh >"$T/start.sh"
denies() { CLOUD_AGENTS_NPM_PROXY_ONLY="$1" sh "$T/start.sh" >/dev/null && grep -q '^http_access deny' "$T/rules"; }
for v in "" "  " 0 " 0 "; do denies "$v" && bad "egress npm switch '$v' is off" || ok "egress npm switch '$v' is off"; done
for v in 1 true 00 "1 0"; do denies "$v" && ok "egress npm switch '$v' is on" || bad "egress npm switch '$v' is on"; done

if [ "$fails" -ne 0 ]; then echo "test-ingress-registry: $fails check(s) failed" >&2; exit 1; fi
echo "test-ingress-registry: all checks passed"
