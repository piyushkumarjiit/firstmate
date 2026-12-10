# Optimizer Digest (2026-12-10)

- Status: `ACTIONABLE_CLUSTERS`
- Window: `7` days
- Thresholds: occurrences>=3, manual_approvals>=2, failed_minutes>=60
- Actionable clusters: 4 (total: 11)

| Score | Repo | Step | Occ | Approvals | Failed Min | Signature |
| ---: | :--- | :--- | ---: | ---: | ---: | :--- |
| 16.0 | mool | lint | 4 | 4 | 0.0 | gate 'doc-coverage' not configured at base (section absent) |
| 8.0 | mool | unknown | 8 | 0 | 0.0 | wait of 8m0s elapsed while driving the run |
| 3.0 | arch-indexer | unknown | 3 | 0 | 0.0 | wait of <dur> elapsed while driving the run |
| 3.0 | arch-indexer | unknown | 3 | 0 | 0.0 | wait failed: connection refused |

## Sample Excerpts

- `c-2130580c233b` (mool / lint): `FG008-doc-coverage,info,"",no-op,Gate 'doc-coverage' not configured at base (section absent)`
- `c-edf06bd353c0` (mool / unknown): `error: wait of 8m0s elapsed while driving the run`
- `c-62de9c975259` (arch-indexer / unknown): `error: wait of 45s elapsed while driving the run`
- `c-ffa52360d329` (arch-indexer / unknown): `error: wait failed: connection refused`
