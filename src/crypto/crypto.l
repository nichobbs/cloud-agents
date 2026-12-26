//! Authenticated encryption at rest for stored credentials.
//!
//! AES-256-CBC then HMAC-SHA256 (encrypt-then-MAC): a random 16-byte IV per
//! encryption, AES-256-CBC/PKCS7 ciphertext, and a 32-byte HMAC-SHA256 tag
//! over `IV ‖ ciphertext`. The body is base64(IV ‖ ciphertext ‖ tag).
//! Decryption verifies the tag in constant time before decrypting, so
//! tampering or a wrong key fails cleanly rather than returning garbage.
//!
//! Key rotation (docs/secret-rotation.md). A stored blob is `k1:<key id>:<body>`,
//! where the key id is the first 8 hex characters of SHA-256("cloud-agents-key-id"
//! ‖ key): it names the key without revealing it. Encryption always uses
//! ENCRYPTION_KEY. Decryption picks the key by id among ENCRYPTION_KEY and
//! ENCRYPTION_KEY_PREVIOUS. A blob with no `k1:` prefix (written before key ids
//! existed) is the bare body: it is tried with the current key, then the previous
//! one, so there is no flag day. `--reencrypt` (CloudAgents.PgStore.Reencrypt)
//! rewrites every stored blob under the current key.
//!
//! Byte buffers are Lyric-native `slice[Byte]`, which the FFI boundary
//! marshals to/from .NET `byte[]` (docs/lyric/reference.md §"Cross-boundary
//! marshalling": "Slices → arrays"). This is what lets the BCL crypto
//! primitives — whose parameters are typed `byte[]` — actually bind: an
//! `extern type = "System.Byte[]"` value instead marshals as `System.Object`
//! and only matches `System.Array`-typed methods (confirmed in CI:
//! `Method not found: ...Aes.set_Key(System.Object)`).
//!
//! AES-GCM is avoided deliberately: `AesGcm`/`RandomNumberGenerator.Fill` are
//! `Span<byte>`-only, which the boundary cannot express. Every call here uses
//! a `byte[]`-shaped overload.
@runtime_checked
package CloudAgents.Crypto

import Std.Core
import CloudAgents.Text
import extern System.Environment as Env
import extern System.String as DotNetString

extern type Encoding = "System.Text.Encoding"

extern type Aes = "System.Security.Cryptography.Aes"

extern type CryptoTransform = "System.Security.Cryptography.ICryptoTransform"

pub union CryptoError {
  case NotConfigured
  case BadKey(message: String)
  case DecryptFailed(message: String)
}

pub func cryptoErrorMessage(e: in CryptoError): String {
  return match e {
    case NotConfigured -> "ENCRYPTION_KEY is not set — credential storage is disabled"
    case BadKey(m) -> "ENCRYPTION_KEY is invalid: " + m
    case DecryptFailed(m) -> "failed to decrypt credential: " + m
  }
}

// ─── BCL bindings (slice[Byte] ⇄ byte[]) ───────────────────────────────────────
@externTarget("System.Convert.FromBase64String")
func fromBase64(s: in String): slice[Byte] = []

@externTarget("System.Convert.ToBase64String")
func toBase64(b: in slice[Byte]): String = ""

@externTarget("System.Convert.ToHexStringLower")
func toHexLower(b: in slice[Byte]): String = ""

@externTarget("System.Text.Encoding.get_UTF8")
func utf8(): Encoding = ()

@externInstance
@externTarget("System.Text.Encoding.GetBytes")
func encGetBytes(enc: in Encoding, s: in String): slice[Byte] = []

@externInstance
@externTarget("System.Text.Encoding.GetString")
func encGetString(enc: in Encoding, b: in slice[Byte]): String = ""

@externTarget("System.Security.Cryptography.RandomNumberGenerator.GetBytes")
func rngGetBytes(count: in Int): slice[Byte] = []

@externTarget("System.Security.Cryptography.SHA256.HashData")
func sha256(data: in slice[Byte]): slice[Byte] = []

@externTarget("System.Security.Cryptography.Aes.Create")
func aesCreate(): Aes = ()

@externInstance
@externTarget("System.Security.Cryptography.Aes.set_Key")
func aesSetKey(self: in Aes, key: in slice[Byte]): Unit = ()

@externInstance
@externTarget("System.Security.Cryptography.Aes.set_IV")
func aesSetIV(self: in Aes, iv: in slice[Byte]): Unit = ()

// Aes defaults to CipherMode.CBC + PaddingMode.PKCS7, so the transform path
// needs no enum argument (EncryptCbc/DecryptCbc take a PaddingMode enum, which
// the boundary marshals as Int32 and .NET then can't resolve). CreateEncryptor
// /CreateDecryptor + ICryptoTransform.TransformFinalBlock use only byte[]/int.
@externInstance
@externTarget("System.Security.Cryptography.Aes.CreateEncryptor")
func aesCreateEncryptor(self: in Aes): CryptoTransform = ()

