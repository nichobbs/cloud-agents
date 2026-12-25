//! CloudAgents.Detect.Destinations: classify a destination host for the
//! behaviour rules (testamur docs/specs/sequence-detection.md §3.3; classes from
//! testamur docs/specs/egress-events.md §3.5). The shared lists below mirror
//! testamur `src/egress/feed.l`, feed_version "testamur-list/1": change them
//! there first. The two local lists are this repository's own additions.
//! Matched exactly or by suffix on a label boundary. No network lookup.
//! A class is not a safety verdict: an allowed source host can still receive data.
package CloudAgents.Detect.Destinations

import Std.Core

pub func feedVersion(): String {
  return "testamur-list/1+cloud-agents"
}

// ── testamur-list/1 ───────────────────────────────────────────────────────────
func modelProviders(): slice[String] {
  return ["api.anthropic.com", "api.openai.com", "generativelanguage.googleapis.com", "aiplatform.googleapis.com"]
}

func sourceHosts(): slice[String] {
  return ["github.com", "githubusercontent.com", "codeload.github.com", "gitlab.com", "bitbucket.org"]
}

func registries(): slice[String] {
  return [
    "registry.npmjs.org",
    "registry.yarnpkg.com",
    "pypi.org",
    "pythonhosted.org",
    "nuget.org",
    "crates.io",
    "static.rust-lang.org",
    "repo1.maven.org",
    "repo.maven.apache.org",
    "plugins.gradle.org",
    "proxy.golang.org",
    "sum.golang.org",
    "rubygems.org",
    "registry-1.docker.io",
    "ghcr.io",
    "deb.debian.org",
    "archive.ubuntu.com",
    "security.ubuntu.com"
  ]
}

func aiServices(): slice[String] {
  return [
    "openrouter.ai",
    "huggingface.co",
    "api.mistral.ai",
    "api.groq.com",
    "api.deepseek.com",
    "api.together.xyz",
    "api.cohere.com",
    "api.perplexity.ai",
    "api.x.ai"
  ]
}

func tunnels(): slice[String] {
  return [
    "ngrok.io",
    "ngrok.app",
    "ngrok.dev",
    "ngrok-free.app",
    "ngrok-free.dev",
    "trycloudflare.com",
    "loca.lt",
    "localhost.run",
    "lhr.life",
    "serveo.net",
    "pinggy.io",
    "bore.pub"
  ]
}

func webhooks(): slice[String] {
  return [
    "webhook.site",
    "requestbin.com",
    "pipedream.net",
    "beeceptor.com",
    "hooks.slack.com",
    "hooks.zapier.com",
    "oast.fun",
    "oast.pro",
    "oast.live",
    "oast.site",
    "oast.online",
    "oast.me",
    "interact.sh",
    "oastify.com",
    "burpcollaborator.net"
  ]
}

func fileTransfers(): slice[String] {
  return [
    "transfer.sh",
    "file.io",
    "0x0.st",
    "gofile.io",
    "wetransfer.com",
    "catbox.moe",
    "tmpfiles.org",
    "bashupload.com"
  ]
}

func pastes(): slice[String] {
  return ["pastebin.com", "paste.ee", "hastebin.com", "dpaste.com", "dpaste.org", "rentry.co", "paste.rs", "ix.io"]
}

// ── Local additions ───────────────────────────────────────────────────────────
// Gists sit under source-host domains but take anonymous-looking uploads, so
// they are checked before the shared lists.
func localPastes(): slice[String] {
  return ["gist.github.com", "gist.githubusercontent.com"]
}

// Endpoints the harness CLIs and toolchain installers call here
// (deploy/egress/allowed-domains.txt); only consulted for a host the shared
// lists do not know, so R1 does not fire on a harness's own login.
func localModelProviders(): slice[String] {
  return [
    "anthropic.com",
    "claude.ai",
    "claude.com",
    "openai.com",
    "chatgpt.com",
    "cloudcode-pa.googleapis.com",
    "oauth2.googleapis.com",
    "accounts.google.com",
    "opencode.ai",
    "models.dev"
  ]
}

func localRegistries(): slice[String] {
  return ["astral.sh", "sh.rustup.rs"]
}

/// True when `host` is `entry` or a subdomain of it (label boundary).
pub func matchesSuffix(host: in String, entry: in String): Bool {
  return host == entry or host.endsWith("." + entry)
}

func anyMatch(host: in String, entries: in slice[String]): Bool {
  var i = 0
  while i < entries.length.toInt() {
    if matchesSuffix(host, entries[i]) {
      return true
    }
    i = i + 1
  }
  return false
}

/// `host` must be lower-cased with no trailing dot, port or userinfo. The
/// shared lists do not overlap; the local paste list wins over them.
pub func classify(host: in String): String {
  if anyMatch(host, localPastes()) or anyMatch(host, pastes()) {
    return "paste"
  }
  if anyMatch(host, modelProviders()) {
    return "model_provider"
  }
  if anyMatch(host, sourceHosts()) {
    return "source_host"
  }
  if anyMatch(host, registries()) {
    return "registry"
  }
  if anyMatch(host, aiServices()) {
    return "ai_service"
  }
  if anyMatch(host, tunnels()) {
    return "tunnel"
  }
  if anyMatch(host, webhooks()) {
    return "webhook"
  }
  if anyMatch(host, fileTransfers()) {
    return "file_transfer"
  }
  if anyMatch(host, localModelProviders()) {
    return "model_provider"
  }
  if anyMatch(host, localRegistries()) {
    return "registry"
  }
  return "unknown"
}
