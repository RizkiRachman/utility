<!-- Agent-authored PR body template.

     This file IS the PR body: copy it, replace every slot comment with real
     content, tick checkboxes honestly, then validate and submit:

       cp .github/PULL_REQUEST_TEMPLATE.agent.md pr-body.md
       (fill every section, remove all slot comments)
       bash .github/validate-pr-body.sh pr-body.md     # must exit 0
       jq -n --arg t "<type(scope): subject>" --rawfile body pr-body.md \
          '{title: $t, body: $body}' > pr.json          # real newlines only
       curl -s -H "Authorization: Bearer $GITHUB_TOKEN" -d @pr.json \
         https://api.github.com/repos/OWNER/REPO/pulls

     Build the payload with --rawfile, never with \n inside --arg values:
     jq --arg does not interpret escape sequences, so a \n typed there ships
     as literal backslash-n text and the body renders as one giant line.

     CI validates every PR body against this template (workflow job: pr-body).
-->

## Summary
<!-- What this PR changes and why. Two to five sentences. Reference related issues, tickets, or ADRs. -->

- **Related Issue / Ticket:** #
- **Related ADR / Memo:** None / `docs/adr/...`

## Type of Change
<!-- Tick exactly the options that apply. -->

- [ ] **Bug fix** (non-breaking change that resolves an issue)
- [ ] **New feature** (non-breaking change that adds functionality)
- [ ] **Breaking change** (fix or feature causing existing behavior, APIs, or schemas to change)
- [ ] **Refactoring / Performance** (code structure, latency, or resource footprint optimization)
- [ ] **Policy / Guard / CI** (updates to workflow rules, schemas, hooks, or validation pipelines)
- [ ] **Documentation / ADR** (architecture records, runbooks, or operational guides)

## Key Changes
<!-- One bullet per file or logical unit, with the path in backticks. State what changed, not that something was "updated". -->

- 
- 

## Verification & Test Evidence
<!-- Tick only what you actually ran locally. Paste the real commands and their outputs. -->

- [ ] Unit and integration tests pass locally
- [ ] Full CI validation suite passes (e.g., `validate.yml`)
- [ ] Schema and contract validations verified (no breaking drift)

**Test Commands / Evidence:**
```bash
# Paste key test commands, benchmark deltas, or verification output here
```

## Review & Operational Checklist
<!-- Tick only what is actually true for this diff. -->

- [ ] Changes are scoped, self-contained, and follow repository conventions
- [ ] No secrets, tokens, or environment-specific credentials are committed
- [ ] Protected paths, state machines, and fail-closed guards remain intact
- [ ] Relevant documentation, ADRs, or configuration examples are updated
- [ ] Resource footprint (image size, memory, runtime dependencies) remains within budget

## Risk & Rollback Plan
<!-- Blast radius and how to undo this change in production. -->

- **Blast Radius:** Low / Medium / High
- **Rollback Strategy:** Standard `git revert` / redeploy previous container tag
