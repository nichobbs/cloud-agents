@test_module
package CloudAgents.NetworkPolicyTests

import Std.Core
import Std.Testing
import CloudAgents.NetworkPolicy
import extern System.Environment as Env

test "networkModeForPolicy maps policies to a Docker NetworkMode" {
  // Start from a clean slate so a stray inherited value can't taint the
  // fail-closed assertions below.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RESTRICTED_NETWORK", "")
  assertEqual(networkModeForPolicy("none"), "none", "'none' isolates the container")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "")
  assertEqual(networkModeForPolicy("full"), "none", "'full' with no full network fails closed, never the default bridge (#1374)")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "full-net")
  assertEqual(networkModeForPolicy("full"), "full-net", "'full' joins the dedicated full network")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "")
  // With no CLOUD_AGENTS_RESTRICTED_NETWORK configured, 'restricted' must fail
  // closed to full isolation, never the default bridge (#247).
  assertEqual(networkModeForPolicy("restricted"), "none", "'restricted' fails closed without an egress network")
  // With an egress network configured, 'restricted' joins it (#303).
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RESTRICTED_NETWORK", "egress-net")
  assertEqual(networkModeForPolicy("restricted"), "egress-net", "'restricted' joins the configured egress network")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RESTRICTED_NETWORK", "")
}

test "proxyEnvForPolicy only emits proxy vars for restricted, when a proxy is set" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_API_URL", "http://api:8080")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_EGRESS_PROXY", "")
  assertTrue(proxyEnvForPolicy("full").length == 0, "'full' gets no proxy vars")
  assertTrue(proxyEnvForPolicy("none").length == 0, "'none' gets no proxy vars")
  assertTrue(proxyEnvForPolicy("restricted").length == 0, "'restricted' with no proxy configured gets no proxy vars")
  // With a proxy configured, restricted emits the four proxy vars (#303).
  Env.SetEnvironmentVariable("CLOUD_AGENTS_EGRESS_PROXY", "http://proxy:3128")
  val vars = proxyEnvForPolicy("restricted")
  assertEqualInt(vars.length.toInt(), 7, "'restricted' with a proxy emits the four proxy vars, NO_PROXY twice and NODE_USE_ENV_PROXY")
  assertEqual(vars[0], "HTTP_PROXY=http://proxy:3128", "first var is HTTP_PROXY")
  assertEqual(vars[4], "NO_PROXY=api,proxy,localhost,127.0.0.1", "NO_PROXY keeps the callback API and the proxy direct")
  assertEqual(vars[5], "no_proxy=api,proxy,localhost,127.0.0.1", "lower-case twin")
  assertEqual(vars[6], "NODE_USE_ENV_PROXY=1", "Node's own fetch honours the proxy variables")
  // With no profile the policy is the deployment default (restricted), so it gets them too.
  assertEqualInt(proxyEnvForPolicy("").length.toInt(), 7, "no profile gets the restricted proxy vars")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_EGRESS_NO_PROXY", "internal.example, 10.1.2.3")
  assertEqual(proxyEnvForPolicy("restricted")[4], "NO_PROXY=api,proxy,localhost,127.0.0.1,internal.example,10.1.2.3", "operator additions are appended, trimmed")
  // 'full' and 'none' stay free of proxy vars even with a proxy configured: a full session
  // must not be forced through the allowlist, and a none session has no route to it.
  assertEqualInt(proxyEnvForPolicy("full").length.toInt(), 0, "'full' emits no proxy vars even with a proxy configured")
  assertEqualInt(proxyEnvForPolicy("none").length.toInt(), 0, "'none' emits no proxy vars even with a proxy configured")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_EGRESS_NO_PROXY", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_EGRESS_PROXY", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_API_URL", "")
}

