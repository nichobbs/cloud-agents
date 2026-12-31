//! Pure network-policy resolution: maps a profile's network_policy to a Docker
//! NetworkMode and the optional egress-proxy env vars.
//!
//! This lives in its own package rather than CloudAgents.Docker so the logic is
//! unit-testable: invoking ANY function from the async CloudAgents.Docker
//! package via the @test_module harness throws "The signature is incorrect."
//! (a documented Lyric runtime limitation, docs/lyric/gotchas.md), even for a
//! pure leaf function — so a test can't reach these while they live there. A
//! test importing this pure package hits no such limitation.
package CloudAgents.NetworkPolicy

import Std.Core
import extern System.Environment as Env
import extern System.String as DotNetString

// ─── Default-deny egress (docs/egress-policy.md) ─────────────────────────────
//
// A session's network policy is one of three words: `restricted` (the
// allowlisting proxy on an internal Docker network), `none` (no network) and
// `full` (a dedicated non-internal network, unrestricted egress). `full` is an EXPLICIT opt-in:
// no profile, an empty policy and an unrecognised value never become it.

/// The three policy words.
pub func isKnownPolicy(p: in String): Bool {
  return p == "restricted" or p == "none" or p == "full"
}

/// The policy a session with no profile (or a profile with an empty policy) gets,
/// from the raw `CLOUD_AGENTS_DEFAULT_NETWORK_POLICY` value: unset or empty is
/// `restricted`; exactly `restricted`, `none` or `full` is itself (an operator may
/// choose any of them, `full` being a deliberate opt-out of default-deny); anything
/// else (a typo, a different case, padding) FAILS CLOSED to `restricted`, never to
/// `full`.
pub func defaultNetworkPolicyFrom(raw: in String): String {
  if isKnownPolicy(raw) {
    return raw
  }
  return "restricted"
}

/// `defaultNetworkPolicyFrom` for the running configuration.
pub func defaultNetworkPolicy(): String {
  val raw = Env.GetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY")
  if DotNetString.IsNullOrEmpty(raw) {
    return "restricted"
  }
  return defaultNetworkPolicyFrom(raw)
}

/// The policy a session really gets, given what was stored (`raw`: "" for none)
/// and the deployment default: empty is the default; a known word is itself; an
/// UNKNOWN word (never written by the API, which validates, but possible through a
/// bad row or a future value) fails closed to `none`, never `full`.
pub func effectivePolicyWith(raw: in String, defaultPolicy: in String): String {
  if raw.length == 0 {
    return defaultPolicy
  }
  if isKnownPolicy(raw) {
    return raw
  }
  return "none"
}

/// `effectivePolicyWith` using the configured default.
pub func effectivePolicy(raw: in String): String {
  return effectivePolicyWith(raw, defaultNetworkPolicy())
}

/// The Docker network name a `full`-policy runner joins, from the raw
/// `CLOUD_AGENTS_FULL_NETWORK` value, or "" when there is none that may be used. The
/// compose stacks create it (non-internal, no other service attached, so a `full` runner
/// has the internet and nothing of ours). It is NEVER the shared `default` bridge any more
/// (#1374): `default`, `bridge`, `host`, `none` and a `container:` mode are refused here as
/// well as by the Docker proxy, so a deployment that still says `default` fails loudly (see
/// `fullNetworkProblem`) instead of putting runners next to the API.
pub func fullNetworkFrom(raw: in String): String {
  if raw.length == 0 {
    return ""
  }
  if raw == "default" or raw == "bridge" or raw == "host" or raw == "none" or raw.startsWith("container:") {
    return ""
  }
  if trimAscii(raw) != raw {
    return ""
  }
  return raw
}

/// `fullNetworkFrom` for the running configuration.
pub func fullNetworkName(): String {
  val raw = Env.GetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK")
  if DotNetString.IsNullOrEmpty(raw) {
    return ""
  }
  return fullNetworkFrom(raw)
}

