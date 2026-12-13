//! Offline tests for CloudAgents.Ledger.Redact's hardening (docs/capture-redaction.md §2.1, §6):
//! the hits API, the exact-marker placeholder rule, the path heuristics (cloud-agents#1335),
//! the extra rules, truncated PEM blocks and a size guard.
@test_module
package CloudAgents.RedactTests

import Std.Core
import Std.Testing
import CloudAgents.Ledger.Redact

val secretB64 = "Zk9QmT3v/Lp7Rw2Xy5Bn8+Cd1Fg4Hj6Ks0Ae"

test "the hits API reports one kind per replacement" {
  val r = redactTextHits("a ghp_abcdefghijklmnopqrstuvwxyz0123 b GITHUB_TOKEN=abcd1234efgh c AKIAABCDEFGHIJKLMNOP")
  assertEqual(r.text, "a [redacted:github-token] b GITHUB_TOKEN=[redacted:secret] c [redacted:aws-key-id]", "text")
  assertEqualInt(r.kinds.length.toInt(), 3, "three hits")
  assertEqual(r.kinds[0], "github-token", "first kind")
  assertEqual(r.kinds[1], "secret", "second kind")
  assertEqual(r.kinds[2], "aws-key-id", "third kind")
}

test "a literal marker in the input is not a hit and does not hide a value" {
  val quoted = redactTextHits("the tool printed [redacted:secret] earlier")
  assertEqualInt(quoted.kinds.length.toInt(), 0, "quoted marker is not a hit")
  assertEqual(redactText("PASSWORD=[redacted:x]realvalue"), "PASSWORD=[redacted:secret]", "marker prefix does not bypass")
  assertEqual(redactText("PASSWORD=[redacted:secret]"), "PASSWORD=[redacted:secret]", "an exact marker stays")
}

test "cloud-agents#1335: a slash-containing base64 secret with one lower-case segment is caught" {
  assertEqual(redactText("key Zk9QmT3v/abc/Lp7Rw2Xy5Bn8Cd1Fg4Hj6Ks0Ae end"), "key [redacted:high-entropy] end", "an accidental /abc/ segment")
  assertEqual(redactText("key " + secretB64 + "."), "key [redacted:high-entropy].", "sentence-ending period")
  assertEqual(redactText("see docs/" + secretB64 + " now"), "see docs/[redacted:high-entropy] now", "docs/<secret>")
  assertEqual(redactText("see src/" + secretB64 + " now"), "see src/[redacted:high-entropy] now", "src/<secret>")
}

test "a URL-path token is caught, real paths are not" {
  val hook = "https://discord.com/api/webhooks/1234567890/Zk9QmT3vLp7Rw2Xy5Bn8Cd1Fg4Hj6Ks0Ae_-xyz"
  assertEqual(redactText(hook), "https://discord.com/api/webhooks/1234567890/[redacted:high-entropy]", "webhook token")
  assertEqual(redactText("see src/lib/Zk9QmT3vLp7Rw2Xy5Bn8Cd1Fg4Hj6Ks0AeQq/index"), "see src/lib/[redacted:high-entropy]/index", "a long mixed segment is judged, the path around it stays")
  val dir = "ls src/lib/Zk9QmT3vLp7Rw2Xy5Bn8Cd1Fg4Hj6Ks0AeQq/"
  assertEqual(redactText(dir), dir, "a directory path ending in / is a path")
  val plain = "see src/handlers/sessions/interactions/events/stream/render/helpers"
  assertEqual(redactText(plain), plain, "an ordinary deep path")
  val ext = "open Zk9QmT3v/Lp7Rw2Xy5Bn8Cd1Fg4Hj6Ks0Ae.md now"
  assertEqual(redactText(ext), ext, "an extension still marks a path")
}

test "extra rules: sk_live_, Authorization token, curl -u, --password" {
  assertEqual(redactText("sk_live_abcdefghijklmnop1234"), "[redacted:api-key]", "stripe-style key")
  assertEqual(redactText("Authorization: token abcdefghij1234"), "Authorization: token [redacted:credential]", "token scheme after Authorization")
  assertEqual(redactText("the token abcdefghij1234 was"), "the token abcdefghij1234 was", "token scheme elsewhere is prose")
  assertEqual(redactText("curl -u alice:hunter22x https://x"), "curl -u alice:[redacted:credentials] https://x", "curl -u")
  assertEqual(redactText("mysql --password hunter22x db"), "mysql --password [redacted:secret] db", "--password value")
  assertEqual(redactText("mysql --password=hunter22x db"), "mysql --password=[redacted:secret] db", "--password=value")
  assertEqual(redactText("curl -u alice https://x"), "curl -u alice https://x", "no password part")
  assertEqual(redactText("docker run -u 1000:1000 img"), "docker run -u 1000:1000 img", "uid:gid is not a credential")
}