// runnerDnsServers: the explicit-DNS override for the default-bridge
// ('full') network, gated off for 'restricted'/'none' (a named network
// already has its own DNS story; overriding it risks breaking a same-network
// peer's name resolution — see the function's own doc comment).
test "runnerDnsServers only applies to the 'full'/default policy, and is operator-overridable" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", "")
  assertTrue(runnerDnsServers("restricted").length == 0, "'restricted' never gets a DNS override")
  assertTrue(runnerDnsServers("none").length == 0, "'none' never gets a DNS override")

  val defaults = runnerDnsServers("full")
  assertEqualInt(defaults.length.toInt(), 2, "'full' gets the default two-server list when unset")
  assertEqual(defaults[0], "1.1.1.1", "first default is Cloudflare's primary resolver")
  assertEqual(defaults[1], "1.0.0.1", "second default is Cloudflare's secondary resolver")

  // An empty policy string (no profile) takes the deployment default, restricted,
  // whose network has its own DNS: no override.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "")
  assertEqualInt(runnerDnsServers("").length.toInt(), 0, "no profile is restricted by default: no DNS override")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "full")
  assertEqualInt(runnerDnsServers("").length.toInt(), 2, "an operator who sets the default to full gets the full policy's DNS")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "")

  // Operator override wins over the default list.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", "9.9.9.9,8.8.4.4")
  val overridden = runnerDnsServers("full")
  assertEqualInt(overridden.length.toInt(), 2, "override list has two servers")
  assertEqual(overridden[0], "9.9.9.9", "override's first server")
  assertEqual(overridden[1], "8.8.4.4", "override's second server")
  // The override still never applies to 'restricted'/'none'.
  assertTrue(runnerDnsServers("restricted").length == 0, "override does not leak into 'restricted'")

  // "off" opts out entirely, restoring the pre-existing un-pinned behavior.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", "off")
  assertTrue(runnerDnsServers("full").length == 0, "\"off\" disables the override")

  // The "off" sentinel is case- and whitespace-tolerant (#1128): an
  // un-normalized "OFF" or " off " must never fall through to splitByComma
  // and come back as a single-entry ["OFF"]/["off"] "DNS server" list —
  // Docker would reject that as an invalid IP at container-create time.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", "OFF")
  assertTrue(runnerDnsServers("full").length == 0, "uppercase \"OFF\" also disables the override")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", " off ")
  assertTrue(runnerDnsServers("full").length == 0, "\" off \" with surrounding whitespace also disables the override")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", "Off")
  assertTrue(runnerDnsServers("full").length == 0, "mixed-case \"Off\" also disables the override")

  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", "")
}

// splitByComma (package-private; exercised through the public
// runnerDnsServers, its only caller) edge cases (#1126): a naturally-typed
// list with spaces after commas, leading/trailing/doubled commas, and a
// single value with no comma at all.
test "runnerDnsServers tolerates whitespace and stray commas in the operator override (#1126)" {
  // A space after each comma — the way most people naturally type a list —
  // must not leak a leading space into an entry (Docker's daemon would
  // reject a malformed IP like " 8.8.8.8" at container-create time).
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", "1.1.1.1, 8.8.8.8")
  val spaced = runnerDnsServers("full")
  assertEqualInt(spaced.length.toInt(), 2, "a space after the comma still yields two entries")
  assertEqual(spaced[0], "1.1.1.1", "first entry has no trailing space")
  assertEqual(spaced[1], "8.8.8.8", "second entry has no leading space")

  // Leading/trailing/doubled commas, and surrounding whitespace around the
  // whole value, are dropped rather than producing empty entries.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", " , 1.1.1.1 ,, 8.8.8.8 , ")
  val messy = runnerDnsServers("full")
  assertEqualInt(messy.length.toInt(), 2, "leading/trailing/doubled commas and whitespace are all dropped")
  assertEqual(messy[0], "1.1.1.1", "first real entry survives the mess")
  assertEqual(messy[1], "8.8.8.8", "second real entry survives the mess")

  // A single value with no comma at all is one entry, not zero.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", "1.1.1.1")
  val single = runnerDnsServers("full")
  assertEqualInt(single.length.toInt(), 1, "a single value with no comma yields one entry")
  assertEqual(single[0], "1.1.1.1", "the single entry is unchanged")

  // An input that's ENTIRELY commas/whitespace (no real value at all) is
  // indistinguishable from an empty override: no entries survive, so no Dns
  // override is applied — the same fail-safe outcome as leaving the var
  // unset-but-"off", not a crash or a malformed Docker request.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", " , , ")
  assertTrue(runnerDnsServers("full").length == 0, "an all-commas/whitespace override yields no entries, not a crash")

  Env.SetEnvironmentVariable("CLOUD_AGENTS_RUNNER_DNS", "")
}

