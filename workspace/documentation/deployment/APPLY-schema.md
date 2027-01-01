# Apply: P0-1 parent pointer schema

The schema is already committed at `workspace/agents/opencode/engine/plugins/opencode-workflow-guard/rules/parent_pointer.schema.json`. It is Draft 2020-12 and mirrors the `parentPointer` definition in `plugins/opencode-workflow-guard/contract/contract.schema.json`.

Verify in a fresh checkout:

```bash
cd <engine-root>
jq -e '."$schema" == "https://json-schema.org/draft/2020-12/schema"' \
  plugins/opencode-workflow-guard/rules/parent_pointer.schema.json
jq -e '.required == ["session_id","contract_path","rules_sha256","created_at","updated_at"]' \
  plugins/opencode-workflow-guard/rules/parent_pointer.schema.json
jq -e '.properties.rules_sha256.pattern == "^[0-9a-f]{64}$"' \
  plugins/opencode-workflow-guard/rules/parent_pointer.schema.json
```

If a deployed engine predates this commit, copy the file from the checkout into `<engine-root>/plugins/opencode-workflow-guard/rules/` (resolve the directory with `wf_rules_dir`) and re-run the three checks. Do not edit `session/policy-manifest.json`; a fresh session restamps it.

To validate a real pointer against the schema, use any Draft 2020-12 validator with `sessions/parents/parent_ses_<id>.json` as the instance. The pointer's `rules_sha256` must also match `sha256sum` of the live `rules.json`, which `state-derive.sh check` enforces.