/// Why a session with this policy cannot be started for want of a full network, or ""
/// when it can. Only an effective `full` needs one. The container start path refuses the
/// run with this text rather than silently isolating it ("none") or, worse, using the
/// default bridge, so an operator who upgraded without setting CLOUD_AGENTS_FULL_NETWORK
/// sees why every `full` run fails.
pub func fullNetworkProblem(policyRaw: in String): String {
  if effectivePolicy(policyRaw) != "full" {
    return ""
  }
  if fullNetworkName().length > 0 {
    return ""
  }
  return "this session's network policy is 'full' but CLOUD_AGENTS_FULL_NETWORK is not set to a usable Docker network name (unset, or one of default, bridge, host, none, container:*). Runners no longer join the shared default bridge (docs/runner-isolation.md); set it to the dedicated runner network the compose files create (cloud-agents-runner-full)"
}

/// One startup line about the `full` network, a WARNING when it is missing.
pub func fullNetworkBanner(): String {
  val name = fullNetworkName()
  if name.length > 0 {
    return "Full-policy runner network: " + name
  }
  return "WARNING: CLOUD_AGENTS_FULL_NETWORK is not set to a usable network name: sessions whose network policy is 'full' will be refused at start (runners no longer join the shared default bridge, docs/runner-isolation.md)"
}

/// Docker NetworkMode for a session's network policy. `""` (a policy with no
/// words, i.e. no profile) takes the deployment default (`restricted` unless
/// configured); "none" fully isolates the container; "full" joins the dedicated
/// non-internal runner network (CLOUD_AGENTS_FULL_NETWORK) and is reached ONLY by an
/// explicit "full". Never the shared default bridge (#1374): with no usable full network
/// it fails closed to "none" (and the start path refuses the run with a message, see
/// `fullNetworkProblem`).
///
/// "restricted" must never fall through to full egress (#247). If the operator
/// has provisioned an egress network — CLOUD_AGENTS_RESTRICTED_NETWORK, a Docker
/// network (`internal: true`) whose only route out is an allowlisting proxy (the
/// compose stacks in deploy/ ship one) — the container joins it; otherwise
/// "restricted" fails closed to full isolation ("none") rather than the default
/// bridge. This is network-level enforcement: the advisory HTTP(S)_PROXY vars from
/// proxyEnvForPolicy alone don't restrict anything (a process can ignore them).
pub func networkModeForPolicy(policyRaw: in String): String {
  val policy = effectivePolicy(policyRaw)
  if policy == "none" {
    return "none"
  }
  if policy == "restricted" {
    val net = Env.GetEnvironmentVariable("CLOUD_AGENTS_RESTRICTED_NETWORK")
    if DotNetString.IsNullOrEmpty(net) {
      return "none"
    }
    return net
  }
  val full = fullNetworkName()
  if full.length == 0 {
    return "none"
  }
  return full
}

/// The host part of a URL (`http://api:8080/x` is `api`, `https://[::1]:1` is
/// `::1`), "" when there is none. Only for building NO_PROXY.
pub func hostOfUrl(url: in String): String {
  var rest = url
  val schemeAt = rest.indexOf("://")
  if schemeAt >= 0 {
    rest = rest.substring(schemeAt + 3, rest.length - schemeAt - 3)
  }
  // The authority ends at the first `/`, `?` or `#` (so `http://host?x=1` is `host`).
  var authEnd = rest.length
  for delim in ["/", "?", "#"] {
    val found = rest.indexOf(delim)
    if found >= 0 and found < authEnd {
      authEnd = found
    }
  }
  rest = rest.substring(0, authEnd)
  val at = rest.indexOf("@")
  if at >= 0 {
    rest = rest.substring(at + 1, rest.length - at - 1)
  }
  if rest.startsWith("[") {
    val close = rest.indexOf("]")
    if close > 0 {
      return rest.substring(1, close - 1)
    }
    return ""
  }
  val colon = rest.indexOf(":")
  if colon >= 0 {
    rest = rest.substring(0, colon)
  }
  return rest
}

