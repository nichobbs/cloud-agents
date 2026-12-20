# claude-code:base — Phase 1 runner image.
#
# Provides everything a Claude Code session needs inside an ephemeral
# container: the Claude Code CLI (via Node), the .NET 11 SDK, and the Lyric
# compiler so the agent can build/format/test Lyric code in the sandbox.
#
# Build:  docker build -t claude-code:base -f docker/Dockerfile .
# Context: the REPO ROOT, not docker/ — this Dockerfile COPYs from both
#   docker/ and shim/, so the build context must be wide enough to see both.
#   (Every COPY below is written repo-root-relative accordingly.)
# Arch:   builds natively for whichever platform `docker build`/`docker
#   compose build` runs on (amd64 or arm64) — see the shim-builder stage's
#   RID-detection step below. This used to hard-force linux/amd64
#   unconditionally (docs/phase1-core-loop.md §Constraints, written when
#   that was believed to be the only architecture Lyric released for), which
#   made this Dockerfile silently depend on QEMU user-mode emulation on any
#   arm64 host — and broke outright on a real Coolify host that didn't have
#   it registered (exec format error, surfacing only as BuildKit's opaque
#   "exit code: 255" with no inner stderr). Lyric actually publishes
#   linux-arm64 releases too (scripts/install.sh already handled this RID),
#   so there's no reason to force emulation on arm64 hosts at all.

# ─── Stage 1: build cloud-agents-shim (docs/phase6-mcp-callbacks.md §5) ──────
#
# The in-container MCP callback server, built from shim/ via the Lyric
# compiler. This used to be built OUTSIDE Docker by scripts/build-docker.sh's
# stage_shim step and copied in as docker/shim-dist/ — but that only worked
# when something ran that script before invoking `docker build`, which no
# generic orchestrator does. Coolify's `docker compose build` (and a bare
# `docker build`) just runs this Dockerfile directly, so shim-dist/ never
# existed and `COPY shim-dist/ ...` failed with "not found" (confirmed
# 2026-07-20). Building the shim in its own stage here makes the image
# buildable standalone by any orchestrator, with no external pre-build step.
FROM mcr.microsoft.com/dotnet/sdk:11.0 AS shim-builder

# Resolution uses `curl -sI .../releases/latest` (a plain web redirect) and
# extracts the version from the redirect's `Location: .../tag/vX.Y.Z`
# header, exactly mirroring ci.yml's already-proven "Resolve latest Lyric
# release" step — NOT api.github.com's REST API, which a real CI run of an
# redirect this now uses instead isn't subject to that API rate limit.
# Retries via an explicit bash loop (curl's --retry still wouldn't help on
# a genuine, if rare, redirect-page hiccup) rather than trusting --retry's
# narrower default retry conditions.
#
# On build caching (#655): a RUN instruction's cache key depends only on
# its own instruction TEXT, never on what it actually printed or fetched at
# runtime — so once this layer is cached, the resolved "latest" stays
# frozen at that value until something upstream (the base image digest,
# an earlier instruction) invalidates the cache, exactly like any other
# RUN. Docker's ADD-from-URL instruction is documented to auto-invalidate
# on a remote Last-Modified/ETag change and was tried here specifically to
# counter that — but it has no retry/fallback of its own, and a live test
# against api.github.com (before the switch to the web-redirect approach
# above) reproduced a bare, non-retried 403 that failed the ENTIRE build
# outright, before the retried curl fallback below ever got a chance to
# run. That trades "may go stale under caching" for "a new unretried
# hard-failure point" — a worse tradeoff, especially given the Coolify
# failure that motivated this whole change may itself have been exactly
# this kind of transient reachability blip. Rejected; not used. Freshness
# here instead comes from: any cache-cold build (a new host, a pruned
# cache, an upstream base-image digest bump) naturally re-resolving to
# whatever's actually latest at that time, the resolved version always
# being visible in the build log, and the override always being available
# — a real improvement over the prior hardcoded pin (which needed a manual
# commit to ever change at all) without adding a new failure mode. Forcing
# a fresh resolution on an otherwise-warm cache is an operational concern
# (docker build --no-cache, or Coolify's "Force rebuild (without cache)" —
# see deploy/COOLIFY.md "Picking up a newer Lyric release" for the concrete
# steps and a known Coolify-side caveat, #661), not something baked into
# the Dockerfile.
ARG LYRIC_VERSION=""
COPY MIN_LYRIC_VERSION /tmp/min-lyric-version.txt