// ── Phase 6: MCP callbacks (docs/phase6-mcp-callbacks.md) ───────────────────
// Stage 4 (docs/phase6 §8): default-on, opt out with the literal "0".
test "callbacksFeatureEnabled is on unless explicitly set to \"0\"" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MCP_CALLBACKS", "")
  assertTrue(callbacksFeatureEnabled(), "unset -> on by default")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MCP_CALLBACKS", "0")
  assertFalse(callbacksFeatureEnabled(), "explicit \"0\" -> off")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MCP_CALLBACKS", "false")
  assertTrue(callbacksFeatureEnabled(), "anything other than the literal \"0\" -> on")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MCP_CALLBACKS", "1")
  assertTrue(callbacksFeatureEnabled(), "explicit \"1\" -> on")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_MCP_CALLBACKS", "")
}

test "callbackApiUrl defaults to host.docker.internal, overridable" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_API_URL", "")
  assertEqual(callbackApiUrl(), "http://host.docker.internal:8080", "default reachable-from-container URL")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_API_URL", "http://cloud-agents-api:8080")
  assertEqual(callbackApiUrl(), "http://cloud-agents-api:8080", "operator override wins")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_API_URL", "")
}

test "networkModeForPolicyWithCallbacks matches networkModeForPolicy except opted-in 'none'+callbacks" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RESTRICTED_NETWORK", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_NETWORK", "")

  // Callbacks off: identical to networkModeForPolicy in every case, including
  // 'none' — the whole point of the flag being off by default (#6).
  assertEqual(networkModeForPolicyWithCallbacks("none", false), "none", "callbacks off: 'none' still fully isolates")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "full-net")
  assertEqual(networkModeForPolicyWithCallbacks("full", false), "full-net", "callbacks off: 'full' unchanged")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "")
  assertEqual(
    networkModeForPolicyWithCallbacks("restricted", false),
    "none",
    "callbacks off: 'restricted' unchanged (fails closed)"
  )

  // Callbacks on but NO dedicated callback network configured: 'none' still
  // stays fully isolated — the extension is opt-in on both axes, not just one.
  assertEqual(
    networkModeForPolicyWithCallbacks("none", true),
    "none",
    "callbacks on with no callback network: still isolated"
  )
  // 'full'/'restricted' are never touched by this function regardless of the
  // callbacks flag — only 'none' has a callbacks-specific carve-out (#5).
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "full-net")
  assertEqual(networkModeForPolicyWithCallbacks("full", true), "full-net", "callbacks on: 'full' still unchanged")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "")
  assertEqual(
    networkModeForPolicyWithCallbacks("restricted", true),
    "none",
    "callbacks on: 'restricted' still fails closed without its own egress network"
  )

  // Callbacks on AND a dedicated callback-only network configured: 'none'
  // joins it instead of full isolation — exactly enough to reach the
  // callback origin (#5).
  Env.SetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_NETWORK", "callback-only-net")
  assertEqual(
    networkModeForPolicyWithCallbacks("none", true),
    "callback-only-net",
    "callbacks on + configured network: 'none' joins the callback-only network"
  )
  assertEqual(
    networkModeForPolicyWithCallbacks("none", false),
    "none",
    "the callback network is only consulted when callbacksEnabled is true"
  )
  Env.SetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_NETWORK", "")
}

// ── Docker transport selection (#377) ────────────────────────────────────────
//
// dockerClient()'s branching (env var set-and-non-empty -> TCP; set-but-empty
// -> socket fallback; unset/error -> socket fallback) lived entirely inside
// CloudAgents.Docker, an async-bearing package a @test_module can't invoke
// even a single pure function from (docs/lyric/gotchas.md) — so it had zero
// coverage. The decision itself is now the pure dockerTransportFor here.
func transportLabel(t: in DockerTransport): String {
  return match t {
    case Tcp(hostPort) -> "tcp:" + hostPort
    case Socket -> "socket"
  }
}

test "dockerTransportFor selects TCP for a set, non-empty host:port (#377)" {
  assertEqual(
    transportLabel(dockerTransportFor(Some(value = "127.0.0.1:2375"))),
    "tcp:127.0.0.1:2375",
    "a configured CLOUD_AGENTS_DOCKER_TCP_HOST selects the TCP transport at that host:port"
  )
}

