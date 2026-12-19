# shellcheck shell=bash
# Shared "what belongs in Recently Landed" rule.
# Usage: . bin/fm-landed-lib.sh; splice "$FM_LANDED_JQ_DEFS" ahead of a jq
# program, then select backlog rows with `landed_record`.
#
# ONE OWNER for the landed selector. Recently Landed is assembled from two
# separate jq programs - bin/fm-bearings-snapshot.sh projects this home's own
# Done rows, and bin/fm-fleet-snapshot.sh projects each secondmate home's Done
# rows into the roll-up that the same section merges in. Both answer the one
# question "is this closed row a delivery the captain should see", so the rule
# lives here and neither program restates it.
#
# A closed row is never actively held: tasks-axi clears the held flag when a
# task closes, but a non-release answer keeps hold-kind and the hold reason.
# Merge approval removes those annotations through the release contract before
# cleanup records the merged PR or local-only landing, so either artifact on a
# Done captain-hold row is not a delivery. A scout's recorded report is its
# delivery regardless of release state or other links in its title.
#
# The distinction that decides the section is delivery: Recently Landed is
# merged PRs, completed scouts, and finished local-only merges. A closed row
# whose artifact matches its merged or done completion verb is a delivery only
# when it retains no captain-question provenance. A retained scout is identified
# by its kind and recorded report because its title links do not change what it
# delivers. A captain question remains kind captain when it closes, so it is
# never rendered as shipped work even when its text names an artifact.
# A local-only completion is a delivery whether or not its row carries a kind.
# The retained hold-kind alone keeps answered calls out of the section.
# Merged PRs and reported scouts remain distinct.
#
# The backlog-selection compatibility fallback keeps a structured Done row
# whose three parsed artifact fields are absent when it does not retain
# hold-kind captain.
# That preserves kindless rows closed before artifact-aware selection without
# admitting answered captain calls or explicit reportless scouts.
# Already-selected v1 secondmate landed rows may omit kind. For those rows,
# landed_artifact preserves a report_path with a reported completion; this
# display compatibility does not admit kindless reports from raw backlog rows.
# tests/fm-bearings-snapshot.test.sh covers both fresh and cached v1 summaries.

# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_LANDED_JQ_DEFS='
  def scout_report:
    .kind == "scout"
    and (.report_path // null) != null;
  def landed_artifact:
    if scout_report or (.kind == null and .completion.verb == "reported") then (.report_path // null)
    elif .completion.verb == "merged" then (.pr_url // null)
    elif .completion.verb == "done" then (.local_note // null)
    else null
    end;
  # The kind-is-not-scout guards below and in the fallback are LOAD-BEARING:
  # they keep an explicit scout that recorded no report out of Recently Landed.
  # Without them such a row has none of the three artifacts, satisfies the
  # compatibility fallback and renders as shipped work with an empty artifact.
  # Pinned by tests/fm-captain-hold-lifecycle.test.sh on "released, retained, or
  # rejected deliveries were misclassified".
  def landed_delivery:
    scout_report
    or (.kind != "scout"
      and .kind != "captain"
      and .hold_kind != "captain"
      and .completion.verb == "merged"
      and (.pr_url // null) != null)
    or (.kind != "scout"
      and .kind != "captain"
      and .hold_kind != "captain"
      and .completion.verb == "done"
      and (.local_note // null) != null);
  def landed_record:
    .state == "done" and .structured
    and (.discarded_note // null) == null
    and (landed_delivery
      or (.kind != "scout"
        and .kind != "captain"
        and .hold_kind != "captain"
        and (.pr_url // null) == null
        and (.report_path // null) == null
        and (.local_note // null) == null));
'

# Shared Captain's Call ranking: in-flight holds, then fresh undated holds,
# then dated live holds (latest due first), then blocked, dated, and aged
# buckets; newest hold_set first within a tier. Both this home's rows and each
# secondmate home's summary rank with it before any slice is taken.
# shellcheck disable=SC2034,SC2016 # Output global (jq source), read by the sourcing caller.
FM_DECISION_ORDER_JQ_DEFS='
  def decision_ts_neg_epoch($s):
    if ($s | type) != "string" or $s == "" then 0
    elif ($s | test("T")) then -((try ($s | fromdateiso8601) catch 0))
    else -((try (($s + "T00:00:00Z") | fromdateiso8601) catch 0))
    end;
  def decision_tier:
    (.hold_bucket // "live") as $b
    | if $b == "live" then
        if .state == "in_flight" then 0
        elif (.hold_until // null) == null then 1
        else 2 end
      elif $b == "blocked" then 3
      elif $b == "dated" then 4
      else 5 end;
  def decision_order_key:
    decision_tier as $t
    | [$t,
       (if $t == 2 then decision_ts_neg_epoch(.hold_until // "") else 0 end),
       decision_ts_neg_epoch(.hold_set // "")];
  def sort_by_decision_order(f):
    to_entries | sort_by([(.value | f), .key]) | map(.value);
  def hold_bucket_counts:
    reduce .[] as $b ({live:0,blocked:0,dated:0,aged:0};
      if has($b) then .[$b] += 1 else . end);
  def merge_hold_bucket_counts:
    reduce .[] as $c ([] | hold_bucket_counts;
      reduce keys_unsorted[] as $k (.; .[$k] += ($c[$k] // 0)));
'
