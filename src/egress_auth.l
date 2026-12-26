//! CloudAgents.EgressAuth: the per-run credential for the egress proxy
//! (docs/egress-policy.md "Attribution"; testamur docs/specs/egress-events.md §3.1).
//!
//! The user name names the run and the password is an HMAC of that name, so the proxy's
//! helper (`deploy/egress/run-auth.pl`) needs only the shared secret: no database, no call
//! to the API. SECURITY-SENSITIVE: a run cannot make another run's credential.
//!
//! The user name is `r1.<session id>.<run seq>.<expiry, unix seconds>`. The squid log
//! records it, which is how a destination is attributed to a run.
@runtime_checked
package CloudAgents.EgressAuth

import Std.Core
import Std.Environment
import CloudAgents.Crypto

/// Environment variable holding the secret shared with the egress proxy.
pub val secretEnv = "CLOUD_AGENTS_EGRESS_AUTH_SECRET"

val domain = "cloudagents-egress:v1:"

/// A credential is accepted by the proxy for this long after the run starts: the run's wall-clock
/// cap (30 minutes, `runWallClockCapMs`) with room for container start and a push.
pub val lifetimeSeconds = 3600

val minSecretLength = 32

val maxSecretLength = 256

/// Printable non-space ASCII, 32 to 256 characters. `deploy/egress/start.sh` applies the
/// same rule, so the API and the proxy agree on whether authentication is on.
pub func isUsableSecret(secret: in String): Bool {
  val n = secret.length
  if n < minSecretLength or n > maxSecretLength {
    return false
  }
  var i = 0
  while i < n {
    val code = secret.codeUnitAt(i)
    if code <= 32 or code > 126 {
      return false
    }
    i = i + 1
  }
  return true
}

/// The configured secret, "" when unset.
pub func configuredSecret(): String {
  return Std.Environment.getVarOrDefault(secretEnv, "")
}

// Letters, digits, `-` and `_`: what a session id is, and safe in a URL's user part.
func isRefSegment(s: in String): Bool {
  val n = s.length
  if n == 0 or n > 64 {
    return false
  }
  var i = 0
  while i < n {
    val c = s.codeUnitAt(i)
    val ok = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 45 or c == 95
    if not ok {
      return false
    }
    i = i + 1
  }
  return true
}

/// The user name for one run, `None` for a session id that cannot be carried safely.
/// `runSeq` is -1 for a container that is not a numbered run.
pub func runRef(sessionId: in String, runSeq: in Int, expiresAtSeconds: in Long): Option[String] {
  if not isRefSegment(sessionId) or runSeq < -1 {
    return None
  }
  return Some("r1." + sessionId + "." + toString(runSeq) + "." + toString(expiresAtSeconds))
}

/// The password that goes with `ref`.
pub func password(secret: in String, ref: in String): String {
  return CloudAgents.Crypto.hmacSha256Hex(secret, domain + ref)
}

/// `scheme://ref:password@rest`, `None` when `proxyUrl` has no scheme or already carries
/// a user part.
pub func withCredential(proxyUrl: in String, ref: in String, pass: in String): Option[String] {
  val parts = proxyUrl.split("://")
  if parts.length != 2 or parts[0].length == 0 or parts[1].length == 0 or parts[1].contains("@") {
    return None
  }
  return Some(parts[0] + "://" + ref + ":" + pass + "@" + parts[1])
}

/// `envs` with every proxy variable whose value is `proxyUrl` replaced by `credentialUrl`.
pub func applyCredential(envs: in slice[String], proxyUrl: in String, credentialUrl: in String): slice[String] {
  val names: slice[String] = ["HTTP_PROXY=", "HTTPS_PROXY=", "http_proxy=", "https_proxy="]
  var acc: slice[String] = []
  var i = 0
  while i < envs.length {
    var value = envs[i]
    var j = 0
    while j < names.length {
      if value == names[j] + proxyUrl {
        value = names[j] + credentialUrl
      }
      j = j + 1
    }
    acc = acc.append(value)
    i = i + 1
  }
  return acc
}

func sameEnvs(a: in slice[String], b: in slice[String]): Bool {
  var i = 0
  while i < a.length {
    if a[i] != b[i] {
      return false
    }
    i = i + 1
  }
  return true
}

/// The envs a container gets: unchanged when authentication is off (no secret), with the
/// run's credential when it is on. `Err` when it is on and a credential cannot be made:
/// the proxy would refuse every request, so the run must not start.
pub func credentialEnvs(
  envs: in slice[String], secret: in String, proxyUrl: in String, sessionId: in String, runSeq: in Int,
  nowSeconds: in Long,
): Result[slice[String], String] {
  if secret.length == 0 or proxyUrl.length == 0 {
    return Ok(envs)
  }
  if not isUsableSecret(secret) {
    return Err(secretEnv + " must be 32 to 256 printable characters with no spaces")
  }
  val ref = match runRef(sessionId, runSeq, nowSeconds + lifetimeSeconds.toLong()) {
    case Some(r) -> r
    case None -> return Err("this session's id cannot be used in an egress credential")
  }
  return match withCredential(proxyUrl, ref, password(secret, ref)) {
    case Some(url) -> {
      val withRun = applyCredential(envs, proxyUrl, url)
      // No proxy variable to carry it: every request would be refused with no sign why.
      if sameEnvs(envs, withRun) {
        Err("no proxy variable of this container takes the egress credential")
      } else {
        Ok(withRun)
      }
    }
    case None -> Err("CLOUD_AGENTS_EGRESS_PROXY must be a URL with no user part for egress authentication")
  }
}

/// The user name `credentialEnvs` gives a container started at `nowSeconds`, `None` when it
/// gives none.
pub func issuedRef(secret: in String, proxyUrl: in String, sessionId: in String, runSeq: in Int, nowSeconds: in Long): Option[String] {
  if not isUsableSecret(secret) or proxyUrl.length == 0 {
    return None
  }
  return runRef(sessionId, runSeq, nowSeconds + lifetimeSeconds.toLong())
}