/// The NO_PROXY list a restricted container gets: the callback API's host (it is
/// reached directly over the internal network, not through the proxy), the proxy
/// itself, loopback, and anything the operator adds in CLOUD_AGENTS_EGRESS_NO_PROXY.
pub func noProxyList(callbackUrl: in String, proxyUrl: in String, extra: in String): String {
  var parts: slice[String] = []
  val cb = hostOfUrl(callbackUrl)
  if cb.length > 0 {
    parts = parts.append(cb)
  }
  val px = hostOfUrl(proxyUrl)
  if px.length > 0 {
    parts = parts.append(px)
  }
  parts = parts.append("localhost")
  parts = parts.append("127.0.0.1")
  val more = splitByComma(extra)
  for m in more {
    parts = parts.append(m)
  }
  var joined = ""
  for part in parts {
    joined = if joined.length == 0 { part } else { joined + "," + part }
  }
  return joined
}

/// The egress proxy URL a container of this policy is pointed at, "" when it gets none.
pub func proxyUrlForPolicy(policyRaw: in String): String {
  if effectivePolicy(policyRaw) != "restricted" {
    return ""
  }
  val proxy = Env.GetEnvironmentVariable("CLOUD_AGENTS_EGRESS_PROXY")
  return if DotNetString.IsNullOrEmpty(proxy) { "" } else { proxy }
}

/// Proxy env vars for the 'restricted' network policy: point the container at
/// the egress proxy named by CLOUD_AGENTS_EGRESS_PROXY, if configured, with a
/// NO_PROXY that keeps the callback API direct, and NODE_USE_ENV_PROXY=1 so Node's
/// own fetch (the Node-based harness CLIs) honours the variables. These are a
/// convenience for proxy-aware clients on top of the network-level enforcement in
/// networkModeForPolicy (which fails closed to full isolation when no restricted
/// network is configured) — they do not themselves restrict egress. With no proxy
/// configured the container gets no proxy vars.
pub func proxyEnvForPolicy(policyRaw: in String): slice[String] {
  val empty: slice[String] = []
  val proxy = proxyUrlForPolicy(policyRaw)
  if proxy.length == 0 {
    return empty
  }
  var extra = Env.GetEnvironmentVariable("CLOUD_AGENTS_EGRESS_NO_PROXY")
  if DotNetString.IsNullOrEmpty(extra) {
    extra = ""
  }
  val noProxy = noProxyList(callbackApiUrl(), proxy, extra)
  return [
    "HTTP_PROXY=" + proxy,
    "HTTPS_PROXY=" + proxy,
    "http_proxy=" + proxy,
    "https_proxy=" + proxy,
    "NO_PROXY=" + noProxy,
    "no_proxy=" + noProxy,
    "NODE_USE_ENV_PROXY=1"
  ]
}

func isTrimmableSpace(c: in String): Bool {
  return c == " " or c == "\t" or c == "\r" or c == "\n"
}

/// Strip leading/trailing spaces, tabs, CR, and LF (hand-rolled scan, not
/// `String.Trim()` — matching this repo's other per-file `trimSpaces`
/// helpers, e.g. `handlers/highlights.l`, `workspace.l`).
func trimAscii(s: in String): String {
  var start = 0
  var stop = s.length.toInt()
  while start < stop and isTrimmableSpace(s.substring(start, 1)) {
    start = start + 1
  }
  while stop > start and isTrimmableSpace(s.substring(stop - 1, 1)) {
    stop = stop - 1
  }
  return s.substring(start, stop - start)
}

/// Split `s` on literal commas into trimmed, non-empty pieces, dropping
/// empty-after-trim runs (leading/trailing/doubled commas, or a piece that's
/// only whitespace). Hand-rolled char scan, not `String.split()` — no proven
/// working precedent for that method in this codebase (docs/lyric/gotchas.md)
/// — mirroring this file's own `lastColonIndex`/`containsDot` scan idiom.
/// Trims each piece so `"1.1.1.1, 8.8.8.8"` (a space after the comma, the
/// natural way most people write a list) doesn't produce a leading-space
/// entry that Docker's daemon would reject as an invalid IP at
/// container-create time — see the #1126 review finding on this PR.
func splitByComma(s: in String): slice[String] {
  var result: slice[String] = []
  var start = 0
  var i = 0
  while i < s.length {
    if s.substring(i, 1) == "," {
      val piece = trimAscii(s.substring(start, i - start))
      if piece.length > 0 {
        result = result.append(piece)
      }
      start = i + 1
    }
    i = i + 1
  }
  val lastPiece = trimAscii(s.substring(start, s.length - start))
  if lastPiece.length > 0 {
    result = result.append(lastPiece)
  }
  return result
}

