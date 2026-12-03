@test_module
package CloudAgents.CryptoTests

import Std.Core
import Std.Testing
import CloudAgents.Crypto
import extern System.Environment as Env

// A fixed 32-byte key (base64 of 32 zero bytes is 44 chars) for deterministic
// setup. Real deployments use a random ENCRYPTION_KEY.
val testKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

func useTestKey(): Unit {
  Env.SetEnvironmentVariable("ENCRYPTION_KEY", testKey)
}

func mustEncrypt(s: in String): String {
  return match CloudAgents.Crypto.encrypt(s) {
    case Ok(blob) -> blob
    case Err(e) -> panic("encrypt failed: " + CloudAgents.Crypto.cryptoErrorMessage(e))
  }
}

func mustDecrypt(blob: in String): String {
  return match CloudAgents.Crypto.decrypt(blob) {
    case Ok(s) -> s
    case Err(e) -> panic("decrypt failed: " + CloudAgents.Crypto.cryptoErrorMessage(e))
  }
}

test "AES-CBC+HMAC round-trips plaintext" {
  useTestKey()
  assertEqual(mustDecrypt(mustEncrypt("hello")), "hello", "short value round-trips")
  assertEqual(mustDecrypt(mustEncrypt("")), "", "empty value round-trips")
  val secret = "ghp_16C7e42F292c6912E7710c838347Ae178B4a"
  assertEqual(mustDecrypt(mustEncrypt(secret)), secret, "github-token-shaped value round-trips")
  val multiline = "line1\nline2\twith tabs\r\nand a quote \" and backslash \\"
  assertEqual(mustDecrypt(mustEncrypt(multiline)), multiline, "value with control/meta chars round-trips")
}

test "Ciphertext is non-deterministic (random nonce)" {
  useTestKey()
  val a = mustEncrypt("same plaintext")
  val b = mustEncrypt("same plaintext")
  assertFalse(a == b, "two encryptions of the same value differ (fresh nonce)")
  // ...but both decrypt back to the original.
  assertEqual(mustDecrypt(a), "same plaintext", "first blob decrypts")
  assertEqual(mustDecrypt(b), "same plaintext", "second blob decrypts")
}

test "Tampered ciphertext fails authentication" {
  useTestKey()
  val blob = mustEncrypt("authentic")
  // Flip the final base64 character to a different valid one — corrupts the
  // HMAC tag, which must fail decryption rather than return garbage.
  val lastChar = blob.substring(blob.length.toInt() - 1, 1)
  val replacement = if lastChar == "A" then "B" else "A"
  val tampered = blob.substring(0, blob.length.toInt() - 1) + replacement
  match CloudAgents.Crypto.decrypt(tampered) {
    case Ok(_) -> assertTrue(false, "tampered ciphertext must not decrypt")
    case Err(_) -> assertTrue(true, "tampering is rejected")
  }
}

test "Missing key is a typed error, not a crash" {
  Env.SetEnvironmentVariable("ENCRYPTION_KEY", "")
  match CloudAgents.Crypto.encrypt("x") {
    case Ok(_) -> assertTrue(false, "encryption without a key must fail")
    case Err(e) -> assertEqual(CloudAgents.Crypto.cryptoErrorMessage(e), "ENCRYPTION_KEY is not set — credential storage is disabled", "unconfigured -> NotConfigured")
  }
  assertFalse(CloudAgents.Crypto.isConfigured(), "isConfigured false without a key")
  useTestKey()
  assertTrue(CloudAgents.Crypto.isConfigured(), "isConfigured true with a key")
}

// ─── Key ids and rotation (docs/secret-rotation.md) ─────────────────────────
val keyA = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

val keyB = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="

val keyC = "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI="

func idOf(k: in String): String {
  return match keyIdOfB64(k) { case Ok(id) -> id; case Err(e) -> panic(cryptoErrorMessage(e)) }
}

