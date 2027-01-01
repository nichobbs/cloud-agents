#!/usr/bin/env bash
# Validates that deploy/docker-compose.yml and deploy/docker-compose.coolify.yml
# resolve their relative paths (build context, bind mounts) to real files/
# directories — each under its own actual invocation convention:
#   - docker-compose.yml: RUNBOOK.md `cd`s into deploy/ before running
#     `docker compose up`, so relative paths resolve against deploy/.
#   - docker-compose.coolify.yml: Coolify instead invokes compose with
#     --project-directory set to the repo root checkout, which overrides
#     Compose's normal compose-file-relative resolution — a path written for
#     the deploy/-relative convention silently resolves one directory off
#     under this one. This exact class of bug shipped and broke a real
#     deploy (nichobbs/cloud-agents#464).
#
# `docker compose config` alone only validates variable interpolation — it
# does not check that a resolved host path actually exists, which is exactly
# how #464 got through review as a plausible-looking diff. This script reads
# the resolved relative-path-bearing fields back out of `docker compose
# config --format json` and stats each one: build.context, build.dockerfile
# (joined onto its context — `docker compose config` leaves it relative to
# context, not resolved to absolute, unlike build.context itself),
# bind-mount volume sources, and top-level configs/secrets `file:` sources
# (nichobbs/cloud-agents#472 — the script previously only covered
# build.context and bind-mount sources).
#
# env_file deliberately has no separate check here: `docker compose config`
# itself resolves and reads env_file eagerly and hard-fails (non-zero exit,
# before ever producing JSON) if the referenced file doesn't exist — see the
# `docker compose config` invocations below, which run under `set -euo
# pipefail` and so already fail this script the same way a MISSING path
# would. There is nothing left for check_json_paths to add for that key.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAIL=0

check_json_paths() {
  local label="$1" json="$2"
  local paths
  paths="$(python3 - "$json" <<'PYEOF'
import json, os, sys
cfg = json.loads(sys.argv[1])
paths = []
for svc in cfg.get("services", {}).values():
    build = svc.get("build")
    if isinstance(build, dict) and build.get("context"):
        context = build["context"]
        paths.append(context)
        # build.dockerfile is left relative to build.context by `docker
        # compose config` (unlike build.context itself, which is resolved
        # to an absolute path) — join them before stat-ing. Skip
        # dockerfile_inline (no on-disk file to check).
        dockerfile = build.get("dockerfile")
        if dockerfile and not build.get("dockerfile_inline"):
            paths.append(os.path.join(context, dockerfile))
    for vol in svc.get("volumes", []) or []:
        if isinstance(vol, dict) and vol.get("type") == "bind":
            paths.append(vol["source"])
# Top-level configs:/secrets: entries with a `file:` source. Services
# reference these by name (services.*.configs/secrets), but the actual
# host path only appears in these top-level sections.
for section in ("configs", "secrets"):
    for entry in cfg.get(section, {}).values():
        if isinstance(entry, dict) and entry.get("file"):
            paths.append(entry["file"])
print("\n".join(paths))
PYEOF
)"
  while IFS= read -r p; do
    [ -z "$p" ] && continue
    # Absolute host paths that only exist on a real Docker host, not this CI
    # runner — not what this check is for (it guards repo-relative path
    # resolution). /var/lib/cloud-agents is the default CLOUD_AGENTS_DATA_DIR
    # bind mount, which Docker creates on the host at first start.
    [ "$p" = "/var/run/docker.sock" ] && continue
    # The data dir and the directories init-data creates inside it on a real
    # host (artifacts/, attachments/), which the docker-proxy mounts read-only.
    case "$p" in
      /var/lib/cloud-agents|/var/lib/cloud-agents/artifacts|/var/lib/cloud-agents/attachments) continue ;;
    esac
    if [ -e "$p" ]; then
      echo "ok ($label): $p"
    else
      echo "MISSING ($label): $p" >&2
      FAIL=1
    fi
  done <<< "$paths"
}

# Placeholder values for every variable the compose files require (`:?`), so
# `docker compose config` renders them; only paths are checked here.
export ENCRYPTION_KEY=ci-check CLOUD_AGENTS_API_TOKEN=ci-check \
  CLOUD_AGENTS_PG_SUPERUSER_PASSWORD=cicheck CLOUD_AGENTS_PG_OWNER_PASSWORD=cicheck \
  CLOUD_AGENTS_PG_APP_PASSWORD=cicheck \
  CLOUD_AGENTS_MAINTENANCE_TOKEN=ci-check-maintenance-token-0123456789

