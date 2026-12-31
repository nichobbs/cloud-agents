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
auth_param basic credentialsttl 1 second
auth_param basic realm egress
acl egress_run proxy_auth REQUIRED
http_access deny !egress_run
CONF
    echo "egress-proxy: per-run proxy authentication is ON"
fi
chmod 644 "$auth"

# Revocation (docs/egress-policy.md "Revocation"): the collector writes the list here. The marker
# says this proxy reads it; without it the collector confirms nothing.
revdir=/var/lib/egress-revoked
if [ -d "$revdir" ]; then
    chmod 1777 "$revdir"
    if [ -n "$secret" ]; then
        : >"$revdir/proxy-enforces"
        chmod 644 "$revdir/proxy-enforces"
    else
        rm -f "$revdir/proxy-enforces"
    fi
fi

# The collector's copy of the log (docs/egress-policy.md "Collection"): only when its volume is mounted,
# and only lines that name a verified run, so refused credentials cannot fill the disk. Rotated by size:
# at most five old files of about 20 MB.
filelog=/run/egress-file-log.conf
logdir=/var/log/egress
if [ -d "$logdir" ]; then
    chown proxy "$logdir"
    chmod 755 "$logdir"
    cat >"$filelog" <<CONF
# World-readable: the collector runs as another user and mounts the volume read-only.
umask 022
logfile_rotate 5
# ONE access_log per file: two directives on one path are rotated twice, and squid then keeps writing
# into a renamed file. The collector reads allow or deny from the result code.
logformat egress_collect ts=%{%Y-%m-%dT%H:%M:%SZ}tg run=%{egress_run}note host=%>rd port=%>rP result=%Ss status=%>Hs bytes=%<st sent=%>st
# Only lines the helper vouched for: anyone can fill a log with requests that name no run.
acl verified_run note egress_run
access_log stdio:$logdir/access.log rotate=5 logformat=egress_collect verified_run !unauthenticated
CONF
    (
        while sleep "${EGRESS_LOG_CHECK_SECONDS:-5}"; do
            size=$(stat -c %s "$logdir/access.log" 2>/dev/null || echo 0)
            if [ "$size" -gt "${EGRESS_LOG_MAX_BYTES:-20971520}" ]; then
                squid -k rotate -f /etc/squid/squid.conf || true
            fi
        done
    ) &
else
    echo "# no /var/log/egress volume: no file copy of the log" >"$filelog"
fi
chmod 644 "$filelog"

# squid drops to the unprivileged `proxy` user, which cannot open the container's stdout pipe: hand the
# pipe to it first. The access log goes to stdout (docker compose logs egress-proxy).
chown proxy /dev/stdout
exec squid -N -f /etc/squid/squid.conf
