//! CloudAgents.IngressRegistry: the pure rules for pointing a run's package manager at the tenant's registry
//! proxy (docs/ingress-registry.md).
//!
//! When an operator sets `CLOUD_AGENTS_INGRESS_URL` and a tenant has stored an ingress key, the run's
//! environment gets the proxy's registry URL (`npm_config_registry`, which npm reads ahead of a cloned
//! repository's own `.npmrc`) and the key, and the proxy's host joins `NO_PROXY` (it is reached directly over
//! the internal network, never through the egress proxy). The container entrypoint writes the key into
//! `~/.npmrc` and removes it from the environment (`docker/ingress-registry.sh`).
//!
//! Nothing here reads a database or logs a key. `isValidKey` is the one check on a key's shape: it ends up in a
//! configuration file, so a newline, a space or a non-ASCII character is refused at the API and again here.
@runtime_checked
package CloudAgents.IngressRegistry

import Std.Core
import CloudAgents.OrgModelSelection
import extern System.Environment as Env
import extern System.String as DotNetString

/// Largest accepted key (an opaque bearer; cloud-agents does not interpret it).
pub val maxKeyLen = 4096

/// The variable the entrypoint reads the key from.
pub val keyEnvName = "CLOUD_AGENTS_INGRESS_KEY"

/// The variable the entrypoint reads the registry URL from.
pub val registryEnvName = "CLOUD_AGENTS_INGRESS_REGISTRY"

func isPrintableAsciiNoSpace(s: in String): Bool {
  var i = 0
  val n = s.length.toInt()
  while i < n {
    val c = s.codeUnitAt(i)
    if c < 33 or c > 126 {
      return false
    }
    i = i + 1
  }
  return true
}

/// Whether `key` may be stored and delivered: 1 to `maxKeyLen` printable ASCII characters, no whitespace.
pub func isValidKey(key: in String): Bool {
  val n = key.length.toInt()
  return n > 0 and n <= maxKeyLen and isPrintableAsciiNoSpace(key)
}

func trimSlashes(s: in String): String {
  var stop = s.length.toInt()
  while stop > 0 and s.substring(stop - 1, 1) == "/" {
    stop = stop - 1
  }
  return s.substring(0, stop)
}

/// The registry base URL, normalised without a trailing slash, or "" when `raw` is not usable: an `http` or
/// `https` URL with a host, printable ASCII only, and no user-info, query or fragment (a credential does not
/// belong in the URL, and npm resolves paths against it).
pub func normalizeUrl(raw: in String): String {
  val t = raw.trim()
  if t.length.toInt() == 0 or not isPrintableAsciiNoSpace(t) {
    return ""
  }
  var rest = ""
  if t.startsWith("https://") {
    rest = t.substring(8, t.length.toInt() - 8)
  } else if t.startsWith("http://") {
    rest = t.substring(7, t.length.toInt() - 7)
  } else {
    return ""
  }
  if rest.indexOf("@") >= 0 or rest.indexOf("?") >= 0 or rest.indexOf("#") >= 0 {
    return ""
  }
  val body = trimSlashes(rest)
  if body.length.toInt() == 0 or body.startsWith("/") or body.startsWith(":") {
    return ""
  }
  return trimSlashes(t)
}

/// The operator's `CLOUD_AGENTS_INGRESS_URL`, normalised; "" when unset or unusable.
pub func configuredUrl(): String {
  val raw: String = Env.GetEnvironmentVariable("CLOUD_AGENTS_INGRESS_URL")
  if DotNetString.IsNullOrEmpty(raw) {
    return ""
  }
  return normalizeUrl(raw)
}

/// A problem with the configuration worth a startup warning: the variable is set but unusable ("" otherwise).
pub func configProblem(): String {
  val raw: String = Env.GetEnvironmentVariable("CLOUD_AGENTS_INGRESS_URL")
  if DotNetString.IsNullOrEmpty(raw) or raw.trim().length.toInt() == 0 {
    return ""
  }
  if normalizeUrl(raw).length.toInt() == 0 {
    return "CLOUD_AGENTS_INGRESS_URL is set but is not an http(s) URL with a host and no user-info, query or fragment, so no run is pointed at the registry proxy"
  }
  return ""
}

// ─── CLOUD_AGENTS_NPM_PROXY_ONLY ─────────────────────────────────────────────
// The operator's statement that the registry proxy is deployed and runners must not reach the public npm
// registry. The egress proxy enforces it for `restricted` runs (deploy/egress/start.sh reads the same
// variable); the API refuses `full` runs, which do not go through the egress proxy.
/// On for any value but unset, blank and `0`: a mistyped "on" must not leave the registry open.
/// deploy/egress/start.sh applies the same rule.
pub func npmProxyOnlyFrom(raw: in String): Bool {
  val v = raw.trim()
  return v.length.toInt() > 0 and v != "0"
}

/// `npmProxyOnlyFrom` for the running configuration.
pub func npmProxyOnly(): Bool {
  val raw: String = Env.GetEnvironmentVariable("CLOUD_AGENTS_NPM_PROXY_ONLY")
  if DotNetString.IsNullOrEmpty(raw) {
    return false
  }
  return npmProxyOnlyFrom(raw)
}

/// Why a run with this EFFECTIVE network policy may not start, or "".
pub func npmProxyOnlyProblem(proxyOnly: in Bool, effectivePolicy: in String): String {
  if proxyOnly and effectivePolicy == "full" {
    return "this session's network policy is 'full', which reaches the public npm registry directly, and CLOUD_AGENTS_NPM_PROXY_ONLY is set; use a 'restricted' profile"
  }
  return ""
}

/// The startup line about the switch, "" when it is off.
pub func npmProxyOnlyBannerFor(proxyOnly: in Bool, registryUrl: in String): String {
  if not proxyOnly {
    return ""
  }
  if registryUrl.length.toInt() == 0 {
    return "WARNING: CLOUD_AGENTS_NPM_PROXY_ONLY is set but CLOUD_AGENTS_INGRESS_URL is not usable: runs cannot install npm packages at all"
  }
  return "npm: runners reach packages only through the registry proxy (full network runs are refused; an organisation without an ingress key cannot install)"
}

func envName(entry: in String): String {
  val eq = entry.indexOf("=")
  if eq < 0 {
    return entry
  }
  return entry.substring(0, eq)
}

func isOwnedName(name: in String): Bool {
  return name == keyEnvName or name == registryEnvName or name == "npm_config_registry" or name == "NPM_CONFIG_REGISTRY" or
    name == "Npm_Config_Registry" or
    name == "npm_config_Registry"
}

/// The run's environment for a tenant with an ingress key: `envs` without any earlier registry setting (a vault
/// credential cannot choose the registry), then the registry URL and the key, and the proxy's host added to
/// `NO_PROXY`. Apply it AFTER the credential variables and the network policy's proxy variables are in `envs`.
pub func withRegistry(envs: in slice[String], baseUrl: in String, key: in String): slice[String] {
  var kept: slice[String] = []
  for e in envs {
    if not isOwnedName(envName(e)) {
      kept = kept.append(e)
    }
  }
  val url = baseUrl + "/"
  val host = CloudAgents.OrgModelSelection.hostOfBaseUrl(baseUrl)
  var acc = CloudAgents.OrgModelSelection.withNoProxyHost(kept, host)
  acc = acc.append("npm_config_registry=" + url)
  acc = acc.append(registryEnvName + "=" + url)
  acc = acc.append(keyEnvName + "=" + key)
  return acc
}