test "dockerTransportFor falls back to the socket transport when the var is set but empty (#377)" {
  assertEqual(
    transportLabel(dockerTransportFor(Some(value = ""))),
    "socket",
    "an explicitly empty CLOUD_AGENTS_DOCKER_TCP_HOST falls back to the socket transport, not an empty-host TCP client"
  )
}

test "dockerTransportFor falls back to the socket transport when the var is absent (#377)" {
  assertEqual(
    transportLabel(dockerTransportFor(None)),
    "socket",
    "an absent/unreadable CLOUD_AGENTS_DOCKER_TCP_HOST falls back to the socket transport"
  )
}

// ── DNS-based SSRF bypass guard for repoUrl (#300) ───────────────────────────
//
// isPrivateOrReservedIpv4/isPrivateOrReservedIpv6/isPrivateOrReservedIpLiteral
// are pure string classification and need no network access at all.
// resolveHostAddresses/isBlockedResolvedHost do call the real .NET resolver,
// but every case below is answered without a network round trip: passing a
// literal IP address (v4 or v6) makes System.Net.Dns.GetHostAddresses parse
// it straight back out with no lookup, "localhost" resolves via the local
// NSS/hosts-file path everywhere, and an over-long host name is rejected by
// the BCL's own local length check before it would ever query a resolver.

test "isPrivateOrReservedIpv4 covers loopback, RFC1918, link-local/metadata, and 172.16-31 boundaries" {
  assertTrue(isPrivateOrReservedIpv4("127.0.0.1"), "loopback")
  assertTrue(isPrivateOrReservedIpv4("10.1.2.3"), "10/8")
  assertTrue(isPrivateOrReservedIpv4("192.168.1.1"), "192.168/16")
  assertTrue(isPrivateOrReservedIpv4("169.254.169.254"), "the cloud metadata address, inside 169.254/16")
  assertTrue(isPrivateOrReservedIpv4("0.0.0.0"), "unspecified address")
  assertFalse(isPrivateOrReservedIpv4("172.15.255.255"), "just below the 172.16/12 range")
  assertTrue(isPrivateOrReservedIpv4("172.16.0.1"), "start of the 172.16/12 range")
  assertTrue(isPrivateOrReservedIpv4("172.31.255.255"), "end of the 172.16/12 range")
  assertFalse(isPrivateOrReservedIpv4("172.32.0.1"), "just above the 172.16/12 range")
  assertFalse(isPrivateOrReservedIpv4("8.8.8.8"), "an ordinary public address")
}

test "isPrivateOrReservedIpv6 covers loopback, unspecified, link-local, ULA, zone ids, and IPv4-mapped forms" {
  assertTrue(isPrivateOrReservedIpv6("::1"), "loopback")
  assertTrue(isPrivateOrReservedIpv6("::"), "unspecified")
  assertTrue(isPrivateOrReservedIpv6("fe80::1"), "fe80::/10 link-local")
  assertTrue(isPrivateOrReservedIpv6("FE80::1"), "link-local, case-insensitively")
  assertTrue(isPrivateOrReservedIpv6("fe80::1%3"), "link-local with a zone id stripped before classifying")
  assertTrue(isPrivateOrReservedIpv6("fc00::1"), "fc00::/7 unique local (fc)")
  assertTrue(isPrivateOrReservedIpv6("fd12:3456::1"), "fc00::/7 unique local (fd)")
  assertTrue(
    isPrivateOrReservedIpv6("::ffff:169.254.169.254"),
    "IPv4-mapped form of the metadata address is classified via the embedded IPv4"
  )
  assertFalse(isPrivateOrReservedIpv6("2001:4860:4860::8888"), "an ordinary public address (Google public DNS)")
}

test "isPrivateOrReservedIpLiteral dispatches on ':' between the IPv4 and IPv6 checks" {
  assertTrue(isPrivateOrReservedIpLiteral("127.0.0.1"), "IPv4 loopback")
  assertTrue(isPrivateOrReservedIpLiteral("::1"), "IPv6 loopback")
  assertFalse(isPrivateOrReservedIpLiteral("8.8.8.8"), "IPv4 public")
  assertFalse(isPrivateOrReservedIpLiteral("2001:4860:4860::8888"), "IPv6 public")
}

test "resolveHostAddresses parses a literal IP straight back out with no lookup" {
  match resolveHostAddresses("169.254.169.254") {
    case Ok(addrs) -> {
      assertTrue(addrs.length == 1, "a literal resolves to exactly itself")
      assertEqual(addrs[0], "169.254.169.254", "no rewriting")
    }
    case Err(e) -> assertTrue(false, "expected Ok, got Err(" + e + ")")
  }
}

