# Optimizer Digest (2026-12-05)

- Status: `ACTIONABLE_CLUSTERS`
- Window: `7` days
- Thresholds: occurrences>=3, manual_approvals>=2, failed_minutes>=60
- Actionable clusters: 1 (total: 2)

| Score | Repo | Step | Occ | Approvals | Failed Min | Signature |
| ---: | :--- | :--- | ---: | ---: | ---: | :--- |
| 3.0 | docsite | blocked | 3 | 0 | 0.0 | registry credentials missing |

## Sample Excerpts

- `c-936169287c71` (docsite / blocked): `blocked: registry credentials missing`
  - Workaround in learnings.md: `- docsite registry credentials missing: export REGISTRY_TOKEN from the vault before shipping.`

## Already Tracked

- `c-7ea26d9c1535` (widgets / lint, score=6.0) -> tracked by `fix-widgets-lint`