test "cloud-agents#1398: numeric uid:gid forms are kept, a real user:password is not" {
  assertEqual(redactText("docker exec -u 0:0 web sh"), "docker exec -u 0:0 web sh", "docker exec -u 0:0")
  assertEqual(redactText("docker run --user 1000:1000 img"), "docker run --user 1000:1000 img", "--user 1000:1000")
  assertEqual(redactText("sudo -u 1000:1000 id"), "sudo -u 1000:1000 id", "sudo -u uid:gid")
  assertEqual(redactText("docker run -u 1000 img"), "docker run -u 1000 img", "uid alone")
  assertEqual(redactText("curl -u 1000:hunter22x https://x"), "curl -u 1000:[redacted:credentials] https://x", "a numeric user with a real password")
  assertEqual(redactText("curl --user alice:hunter22x https://x"), "curl --user alice:[redacted:credentials] https://x", "--user user:password")
  assertEqual(redactText("curl -u 1000:1000hunter https://x"), "curl -u 1000:[redacted:credentials] https://x", "digits then letters is not uid:gid")
}

test "secret-key plurals are secret names; counters are not" {
  assertTrue(isSecretKeyName("secrets"), "secrets")
  assertTrue(isSecretKeyName("db_passwords"), "passwords")
  assertTrue(isSecretKeyName("api_keys"), "api_keys")
  assertTrue(isSecretKeyName("GITHUB_TOKEN"), "unchanged")
  assertFalse(isSecretKeyName("max_tokens"), "a counter")
  assertFalse(isSecretKeyName("tokens"), "plain tokens stays excluded")
  assertFalse(isSecretKeyName("secretary"), "a word that merely starts with secret")
  assertEqual(redactText("secrets: hunter22x"), "secrets: [redacted:secret]", "secrets assignment")
  assertEqual(redactText("max_tokens: 4096 and secretary: hello"), "max_tokens: 4096 and secretary: hello", "ordinary text untouched")
}

test "a PEM block cut off before its END line is redacted to the end" {
  val body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKjMzEfYyjiWA4R4/M2bS1GB4t7NXp98C3SC6dVMvDuictGeurT8jNbvJZHtCSuYEvuNMoSfm76oqFvAp8Gy0iz5sxjZmSnXyCdPEovGhLa0VzMaQ8s"
  assertEqual(redactText("x -----BEGIN PRIVATE KEY-----\\n" + body), "x [redacted:private-key]", "truncated block")
  assertEqual(redactText("the -----BEGIN PRIVATE KEY----- header"), "the -----BEGIN PRIVATE KEY----- header", "a mention is not a key")
}

test "redaction is idempotent and linear on a large input" {
  var big = ""
  var i = 0
  while i < 3000 {
    big = big + "line " + toString(i) + " token=abcd1234efgh ghp_abcdefghijklmnopqrstuvwxyz0123 plain words here\n"
    i = i + 1
  }
  val once = redactText(big)
  assertEqual(redactText(once), once, "idempotent")
  assertEqualInt(redactTextHits(big).kinds.length.toInt(), 6000, "two hits per line")
}

test "redactTextHitsNoEntropy skips only the entropy rule" {
  val run = "x Zk9QmT3vLp7Rw2Xy5Bn8Cd1Fg4Hj6Ks0Ae end"
  val r = redactTextHitsNoEntropy(run)
  assertEqual(r.text, run, "a long mixed run is kept")
  assertEqualInt(r.kinds.length.toInt(), 0, "no hits")
  val tok = redactTextHitsNoEntropy("a ghp_abcdefghijklmnopqrstuvwxyz0123 b")
  assertEqual(tok.text, "a [redacted:github-token] b", "other rules apply")
  assertEqualInt(tok.kinds.length.toInt(), 1, "one hit")
  assertEqual(tok.kinds[0], "github-token", "its kind is reported")
  assertEqual(redactTextHits(run).text, "x [redacted:high-entropy] end", "the entropy rule fires on the same run in the full API")
  val mixed = redactTextHitsNoEntropy("tok ghp_abcdefghijklmnopqrstuvwxyz0123 run Zk9QmT3vLp7Rw2Xy5Bn8Cd1Fg4Hj6Ks0Ae pw=hunter22x")
  assertEqual(mixed.text, "tok [redacted:github-token] run Zk9QmT3vLp7Rw2Xy5Bn8Cd1Fg4Hj6Ks0Ae pw=hunter22x", "the run stays; pw is not a secret name")
  assertEqualInt(mixed.kinds.length.toInt(), 1, "only the token reported")
  assertEqual(redactTextHitsNoEntropy("GITHUB_TOKEN=abcd1234efgh").kinds[0], "secret", "an assignment still fires")
}