@externInstance
@externTarget("System.Security.Cryptography.Aes.CreateDecryptor")
func aesCreateDecryptor(self: in Aes): CryptoTransform = ()

@externInstance
@externTarget("System.Security.Cryptography.ICryptoTransform.TransformFinalBlock")
func transformFinal(self: in CryptoTransform, input: in slice[Byte], offset: in Int, count: in Int): slice[Byte] = []

@externInstance
@externTarget("System.IDisposable.Dispose")
func transformDispose(self: in CryptoTransform): Unit = ()

@externInstance
@externTarget("System.IDisposable.Dispose")
func aesDispose(self: in Aes): Unit = ()

// Static one-shot HMAC (byte[] key, byte[] source) -> byte[]. Avoids the
// HMACSHA256(byte[]) constructor, whose `.new` extern binding does not
// resolve (CI: `Method not found: ...HMACSHA256.new(Byte[])`), the same way
// SHA256.HashData is used above.
@externTarget("System.Security.Cryptography.HMACSHA256.HashData")
func hmacHashData(key: in slice[Byte], source: in slice[Byte]): slice[Byte] = []

val ivLen = 16

val macLen = 32

/// Base64 SHA-256 of a UTF-8 string. Used to key the GitHub-token validation
/// cache by a token's hash instead of the token itself, so the cache table
/// never stores a usable secret.
pub func sha256Base64(s: in String): String {
  return toBase64(sha256(encGetBytes(utf8(), s)))
}

/// Lowercase hex SHA-256 of a UTF-8 string (64 chars). Used to store the
/// per-session MCP-callback bearer token as a hash (CloudAgents.Auth
/// .hashCallbackToken), so the sessions table never holds a usable secret.
/// Hex rather than base64 so an operator can reproduce it with `sha256sum`.
pub func sha256Hex(s: in String): String {
  return toHexLower(sha256(encGetBytes(utf8(), s)))
}

/// Lowercase hex HMAC-SHA256 of `message` under `key`, both as UTF-8. Used for the
/// per-run egress proxy credential, which `deploy/egress/run-auth.pl` recomputes.
pub func hmacSha256Hex(key: in String, message: in String): String {
  return toHexLower(hmacHashData(encGetBytes(utf8(), key), encGetBytes(utf8(), message)))
}

/// Constant-time equality of two base64 strings (the two 44-char MAC tags).
/// Comparing the base64 encodings sidesteps byte-slice indexing (which needs
/// Nat indices, and Int.toNat() is broken at runtime — see
/// docs/lyric/gotchas.md); String.substring/.length are known-good.
///
/// Thin re-export of CloudAgents.Text.constantTimeEquals (#204) — that
/// shared implementation is the already-hardened, expected-length-bound
/// shape #212 fixed CloudAgents.Auth's copy to; this function used to be an
/// independently maintained, max-length-bound copy — a latent variant of
/// the same timing leak #212 fixed in the token check.
func constantTimeEqualsB64(presented: in String, expected: in String): Bool {
  return CloudAgents.Text.constantTimeEquals(presented, expected)
}

/// The prefix of a blob that names its key. The legacy format is bare base64, whose alphabet has
/// no `:`, so the two cannot be confused.
pub func keyedPrefix(): String {
  return "k1:"
}

/// The id of a key: first 8 hex characters of SHA-256("cloud-agents-key-id" ‖ key). Domain
/// separated from the AES key and the MAC key, and one-way, so it can be logged and stored.
pub func keyIdOfBytes(key: in slice[Byte]): String {
  val digest = toHexLower(sha256(encGetBytes(utf8(), "cloud-agents-key-id").concat(key)))
  return digest.substring(0, 8)
}

/// Decode a base64 key and check it is 32 bytes (AES-256).
pub func parseKeyB64(raw: in String): Result[slice[Byte], CryptoError] {
  if DotNetString.IsNullOrEmpty(raw) {
    return Err(error = NotConfigured)
  }
  return try {
    val key = fromBase64(raw)
    if key.length.toInt() != 32 {
      Err(error = BadKey(message = "must be 32 bytes (base64) for AES-256, got " + toString(key.length.toInt())))
    } else {
      Ok(value = key)
    }
  } catch Bug as b {
    Err(error = BadKey(message = "not valid base64: " + b.message))
  }
}

/// The id of a base64 key, or the reason it is unusable.
pub func keyIdOfB64(raw: in String): Result[String, CryptoError] {
  val key = parseKeyB64(raw)?
  return Ok(value = keyIdOfBytes(key))
}