func enc(k: in String, s: in String): String {
  return match encryptWithKeyB64(k, s) { case Ok(b) -> b; case Err(e) -> panic(cryptoErrorMessage(e)) }
}

func decOk(blob: in String, cur: in String, prev: in String): String {
  return match decryptWithKeysB64(blob, cur, prev) { case Ok(s) -> s; case Err(e) -> "ERR:" + cryptoErrorMessage(e) }
}

func isErr(blob: in String, cur: in String, prev: in String): Bool {
  return match decryptWithKeysB64(blob, cur, prev) { case Ok(_) -> false; case Err(_) -> true }
}

func legacyOf(blob: in String): String {
  return blobBody(blob)
}

test "key ids are 8 hex characters, stable, distinct per key, and not the key" {
  val a = idOf(keyA)
  assertEqualInt(a.length.toInt(), 8, "8 characters")
  assertEqual(a, idOf(keyA), "stable")
  assertFalse(a == idOf(keyB), "different keys differ")
  assertFalse(keyA.contains(a), "the id is not a piece of the key text")
  assertEqual(a, "9f8379ec", "pinned: a changed derivation would orphan every stored blob")
}

test "a keyed blob names its key, and decrypts with it" {
  val b = enc(keyA, "secret-1")
  assertTrue(b.startsWith("k1:" + idOf(keyA) + ":"), "prefix is k1:<id>:")
  assertEqual(blobKeyId(b), idOf(keyA), "blobKeyId")
  assertTrue(isKeyedBlob(b), "keyed")
  assertEqual(decOk(b, keyA, ""), "secret-1", "round trip")
  assertFalse(b.contains("secret-1"), "plaintext not visible")
}

test "decryption picks the key by id among current and previous" {
  val underA = enc(keyA, "a-secret")
  val underB = enc(keyB, "b-secret")
  assertEqual(decOk(underA, keyB, keyA), "a-secret", "old blob under the previous key")
  assertEqual(decOk(underB, keyB, keyA), "b-secret", "new blob under the current key")
  assertEqual(decOk(underA, keyA, keyB), "a-secret", "and the other way round")
  assertEqual(decOk(underB, keyA, keyB), "b-secret", "both directions")
}

test "a blob under an unknown key id fails with the id, never garbage" {
  val underC = enc(keyC, "c-secret")
  assertTrue(isErr(underC, keyB, keyA), "unknown key id refused")
  assertTrue(decOk(underC, keyB, keyA).contains(idOf(keyC)), "the error names the id")
  assertTrue(isErr(enc(keyA, "x"), keyB, ""), "previous not configured: the old blob is refused")
}

test "an unusable previous key is skipped, never an error and never a wider key set" {
  val underB = enc(keyB, "ok")
  assertEqual(decOk(underB, keyB, "not base64!!"), "ok", "garbage previous ignored")
  assertEqual(decOk(underB, keyB, "AAAA"), "ok", "short previous ignored")
  assertTrue(isErr(enc(keyA, "x"), keyB, "AAAA"), "and it opens nothing")
}

test "legacy blobs (no key id) try the current key then the previous" {
  val legacyA = legacyOf(enc(keyA, "legacy-a"))
  val legacyB = legacyOf(enc(keyB, "legacy-b"))
  assertFalse(isKeyedBlob(legacyA), "legacy has no prefix")
  assertEqual(blobKeyId(legacyA), "", "no key id")
  assertEqual(decOk(legacyA, keyA, ""), "legacy-a", "legacy under the current key")
  assertEqual(decOk(legacyA, keyB, keyA), "legacy-a", "legacy under the previous key")
  assertEqual(decOk(legacyB, keyB, keyA), "legacy-b", "legacy under the current key, previous configured")
  assertTrue(isErr(legacyA, keyB, ""), "legacy under a key that is not configured fails")
  assertTrue(isErr(legacyA, keyC, keyB), "legacy under neither key fails")
}

