# Code Review Deferred Ledger

- **Branch:** master
- **BASE_REF:** HEAD (`b23ca37`)
- **Round reached:** 1
- **Reviewer models:** opencode-go/deepseek-v4.1-flash:max (Reviewer A), opencode-go/muse-ember-1.1:max (Reviewer B; `muse-ember-1.1-free` was deprecated and replaced)
- **Deferred because:** the fix touches files outside this change's scope set (`.github/workflows/*.yml`); user chose "Defer to ledger" at the Scope Gate.

## Findings

| Severity | Location | Description | Status |
| -------- | -------- | ----------- | ------ |
| MEDIUM | `.github/workflows/workflow-docker-release.yml`, `.github/workflows/workflow-docker-manual.yml` | Nothing runs the new `tests/test_emby_package_conflicts.sh` in CI, so the regression guard is manual-only. Both workflows are thin callers delegating to the external `binhex/templates` reusable workflow; wiring the test in requires a step in that template workflow. | deferred |

## Status

not fixed — outside this change