test "isBlockedResolvedHost blocks a repoUrl host resolving to the metadata address" {
  // Stands in for the #300 scenario (a public DNS name an attacker points at
  // 169.254.169.254): the classification path is identical whether the
  // address came from a real DNS answer or, as here, a literal-IP "resolve".
  assertTrue(isBlockedResolvedHost("169.254.169.254"), "resolves to the metadata address")
  assertTrue(isBlockedResolvedHost("::1"), "resolves to an IPv6 loopback literal")
  assertFalse(isBlockedResolvedHost("8.8.8.8"), "resolves to an ordinary public address")
}

test "isBlockedResolvedHost blocks 'localhost', exercising a real (offline) DNS resolution" {
  // localhost resolves via the local NSS/hosts-file lookup on every platform
  // this runs on, never a real network query.
  assertTrue(isBlockedResolvedHost("localhost"), "localhost resolves to a loopback address")
}

func makeOverlongHost(): String {
  // System.Net.Dns.GetHostAddresses rejects a name over 255 characters with
  // a local, synchronous ArgumentOutOfRangeException, before any resolver
  // would be consulted — so this exercises the fail-closed Err path with no
  // network dependency at all.
  var s = ""
  var i = 0
  while i < 260 {
    s = s + "a"
    i = i + 1
  }
  return s
}

test "resolveHostAddresses / isBlockedResolvedHost fail closed on a resolution error (#300)" {
  match resolveHostAddresses(makeOverlongHost()) {
    case Ok(_) -> assertTrue(false, "an over-255-character host must not resolve")
    case Err(_) -> assertTrue(true, "resolution failure surfaces as Err")
  }
  assertTrue(
    isBlockedResolvedHost(makeOverlongHost()),
    "a host that cannot be resolved is treated as blocked (fail closed), not allowed through"
  )
}

// ─── Default-deny egress (docs/egress-policy.md) ─────────────────────────────
test "the default network policy parses strictly and fails closed, never to full" {
  assertEqual(defaultNetworkPolicyFrom(""), "restricted", "unset is restricted")
  assertEqual(defaultNetworkPolicyFrom("restricted"), "restricted", "restricted")
  assertEqual(defaultNetworkPolicyFrom("none"), "none", "an operator may default to none")
  assertEqual(defaultNetworkPolicyFrom("full"), "full", "an operator may explicitly default to full")
  assertEqual(defaultNetworkPolicyFrom("Full"), "restricted", "case matters: a near-miss is not full")
  assertEqual(defaultNetworkPolicyFrom(" full"), "restricted", "padding is not full")
  assertEqual(defaultNetworkPolicyFrom("ful"), "restricted", "a typo is restricted")
  assertEqual(defaultNetworkPolicyFrom("open"), "restricted", "garbage is restricted")
  assertEqual(defaultNetworkPolicyFrom("1"), "restricted", "a truthy value is not full")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "")
  assertEqual(defaultNetworkPolicy(), "restricted", "the running default is restricted")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "bogus")
  assertEqual(defaultNetworkPolicy(), "restricted", "an unrecognised setting fails closed")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "none")
  assertEqual(defaultNetworkPolicy(), "none", "none is honoured")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "")
}

test "the effective policy: empty takes the default, known words stand, unknown words fail closed to none" {
  assertEqual(effectivePolicyWith("", "restricted"), "restricted", "empty is the default")
  assertEqual(effectivePolicyWith("", "none"), "none", "empty follows a none default")
  assertEqual(effectivePolicyWith("full", "restricted"), "full", "an explicit profile full is honoured")
  assertEqual(effectivePolicyWith("none", "restricted"), "none", "an explicit profile none is honoured")
  assertEqual(effectivePolicyWith("restricted", "full"), "restricted", "an explicit profile restricted beats a full default")
  assertEqual(effectivePolicyWith("fully", "restricted"), "none", "an unknown profile word is none, never full")
  assertEqual(effectivePolicyWith("FULL", "restricted"), "none", "case matters for a stored value too")
  assertTrue(isKnownPolicy("full") and isKnownPolicy("none") and isKnownPolicy("restricted"), "three words")
  assertFalse(isKnownPolicy(""), "empty is not a word")
}

