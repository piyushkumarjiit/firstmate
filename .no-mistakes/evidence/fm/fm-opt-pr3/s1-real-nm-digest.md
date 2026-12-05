# Optimizer Digest (2026-12-05)

- Status: `ACTIONABLE_CLUSTERS`
- Window: `7` days
- Thresholds: occurrences>=3, manual_approvals>=2, failed_minutes>=60
- Actionable clusters: 1 (total: 1)

| Score | Repo | Step | Occ | Approvals | Failed Min | Signature |
| ---: | :--- | :--- | ---: | ---: | ---: | :--- |
| 3.0 | repo | review | 3 | 0 | 0.05 | agent review: acpx exited: exit status 1: failed to spawn agent command: fmlabmissing. the agent process could not start |

## Sample Excerpts

- `c-eacb6e157278` (repo / review): `run 01M93TKSWYNQAFMDZAX0388RVM step=review status=failed: agent review: acpx exited: exit status 1: Failed to spawn agent command: fmlabmissing. The agent process could not start because a required executable, interpreter, working directory`