echo "== docker-compose.yml (cd deploy/ invocation, per RUNBOOK.md) =="
json_std="$(cd "$REPO_ROOT/deploy" && docker compose config --format json)"
check_json_paths "docker-compose.yml" "$json_std"

echo "== docker-compose.coolify.yml (--project-directory repo-root, per Coolify) =="
# codex-base/opencode-base/gemini-base/antigravity-base build unconditionally
# now (no `profiles:` gating — see the compose file's own comments for why
# that gating existed and why it's no longer necessary), so `docker compose
# config` always renders all five services and this check validates all of
# their paths with no special activation needed.
#
# exclude_from_hc (nichobbs/cloud-agents#516) is a real, documented Coolify
# service property (https://coolify.io/docs/knowledge-base/docker/compose)
# — Coolify's own deploy-time parser accepts it fine — but it isn't part of
# the upstream Compose Specification, so the real `docker compose` CLI used
# here purely to resolve/validate paths rejects it outright ("additional
# properties 'exclude_from_hc' not allowed"). Strip it from a scratch copy
# before running that CLI against it; the committed file (with the field
# Coolify actually needs) is untouched.
coolify_scratch="$(mktemp "$REPO_ROOT/deploy/.coolify-path-check.XXXXXX.yml")"
trap 'rm -f "$coolify_scratch"' EXIT
grep -v 'exclude_from_hc:' "$REPO_ROOT/deploy/docker-compose.coolify.yml" > "$coolify_scratch"
json_coolify="$(cd "$REPO_ROOT" && docker compose --project-directory . -f "$coolify_scratch" config --format json)"
check_json_paths "docker-compose.coolify.yml" "$json_coolify"

# Egress topology (docs/egress-policy.md): both compose files must carry the same proxy
# image default (scripts/check-egress.sh reads it from deploy/docker-compose.yml), and
# agents must be able to reach only the proxy and the callback gateway.
echo "== egress topology =="
for entry in "docker-compose.yml:$json_std" "docker-compose.coolify.yml:$json_coolify"; do
  label="${entry%%:*}"; json="${entry#*:}"
  if ! python3 - "$label" "$json" <<'PYEOF'
import json, sys
label, cfg = sys.argv[1], json.loads(sys.argv[2])
svcs = cfg["services"]
members = sorted(n for n, sv in svcs.items() if "agent_egress" in (sv.get("networks") or {}))
if members != ["callback-gateway", "egress-proxy", "model-proxy"]:
    print(f"BAD ({label}): agent_egress members are {members}, want [callback-gateway, egress-proxy, model-proxy]", file=sys.stderr); sys.exit(1)
sq = svcs['egress-proxy']
# The Coolify file bakes the config into a build whose base image is the pinned one (build arg), the other uses it directly.
sq_image = sq.get('image') or (sq.get('build') or {}).get('args', {}).get('EGRESS_PROXY_IMAGE')
print(f"ok ({label}): agent_egress members {members}; proxy image {sq_image}")
PYEOF
  then FAIL=1; fi
done
default_std="$(sed -n 's/.*CLOUD_AGENTS_EGRESS_PROXY_IMAGE:-\([^}]*\)}.*/\1/p' "$REPO_ROOT/deploy/docker-compose.yml" | head -n1)"
default_coolify="$(sed -n 's/.*CLOUD_AGENTS_EGRESS_PROXY_IMAGE:-\([^}]*\)}.*/\1/p' "$REPO_ROOT/deploy/docker-compose.coolify.yml" | head -n1)"
if [ -z "$default_std" ] || [ "$default_std" != "$default_coolify" ]; then
  echo "MISSING/DIFFERENT proxy image default: '$default_std' vs '$default_coolify'" >&2
  FAIL=1
else
  echo "ok: both compose files default the proxy image to $default_std"
fi
# The proxy image is a beta tag, and tags are mutable: it must also carry a digest (#1362).
case "$default_std" in
  *@sha256:????????????????????????????????????????????????????????????????) echo "ok: the proxy image default is pinned by digest" ;;
  *) echo "the proxy image default '$default_std' is not pinned by @sha256 digest" >&2; FAIL=1 ;;
