//! CloudAgents.EgressAuth: the per-run egress proxy credential (docs/egress-policy.md "Attribution").
@test_module
package CloudAgents.EgressAuthTests

import Std.Core
import Std.Testing
import CloudAgents.EgressAuth

val secret = "0123456789abcdef0123456789abcdef"

val sid = "11111111-1111-1111-1111-111111111111"

test "only a long printable secret without spaces is usable" {
  assertTrue(isUsableSecret(secret), "32 characters")
  assertTrue(not isUsableSecret("short"), "short")
  assertTrue(not isUsableSecret(""), "unset")
  assertTrue(not isUsableSecret("0123456789abcdef 0123456789abcdef"), "space")
  assertTrue(not isUsableSecret("0123456789abcdef0123456789abcdé"), "non-ascii")
}

test "the run reference names session, run and expiry, and refuses unsafe ids" {
  match runRef(sid, 3, 1700000000i64) {
    case Some(r) -> assertEqual(r, "r1." + sid + ".3.1700000000", "format")
    case None -> assertTrue(false, "expected a ref")
  }
  assertTrue(match runRef(sid, -1, 1700000000i64) { case Some(_) -> true; case None -> false }, "a push")
  assertTrue(match runRef("a.b", 1, 1i64) { case Some(_) -> false; case None -> true }, "dot")
  assertTrue(match runRef("a:b@c", 1, 1i64) { case Some(_) -> false; case None -> true }, "url characters")
  assertTrue(match runRef("", 1, 1i64) { case Some(_) -> false; case None -> true }, "empty")
}

test "the password matches the value openssl computes, and differs per run" {
  // printf '%s' 'cloudagents-egress:v1:r1.s.1.1700000000' | openssl dgst -sha256 -hmac "$secret"
  assertEqual(
    password(secret, "r1.s.1.1700000000"),
    "7c4ca7263aa09a443eb5ed027add20105a8bde81408f0f7bf8361e40a813a397",
    "same as the helper computes"
  )
  assertTrue(password(secret, "r1.s.1.1700000000") != password(secret, "r1.s.2.1700000000"), "per run")
}

test "credential envs: off without a secret, on with one, refused when unusable" {
  val envs: slice[String] = ["HTTPS_PROXY=http://egress-proxy:3128", "NO_PROXY=api", "http_proxy=http://egress-proxy:3128"]
  match credentialEnvs(envs, "", "http://egress-proxy:3128", sid, 1, 1000i64) {
    case Ok(got) -> assertEqual(got[0], envs[0], "unchanged")
    case Err(m) -> assertTrue(false, m)
  }
  match credentialEnvs(envs, secret, "http://egress-proxy:3128", sid, 1, 1000i64) {
    case Ok(got) -> {
      val ref = "r1." + sid + ".1.4600"
      assertEqual(got[0], "HTTPS_PROXY=http://" + ref + ":" + password(secret, ref) + "@egress-proxy:3128", "https")
      assertEqual(got[1], "NO_PROXY=api", "other vars untouched")
      assertTrue(got[2].startsWith("http_proxy=http://r1."), "lower case too")
    }
    case Err(m) -> assertTrue(false, m)
  }
  val bare: slice[String] = ["NO_PROXY=api"]
  assertTrue(
    match credentialEnvs(bare, secret, "http://egress-proxy:3128", sid, 1, 1000i64) { case Ok(_) -> false; case Err(_) -> true },
    "nothing to carry the credential refuses the run"
  )
  assertTrue(
    match credentialEnvs(envs, "short", "http://egress-proxy:3128", sid, 1, 1000i64) { case Ok(_) -> false; case Err(_) -> true },
    "a bad secret refuses the run"
  )
  assertTrue(
    match credentialEnvs(envs, secret, "http://u:p@egress-proxy:3128", sid, 1, 1000i64) { case Ok(_) -> false; case Err(_) -> true },
    "an operator proxy URL with a user part is refused"
  )
}
