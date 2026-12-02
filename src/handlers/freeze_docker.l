//! CloudAgents.FreezeDocker — the container side of the kill switch
//! (docs/kill-switch.md): stops and removes one runner container, through the same
//! `terminateSessionContainer` the per-session cancel uses. Kept apart from
//! CloudAgents.FreezeHandlers so the sweep there can be tested against a fake.
package CloudAgents.FreezeDocker

import Std.Core
import CloudAgents.Docker
import CloudAgents.FreezeHandlers

pub record DockerStopper {
  pub unused: String
}

pub func dockerStopper(): DockerStopper {
  return DockerStopper(unused = "")
}

impl ContainerStopper for DockerStopper {
  func stopContainer(containerId: in String): Result[Unit, String] {
    return CloudAgents.Docker.terminateSessionContainerFast(containerId)
  }
}
