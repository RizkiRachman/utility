# Apply: workflow controller

`workflow-controller.sh.patched` is a post-merge baseline snapshot of `scripts/workflow-controller.sh` from commit `80bbb5e`. It is a durable record; the real script is already in the repository and deployed. The D-21 confirmation-auth fixes and confirm-feature enforcement are not present in this merged baseline.

Verify parity before any manual copy:

```bash
cd <engine-root>
sha256sum scripts/workflow-controller.sh
sha256sum <checkout>/workspace/documentation/deployment/workflow-controller.sh.patched
```

The two digests must match. On an older host, copy the patched file over `scripts/workflow-controller.sh`, re-check both digests, then start a fresh session to restamp `session/policy-manifest.json`. Never hand-edit the manifest.

The controller centralizes state mutation through `transition.sh`. Every `edit`, `write`, and `patch` passes through `pre_tool_action` / `post_tool_action`. Writes to `contract.json`, ledgers, `.env`, `opencode.json`, and `.session/` are denied. `pre_delegation` requires an explicit agent identity; `pre_transition` requires evidence permitted for the edge. These lanes were not changed by the v0.9.0 work and remain in force.
