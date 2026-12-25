#!/bin/sh
# Entrypoint of the egress proxy (both compose files and scripts/check-egress.sh).
# Writes the npm deny rules squid.conf includes, then runs squid in the foreground.
#
# CLOUD_AGENTS_NPM_PROXY_ONLY (docs/ingress-registry.md): any value but unset, blank and 0 denies the public
# npm registry whatever allowed-domains.txt says, so runners can only install through the registry proxy.
# The API applies the same rule (CloudAgents.IngressRegistry.npmProxyOnlyFrom).
set -eu

rules=/run/egress-npm-deny.conf
value=$(printf '%s' "${CLOUD_AGENTS_NPM_PROXY_ONLY:-}" | tr -d '[:space:]')
if [ -n "$value" ] && [ "$value" != 0 ]; then
    printf 'acl npm_registry dstdomain .npmjs.org .npmjs.com .yarnpkg.com\nhttp_access deny npm_registry\n' >"$rules"
    echo "egress-proxy: the public npm registry is DENIED (CLOUD_AGENTS_NPM_PROXY_ONLY)"
else
    echo "# CLOUD_AGENTS_NPM_PROXY_ONLY is off" >"$rules"
fi
chmod 644 "$rules"

# squid drops to the unprivileged `proxy` user, which cannot open the container's stdout pipe: hand the
# pipe to it first. The access log goes to stdout (docker compose logs egress-proxy).
chown proxy /dev/stdout
exec squid -N -f /etc/squid/squid.conf