esac

# The network the API puts a no-profile session on (CLOUD_AGENTS_RESTRICTED_NETWORK, which
# CloudAgents.NetworkPolicy.networkModeForPolicy returns for the default `restricted` policy;
# unit-tested in tests/network_policy_tests.l) must be the internal agent network the compose
# file creates, or every default session joins a network that does not exist (#1362).
for entry in "docker-compose.yml:$json_std" "docker-compose.coolify.yml:$json_coolify"; do
  label="${entry%%:*}"; json="${entry#*:}"
  if ! python3 - "$label" "$json" <<'PYEOF'
import json, sys
label, cfg = sys.argv[1], json.loads(sys.argv[2])
env = cfg["services"]["api"].get("environment") or {}
if isinstance(env, list):
    env = dict(e.split("=", 1) for e in env if "=" in e)
api_net = env.get("CLOUD_AGENTS_RESTRICTED_NETWORK")
net = cfg["networks"]["agent_egress"]
if not api_net or api_net != net.get("name") or net.get("internal") is not True:
    print(f"BAD ({label}): api CLOUD_AGENTS_RESTRICTED_NETWORK={api_net!r} vs agent_egress name={net.get('name')!r} internal={net.get('internal')!r}", file=sys.stderr); sys.exit(1)
print(f"ok ({label}): api restricted network {api_net!r} is the internal agent_egress network")
PYEOF
  then FAIL=1; fi
done

# Runner networks (#1374). The compose files, the API and the Docker proxy must agree on both runner
# networks, and the shared `default` bridge must be on neither side: the API names the restricted
# (internal) and the full-policy (non-internal) networks, the proxy allows exactly those plus `none`
# (and parses the very value the compose file passes, so a value the proxy would refuse at start fails
# here), and the full network has no member but the callback-only gateway and the model proxy: no API, postgres, Docker proxy.
echo "== runner networks =="
for entry in "docker-compose.yml:$json_std" "docker-compose.coolify.yml:$json_coolify"; do
  label="${entry%%:*}"; json="${entry#*:}"
  if ! python3 - "$label" "$json" "$REPO_ROOT/deploy/docker-proxy" <<'PYEOF'
import json, sys
label, cfg, proxy_dir = sys.argv[1], json.loads(sys.argv[2]), sys.argv[3]
sys.path.insert(0, proxy_dir)
import policy
def bad(msg):
    print("BAD (%s): %s" % (label, msg), file=sys.stderr); sys.exit(1)
def envdict(svc):
    env = cfg["services"][svc].get("environment") or {}
    if isinstance(env, list):
        env = dict(e.split("=", 1) for e in env if "=" in e)
    return env
api = envdict("api")
restricted, full = api.get("CLOUD_AGENTS_RESTRICTED_NETWORK"), api.get("CLOUD_AGENTS_FULL_NETWORK")
if not full:
    bad("api CLOUD_AGENTS_FULL_NETWORK is not set")
if full in ("default", "bridge", "host", "none") or full.startswith("container:") or full == restricted:
    bad("api CLOUD_AGENTS_FULL_NETWORK=%r is not a dedicated network" % full)
allowed_text = envdict("docker-proxy").get("DOCKER_PROXY_ALLOWED_NETWORKS", "")
if "default" in [x.strip() for x in allowed_text.split(",")]:
    bad("DOCKER_PROXY_ALLOWED_NETWORKS=%r lists the shared default bridge" % allowed_text)
try:
    allowed = policy.parse_networks(allowed_text)
except policy.ConfigError as e:
    bad("the proxy would refuse DOCKER_PROXY_ALLOWED_NETWORKS=%r: %s" % (allowed_text, e))
want = frozenset(["none", restricted, full] + ([api["CLOUD_AGENTS_CALLBACK_NETWORK"]] if api.get("CLOUD_AGENTS_CALLBACK_NETWORK") else []))
if allowed != want or "" in allowed:
    bad("proxy allows %s, want exactly %s" % (sorted(allowed), sorted(want)))
