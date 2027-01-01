//! Pure timeout/retry decision logic for the container run lifecycle
//! (#56/#67). This lives in its own package rather than CloudAgents.Docker
//! so it is unit-testable: invoking ANY function from the async
//! CloudAgents.Docker package via the @test_module harness throws "The
//! signature is incorrect." (a documented Lyric runtime limitation,
//! docs/lyric/gotchas.md), even for a pure leaf function — so a test can't
//! reach these while they live there. A test importing this pure package
//! hits no such limitation. Same rationale as CloudAgents.NetworkPolicy,
//! split out of CloudAgents.Docker for exactly this reason.
package CloudAgents.DockerPolicy

import Std.Core

/// Whether a run that started at `startMs` has exceeded `timeoutMs` as of
/// `nowMs` — the boundary condition (exactly at the cap does NOT count as
/// exceeded; only strictly over it does) for the 30-minute hard cap
/// `streamSessionMessage` enforces around the whole run (#481).
pub func hasExceededRunTimeout(nowMs: in Long, startMs: in Long, timeoutMs: in Long): Bool {
  return nowMs - startMs > timeoutMs
}

/// Whether a `/wait` call should be retried rather than surfacing the
/// failure immediately (#56).
///
/// Docker's `/wait` endpoint long-polls until the container process exits,
/// which can legitimately take up to the full 30-minute run cap — but the
/// HTTP client `Lyric.Docker`'s `waitContainer` sends through is entirely
/// out of this project's control: `makeDockerClient()` and friends take no
/// timeout parameter, and `DockerClient`'s `handle: Std.Http.HttpClient`
/// field lives on an opaque type with no public accessor (confirmed by
/// inspecting the published `Lyric.Docker` 0.4.31 package's own contract
/// metadata — there is no timeout-configuring function anywhere in its
/// public surface). If that client's own request timeout is shorter than 30
/// minutes (a bare .NET `HttpClient` commonly defaults to ~100 seconds), a
/// run that legitimately takes longer would fail the `/wait` call well
/// before the container actually finishes.
///
/// Since the client's timeout can't be configured from here, `waitContainer`
/// is retried instead: `/wait` is idempotent to re-call (an already-exited
/// container returns its exit code immediately; a still-running one just
/// resumes the long-poll), so one client-side timeout costs an extra round
/// trip rather than failing the run outright. Deliberately does NOT try to
/// distinguish "client-side timeout" from "real Docker error" by inspecting
/// `DockerError`'s fields — retrying is bounded two independent ways
/// instead, so a genuinely-doomed
/// call (e.g. "no such container") still costs only a handful of extra
/// round trips, not an unbounded spin:
/// - `attempts` has not reached `maxAttempts` — a hard cap independent of
///   wall-clock time, so a failure that fails instantly and repeatedly
///   (e.g. the daemon is simply unreachable) cannot spin for the full
///   30-minute window; it gives up after a bounded number of attempts.
/// - `nowMs` has not reached `deadlineMs` — the overall wall-clock budget,
///   matching the 30-minute cap the run's own hard timeout enforces.
pub func shouldRetryContainerWait(attempts: in Int, maxAttempts: in Int, nowMs: in Long, deadlineMs: in Long): Bool {
  if attempts >= maxAttempts {
    return false
  }
  return nowMs < deadlineMs
}

/// Appends a `DockerError`'s `details` (the raw Docker daemon HTTP response
/// body — e.g. `{"message":"No such image: opencode:base"}`) to its generic
/// `message` (a caller-supplied literal like "Create container failed"),
/// whenever `details` is non-empty. Split out here — rather than left inline
/// in `docker_manager.l`'s `createRunnerContainer` — for the same reason as
/// every other function in this file: `CloudAgents.Docker` is an async
/// package the `@test_module` harness cannot import from at all, so this
/// pure formatting step needs to live in a plain package to get any direct
/// test coverage.
pub func formatDockerError(message: in String, details: in String): String {
  if details.length > 0 {
    return message + ": " + details
  }
  return message
}

/// Whether a Docker error status means the container does not exist, so a
/// remove has nothing left to do (#1210).
pub func containerAlreadyGone(statusCode: in Option[Int]): Bool {
  return match statusCode { case Some(code) -> code == 404; case None -> false }
}

/// The note appended to a stop or remove failure when the Docker proxy answered 403: the proxy acts
/// only on containers it labelled `cloud-agents.managed`, so a 403 on a container the API holds an
/// id for is a runner created before the proxy existed. Empty for any other status.
pub func unlabelledContainerHint(statusCode: in Option[Int]): String {
  return match statusCode {
    case Some(code) -> if code == 403 {
      " (refused by the Docker proxy: an unlabelled container from before the proxy; remove it manually, see scripts/remove-unlabelled-runners.sh)"
    } else {
      ""
    }
    case None -> ""
  }
}

/// Whether `part` may appear in a workspace volume name: 1 to 128 of letters, digits, `_` and `-`,
/// starting with a letter or digit (so it can never be read as an option or contain a path separator).
pub func isSafeVolumeIdPart(part: in String): Bool {
  if part.length == 0 or part.length > 128 {
    return false
  }
  var i = 0
  while i < part.length {
    val c = part.codeUnitAt(i)
    val alnum = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122)
    if not alnum and (i == 0 or (c != 45 and c != 95)) {
      return false
    }
    i = i + 1
  }
  return true
}

/// The workspace volume of a session, or None when an id would make the name unsafe. A blank or
/// `default` user has no user segment.
pub func workspaceVolumeName(userId: in String, sessionId: in String): Option[String] {
  if not isSafeVolumeIdPart(sessionId) {
    return None
  }
  if userId.length == 0 or userId == "default" {
    return Some(value = "session-" + sessionId + "-workspace")
  }
  // A hand-off owner is `handoff:<token id>`; its volume name carries `handoff-` instead, the same rule as
  // CloudAgents.Db.volumeOwnerSegment (a colon is not allowed in a volume name or a bind string).
  val owner = if userId.startsWith("handoff:") then "handoff-" + userId.substring(8, userId.length - 8) else userId
  if not isSafeVolumeIdPart(owner) {
    return None
  }
  return Some(value = "session-" + owner + "-" + sessionId + "-workspace")
}

/// The arguments of `docker volume rm` for `name`: the name follows `--`, so it can never be an option.
pub func volumeRmArgs(name: in String): String {
  return "volume rm -- " + name
}
