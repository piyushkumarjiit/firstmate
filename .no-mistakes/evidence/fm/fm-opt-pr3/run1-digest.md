# Optimizer Digest (2026-12-05)

- Status: `ACTIONABLE_CLUSTERS`
- Window: `7` days
- Thresholds: occurrences>=3, manual_approvals>=2, failed_minutes>=60
- Actionable clusters: 2 (total: 2)

| Score | Repo | Step | Occ | Approvals | Failed Min | Signature |
| ---: | :--- | :--- | ---: | ---: | ---: | :--- |
| 8.0 | widgets | lint | 4 | 0 | 60.0 | step lint failed |
| 3.0 | docsite | blocked | 3 | 0 | 0.0 | registry credentials missing |

## Sample Excerpts

- `c-7ea26d9c1535` (widgets / lint): `run run-a step=lint status=failed: step lint failed`
- `c-936169287c71` (docsite / blocked): `blocked: registry credentials missing`
  - Workaround in learnings.md: `- docsite registry credentials missing: export REGISTRY_TOKEN from the vault before shipping.`