/// The key id a stored blob names, or "" for a legacy blob (no prefix) or a malformed prefix.
pub func blobKeyId(blob: in String): String {
  if not blob.startsWith(keyedPrefix()) {
    return ""
  }
  if blob.length < 12 or blob.substring(11, 1) != ":" {
    return ""
  }
  val id = blob.substring(3, 8)
  var i = 0
  while i < 8 {
    val c = id.codeUnitAt(i)
    val hex = (c >= 48 and c <= 57) or (c >= 97 and c <= 102)
    if not hex {
      return ""
    }
    i = i + 1
  }
  return id
}

/// Whether the blob is in the keyed format (prefix present, id well formed).
pub func isKeyedBlob(blob: in String): Bool {
  return blobKeyId(blob).length > 0
}

/// The base64 body of a blob: after `k1:<id>:` for a keyed blob, the whole text for a legacy one.
pub func blobBody(blob: in String): String {
  if isKeyedBlob(blob) {
    return blob.substring(12, blob.length - 12)
  }
  return blob
}

/// Where a stored blob stands against the configured keys: `current`, `previous`, `legacy` (no key
/// id), `unknown` (names a key that is neither), or `malformed` (a `k1:` prefix that is not well formed).
pub func blobStanding(blob: in String, currentKeyId: in String, previousKeyId: in String): String {
  if blob.startsWith(keyedPrefix()) and not isKeyedBlob(blob) {
    return "malformed"
  }
  val id = blobKeyId(blob)
  if id.length == 0 {
    return "legacy"
  }
  if currentKeyId.length > 0 and id == currentKeyId {
    return "current"
  }
  if previousKeyId.length > 0 and id == previousKeyId {
    return "previous"
  }
  return "unknown"
}

/// Separate the MAC key from the AES key by hashing it with a domain label, so
/// the same bytes are never used for both cipher and MAC.
func macKeyFor(aesKey: in slice[Byte]): slice[Byte] {
  return sha256(aesKey.concat(encGetBytes(utf8(), "cloud-agents-hmac")))
}

func macOf(macKey: in slice[Byte], data: in slice[Byte]): slice[Byte] {
  return hmacHashData(macKey, data)
}

func encryptBody(key: in slice[Byte], plaintext: in String): Result[String, CryptoError] {
  return try {
    val ptBytes = encGetBytes(utf8(), plaintext)
    val iv = rngGetBytes(ivLen)
    val aes = aesCreate()
    aesSetKey(aes, key)
    aesSetIV(aes, iv)
    val enc = aesCreateEncryptor(aes)
    val ct = transformFinal(enc, ptBytes, 0, ptBytes.length.toInt())
    transformDispose(enc)
    aesDispose(aes)

    val ivAndCt = iv.concat(ct)
    val tag = macOf(macKeyFor(key), ivAndCt)
    Ok(value = toBase64(ivAndCt.concat(tag)))
  } catch Bug as b {
    Err(error = BadKey(message = b.message))
  }
}

func decryptBody(key: in slice[Byte], body: in String): Result[String, CryptoError] {
  return try {
    val all = fromBase64(body)
    val total = all.length.toInt()
    val ctLen = total - ivLen - macLen
    if ctLen < 0 {
      Err(error = DecryptFailed(message = "blob too short"))
    } else {
      val ivAndCt = all.slice(0, ivLen + ctLen)
      val presentedTag = toBase64(all.slice(ivLen + ctLen, total))
      val expectedTag = toBase64(macOf(macKeyFor(key), ivAndCt))
      if not constantTimeEqualsB64(presentedTag, expectedTag) {
        Err(error = DecryptFailed(message = "authentication failed (wrong key or tampered data)"))
      } else {
        val iv = all.slice(0, ivLen)
        val ct = all.slice(ivLen, ivLen + ctLen)
        val aes = aesCreate()
        aesSetKey(aes, key)
        aesSetIV(aes, iv)
        val dec = aesCreateDecryptor(aes)
        val pt = transformFinal(dec, ct, 0, ct.length.toInt())
        transformDispose(dec)
        aesDispose(aes)
        Ok(value = encGetString(utf8(), pt))
      }
    }
  } catch Bug as b {
    Err(error = DecryptFailed(message = b.message))
  }
}

/// Encrypt under the base64 key `keyB64`: `k1:<key id>:<body>`.
pub func encryptWithKeyB64(keyB64: in String, plaintext: in String): Result[String, CryptoError] {
  val key = parseKeyB64(keyB64)?
  val body = encryptBody(key, plaintext)?
  return Ok(value = keyedPrefix() + keyIdOfBytes(key) + ":" + body)
}

