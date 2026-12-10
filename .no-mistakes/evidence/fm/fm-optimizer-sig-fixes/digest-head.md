# Optimizer Digest (2026-12-10)

- Status: `ACTIONABLE_CLUSTERS`
- Window: `7` days
- Thresholds: occurrences>=3, manual_approvals>=2, failed_minutes>=60
- Actionable clusters: 4 (total: 4)

| Score | Repo | Step | Occ | Approvals | Failed Min | Signature |
| ---: | :--- | :--- | ---: | ---: | ---: | :--- |
| 16.0 | mool | lint | 4 | 4 | 0.0 | diff size of <n> lines exceeds cap of <n> lines. |
| 4.0 | mool | lint | 4 | 0 | 0.0 | gate 'doc-coverage' not configured at base (section absent) |
| 3.0 | arch-indexer | unknown | 3 | 0 | 0.0 | daemon exited with exit code <n> |
| 3.0 | arch-indexer | unknown | 3 | 0 | 0.0 | wait failed: connection refused |

## Sample Excerpts

- `c-f6b6bd37a089` (mool / lint): `SC002-cap,warning,"",ask-user,"Diff size of 669 lines exceeds cap of 600 lines. Top files by changed lines: src/f1.py (569), tests/t1.py (100)."`
- `c-2130580c233b` (mool / lint): `FG008-doc-coverage,info,"",no-op,Gate 'doc-coverage' not configured at base (section absent)`
- `c-382bcc559523` (arch-indexer / unknown): `error: daemon exited with exit code 1`
- `c-ffa52360d329` (arch-indexer / unknown): `error: wait failed: connection refused`
