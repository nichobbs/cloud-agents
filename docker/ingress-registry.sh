#!/bin/sh
# Point the package manager at the tenant's registry proxy (docs/ingress-registry.md).
#
# Reads CLOUD_AGENTS_INGRESS_REGISTRY (the proxy's registry URL) and CLOUD_AGENTS_INGRESS_KEY (the tenant's
# `ingress` key) and writes a managed block into ~/.npmrc that gives npm, pnpm and yarn the key for that registry
# only. The registry itself is chosen by `npm_config_registry`, which the API sets and which npm reads ahead of a
# cloned repository's own .npmrc.
#
# The home directory is a persistent volume, so the block is removed on EVERY run and written again only when both
# variables are set: clearing the key in the API removes it from the next run's ~/.npmrc. Nothing is printed
# about the key, and the file is mode 600. The caller unsets CLOUD_AGENTS_INGRESS_KEY afterwards.
#
# Usage: ingress-registry-setup   (HOME and the two variables from the environment)
set -eu

BEGIN='# BEGIN cloud-agents ingress registry (managed, rewritten every run)'
END='# END cloud-agents ingress registry'
NPMRC="${HOME:?HOME is not set}/.npmrc"

umask 077
tmp="${NPMRC}.cloud-agents.$$"
trap 'rm -f "$tmp"' EXIT

# The existing file without any previous managed block (a missing file is empty).
if [ -f "$NPMRC" ]; then
    awk -v b="$BEGIN" -v e="$END" '
        $0 == b { skip = 1; next }
        $0 == e { skip = 0; next }
        !skip { print }
    ' "$NPMRC" > "$tmp"
else
    : > "$tmp"
fi

registry="${CLOUD_AGENTS_INGRESS_REGISTRY:-}"
key="${CLOUD_AGENTS_INGRESS_KEY:-}"

if [ -n "$registry" ] && [ -n "$key" ]; then
    case "$registry" in
        http://*|https://*) ;;
        *) echo "ingress-registry: CLOUD_AGENTS_INGRESS_REGISTRY is not an http(s) URL" >&2; exit 1 ;;
    esac
    # The key goes into a configuration file: printable ASCII only, no whitespace.
    # (tr, not grep: grep checks line by line, so an embedded newline would pass.)
    if [ "$(printf '%s' "$key" | LC_ALL=C tr -d '!-~' | wc -c | tr -d ' ')" -ne 0 ]; then
        echo "ingress-registry: the ingress key has characters that are not allowed; not written" >&2
        exit 1
    fi
    case "$registry" in */) ;; *) registry="${registry}/" ;; esac
    scope="${registry#*:}"
    {
        echo "$BEGIN"
        echo "registry=${registry}"
        echo "${scope}:_authToken=${key}"
        echo "$END"
    } >> "$tmp"
    echo "ingress-registry: ~/.npmrc points at the registry proxy" >&2
fi

if [ -s "$tmp" ] || [ -f "$NPMRC" ]; then
    chmod 600 "$tmp"
    mv "$tmp" "$NPMRC"
fi
trap - EXIT