/// Explicit DNS resolver list to pin on a runner container, or empty when
/// none should be pinned.
///
/// Only meaningful for the 'full' (and un-profiled/default) policy, whose
/// containers land on Docker's default `bridge` network — see
/// `Lyric.Docker.createContainerWithNetworkAndDns`'s own doc comment for why
/// that network's DNS resolution is unreliable: it copies the DAEMON HOST's
/// own `/etc/resolv.conf` rather than using Docker's embedded DNS, so a host
/// whose resolver is a loopback stub (e.g. `systemd-resolved`'s 127.0.0.53,
/// the common case on modern Debian/Ubuntu) leaves such containers unable to
/// resolve external hosts. `restricted` and `none` get an empty list here —
/// a restricted-network container should rely on that named network's own
/// (embedded, or egress-proxy-routed) DNS story instead of an override that
/// could break resolution of a same-network peer's container name, and
/// `none` has no network stack to pin DNS on at all.
///
/// Operator-overridable via `CLOUD_AGENTS_RUNNER_DNS` (comma-separated, e.g.
/// `1.1.1.1, 8.8.8.8` — surrounding whitespace around each entry is
/// trimmed); set it to `off` (case-insensitive, surrounding whitespace
/// tolerated — e.g. `OFF`, ` off `) to opt out and fall back to whatever
/// the daemon host's own default-bridge DNS resolution does (the
/// pre-existing, un-pinned behavior — also the right choice for a host with
/// a working custom/corporate/split-horizon resolver this override would
/// otherwise shadow). Defaults to Cloudflare's public resolvers when unset.
pub func runnerDnsServers(policyRaw: in String): slice[String] {
  val empty: slice[String] = []
  // Only an effective "full" lands on the dedicated full network (explicit DNS keeps its
  // resolution independent of the host's); no profile now defaults
  // to the restricted network, which has its own DNS.
  if effectivePolicy(policyRaw) != "full" {
    return empty
  }
  val override = Env.GetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS")
  if DotNetString.IsNullOrEmpty(override) {
    return ["1.1.1.1", "1.0.0.1"]
  }
  // Case/whitespace-tolerant: an un-normalized "OFF" or " off " must never
  // fall through to splitByComma and come back as a single-entry
  // ["off"]/["OFF"] "DNS server" list — Docker's daemon would reject that as
  // an invalid IP at container-create time, breaking every session start
  // (#1128).
  if toLowerInvariant(trimAscii(override)) == "off" {
    return empty
  }
  return splitByComma(override)
}

// ─── Phase 6: MCP callbacks (docs/phase6-mcp-callbacks.md) ───────────────────
//
// Stage 4 (docs/phase6 §8): on by default now that the in-container shim
// (`cloud-agents-shim`, stage 3) ships in every runner image — see
// CloudAgents.Docker, which reads this flag before minting a callback token
// or injecting the two callback env vars, and docker/entrypoint.sh, which
// reads the SAME env var name (mirroring this same on-unless-"0" default in
// shell) before registering the shim's MCP-server entry or adding
// `--permission-prompt-tool`. An operator opts OUT with
// CLOUD_AGENTS_MCP_CALLBACKS=0. The entrypoint's existing guards (template
// present, env vars minted) keep a run working even when the flag is on but
// no token was minted (mint failure, pre-Phase-6 upgrade path) — see
// docker_manager.l's best-effort mint comment and entrypoint.sh's template
// existence checks.
/// Whether the MCP-callback feature is enabled for this deployment.
pub func callbacksFeatureEnabled(): Bool {
  return Env.GetEnvironmentVariable("CLOUD_AGENTS_MCP_CALLBACKS") != "0"
}