/// Decrypt `blob` given the current and previous base64 keys (either may be empty). A keyed blob
/// uses the key its id names; a legacy blob is tried with the current key, then the previous one.
/// A previous key that is unusable (not base64, not 32 bytes) is skipped: it can only be absent.
pub func decryptWithKeysB64(blob: in String, currentB64: in String, previousB64: in String): Result[String, CryptoError] {
  val cur = parseKeyB64(currentB64)?
  var havePrev = false
  var prev: slice[Byte] = []
  match parseKeyB64(previousB64) {
    case Ok(k) -> {
      prev = k
      havePrev = true
    }
    case Err(_) -> ()
  }
  if blob.startsWith(keyedPrefix()) and not isKeyedBlob(blob) {
    return Err(error = DecryptFailed(message = "malformed key id prefix"))
  }
  val id = blobKeyId(blob)
  val body = blobBody(blob)
  if id.length > 0 {
    if id == keyIdOfBytes(cur) {
      return decryptBody(cur, body)
    }
    if havePrev and id == keyIdOfBytes(prev) {
      return decryptBody(prev, body)
    }
    return Err(
      error = DecryptFailed(
        message = "encrypted under key id " + id + ", which is neither ENCRYPTION_KEY nor ENCRYPTION_KEY_PREVIOUS"
      )
    )
  }
  // Legacy blob: no key id. The tag check tells the right key from a wrong one.
  match decryptBody(cur, body) {
    case Ok(t) -> return Ok(value = t)
    case Err(e) -> {
      if not havePrev {
        return Err(error = e)
      }
      return decryptBody(prev, body)
    }
  }
}

/// Whether credential encryption is available (ENCRYPTION_KEY present).
pub func isConfigured(): Bool {
  return not DotNetString.IsNullOrEmpty(Env.GetEnvironmentVariable("ENCRYPTION_KEY"))
}

func envOrEmpty(name: in String): String {
  val v = Env.GetEnvironmentVariable(name)
  if DotNetString.IsNullOrEmpty(v) {
    return ""
  }
  return v
}

/// The id of ENCRYPTION_KEY, or "" when it is unset or unusable.
pub func currentKeyId(): String {
  return match keyIdOfB64(envOrEmpty("ENCRYPTION_KEY")) {
    case Ok(id) -> id
    case Err(_) -> ""
  }
}

/// The id of ENCRYPTION_KEY_PREVIOUS, or "" when it is unset, unusable, or the same key as the
/// current one (a previous key equal to the current one adds nothing).
pub func previousKeyId(): String {
  val prev = match keyIdOfB64(envOrEmpty("ENCRYPTION_KEY_PREVIOUS")) {
    case Ok(id) -> id
    case Err(_) -> ""
  }
  if prev == currentKeyId() {
    return ""
  }
  return prev
}

/// Startup lines about the key set: the current key id and whether a previous key is honoured.
/// Key ids are one-way hashes, safe to log; the keys themselves never are.
pub func keyBannerLines(currentB64: in String, previousB64: in String): slice[String] {
  var lines: slice[String] = []
  if DotNetString.IsNullOrEmpty(currentB64) {
    return lines
  }
  val cur = match keyIdOfB64(currentB64) {
    case Ok(id) -> id
    case Err(_) -> ""
  }
  if cur.length == 0 {
    return lines
  }
  if DotNetString.IsNullOrEmpty(previousB64) {
    return lines.append("encryption: key id " + cur + ", no previous key")
  }
  val prev = match keyIdOfB64(previousB64) {
    case Ok(id) -> id
    case Err(_) -> ""
  }
  if prev.length == 0 {
    return lines.append("WARNING: ENCRYPTION_KEY_PREVIOUS is not a valid 32-byte base64 key: ignored (current key id " + cur + ")")
  }
  if prev == cur {
    return lines.append("WARNING: ENCRYPTION_KEY_PREVIOUS is the same key as ENCRYPTION_KEY: ignored (key id " + cur + ")")
  }
  return lines.append(
    "encryption: key id " + cur + ", previous key id " + prev + " is accepted for decryption; run --reencrypt, then remove ENCRYPTION_KEY_PREVIOUS"
  )
}

/// Encrypt a plaintext value under ENCRYPTION_KEY, returning `k1:<key id>:<base64 body>`.
pub func encrypt(plaintext: in String): Result[String, CryptoError] {
  return encryptWithKeyB64(envOrEmpty("ENCRYPTION_KEY"), plaintext)
}

/// Decrypt a blob produced by `encrypt` (or by an earlier release, with no key id), verifying
/// its tag first, with ENCRYPTION_KEY and, if set, ENCRYPTION_KEY_PREVIOUS.
pub func decrypt(blob: in String): Result[String, CryptoError] {
  return decryptWithKeysB64(blob, envOrEmpty("ENCRYPTION_KEY"), envOrEmpty("ENCRYPTION_KEY_PREVIOUS"))
}