test "a session with no profile resolves to default-deny, and only an explicit full reaches the full network" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RESTRICTED_NETWORK", "")
  assertEqual(networkModeForPolicy(""), "none", "no profile and no egress network fails closed to none, not the bridge")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RESTRICTED_NETWORK", "egress-net")
  assertEqual(networkModeForPolicy(""), "egress-net", "no profile joins the restricted network")
  assertEqual(networkModeForPolicy("restricted"), "egress-net", "explicit restricted joins it")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "full-net")
  assertEqual(networkModeForPolicy("full"), "full-net", "an explicit full profile joins the dedicated full network")
  assertEqual(networkModeForPolicy("none"), "none", "none stays none")
  assertEqual(networkModeForPolicy("whatever"), "none", "an unknown policy is isolated, never the bridge")
  assertEqual(networkModeForPolicy("Full"), "none", "a miscased full is isolated")
  // An unrecognised deployment default is restricted, not full.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "yes please")
  assertEqual(networkModeForPolicy(""), "egress-net", "a bad default setting fails closed to restricted")
  // An operator can still choose the old behaviour explicitly.
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "full")
  assertEqual(networkModeForPolicy(""), "full-net", "an explicit full default uses the dedicated full network")
  assertEqual(networkModeForPolicy("restricted"), "egress-net", "a profile can still pick restricted under a full default")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "none")
  assertEqual(networkModeForPolicy(""), "none", "a none default isolates")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_RESTRICTED_NETWORK", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "")
}

test "the full network is never the shared default bridge, and a missing one is reported (#1374)" {
  assertEqual(fullNetworkFrom(""), "", "empty is no network")
  assertEqual(fullNetworkFrom("default"), "", "the shared default bridge is refused")
  assertEqual(fullNetworkFrom("bridge"), "", "the bridge is refused")
  assertEqual(fullNetworkFrom("host"), "", "host networking is refused")
  assertEqual(fullNetworkFrom("none"), "", "none is not a full network")
  assertEqual(fullNetworkFrom("container:abc"), "", "joining a container's network is refused")
  assertEqual(fullNetworkFrom(" runner-full"), "", "padding is refused")
  assertEqual(fullNetworkFrom("cloud-agents-runner-full"), "cloud-agents-runner-full", "a named network is accepted")

  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "default")
  assertEqual(networkModeForPolicy("full"), "none", "an env that still names default fails closed")
  assertTrue(fullNetworkProblem("full").length > 0, "and the start path is told why")
  assertTrue(fullNetworkProblem("full").contains("CLOUD_AGENTS_FULL_NETWORK"), "the message names the variable")
  assertEqual(fullNetworkProblem("restricted"), "", "restricted needs no full network")
  assertEqual(fullNetworkProblem("none"), "", "none needs no full network")
  assertEqual(fullNetworkProblem(""), "", "no profile is restricted, not full")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "full-net")
  assertEqual(fullNetworkProblem("full"), "", "a configured network clears the problem")
  assertTrue(fullNetworkBanner().startsWith("Full-policy runner network: full-net"), "the banner names it")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_FULL_NETWORK", "")
  assertTrue(fullNetworkBanner().startsWith("WARNING"), "the banner warns when it is missing")
}

test "the callback-aware mode resolves the default first" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "none")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_NETWORK", "cb-net")
  assertEqual(networkModeForPolicyWithCallbacks("", true), "cb-net", "a none default joins the callback network when enabled")
  assertEqual(networkModeForPolicyWithCallbacks("", false), "none", "and stays none when callbacks are off")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "")
  Env.SetEnvironmentVariable("CLOUD_AGENTS_CALLBACK_NETWORK", "")
}

test "hostOfUrl and noProxyList build the direct-connection list" {
  assertEqual(hostOfUrl("http://api:8080"), "api", "host and port")
  assertEqual(hostOfUrl("http://api:8080/x/y"), "api", "with a path")
  assertEqual(hostOfUrl("https://user:pw@host.example/p"), "host.example", "userinfo is dropped")
  assertEqual(hostOfUrl("http://[::1]:80/"), "::1", "an IPv6 literal")
  assertEqual(hostOfUrl("api"), "api", "no scheme")
  assertEqual(hostOfUrl(""), "", "empty")
  assertEqual(noProxyList("http://api:8080", "http://egress-proxy:3128", ""), "api,egress-proxy,localhost,127.0.0.1", "defaults")
  assertEqual(noProxyList("", "", " a , ,b"), "localhost,127.0.0.1,a,b", "extras trimmed, blanks dropped")
}