/// The operator-set CLOUD_AGENTS_CALLBACK_TIMEOUT_MS, or "" when unset.
/// Forwarded verbatim into session containers by CloudAgents.Docker so the
/// shim's client-side deadline and the host-side backstop share one knob
/// (#528). Not validated here — both consumers fall back to their default
/// on an unparseable value.
pub func callbackTimeoutOverride(): String {
  val raw = Env.GetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_TIMEOUT_MS")
  if DotNetString.IsNullOrEmpty(raw) {
    return ""
  }
  return raw
}

/// Base URL of the host API as reachable from the container network — the
/// value injected as CLOUD_AGENTS_API_URL (docs/phase6 §2). Configurable
/// because the reachable address depends entirely on the deployment's Docker
/// networking (bridge vs. host-gateway vs. a custom network); the
/// `host.docker.internal` default only works out of the box on Docker
/// Desktop.
pub func callbackApiUrl(): String {
  val url = Env.GetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_API_URL")
  if DotNetString.IsNullOrEmpty(url) {
    return "http://host.docker.internal:8080"
  }
  return url
}

/// The raw CLOUD_AGENTS_CALLBACK_API_URL ("" when unset), without callbackApiUrl()'s default.
pub func callbackApiUrlConfigured(): String {
  val url = Env.GetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_API_URL")
  if DotNetString.IsNullOrEmpty(url) {
    return ""
  }
  return url
}

/// A warning for the one callback misconfiguration that silently breaks every
/// restricted session: callbacks are on, the session is restricted, and
/// CLOUD_AGENTS_CALLBACK_API_URL is unset, so the container is told to call
/// `host.docker.internal`, which the internal agent network cannot reach.
/// "" when there is nothing to warn about. `callbackUrlEnv` is the raw
/// variable value (not callbackApiUrl(), which substitutes the default).
pub func callbackUnreachableWarning(policyRaw: in String, callbacksOn: in Bool, callbackUrlEnv: in String): String {
  if not callbacksOn {
    return ""
  }
  if effectivePolicy(policyRaw) != "restricted" {
    return ""
  }
  if callbackUrlEnv.length > 0 {
    return ""
  }
  return "WARNING: CLOUD_AGENTS_CALLBACK_API_URL is not set, so a restricted session is told to call " +
    "http://host.docker.internal:8080, which the internal agent network cannot reach; its MCP callbacks will fail. " +
    "Set it to the callback gateway (http://callback-gateway:8080 in the shipped compose files)."
}

/// networkModeForPolicy, extended to admit outbound calls to the host
/// callback API for a "none" (fully isolated) session when callbacks are
/// enabled — exactly enough to reach the callback origin, and nothing else
/// new (#docs/phase6 §5). Only takes effect when BOTH `callbacksEnabled` is
/// true AND the operator has configured a dedicated callback-only Docker
/// network via CLOUD_AGENTS_CALLBACK_NETWORK (typically an `--internal`
/// network whose only reachable host is this API — the same "provision an
/// egress network" pattern 'restricted' already uses via
/// CLOUD_AGENTS_RESTRICTED_NETWORK). Without that opt-in, behaviour is
/// byte-for-byte identical to networkModeForPolicy — a "none" session stays
/// fully isolated, and 'restricted'/'full' are untouched (an operator who
/// wants restricted sessions to reach the callback API adds the callback
/// origin to their existing egress allowlist, same as any other required
/// egress).
pub func networkModeForPolicyWithCallbacks(policyRaw: in String, callbacksEnabled: in Bool): String {
  val policy = effectivePolicy(policyRaw)
  if callbacksEnabled and policy == "none" {
    val net = Env.GetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_NETWORK")
    if not DotNetString.IsNullOrEmpty(net) {
      return net
    }
  }
  return networkModeForPolicy(policy)
}

