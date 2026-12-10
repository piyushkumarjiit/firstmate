# fm-optimizer-digest before (26721bd2) vs after (b9768519) on the same disposable FM_HOME
Fixture: build-fixture.sh (4 mool parks: SC002 ask-user + FG008 no-op, approved; 8x "wait of 8m0s elapsed";
3 arch-indexer logs: "wait of 45s elapsed", "wait failed: connection refused", "daemon exited with exit code N").
Command: FM_HOME=<home> fm-optimizer-digest.sh --no-pipeline-spend --no-fleet-ledger --min-occurrences 3 (NM_HOME pointed at an empty dir)

BEFORE: rank1 FG008 doc-coverage (no-op) occ=4 appr=4 score=16; wait-of-8m0s occ=8; wait-of-<dur> occ=3; SC002 absent; exit-code errors split 3 ways (11 total clusters)
AFTER:  rank1 SC002 "diff size of <n> lines exceeds cap of <n> lines." occ=4 appr=4 score=16; FG008 appr=0 score=4;
        no wait-elapsed clusters; "daemon exited with exit code <n>" occ=3; "wait failed: connection refused" still counted (4 total clusters)