# Split into three separate RUN steps (was one combined chain) so a build
# failure's Dockerfile line number actually narrows down which of
# apt-get/curl-resolve/curl-download failed, instead of pointing at a single
# ~20-line RUN covering all three — a real Coolify failure on this exact
# block (nichobbs/cloud-agents#654 postmortem) only ever surfaced BuildKit's
# generic "process ... did not complete successfully: exit code: 255"
# wrapper with no inner stderr visible in Coolify's UI, and the combined
# chain gave no way to tell which command inside it actually failed.
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Optional corporate/proxy root CA trust (e.g. Zscaler TLS inspection) — see
# docker/extra-ca-certs/README.md. A no-op when that directory holds only
# its placeholder README (the common case); installs and trusts whatever
# .crt/.pem/.cer files a local build dropped in there otherwise. Must run before
# any of this stage's own outbound HTTPS calls (curl below, `lyric restore`
# in the shim build) — each build stage is its own container with its own
# CA trust store, so a host-trusted corporate root is invisible here
# without this. The actual split/trust logic lives in trust-extra-cas.sh
# (#686) — shared byte-for-byte across every runner Dockerfile's build
# stages instead of copy-pasted per file.
COPY docker/extra-ca-certs /tmp/extra-ca-certs
COPY docker/split-ca-bundle.sh docker/trust-extra-cas.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/split-ca-bundle.sh /usr/local/bin/trust-extra-cas.sh \
    && /usr/local/bin/trust-extra-cas.sh

# Lyric release RID matching THIS build's actual architecture (native — no
# --platform override above, so this is whatever the host/builder actually
# is), via the shared scripts/lyric-rid.sh (#675) — the same x86_64->
# linux-x64 / aarch64->linux-arm64 mapping scripts/install.sh and
# deploy/api.Dockerfile also use, from one source instead of three
# hand-copied case statements. Resolved once here and shared into stage 2
# via /tmp/lyric-rid.txt, same pattern as /tmp/lyric-version.txt below
# (#657) — both stages build on the same host in a single `docker build`
# invocation anyway, but this avoids re-running the resolution twice.
COPY scripts/lyric-rid.sh scripts/verify-lyric-checksum.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/lyric-rid.sh /usr/local/bin/verify-lyric-checksum.sh \
    && LYRIC_RID="$(/usr/local/bin/lyric-rid.sh)" \
    && echo -n "$LYRIC_RID" > /tmp/lyric-rid.txt

RUN if [ -z "$LYRIC_VERSION" ]; then \
         for attempt in 1 2 3; do \
           LYRIC_VERSION="$(curl -sI --connect-timeout 10 --max-time 30 https://github.com/nichobbs/lyric-lang/releases/latest | sed -n 's/.*tag\/v\([0-9.]*\).*/\1/p' | tr -d '\r')"; \
           [ -n "$LYRIC_VERSION" ] && break; \
           echo "attempt $attempt: could not resolve latest Lyric release tag, retrying..." >&2; \
           sleep 3; \
         done; \
       fi \
    && if [ -z "$LYRIC_VERSION" ]; then echo "ERROR: could not resolve the latest Lyric version after 3 attempts" >&2; exit 1; fi \
    && MIN_VERSION="$(cat /tmp/min-lyric-version.txt)" \
    && LOWEST="$(printf '%s\n%s\n' "$MIN_VERSION" "$LYRIC_VERSION" | sort -V | head -1)" \
    && if [ "$LOWEST" != "$MIN_VERSION" ]; then echo "ERROR: Lyric version $LYRIC_VERSION is below the documented floor MIN_LYRIC_VERSION ($MIN_VERSION)" >&2; exit 1; fi \
    && echo "Installing Lyric compiler v${LYRIC_VERSION}" \
    && echo -n "${LYRIC_VERSION}" > /tmp/lyric-version.txt