// ─── Docker transport selection (#377) ───────────────────────────────────────
//
// CloudAgents.Docker.dockerClient() picks between the TCP and Unix-socket
// Docker transports based on CLOUD_AGENTS_DOCKER_TCP_HOST — see that
// function's doc comment for the full rationale (the socket transport's
// upstream dependency is absent from a standalone compiled program's
// output). The branch DECISION is pure (env var present-and-non-empty -> TCP
// at that host:port; present-but-empty or absent -> socket) but lived
// entirely inside CloudAgents.Docker, an async-bearing package a
// @test_module can't invoke even a single pure function from (docs/lyric/
// gotchas.md) — so it had zero test coverage. Extracted here, the same way
// networkModeForPolicy/proxyEnvForPolicy were split out of CloudAgents.Docker
// for exactly this reason, so the three branches (TCP / empty-falls-back-to-
// socket / absent-falls-back-to-socket) are unit-testable.
/// Which Docker transport dockerClient() should use, given the result of
/// looking up CLOUD_AGENTS_DOCKER_TCP_HOST (`Some(value)` when the env var is
/// set, `None` when it is absent or unreadable — the caller normalizes
/// Std.Environment.getVar's `Result[String, IOError]` to this before calling,
/// so this package stays free of any Std.Environment error type).
pub union DockerTransport {
  case Tcp(hostPort: String)
  case Socket
}

/// Pure decision: a set-and-non-empty value selects TCP at that host:port;
/// a set-but-empty value or an absent value both fall back to the
/// Unix-socket default.
pub func dockerTransportFor(hostPortVar: in Option[String]): DockerTransport {
  return match hostPortVar {
    case Some(hostPort) -> if hostPort.length > 0 { Tcp(hostPort = hostPort) } else { Socket }
    case None -> Socket
  }
}

/// One startup line stating how the API reaches Docker (docs/runner-isolation.md). Through
/// `CLOUD_AGENTS_DOCKER_TCP_HOST` it talks to the mediating proxy, which enforces the runner
/// isolation policy; without it the API talks to the daemon socket directly, where nothing
/// does: development only.
pub func dockerTransportBanner(hostPortVar: in Option[String]): String {
  return match dockerTransportFor(hostPortVar) {
    case Tcp(hostPort) -> "Docker transport: tcp://" + hostPort + " (the runner isolation policy is enforced by the Docker proxy there; nothing here checks that it is one)"
    case Socket -> "WARNING: Docker transport: the daemon socket DIRECTLY (CLOUD_AGENTS_DOCKER_TCP_HOST is not set): no proxy enforces the runner isolation policy (capabilities, limits, binds, images) and this process can start a privileged container. Fine for development; production must use the docker-proxy service (docs/runner-isolation.md)"
  }
}

/// `dockerTransportBanner` over the process environment.
pub func dockerTransportBannerNow(): String {
  val v = Env.GetEnvironmentVariable("CLOUD_AGENTS_DOCKER_TCP_HOST")
  if DotNetString.IsNullOrEmpty(v) {
    return dockerTransportBanner(None)
  }
  return dockerTransportBanner(Some(value = v))
}

// ─── DNS-based SSRF bypass guard for repoUrl (#300) ─────────────────────────
//
// `CloudAgents.Handlers.isBlockedRepoHost` only ever inspected the LITERAL
// repoUrl hostname string against a blocklist of loopback/private/link-local
// hostnames and obvious IP-literal forms (reusing
// `CloudAgents.Webhooks.isBlockedWebhookHost`). A public DNS name an
// attacker controls (e.g. `evil.example.com` -> `169.254.169.254`) sails
// straight through that check — the SSRF only happens later, at `git clone`
// time, inside the session's Docker container. Before default-deny egress that
// container's default `network_policy` was `'full'` (unrestricted bridge egress);
// it is now `'restricted'` unless a profile says `'full'`, which narrows what a
// resolved-to-internal address can reach but does not replace this check. Unlike the
// webhook-delivery path the literal check was borrowed from, there is no
// secondary backstop for repoUrl in the common (no-profile) case, so
// resolving the hostname and checking every answer against the same
// private/loopback/link-local/ULA/metadata ranges is the only remaining
// control.
//
// This stays a synchronous BCL call (no `async func`), so — like everything
// else in this file — it stays reachable from a plain @test_module (docs/
// lyric/gotchas.md's async-package test restriction doesn't apply). The
// `localhost` host used in tests resolves via the local NSS/hosts-file
// lookup on every platform this runs on, never a real network query, so the
// suite stays offline.
//
// Still not a complete fix for TOCTOU/DNS-rebinding (the answer could change
// between this check and the later `git clone`) — that residual risk is the
// same one `isBlockedWebhookHost`'s own doc comment already calls out for
// the webhook path, and closing it fully needs re-checking at connect time
// inside the clone itself (or the network_policy-level defense-in-depth
// #300 also suggests: default un-profiled sessions to a restricted network).

