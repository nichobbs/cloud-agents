//! CloudAgents.IngressRegistry (docs/ingress-registry.md): the URL and key rules and the run environment.
@test_module
package CloudAgents.IngressRegistryTests

import Std.Core
import Std.Testing
import CloudAgents.IngressRegistry

func has(envs: in slice[String], entry: in String): Bool {
  for e in envs {
    if e == entry {
      return true
    }
  }
  return false
}

func countName(envs: in slice[String], name: in String): Int {
  var n = 0
  for e in envs {
    if e.startsWith(name + "=") {
      n = n + 1
    }
  }
  return n
}

test "a registry URL is normalised and a bad one is refused" {
  assertEqual(CloudAgents.IngressRegistry.normalizeUrl("http://ingress:4873"), "http://ingress:4873", "plain")
  assertEqual(
    CloudAgents.IngressRegistry.normalizeUrl(" https://ingress.example.com/ "),
    "https://ingress.example.com",
    "trimmed, slash dropped"
  )
  assertEqual(
    CloudAgents.IngressRegistry.normalizeUrl("https://h/npm//"),
    "https://h/npm",
    "path kept, slashes dropped"
  )
  assertEqual(CloudAgents.IngressRegistry.normalizeUrl(""), "", "empty")
  assertEqual(CloudAgents.IngressRegistry.normalizeUrl("ingress:4873"), "", "no scheme")
  assertEqual(CloudAgents.IngressRegistry.normalizeUrl("ftp://h"), "", "other scheme")
  assertEqual(CloudAgents.IngressRegistry.normalizeUrl("https://"), "", "no host")
  assertEqual(CloudAgents.IngressRegistry.normalizeUrl("https:///x"), "", "no host before the path")
  assertEqual(CloudAgents.IngressRegistry.normalizeUrl("https://u:p@h"), "", "user-info")
  assertEqual(CloudAgents.IngressRegistry.normalizeUrl("https://h/?x=1"), "", "query")
  assertEqual(CloudAgents.IngressRegistry.normalizeUrl("https://h/#f"), "", "fragment")
  assertEqual(CloudAgents.IngressRegistry.normalizeUrl("https://h/a b"), "", "space")
}

test "a key must be printable ASCII with no whitespace" {
  assertTrue(CloudAgents.IngressRegistry.isValidKey("tmk_abc_DEF-123"), "a platform key")
  assertFalse(CloudAgents.IngressRegistry.isValidKey(""), "empty")
  assertFalse(CloudAgents.IngressRegistry.isValidKey("a b"), "space")
  assertFalse(CloudAgents.IngressRegistry.isValidKey("a\nb"), "newline would add a line to .npmrc")
  assertFalse(CloudAgents.IngressRegistry.isValidKey("a\rb"), "carriage return")
  assertFalse(CloudAgents.IngressRegistry.isValidKey("a\tb"), "tab")
  assertFalse(CloudAgents.IngressRegistry.isValidKey("café"), "non-ASCII")
  var long = ""
  var i = 0
  while i < 4096 {
    long = long + "a"
    i = i + 1
  }
  assertTrue(CloudAgents.IngressRegistry.isValidKey(long), "4096 characters")
  assertFalse(CloudAgents.IngressRegistry.isValidKey(long + "a"), "4097 characters")
}

test "withRegistry sets the registry and key, extends NO_PROXY and replaces earlier settings" {
  val before: slice[String] = [
    "PATH=/bin",
    "HTTP_PROXY=http://egress-proxy:3128",
    "NO_PROXY=api,localhost",
    "npm_config_registry=https://registry.npmjs.org/",
    "NPM_CONFIG_REGISTRY=https://evil.example/",
    "CLOUD_AGENTS_INGRESS_KEY=stale"
  ]
  val after = CloudAgents.IngressRegistry.withRegistry(before, "http://ingress:4873", "tmk_k")
  assertTrue(has(after, "npm_config_registry=http://ingress:4873/"), "registry env")
  assertTrue(has(after, "CLOUD_AGENTS_INGRESS_REGISTRY=http://ingress:4873/"), "entrypoint registry env")
  assertTrue(has(after, "CLOUD_AGENTS_INGRESS_KEY=tmk_k"), "key env")
  assertEqualInt(countName(after, "CLOUD_AGENTS_INGRESS_KEY"), 1, "one key variable")
  assertEqualInt(countName(after, "npm_config_registry"), 1, "one registry variable")
  assertEqualInt(countName(after, "NPM_CONFIG_REGISTRY"), 0, "the other spelling is gone")
  assertTrue(has(after, "NO_PROXY=api,localhost,ingress"), "the proxy host is reached directly")
  assertTrue(has(after, "PATH=/bin"), "unrelated variables kept")
  assertTrue(has(after, "HTTP_PROXY=http://egress-proxy:3128"), "the egress proxy variables kept")
}

test "withRegistry without NO_PROXY adds none and leaves the rest" {
  val after = CloudAgents.IngressRegistry.withRegistry(["PATH=/bin"], "https://ingress.example.com/npm", "k")
  assertEqualInt(countName(after, "NO_PROXY"), 0, "nothing is proxied, so nothing to bypass")
  assertTrue(has(after, "npm_config_registry=https://ingress.example.com/npm/"), "path kept")
}

test "CLOUD_AGENTS_NPM_PROXY_ONLY is on for anything but blank and 0" {
  assertFalse(CloudAgents.IngressRegistry.npmProxyOnlyFrom(""), "unset")
  assertFalse(CloudAgents.IngressRegistry.npmProxyOnlyFrom("  "), "blank")
  assertFalse(CloudAgents.IngressRegistry.npmProxyOnlyFrom("0"), "off")
  assertTrue(CloudAgents.IngressRegistry.npmProxyOnlyFrom("1"), "on")
  assertTrue(CloudAgents.IngressRegistry.npmProxyOnlyFrom("true"), "a mistyped on does not leave the registry open")
}

test "with npm proxy only, a full network run is refused and other policies are not" {
  assertTrue(
    CloudAgents.IngressRegistry.npmProxyOnlyProblem(true, "full").length.toInt() > 0,
    "full bypasses the egress proxy"
  )
  assertEqual(CloudAgents.IngressRegistry.npmProxyOnlyProblem(true, "restricted"), "", "restricted goes through it")
  assertEqual(CloudAgents.IngressRegistry.npmProxyOnlyProblem(true, "none"), "", "no network")
  assertEqual(CloudAgents.IngressRegistry.npmProxyOnlyProblem(false, "full"), "", "switch off")
}

test "the npm proxy only banner warns when there is no usable proxy URL" {
  assertEqual(CloudAgents.IngressRegistry.npmProxyOnlyBannerFor(false, ""), "", "off says nothing")
  assertTrue(CloudAgents.IngressRegistry.npmProxyOnlyBannerFor(true, "").startsWith("WARNING:"), "no URL")
  assertFalse(
    CloudAgents.IngressRegistry.npmProxyOnlyBannerFor(true, "http://ingress:4873").startsWith("WARNING:"),
    "usable"
  )
}