RUN LYRIC_VERSION="$(cat /tmp/lyric-version.txt)" \
    && LYRIC_RID="$(cat /tmp/lyric-rid.txt)" \
    && LYRIC_ARCHIVE="lyric-${LYRIC_VERSION}-${LYRIC_RID}.tar.gz" \
    && curl -fsSL --connect-timeout 10 --max-time 120 --retry 3 --retry-delay 3 \
        -o /tmp/lyric.tgz \
        "https://github.com/nichobbs/lyric-lang/releases/download/v${LYRIC_VERSION}/${LYRIC_ARCHIVE}" \
    && /usr/local/bin/verify-lyric-checksum.sh "$LYRIC_VERSION" /tmp/lyric.tgz "$LYRIC_ARCHIVE" \
    && mkdir -p /usr/local/bin \
    && tar -xzf /tmp/lyric.tgz -C /usr/local/bin \
    && rm -f /tmp/lyric.tgz
WORKDIR /src/shim
COPY shim/ ./
RUN lyric restore && lyric build

# ─── Stage 2: the runner image itself ────────────────────────────────────────
FROM mcr.microsoft.com/dotnet/sdk:11.0

ENV DEBIAN_FRONTEND=noninteractive

# Base tooling + Node and npm from standard APT repositories (plain HTTP, avoiding SSL intercept issues).
# gettext-base provides envsubst, used by docker/inject-library.sh to expand
# ${VAR} references in a seeded/user-authored MCP server's env values against
# this container's own credential env vars (#mcp-server-seeding).
RUN apt-get update && apt-get install -y --no-install-recommends \
        git bash make python3 python3-pip curl ca-certificates jq nodejs npm gettext-base \
    && rm -rf /var/lib/apt/lists/*

# Optional corporate/proxy root CA trust (e.g. Zscaler TLS inspection) — see
# docker/extra-ca-certs/README.md. A no-op when that directory holds only
# its placeholder README. Must run before npm install below, this stage's
# own outbound HTTPS call — a separate container from the shim-builder
# stage above, so its own CA trust needs the same treatment independently.
# Trusts the cert(s) both at the OS level (update-ca-certificates, for
# curl/git) AND via NODE_EXTRA_CA_CERTS — Node ships its own bundled CA
# store and does NOT consult the OS trust store, so update-ca-certificates
# alone is not enough to get npm past a corporate proxy's re-signed certs
# (confirmed: npm still failed SELF_SIGNED_CERT_IN_CHAIN after
# update-ca-certificates alone reported the cert added). trust-extra-cas.sh
# (#686) always (re)writes the combined pem, even empty, so
# NODE_EXTRA_CA_CERTS can be set unconditionally below at the image level —
# an empty file here does NOT mean "harmless no-op" at runtime (confirmed
# false, docs/BUILD.md: it broke TLS validation for claude's bundled Node
# runtime); docker/sanitize-empty-node-extra-ca-certs.sh, sourced by
# entrypoint.sh, is what actually makes the empty case safe, by unsetting
# this env var at container runtime before the harness is invoked.
COPY docker/extra-ca-certs /tmp/extra-ca-certs
COPY docker/split-ca-bundle.sh docker/trust-extra-cas.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/split-ca-bundle.sh /usr/local/bin/trust-extra-cas.sh \
    && /usr/local/bin/trust-extra-cas.sh
ENV NODE_EXTRA_CA_CERTS=/usr/local/share/ca-certificates/extra-combined.pem

# Harness CLIs and uv are installed at their newest release that is at least
# HARNESS_CLI_MIN_AGE_DAYS old (a cool-down against compromised releases; 0
# takes the newest) and checked against the flags cloud-agents passes them,
# falling back to a known-good release if that check fails
# (docker/install-harness-cli.sh). Each ADD fetches the registry's or
# installer's current `latest` on every build; Docker reruns the install step
# only when that content changes, i.e. on a new release.
ARG HARNESS_CLI_MIN_AGE_DAYS=7
COPY docker/check-harness-cli.sh docker/install-harness-cli.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/check-harness-cli.sh /usr/local/bin/install-harness-cli.sh

ADD https://registry.npmjs.org/@anthropic-ai/claude-code/latest /tmp/cli-latest/claude.json
RUN install-harness-cli.sh --latest-json /tmp/cli-latest/claude.json claude

# OpenCode CLI, as a worker for docker/delegate-task.sh (docs/delegation.md):
# Claude Code stays the orchestrator on the owner's subscription and hands
# well-specified tasks to cheaper or free models through `opencode run`.
# Installed the same way as in docker/Dockerfile.opencode.
ADD https://registry.npmjs.org/opencode-ai/latest /tmp/cli-latest/opencode.json
RUN install-harness-cli.sh --latest-json /tmp/cli-latest/opencode.json opencode

# GitHub CLI (gh): lets an agent session interact with GitHub (PRs, issues,
# checks) via `gh`/`gh api` without needing a GitHub MCP server or hand-
# rolled curl+jq calls. Installed from the official apt repository
# (cli.github.com/packages) rather than a pinned github.com release
# tarball, matching this Dockerfile's own use of plain APT for other
# mature, stable CLIs (git, jq, nodejs) above — and unlike a github.com
# release download, this repo is reachable even when a build environment's
# proxy restricts direct github.com access (the exact constraint that
# forces the Lyric compiler's redirect-based version resolution above).
# Installed after the CA-trust step so the keyring/package fetch works
# behind a TLS-intercepting proxy too. Deliberately NOT version-pinned,
# and with no known-good fallback: the apt repo only ever
# serves the newest gh, so an exact `gh=<version>` pin fails the build as
# soon as a new gh ships (2.100.0 did). Installs whatever is current when
# this layer is (re)built.
RUN mkdir -p -m 755 /etc/apt/keyrings \
    && curl -fsSL --connect-timeout 10 --max-time 30 --retry 3 --retry-delay 3 \
        https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/*

# uv/uvx: a standalone Rust binary (no Python runtime dependency of its own),
# installed system-wide so it's on PATH regardless of which user runs a
# session. Needed to launch the official `mcp-server-fetch` MCP server (the
# seeded "fetch" default, seed/mcp-servers/fetch.json) via `uvx
# mcp-server-fetch` — deliberately the official reference implementation
# (github.com/modelcontextprotocol/servers) rather than a smaller
# single-maintainer npm alternative, since this ships to every user by
# default. Installed by install-harness-cli.sh, like the CLIs above.
ADD https://astral.sh/uv/install.sh /tmp/cli-latest/uv-install.sh
RUN UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 install-harness-cli.sh --latest-json /tmp/cli-latest/uv-install.sh uv

# Install the Lyric compiler to a system location — the EXACT SAME version
# AND architecture RID the shim-builder stage above already resolved and
# floor-checked (#657), via the shared /tmp/lyric-version.txt and
# /tmp/lyric-rid.txt it wrote. No independent ARG/resolution/floor-check/
# arch-detection here: a single source of truth instead of two stages each
# re-deriving it (and, before this stage also builds natively — no
# --platform override on this FROM either — potentially disagreeing on
# which architecture they're even installing for).
COPY --from=shim-builder /tmp/lyric-version.txt /tmp/lyric-version.txt
COPY --from=shim-builder /tmp/lyric-rid.txt /tmp/lyric-rid.txt
COPY scripts/verify-lyric-checksum.sh /usr/local/bin/verify-lyric-checksum.sh
RUN chmod +x /usr/local/bin/verify-lyric-checksum.sh \
    && LYRIC_VERSION="$(cat /tmp/lyric-version.txt)" \
    && LYRIC_RID="$(cat /tmp/lyric-rid.txt)" \
    && LYRIC_ARCHIVE="lyric-${LYRIC_VERSION}-${LYRIC_RID}.tar.gz" \
    && echo "Installing Lyric compiler v${LYRIC_VERSION} (${LYRIC_RID})" \
    && curl -fsSL --connect-timeout 10 --max-time 120 --retry 3 --retry-delay 3 \
        -o /tmp/lyric.tgz \
        "https://github.com/nichobbs/lyric-lang/releases/download/v${LYRIC_VERSION}/${LYRIC_ARCHIVE}" \
    && /usr/local/bin/verify-lyric-checksum.sh "$LYRIC_VERSION" /tmp/lyric.tgz "$LYRIC_ARCHIVE" \
    && rm -f /tmp/lyric-version.txt /tmp/lyric-rid.txt \
    && tar -xzf /tmp/lyric.tgz -C /usr/local/bin \
    && rm -f /tmp/lyric.tgz \
    && lyric --version

# Non-root user. The home directory is mounted from the per-user credential
# volume at runtime (holds the authenticated ~/.claude folder).
RUN useradd --create-home --home-dir /home/claude-user --shell /bin/bash claude-user
WORKDIR /workspace
RUN chown claude-user:claude-user /workspace

# cloud-agents-shim, built in the shim-builder stage above. Shipped
# unconditionally; docker/entrypoint.sh's CLOUD_AGENTS_MCP_CALLBACKS gate
# (default off) controls whether it's ever actually registered/invoked.
COPY --from=shim-builder /src/shim/bin/. /opt/cloud-agents-shim/
COPY docker/cloud-agents-shim /usr/local/bin/cloud-agents-shim

COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY docker/github-credential-helper.sh /usr/local/bin/github-credential-helper
COPY docker/ingress-registry.sh /usr/local/bin/ingress-registry-setup
COPY docker/handoff-push.sh /usr/local/bin/handoff-push
COPY docker/restore-claude-credentials.sh /usr/local/bin/restore-claude-credentials.sh
COPY docker/reconcile-repos.sh /usr/local/bin/reconcile-repos.sh
COPY docker/create-fallback-branch.sh /usr/local/bin/create-fallback-branch.sh
COPY docker/inject-library.sh /usr/local/bin/inject-library.sh
COPY docker/user-tools.sh /usr/local/bin/user-tools.sh
COPY docker/render-branch-policy.sh /usr/local/bin/render-branch-policy.sh
COPY docker/delegate-task.sh /usr/local/bin/delegate-task
# Shipped for its exclude_from_git helper (entrypoint.sh sources it, #792) —
# the claude harness keeps its own MCP registration, so register_callbacks_mcp
# itself is never called here.
COPY docker/register-callbacks-mcp.sh /usr/local/bin/register-callbacks-mcp.sh
COPY docker/repo-mcp-trust.sh /usr/local/bin/repo-mcp-trust.sh
# entrypoint.sh sources this (never runs it as its own process — see its own
# header comment for why) to unset NODE_EXTRA_CA_CERTS before the harness
# starts when no corporate/proxy root CA was baked in, avoiding the TLS
# breakage an empty extra-combined.pem causes for Node-based CLIs.
COPY docker/sanitize-empty-node-extra-ca-certs.sh /usr/local/bin/sanitize-empty-node-extra-ca-certs.sh
COPY docker/mcp-callbacks.json.template /etc/claude/mcp-callbacks.json.template
COPY docker/settings.json.template /etc/claude/settings.json.template
COPY docker/settings-callbacks.json.template /etc/claude/settings-callbacks.json.template
COPY docker/branch-policy-rules.md /etc/cloud-agents/branch-policy-rules.md
COPY docker/branch-policy-handoff.md /etc/cloud-agents/branch-policy-handoff.md
COPY docker/session-tools-guide.md /etc/cloud-agents/session-tools-guide.md
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/github-credential-helper /usr/local/bin/ingress-registry-setup /usr/local/bin/handoff-push /usr/local/bin/reconcile-repos.sh /usr/local/bin/create-fallback-branch.sh /usr/local/bin/inject-library.sh /usr/local/bin/render-branch-policy.sh /usr/local/bin/register-callbacks-mcp.sh /usr/local/bin/repo-mcp-trust.sh /usr/local/bin/sanitize-empty-node-extra-ca-certs.sh /usr/local/bin/cloud-agents-shim /usr/local/bin/delegate-task

# Build-time shim smoke test (#805/#814, same as the other four runner
# images): run the shim with no env and expect its own missing-required-env
# panic — proving the wrapper, dotnet, and the copied DLLs genuinely execute.
# Run from /tmp with core dumps off: the shim's missing-env panic aborts the process, and where
# the build host's kernel core_pattern is a bare "core" (Colima/Lima VMs) the dump lands in the
# cwd, /workspace, was baked into the image, and made every new session's workspace volume
# non-empty, so the entrypoint's `git clone` into /workspace failed. The rm clears any leftover.
RUN shim_out=$(cd /tmp && ulimit -c 0 && cloud-agents-shim 2>&1 || true) \
    && case "$shim_out" in \
         *CLOUD_AGENTS_API_URL*) echo "shim smoke test ok"; rm -f /workspace/core /workspace/core.* ;; \
         *) echo "shim smoke test FAILED — expected the missing-env panic, got: $shim_out" >&2; exit 1 ;; \
       esac

ENV HOME=/home/claude-user

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