extern type IPAddress = "System.Net.IPAddress"
extern type IPAddressArray = "System.Net.IPAddress[]"

// Explicit @externTarget binding (not the lighter `import extern X as Y`
// form network_policy.l otherwise uses for Environment) — that lighter form
// is only proven elsewhere for primitive returns; a complex array return
// type follows the explicit-binding shape confirmed working for
// AgentSessionArray/StringArray (session_manager.l).
@externTarget("System.Net.Dns.GetHostAddresses")
func dnsGetHostAddresses(host: in String): IPAddressArray = ()

@externInstance
@externTarget("System.Array.get_Length")
func ipAddressArrayLength(arr: in IPAddressArray): Int = ()

@externInstance
@externTarget("System.Array.GetValue")
func ipAddressArrayValue(arr: in IPAddressArray, index: in Int): IPAddress = ()

@externInstance
@externTarget("System.Net.IPAddress.ToString")
func ipAddressToString(ip: in IPAddress): String = ""

@externInstance
@externTarget("System.String.ToLowerInvariant")
func toLowerInvariant(s: in String): String = ()

/// Resolve `host` to its literal IP address strings via the real .NET
/// resolver (`System.Net.Dns.GetHostAddresses`), or `Err` with the
/// platform's message when resolution fails (unknown host, no resolver
/// reachable, ...). A bare IP-literal `host` round-trips with no network
/// query — the BCL parses it straight back out.
pub func resolveHostAddresses(host: in String): Result[slice[String], String] {
  return try {
    val addrs = dnsGetHostAddresses(host)
    val len = ipAddressArrayLength(addrs)
    var addrStrings: slice[String] = []
    var i = 0
    while i < len {
      addrStrings = addrStrings.append(ipAddressToString(ipAddressArrayValue(addrs, i)))
      i = i + 1
    }
    Ok(value = addrStrings)
  } catch Bug as b {
    Err(error = "DNS resolution of '" + host + "' failed: " + b.message)
  }
}

func digitValNp(c: in String): Int {
  if c == "0" {
    return 0
  }
  if c == "1" {
    return 1
  }
  if c == "2" {
    return 2
  }
  if c == "3" {
    return 3
  }
  if c == "4" {
    return 4
  }
  if c == "5" {
    return 5
  }
  if c == "6" {
    return 6
  }
  if c == "7" {
    return 7
  }
  if c == "8" {
    return 8
  }
  if c == "9" {
    return 9
  }
  return 0
}

/// The value of the digit run starting at `start` in `ip`, up to (but not
/// including) the next '.' or the end of the string. `ip` is assumed to be
/// canonical dotted-decimal (it always is here — the only caller passes a
/// `System.Net.IPAddress.ToString()` result, never a raw attacker string),
/// so no overflow guard is needed the way `isPrivate172` in webhooks.l needs
/// one against a fully attacker-controlled literal.
func octetStartingAt(ip: in String, start: in Int): Int {
  var n = 0
  var i = start
  while i < ip.length and ip.substring(i, 1) != "." {
    n = n * 10 + digitValNp(ip.substring(i, 1))
    i = i + 1
  }
  return n
}