nets = cfg["networks"]
rf = nets.get("runner_full") or bad("no runner_full network")
if rf.get("name") != full or rf.get("internal"):
    bad("runner_full name=%r internal=%r vs api CLOUD_AGENTS_FULL_NETWORK=%r (must be non-internal)" % (rf.get("name"), rf.get("internal"), full))
members = sorted(n for n, sv in cfg["services"].items() if "runner_full" in (sv.get("networks") or {}))
if members != ["callback-gateway", "model-proxy"]:
    bad("runner_full members are %s, want [callback-gateway, model-proxy] only" % members)
print("ok (%s): runners join %r (restricted, internal) or %r (full, only the gateway on it); proxy allows %s, never default" % (label, restricted, full, sorted(allowed)))
PYEOF
  then FAIL=1; fi
done

# Docker topology (docs/runner-isolation.md): the API holds no Docker socket and does not run as
# root; the mediating proxy is the only service with the socket; the control network holds the
# API and the proxy and nothing else, and is internal.
echo "== docker proxy topology =="
for entry in "docker-compose.yml:$json_std" "docker-compose.coolify.yml:$json_coolify"; do
  label="${entry%%:*}"; json="${entry#*:}"
  if ! python3 - "$label" "$json" <<'PYEOF'
import json, sys
label, cfg = sys.argv[1], json.loads(sys.argv[2])
svcs = cfg["services"]
def bad(msg):
    print("BAD (%s): %s" % (label, msg), file=sys.stderr); sys.exit(1)
sock = sorted(n for n, sv in svcs.items() for v in (sv.get("volumes") or []) if isinstance(v, dict) and "docker.sock" in str(v.get("source", "")))
if sock != ["docker-proxy"]:
    bad("services mounting the Docker socket are %s, want [docker-proxy]" % sock)
api = svcs["api"]
if str(api.get("user", "")).split(":")[0] in ("", "0", "root"):
    bad("api must run as a non-root user, got %r" % api.get("user"))
if "docker-proxy:2375" not in str(api.get("environment")):
    bad("api must reach Docker through docker-proxy:2375")
members = sorted(n for n, sv in svcs.items() if "docker_control" in (sv.get("networks") or {}))
if members != ["api", "docker-proxy"]:
    bad("docker_control members are %s, want [api, docker-proxy]" % members)
if not cfg["networks"]["docker_control"].get("internal"):
    bad("docker_control must be internal")
proxy = svcs["docker-proxy"]
if sorted(proxy.get("networks") or {}) != ["docker_control"]:
    bad("docker-proxy must be on docker_control only")
if not proxy.get("read_only") or "ALL" not in (proxy.get("cap_drop") or []) or str(proxy.get("user", "")).split(":")[0] in ("", "0", "root"):
    bad("docker-proxy must be non-root, read-only, with all capabilities dropped")
for forbidden in ("ports",):
    if proxy.get(forbidden):
        bad("docker-proxy must not publish ports")
print("ok (%s): socket only on docker-proxy, api non-root, docker_control = %s" % (label, members))
PYEOF
  then FAIL=1; fi
done

# Model proxy topology (docs/org-model-credentials.md section 2.11, docs/runner-isolation.md "Model proxy"):
# `model-proxy` (stock caddy:2) is the only service a runner reaches that can ask for a key, and it asks
# `model-auth` (the API image, `--model-auth`) over an internal network nothing else is on. `model-auth`
# decrypts organisation keys, so it must be on no runner network and publish no port; `model-proxy` has no
# database, no Docker socket and no capabilities; the two share the front secret and nothing else.
echo "== model proxy topology =="
for entry in "docker-compose.yml:$json_std" "docker-compose.coolify.yml:$json_coolify"; do
  label="${entry%%:*}"; json="${entry#*:}"
  if ! python3 - "$label" "$json" <<'PYEOF'
import json, os, sys
label, cfg = sys.argv[1], json.loads(sys.argv[2])
svcs, nets = cfg["services"], cfg["networks"]
def bad(msg):
    print("BAD (%s): %s" % (label, msg), file=sys.stderr); sys.exit(1)
def envdict(svc):
    env = svcs[svc].get("environment") or {}
    if isinstance(env, list):
        env = dict(e.split("=", 1) for e in env if "=" in e)
    return env
for name in ("model-proxy", "model-auth"):
    if name not in svcs:
        bad("no %s service" % name)
