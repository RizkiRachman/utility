# Apply: scoped guard matcher

`guard-matcher.sh.patched` is a post-merge baseline snapshot of `scripts/lib/guard-matcher.sh` from commit `80bbb5e`. It is a durable record, not a required install step: the real script is already in the repository and deployed on this host. It does not contain scoped-override enforcement; the merged matcher has no confirm-feature code.

Verify parity before any manual copy:

```bash
cd <engine-root>
sha256sum scripts/lib/guard-matcher.sh
sha256sum <checkout>/workspace/documentation/deployment/guard-matcher.sh.patched
```

The two digests must match. If a deployed host has an older matcher, copy the patched file over `scripts/lib/guard-matcher.sh`, re-run both `sha256sum` commands, then start a fresh session so `session/policy-manifest.json` is restamped. Never hand-edit the manifest.

Guard semantics: `WORKFLOW_CONFIRM_FEATURE=1` enables scoped structural overrides on the host only. With the flag unset, behavior is byte-identical to the base engine. The allowlist is exactly `structural_rules_dir` (`rules/`), `structural_docs_adr` (`docs/adr/`), `structural_memos` (`memos/`); unknown policies fail closed. The hard floor is never overridable.
