## In flight
- [ ] held-ship - Held ship awaiting merge call (repo: alpha) (kind: ship) (hold: merge after CI?) (hold-kind: captain)
  Captain hold set: 2026-12-10T00:00:00Z
- [ ] ci-ship - Ordinary ship in CI (repo: alpha) (kind: ship)

## Queued
- [ ] due-today - Dated decision due today (repo: alpha) (kind: captain) (hold: approve release) (hold-kind: captain) (hold-until: 2026-12-18)
  Captain hold set: 2026-12-01T00:00:00Z
- [ ] fresh-undated - Fresh undated decision (repo: alpha) (kind: captain) (hold: pick vendor) (hold-kind: captain)
  Captain hold set: 2026-12-17T00:00:00Z
- [ ] archived-call - Call blocked by archived dep blocked-by: archived-dep (repo: alpha) (kind: captain) (hold: decide now) (hold-kind: captain)
  Captain hold set: 2026-12-16T00:00:00Z
- [ ] missing-call - Call blocked by missing dep blocked-by: nonexistent-dep (repo: alpha) (kind: captain) (hold: decide later) (hold-kind: captain)
  Captain hold set: 2026-12-16T00:00:00Z

## Done
- [x] unverified-ship - Unverified ship (repo: alpha) (kind: ship) (done 2026-12-18)
  discarded (merge state unverified): PR https://github.com/example/repo/pull/12
- [x] discarded-ship - Discarded ship (repo: alpha) (kind: ship) (done 2026-12-18)
  discarded: PR https://github.com/example/repo/pull/11 not merged
- [x] merged-ship - Merged ship https://github.com/example/repo/pull/10 (repo: alpha) (kind: ship) (merged 2026-12-18)