test "tampering is detected for keyed blobs, and a swapped key id cannot make a wrong key accept" {
  val b = enc(keyA, "authentic")
  val lastChar = b.substring(b.length.toInt() - 1, 1)
  val flipped = b.substring(0, b.length.toInt() - 1) + (if lastChar == "A" then "B" else "A")
  assertTrue(isErr(flipped, keyA, ""), "tag flip refused")
  // Relabel a key-A blob with key B's id: B is selected, the MAC fails.
  val relabelled = "k1:" + idOf(keyB) + ":" + blobBody(b)
  assertTrue(isErr(relabelled, keyB, keyA), "a relabelled blob fails authentication")
  assertTrue(isErr("k1:zzzzzzzz:" + blobBody(b), keyA, ""), "malformed id refused")
  assertTrue(isErr("k1:" + idOf(keyA), keyA, ""), "truncated prefix refused")
  assertTrue(isErr("", keyA, ""), "empty blob refused")
}

test "blobStanding classifies against the configured ids" {
  val ida = idOf(keyA)
  val idb = idOf(keyB)
  assertEqual(blobStanding(enc(keyB, "x"), idb, ida), "current", "current")
  assertEqual(blobStanding(enc(keyA, "x"), idb, ida), "previous", "previous")
  assertEqual(blobStanding(enc(keyC, "x"), idb, ida), "unknown", "unknown")
  assertEqual(blobStanding(legacyOf(enc(keyA, "x")), idb, ida), "legacy", "legacy")
  assertEqual(blobStanding("k1:nothex!!:abc", idb, ida), "malformed", "malformed prefix")
  assertEqual(blobStanding(enc(keyA, "x"), idb, ""), "unknown", "previous not configured: its blobs are unknown")
  assertEqual(blobStanding(enc(keyB, "x"), "", ""), "unknown", "nothing configured")
}

test "encryption always uses the current key from the environment" {
  Env.SetEnvironmentVariable("ENCRYPTION_KEY", keyB)
  Env.SetEnvironmentVariable("ENCRYPTION_KEY_PREVIOUS", keyA)
  val b = mustEncrypt("env-secret")
  assertEqual(blobKeyId(b), idOf(keyB), "uses ENCRYPTION_KEY, never the previous")
  assertEqual(currentKeyId(), idOf(keyB), "current id")
  assertEqual(previousKeyId(), idOf(keyA), "previous id")
  assertEqual(mustDecrypt(enc(keyA, "old")), "old", "decrypt honours ENCRYPTION_KEY_PREVIOUS")
  Env.SetEnvironmentVariable("ENCRYPTION_KEY_PREVIOUS", keyB)
  assertEqual(previousKeyId(), "", "a previous equal to the current is no previous")
  Env.SetEnvironmentVariable("ENCRYPTION_KEY_PREVIOUS", "")
  assertEqual(previousKeyId(), "", "unset")
  assertTrue(isErr(enc(keyA, "old"), keyB, ""), "and then the old blob is unreadable")
  useTestKey()
}

test "key banners say what is configured and never print a key" {
  assertEqualInt(keyBannerLines("", "").length.toInt(), 0, "no key: silent here")
  val one = keyBannerLines(keyB, "")
  assertEqualInt(one.length.toInt(), 1, "one line")
  assertTrue(one[0].contains(idOf(keyB)), "names the key id")
  assertFalse(one[0].contains(keyB), "never the key")
  val two = keyBannerLines(keyB, keyA)
  assertTrue(two[0].contains(idOf(keyA)) and two[0].contains("--reencrypt"), "names both ids and the next step")
  assertFalse(two[0].contains(keyA), "never the previous key")
  assertTrue(keyBannerLines(keyB, keyB)[0].startsWith("WARNING"), "same key warns")
  assertTrue(keyBannerLines(keyB, "AAAA")[0].startsWith("WARNING"), "invalid previous warns")
}