test "hostOfUrl edge cases: userinfo with an IPv6 host, missing scheme, empty, trailing dot, query and fragment" {
  assertEqual(hostOfUrl("https://user:pw@[2001:db8::1]:8443/p"), "2001:db8::1", "userinfo then a bracketed IPv6 host and port")
  assertEqual(hostOfUrl("http://u@[::1]"), "::1", "userinfo and a bare bracketed IPv6 host")
  assertEqual(hostOfUrl("http://[::1"), "", "an unclosed bracket has no host")
  assertEqual(hostOfUrl("http://[]:80/"), "", "an empty bracket has no host")
  assertEqual(hostOfUrl("api:8080/x"), "api", "no scheme, with port and path")
  assertEqual(hostOfUrl("api/x"), "api", "no scheme, with path")
  assertEqual(hostOfUrl("//api:8080/x"), "", "a scheme-relative URL has no host here (it is not a callback URL form)")
  assertEqual(hostOfUrl("http://"), "", "a scheme and nothing else")
  assertEqual(hostOfUrl("http:///path"), "", "an empty authority")
  assertEqual(hostOfUrl("   "), "   ", "blank text is returned as given, and noProxyList's callers pass operator-set URLs")
  assertEqual(hostOfUrl("http://api.:8080/x"), "api.", "a trailing dot is kept as written")
  assertEqual(hostOfUrl("http://host.example.:80"), "host.example.", "a trailing-dot FQDN with a port")
  assertEqual(hostOfUrl("http://api?next=a/b"), "api", "a query with no path")
  assertEqual(hostOfUrl("http://api#frag/x"), "api", "a fragment with no path")
  assertEqual(hostOfUrl("http://api:8080?x=1"), "api", "port then query")
  assertEqual(hostOfUrl("http://host/p@q"), "host", "an @ in the path is not userinfo")
  assertEqual(hostOfUrl("http://a@b@host/"), "b@host", "only the first @ ends the userinfo")
  assertEqual(hostOfUrl("::1"), "", "a bare IPv6 text with no brackets has no usable host")
  assertEqual(noProxyList("http://[::1]:8080", "", ""), "::1,localhost,127.0.0.1", "a bracketed IPv6 callback host is added bare")
  assertEqual(noProxyList("http://api.:8080", "http://egress-proxy:3128", "x"), "api.,egress-proxy,localhost,127.0.0.1,x", "a trailing-dot host passes through")
}

test "callbackUnreachableWarning fires only for a restricted session with callbacks on and no callback URL" {
  Env.SetEnvironmentVariable("CLOUD_AGENTS_DEFAULT_NETWORK_POLICY", "")
  assertTrue(callbackUnreachableWarning("restricted", true, "").length > 0, "restricted + callbacks + no URL warns")
  assertTrue(callbackUnreachableWarning("", true, "").length > 0, "no profile resolves to restricted and warns")
  assertEqual(callbackUnreachableWarning("restricted", true, "http://callback-gateway:8080"), "", "a configured URL does not warn")
  assertEqual(callbackUnreachableWarning("restricted", false, ""), "", "callbacks off does not warn")
  assertEqual(callbackUnreachableWarning("full", true, ""), "", "full reaches host.docker.internal; no warning")
  assertEqual(callbackUnreachableWarning("none", true, ""), "", "none has its own callback network rule; no warning here")
}

test "the startup line says whether the API talks to the Docker proxy or straight to the socket" {
  val proxied = dockerTransportBanner(Some(value = "docker-proxy:2375"))
  assertTrue(proxied.contains("tcp://docker-proxy:2375"), "names the proxy address: " + proxied)
  assertFalse(proxied.contains("WARNING"), "not a warning")
  val direct = dockerTransportBanner(None)
  assertTrue(direct.startsWith("WARNING"), "a direct socket is a warning: " + direct)
  assertTrue(direct.contains("privileged"), "and says why")
  assertTrue(dockerTransportBanner(Some(value = "")).startsWith("WARNING"), "an empty value is the socket too")
}
