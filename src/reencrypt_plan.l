//! CloudAgents.ReencryptPlan — the pure core of `--reencrypt` (docs/secret-rotation.md): how
//! stored ciphertext is counted by key id, which rows need rewriting, when the command refuses
//! to run, and how the report reads. No database, no keys, no values: only key ids and counts.
package CloudAgents.ReencryptPlan

import Std.Core

/// Counts of stored blobs by label. A label is a key id, `legacy` (no key id, decryptable with a
/// configured key), `legacy_unreadable` (no key id, decryptable with neither), `unreadable` (names a
/// configured key but fails authentication: tampered or corrupt) or `malformed`.
pub record Tally {
  pub labels: slice[String]
  pub counts: slice[Int]
}

pub func emptyTally(): Tally {
  return Tally(labels = [], counts = [])
}

/// The label of a blob. `standing` is `CloudAgents.Crypto.blobStanding`, `keyId` the blob's id
/// (or ""), and `readable` whether a legacy blob decrypted under a configured key.
pub func labelOf(standing: in String, keyId: in String, readable: in Bool): String {
  if standing == "legacy" {
    return if readable { "legacy" } else { "legacy_unreadable" }
  }
  if standing == "malformed" {
    return "malformed"
  }
  if (standing == "current" or standing == "previous") and not readable {
    return "unreadable"
  }
  return keyId
}

/// The tally with one more blob under `label`.
pub func tallyAdd(t: in Tally, label: in String): Tally {
  var labels: slice[String] = []
  var counts: slice[Int] = []
  var found = false
  var i = 0
  while i < t.labels.length {
    if t.labels[i] == label {
      labels = labels.append(t.labels[i])
      counts = counts.append(t.counts[i] + 1)
      found = true
    } else {
      labels = labels.append(t.labels[i])
      counts = counts.append(t.counts[i])
    }
    i = i + 1
  }
  if not found {
    labels = labels.append(label)
    counts = counts.append(1)
  }
  return Tally(labels = labels, counts = counts)
}

/// The sum of two tallies.
pub func tallyMerge(a: in Tally, b: in Tally): Tally {
  var acc = a
  var i = 0
  while i < b.labels.length {
    var n = 0
    while n < b.counts[i] {
      acc = tallyAdd(acc, b.labels[i])
      n = n + 1
    }
    i = i + 1
  }
  return acc
}

pub func tallyCount(t: in Tally, label: in String): Int {
  var i = 0
  while i < t.labels.length {
    if t.labels[i] == label {
      return t.counts[i]
    }
    i = i + 1
  }
  return 0
}

pub func tallyTotal(t: in Tally): Int {
  var total = 0
  var i = 0
  while i < t.counts.length {
    total = total + t.counts[i]
    i = i + 1
  }
  return total
}

/// How a label stands against the configured key ids: `current`, `previous`, `legacy`
/// (rewritable), or `stuck` (cannot be read with either configured key).
pub func roleOf(label: in String, currentId: in String, previousId: in String): String {
  if label == "legacy" {
    return "legacy"
  }
  if currentId.length > 0 and label == currentId {
    return "current"
  }
  if previousId.length > 0 and label == previousId {
    return "previous"
  }
  return "stuck"
}

/// Whether a blob in this role is rewritten under the current key.
pub func needsRewrite(role: in String): Bool {
  return role == "previous" or role == "legacy"
}

/// Blobs the configured keys cannot read: a key id that is neither current nor previous, a
/// malformed prefix, or an unreadable legacy blob.
pub func stuckCount(t: in Tally, currentId: in String, previousId: in String): Int {
  var n = 0
  var i = 0
  while i < t.labels.length {
    if roleOf(t.labels[i], currentId, previousId) == "stuck" {
      n = n + t.counts[i]
    }
    i = i + 1
  }
  return n
}

/// Blobs still to rewrite (under the previous key, or legacy).
pub func pendingCount(t: in Tally, currentId: in String, previousId: in String): Int {
  var n = 0
  var i = 0
  while i < t.labels.length {
    if needsRewrite(roleOf(t.labels[i], currentId, previousId)) {
      n = n + t.counts[i]
    }
    i = i + 1
  }
  return n
}

/// The reason `--reencrypt` must not run, or "": with no previous key configured, any blob under
/// a key id that is not the current one is unreadable, and running would only fail on it. The
/// message names counts and key ids, never a value.
pub func refusal(t: in Tally, currentId: in String, previousId: in String, previousConfigured: in Bool): String {
  if currentId.length == 0 {
    return "ENCRYPTION_KEY is not set or not a valid 32-byte base64 key"
  }
  if previousConfigured {
    return ""
  }
  val stuck = stuckCount(t, currentId, previousId)
  if stuck == 0 {
    return ""
  }
  var detail = ""
  var i = 0
  while i < t.labels.length {
    if roleOf(t.labels[i], currentId, previousId) == "stuck" {
      detail = detail + " " + t.labels[i] + "=" + toString(t.counts[i])
    }
    i = i + 1
  }
  return toString(stuck) + " stored value(s) are under a key that is not ENCRYPTION_KEY and ENCRYPTION_KEY_PREVIOUS is not set; set it to the old key and run again (by key id:" + detail + ")"
}

/// One report block: a title, then a line per label in a fixed order (current id first).
pub func renderTally(title: in String, t: in Tally, currentId: in String, previousId: in String): slice[String] {
  var lines: slice[String] = []
  lines = lines.append(title + " (" + toString(tallyTotal(t)) + " value(s))")
  if tallyTotal(t) == 0 {
    return lines
  }
  var i = 0
  while i < t.labels.length {
    val role = roleOf(t.labels[i], currentId, previousId)
    val name = if role == "stuck" and t.labels[i] != "legacy_unreadable" and t.labels[i] != "malformed" and t.labels[i] != "unreadable" {
      "key " + t.labels[i] + " (neither configured key)"
    } else if role == "current" {
      "key " + t.labels[i] + " (current)"
    } else if role == "previous" {
      "key " + t.labels[i] + " (previous)"
    } else {
      t.labels[i]
    }
    lines = lines.append("  " + name + ": " + toString(t.counts[i]))
    i = i + 1
  }
  return lines
}

/// The process exit code of a finished run: 0 when nothing is left to rewrite and nothing is
/// stuck, 1 otherwise (so a script can gate the removal of ENCRYPTION_KEY_PREVIOUS on it).
pub func exitCode(after: in Tally, currentId: in String, previousId: in String): Int {
  if pendingCount(after, currentId, previousId) == 0 and stuckCount(after, currentId, previousId) == 0 {
    return 0
  }
  return 1
}
