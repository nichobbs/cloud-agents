# Vocabulary

cloud-agents follows the glossary of the book "More Waste, Less Speed"
(`chapters/92-glossary.md`, repository `nichobbs/ai-sdlc-book`) for the words
people read in the UI and the docs. Each word has one sense. Code, routes, tables,
JSON fields, tool names and environment variables keep their original names,
because renaming them would break clients, agents and stored data.

## Mapping

| Book term | Book meaning | In the UI and docs | In the API and code (unchanged) |
|-----------|--------------|--------------------|---------------------------------|
| Feature | Something a user can do, as named on a roadmap; a family of slices | Not modelled. A slice's name and `sourceRef` say which feature it belongs to | none |
| Slice | One version of a feature that could be released on its own | **Slice** (nav item "Slices", page "Slices", "Back to slice") | space: `/api/spaces`, `/spaces`, `spaces` tables, `CloudAgents.Spaces`, `space_*` shim tools |
| Task | A technical piece of a slice: one change that can be reviewed and deployed by itself | **Task**: a session attached to a slice, one per area (panel "Tasks", "Task transcript") | `session` with `spaceId` and `area`; `/api/spaces/{id}/sessions` |
| Plan check | Reviewing the agent's stated plan and contract before code is written | Plan tab, "Plan draft", "Approve plan" | `plan_draft`, `/api/spaces/{id}/plan`, `contract` |
| Slice owner | The one engineer accountable for a slice | Owner (role `owner`) | `spaces.owner_user_id`, role `owner` |
| Driver | Whoever steers the agent through a task | The person who sends messages, pauses or redirects a session | none |
| Decision log and decision record | Dated record of decisions | Decisions tab | `proposals` with status `decided`, `reason` |
| Deploy | Put code into an environment, possibly switched off | Used only in this sense. "This deployment" means one installation of cloud-agents | none |
| Release | Make available to users | Not an action cloud-agents performs | none |
| Proved | The tester has proved the slice against its examples | Not modelled | none |
| Health signal | A measure that shows a slice is used and working | Not modelled | none |

## Words that are not book terms

- **Session** is a cloud-agents word: one conversation with an agent in a
  container. An ordinary session is not a task. A session is a task only when it
  is attached to a slice and stands for one reviewable, deployable change of it.
- **Todo** and **follow-up** are the agent's own reporting items (now the session
  ledger, `docs/session-ledger.md`). They are not book tasks, and the UI never
  calls them tasks.
- **Delegate task** (`delegate-task`, a profile setting) is an agent handing a
  piece of work to a worker. It is an identifier and keeps its name.

## Deliberate differences

- The code and routes keep "space", because `/api/spaces/...`, the `space_*`
  tables and migrations, the `space_*` tools agents call, and the `spaceId`
  JSON field are public or stored contracts.
- Frontend file and component names (`Spaces.tsx`, `SpaceDetail.tsx`) keep
  "Space" for the same reason: they mirror the API and the `/spaces` URLs, which
  are bookmarked.
- Agent-facing text (`docker/session-tools-guide.md`, shim tool descriptions,
  server error strings such as "Space not found") is not reworded here; it names
  API objects.
- Not every session in a slice is guaranteed to be exactly one deployable change
  (a `planner` session produces the plan). The UI still calls the group "Tasks"
  because that is what the slice's sessions do in the common case.
- "Deployment" in operator-facing text (`this deployment`) means an installation
  of cloud-agents, not the act of deploying a task.
