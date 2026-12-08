# Apply: realize the planned workflow layout

`scripts/workflow-layout-init.sh` creates `.opencode/workflow/rules/`, mirrors the four rule assets and five contract assets with `.sha256` sidecars, and is safe to re-run. It is opt-in; the merged engine does not call it automatically.

Run from the engine root:

```bash
cd <engine-root>
bash scripts/workflow-layout-init.sh
```

Expected: nine `ok <path> (<12-hex>)` lines, then a summary line with `rules_assets=4 contract_assets=5`.

Optional session-dir projections (`state.md`, `scores.jsonl`, `audit.jsonl` under `.opencode/workflow/sessions/ses_<id>/`):

```bash
bash scripts/workflow-layout-init.sh --with-session-projections
```

The script is content-hash gated. It copies a missing asset and refuses to overwrite a differing live asset with exit 3. If that happens, reconcile the difference deliberately before re-running; do not force-copy.

Deployed hosts currently keep `state.md` and the audit ledgers under `/home/node/workspace/session/<id>/`. The projection flag does not move them; it only creates missing files in the workflow root.
