//! CloudAgents.Detect.Destinations: classify a destination host for the
//! behaviour rules (testamur docs/specs/sequence-detection.md §3.3; the class
//! set is testamur docs/specs/egress-events.md §3.5, ticket #373). A checked-in
//! list, matched exactly or by suffix on a label boundary. No network lookup.
//! A class is not a safety verdict: an allowed source host can still receive data.
package CloudAgents.Detect.Destinations

import Std.Core

pub func feedVersion(): String {
  return "cloud-agents-1"
}

func modelProviders(): slice[String] {
  return [
    "anthropic.com",
    "claude.ai",
    "claude.com",
    "openai.com",
    "chatgpt.com",
    "generativelanguage.googleapis.com",
    "cloudcode-pa.googleapis.com",
    "oauth2.googleapis.com",
    "accounts.google.com",
    "opencode.ai",
    "models.dev"
  ]
}

func sourceHosts(): slice[String] {
  return [
    "github.com",
    "api.github.com",
    "codeload.github.com",
    "raw.githubusercontent.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "cli.github.com",
    "gitlab.com",
    "bitbucket.org"
  ]
}

func registries(): slice[String] {
  return [
    "registry.npmjs.org",
    "registry.yarnpkg.com",
    "pypi.org",
    "files.pythonhosted.org",
    "astral.sh",
    "crates.io",
    "static.rust-lang.org",
    "sh.rustup.rs",
    "proxy.golang.org",
    "sum.golang.org",
    "repo.maven.apache.org",
    "repo1.maven.org",
    "plugins.gradle.org",
    "services.gradle.org",
    "nuget.org",
    "rubygems.org",
    "deb.debian.org",
    "security.debian.org",
    "archive.ubuntu.com"
  ]
}

func tunnels(): slice[String] {
  return [
    "ngrok.io",
    "ngrok.app",
    "ngrok-free.app",
    "trycloudflare.com",
    "loca.lt",
    "localtunnel.me",
    "serveo.net",
    "localhost.run",
    "pagekite.me",
    "tunnelmole.net",
    "bore.pub"
  ]
}

func webhooks(): slice[String] {
  return [
    "webhook.site",
    "requestbin.com",
    "pipedream.net",
    "hooks.slack.com",
    "discord.com",
    "discordapp.com",
    "api.telegram.org",
    "oastify.com",
    "burpcollaborator.net",
    "interact.sh",
    "oast.fun",
    "beeceptor.com"
  ]
}

func fileTransfers(): slice[String] {
  return [
    "transfer.sh",
    "file.io",
    "0x0.st",
    "gofile.io",
    "wetransfer.com",
    "bashupload.com",
    "catbox.moe",
    "anonfiles.com",
    "temp.sh"
  ]
}

func pastes(): slice[String] {
  return [
    "pastebin.com",
    "hastebin.com",
    "paste.ee",
    "dpaste.com",
    "dpaste.org",
    "gist.github.com",
    "gist.githubusercontent.com",
    "rentry.co",
    "termbin.com",
    "ix.io",
    "paste.rs"
  ]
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
/// narrower classes are checked first (gist.github.com is a paste site, not a
/// source host).
pub func classify(host: in String): String {
  if anyMatch(host, pastes()) {
    return "paste"
  }
  if anyMatch(host, webhooks()) {
    return "webhook"
  }
  if anyMatch(host, tunnels()) {
    return "tunnel"
  }
  if anyMatch(host, fileTransfers()) {
    return "file_transfer"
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
  return "unknown"
}