/// Whether a canonical dotted-decimal IPv4 literal is loopback (127/8),
/// RFC1918 private (10/8, 172.16/12, 192.168/16), link-local — which
/// includes the cloud-metadata address 169.254.169.254 (169.254/16) — or the
/// unspecified address (0.0.0.0).
pub func isPrivateOrReservedIpv4(ip: in String): Bool {
  if ip.startsWith("127.") {
    return true
  }
  if ip.startsWith("10.") {
    return true
  }
  if ip.startsWith("192.168.") {
    return true
  }
  if ip.startsWith("169.254.") {
    return true
  }
  if ip == "0.0.0.0" {
    return true
  }
  if ip.startsWith("172.") {
    val second = octetStartingAt(ip, 4)
    return second >= 16 and second <= 31
  }
  return false
}

/// Index of the last ':' in `s`, or -1 if there is none.
func lastColonIndex(s: in String): Int {
  var idx = -1
  var i = 0
  while i < s.length {
    if s.substring(i, 1) == ":" {
      idx = i
    }
    i = i + 1
  }
  return idx
}

/// `s` up to (not including) its first '%' — strips a zone/scope-id suffix
/// .NET appends to a link-local IPv6 address's ToString() (e.g.
/// "fe80::1%3").
func stripZoneId(s: in String): String {
  var i = 0
  while i < s.length {
    if s.substring(i, 1) == "%" {
      return s.substring(0, i)
    }
    i = i + 1
  }
  return s
}

func containsDot(s: in String): Bool {
  var i = 0
  while i < s.length {
    if s.substring(i, 1) == "." {
      return true
    }
    i = i + 1
  }
  return false
}

/// Whether an IPv6 literal (zone id already stripped, case-folded) is
/// loopback (::1), unspecified (::), link-local (fe80::/10), or a unique
/// local address (fc00::/7, i.e. the first hex group starts "fc" or "fd") —
/// or, for an IPv4-mapped/-compatible form (contains a '.', e.g.
/// "::ffff:169.254.169.254"), whether the embedded IPv4 address is one of
/// the above IPv4 categories.
pub func isPrivateOrReservedIpv6(ipRaw: in String): Bool {
  val ip = toLowerInvariant(stripZoneId(ipRaw))
  if ip == "::1" or ip == "::" {
    return true
  }
  if containsDot(ip) {
    val colonIdx = lastColonIndex(ip)
    val embedded = ip.substring(colonIdx + 1, ip.length - colonIdx - 1)
    return isPrivateOrReservedIpv4(embedded)
  }
  if ip.startsWith("fe8") or ip.startsWith("fe9") or ip.startsWith("fea") or ip.startsWith("feb") {
    return true // fe80::/10 link-local
  }
  if ip.startsWith("fc") or ip.startsWith("fd") {
    return true // fc00::/7 unique local address
  }
  return false
}

/// Whether a resolved literal address string (as returned by
/// `resolveHostAddresses`) is loopback/private/link-local/ULA/metadata,
/// dispatching on IPv4 vs. IPv6 by the presence of a ':'.
pub func isPrivateOrReservedIpLiteral(ip: in String): Bool {
  if ip.contains(":") {
    return isPrivateOrReservedIpv6(ip)
  }
  return isPrivateOrReservedIpv4(ip)
}

/// Whether `host` resolves to any loopback/private/link-local/ULA/metadata
/// address — the DNS-based half of the repoUrl SSRF guard (#300); the
/// literal-hostname half stays in `isBlockedWebhookHost`. Fails CLOSED: a
/// host that cannot be resolved at all is treated as blocked, since there is
/// no address to have verified safe (and if it's genuinely unresolvable,
/// the later `git clone` cannot succeed either, so nothing legitimate is
/// lost).
pub func isBlockedResolvedHost(host: in String): Bool {
  match resolveHostAddresses(host) {
    case Ok(addrs) -> {
      var blocked = false
      var i = 0
      while i < addrs.length {
        if isPrivateOrReservedIpLiteral(addrs[i]) {
          blocked = true
        }
        i = i + 1
      }
      blocked
    }
    case Err(_) -> true
  }
}
