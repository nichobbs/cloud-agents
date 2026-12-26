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

# CLOUD_AGENTS_EGRESS_AUTH_SECRET (docs/egress-policy.md "Attribution"): set, every request needs the
# run's credential and is logged with the run; unset, no authentication. The API applies the same
# rule (CloudAgents.EgressAuth.isUsableSecret). An unusable value stops the proxy, never turns it off.
auth=/run/egress-auth.conf
secret="${CLOUD_AGENTS_EGRESS_AUTH_SECRET:-}"
if [ -z "$secret" ]; then
    echo "# CLOUD_AGENTS_EGRESS_AUTH_SECRET is unset: no proxy authentication" >"$auth"
else
    if [ "${#secret}" -lt 32 ] || [ "${#secret}" -gt 256 ] || printf '%s' "$secret" | LC_ALL=C grep -q '[^!-~]'; then
        echo "egress-proxy: CLOUD_AGENTS_EGRESS_AUTH_SECRET must be 32 to 256 printable characters with no spaces" >&2
        exit 1
    fi
    cat >"$auth" <<'CONF'
auth_param basic program /usr/bin/perl /etc/squid/run-auth.pl
auth_param basic children 10 startup=2 idle=2
auth_param basic casesensitive on
auth_param basic credentialsttl 5 minutes
auth_param basic realm egress
acl egress_run proxy_auth REQUIRED
http_access deny !egress_run
CONF
    echo "egress-proxy: per-run proxy authentication is ON"
fi
chmod 644 "$auth"

# squid drops to the unprivileged `proxy` user, which cannot open the container's stdout pipe: hand the
# pipe to it first. The access log goes to stdout (docker compose logs egress-proxy).
chown proxy /dev/stdout
exec squid -N -f /etc/squid/squid.conf