mp, ma = svcs["model-proxy"], svcs["model-auth"]
if sorted(mp.get("networks") or {}) != ["agent_egress", "egress_out", "model_control", "runner_full"]:
    bad("model-proxy networks are %s, want agent_egress, egress_out, model_control, runner_full" % sorted(mp.get("networks") or {}))
if sorted(ma.get("networks") or {}) != ["default", "model_control"]:
    bad("model-auth networks are %s, want default and model_control only (never a runner network)" % sorted(ma.get("networks") or {}))
control = sorted(n for n, sv in svcs.items() if "model_control" in (sv.get("networks") or {}))
if control != ["model-auth", "model-proxy"]:
    bad("model_control members are %s, want [model-auth, model-proxy]" % control)
if not nets["model_control"].get("internal"):
    bad("model_control must be internal")
for name, sv in (("model-proxy", mp), ("model-auth", ma)):
    if sv.get("ports"):
        bad("%s must not publish ports" % name)
    if "ALL" not in (sv.get("cap_drop") or []) or "no-new-privileges:true" not in (sv.get("security_opt") or []):
        bad("%s must drop all capabilities and set no-new-privileges" % name)
# Stock caddy:2, used directly or (the Coolify file, which cannot bind-mount repository files) as the
# base of a build that only COPYs the Caddyfile in.
mp_image = mp.get("image")
if mp_image is None and isinstance(mp.get("build"), dict):
    df = os.path.join(mp["build"]["context"], mp["build"].get("dockerfile", "Dockerfile"))
    lines = [l.split() for l in open(df).read().splitlines() if l.strip() and not l.lstrip().startswith("#")]
    mp_image = lines[0][1] if lines and lines[0][0].upper() == "FROM" else None
    if any(w[0].upper() not in ("FROM", "COPY") for w in lines):
        bad("the model-proxy Dockerfile may only FROM and COPY, found %r" % [w[0] for w in lines])
if mp_image != "caddy:2":
    bad("model-proxy must be the stock caddy:2 image, got %r" % mp_image)
if any("docker.sock" in str(v) for v in (mp.get("volumes") or []) + (ma.get("volumes") or [])):
    bad("the model proxy services must not mount the Docker socket")
if str(ma.get("user", "")).split(":")[0] in ("", "0", "root"):
    bad("model-auth must run as a non-root user, got %r" % ma.get("user"))
if list(ma.get("command") or []) != ["--model-auth"]:
    bad("model-auth must run the API image with --model-auth, got %r" % ma.get("command"))
mpe, mae, ape = envdict("model-proxy"), envdict("model-auth"), envdict("api")
if "CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET" not in mpe or "CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET" not in mae:
    bad("model-proxy and model-auth must both be given the front secret")
if "CLOUD_AGENTS_MODEL_PROXY_FRONT_SECRET" in ape:
    bad("the API does not need the front secret and must not get it")
for forbidden in ("ENCRYPTION_KEY", "CLOUD_AGENTS_API_TOKEN", "CLOUD_AGENTS_MAINTENANCE_TOKEN", "CLOUD_AGENTS_PG_OWNER_PASSWORD"):
    if forbidden in mpe:
        bad("model-proxy must not hold %s" % forbidden)
for forbidden in ("CLOUD_AGENTS_API_TOKEN", "CLOUD_AGENTS_MAINTENANCE_TOKEN", "CLOUD_AGENTS_GITHUB_APP_PRIVATE_KEY"):
    if forbidden in mae:
        bad("model-auth must not hold %s" % forbidden)
if "postgres://cloudagents_app:" not in str(mae.get("LYRIC_CONFIG_DB_CONNECTION_URL", "")):
    bad("model-auth must use the service role, never the owner")
if "cloudagents_owner" in str(mae):
    bad("model-auth must not be given the owner role")
for var in ("CLOUD_AGENTS_MODEL_PROXY_ANTHROPIC_URL", "CLOUD_AGENTS_MODEL_PROXY_GOOGLE_URL"):
    if var not in ape:
        bad("api must carry %s" % var)
print("ok (%s): model-proxy on %s, model-auth on %s, model_control internal with %s" % (label, sorted(mp["networks"]), sorted(ma["networks"]), control))
PYEOF
  then FAIL=1; fi
done

exit $FAIL
