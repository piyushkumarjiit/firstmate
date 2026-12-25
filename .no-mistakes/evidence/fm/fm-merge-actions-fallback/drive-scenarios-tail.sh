  mv "$case_dir/view.tmp" "$case_dir/github-view.json"
  printf 'no_ci: true\n' > "$case_dir/github-no-ci-default.yaml"
  printf '{"tree":[{"path":".github/workflows/ci.yml","type":"blob"}],"truncated":false}\n' > "$case_dir/github-tree-$head.json"
  printf '{"tree":[],"truncated":false}\n' > "$case_dir/github-tree-main.json"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/83 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  expect_code 1 "$?" "PR removing no_ci while adding new workflow must refuse"
  set -e
  assert_grep '.github/workflows/ci.yml' "$case_dir/stderr" "must name newly added workflow"

  pass "fm-pr-merge enforces no_ci contradiction guard and stale-flag cleanup exemption"
}
R403='GraphQL: Resource not accessible by personal access token (repository.pullRequest.commits.nodes[0].commit.statusCheckRollup)'
show() { # label case_dir rc
  printf '\n===== %s =====\nexit=%s\n--- stderr ---\n%s\n--- stdout ---\n%s\n--- gh calls (merge / actions / status) ---\n' "$1" "$3" "$(cat "$2/stderr")" "$(cat "$2/stdout")"
  grep -E '^pr merge |actions/runs|/status' "$2/gh.log" || echo '(none)'
}
scen() { # label url
  local c=$1 rc; set +e; run_pr_merge "$c" task-x1 "$2" > "$c/stdout" 2> "$c/stderr"; rc=$?; set -e; show "$3" "$c" $rc
}
H=abababababababababababababababababababab
runs() { printf '{"total_count":1,"workflow_runs":[{"id":201,"name":"CI","head_sha":"%s","status":"%s","conclusion":%s}]}\n' "$H" "$2" "$3" > "$1/github-actions-runs.json"; }
jobs() { printf '{"total_count":2,"jobs":[{"id":1,"run_id":201,"name":"build","head_sha":"%s","status":"completed","conclusion":"success"},{"id":2,"run_id":201,"name":"test","head_sha":"%s","status":"completed","conclusion":"%s"}]}\n' "$H" "$H" "$2" > "$1/github-actions-jobs-201.json"; }

c=$(make_case d1); add_gh_mocks $c $H; echo "$R403" > $c/github-view-rollup-err; runs $c completed '"success"'; jobs $c success
scen $c https://github.com/example/ci-platform/pull/11 "S1 rollup 403, every Actions job green -> merges"
c=$(make_case d2); add_gh_mocks $c $H; echo "$R403" > $c/github-view-rollup-err; runs $c completed '"failure"'; jobs $c failure
scen $c https://github.com/example/ci-platform/pull/12 "S2 rollup 403, one Actions job failed -> refused"
c=$(make_case d3); add_gh_mocks $c $H; echo "$R403" > $c/github-view-rollup-err; runs $c in_progress null; jobs $c success
scen $c https://github.com/example/ci-platform/pull/13 "S3 rollup 403, workflow run still in progress -> refused"
c=$(make_case d4); add_gh_mocks $c $H; echo "$R403" > $c/github-view-rollup-err; printf '{"total_count":0,"workflow_runs":[]}\n' > $c/github-actions-runs.json
scen $c https://github.com/example/ci-platform/pull/14 "S4 rollup 403, no workflow runs at head, no no_ci -> refused as unreported"
c=$(make_case d5); add_gh_mocks $c $H; echo "$R403" > $c/github-view-rollup-err; runs $c completed '"success"'; jobs $c success
printf '{"state":"failure","total_count":1,"statuses":[{"context":"ci/circleci","state":"failure","created_at":"2026-12-01T10:00:00Z"}]}\n' > $c/github-commit-status.json
scen $c https://github.com/example/ci-platform/pull/15 "S5 rollup 403, Actions green but external commit status red -> refused"
c=$(make_case d6); add_gh_mocks $c $H; write_github_required $c classic:deploy-gate; echo "$R403" > $c/github-view-rollup-err; runs $c completed '"success"'; jobs $c success
scen $c https://github.com/example/ci-platform/pull/16 "S6 rollup 403, Actions green but required check 'deploy-gate' never reported -> refused"
c=$(make_case d7); add_gh_mocks $c $H; echo 'GraphQL: Something went wrong while executing your query (HTTP 502)' > $c/github-view-rollup-err; runs $c completed '"success"'; jobs $c success
scen $c https://github.com/example/ci-platform/pull/17 "S7 rollup fails with an unrelated error (502), Actions green -> no fallback, refused"
