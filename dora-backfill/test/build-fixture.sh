#!/usr/bin/env bash
# Lab only: build a Datadog-shaped DORA deployments export (POST /api/v2/dora/deployments response) from the
# release history of the public repository cli/cli. Each release = one production deploy at its publish time.
# Usage: build-fixture.sh > fixture.json      (cli-releases.txt: "<tag> <sha> <published_at>" per line, oldest first)
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REL="$HERE/cli-releases.txt"
REPO_ID="github.com/cli/cli"
n=0
ev() {  # ev SERVICE SHA FINISHED_AT VERSION [TEAM] [TAGS_JSON] [STARTED_AT]
  n=$((n + 1))
  jq -cn --arg id "$(printf 'bf%04d' "$n")" --arg s "$1" --arg sha "$2" --arg fin "$3" --arg v "$4" --arg team "${5:-bf-team}" \
     --argjson tags "${6:-[]}" --arg start "${7:-}" --arg repo "$REPO_ID" \
    '{id: $id, type: "dora_deployment",
      attributes: ({service: $s, env: "production", team: $team, version: $v, custom_tags: $tags,
                    started_at: (if $start != "" then $start else ($fin | sub("Z$"; "") | . + "Z" | fromdateiso8601 - 240 | todateiso8601) end),
                    finished_at: $fin}
                   + (if $sha == "" then {} else {git: {commit_sha: $sha, repository_id: $repo}} end))}'
}
sha_of() { awk -v t="$1" '$1 == t {print $2}' "$REL"; }
{
  # Two services cut from the same release train, each with its own monorepo folder: 31 deploys over 12 months each.
  while read -r tag sha at; do
    ev bf-test-cli-pr   "$sha" "$at" "$tag" bf-team-pr
    ev bf-test-cli-repo "$sha" "$at" "$tag" bf-team-repo
  done <"$REL"
  # Rollback: forward, forward, back to the first (rollback), back further (second rollback), forward again.
  ev bf-test-rollback "$(sha_of v2.100.0)" 2026-09-03T15:43:20Z v2.100.0 bf-team-rb '["region:us-east-1"]'
  ev bf-test-rollback "$(sha_of v2.101.0)" 2026-09-15T14:24:34Z v2.101.0 bf-team-rb '["region:us-east-1"]'
  ev bf-test-rollback "$(sha_of v2.100.0)" 2026-09-16T09:00:00Z v2.100.0 bf-team-rb '["region:us-east-1"]'
  ev bf-test-rollback "$(sha_of v2.99.0)"  2026-09-17T09:00:00Z v2.99.0  bf-team-rb '["region:us-east-1"]'
  ev bf-test-rollback "$(sha_of v2.102.0)" 2026-09-30T02:40:02Z v2.102.0 bf-team-rb '["region:us-east-1"]'
  # More than 250 commits between two deploys (whole repository, project_path ".").
  ev bf-test-big "$(sha_of v2.93.0)"  2026-05-27T17:47:48Z v2.93.0  bf-team-big
  ev bf-test-big "$(sha_of v2.103.0)" 2026-10-21T15:33:31Z v2.103.0 bf-team-big
  # A commit that is not on the default branch (open PR head), a SHA that does not exist, an event with no git info,
  # and odd time formats (fractional seconds, numeric offset).
  ev bf-test-branch "$(sha_of v2.104.0)" 2026-11-12T19:03:51Z v2.104.0 bf-team-edge
  ev bf-test-branch 2e734c0e0a194e9b323e1b2aea98aea16b0f49d7 "2026-11-14T10:00:00.123+00:00" pr-head bf-team-edge '[]' "2026-11-14T04:55:00.000-05:00"
  ev bf-test-branch 0123456789abcdef0123456789abcdef01234567 2026-11-15T10:00:00Z ghost bf-team-edge
  ev bf-test-branch "" 2026-11-16T10:00:00Z no-git bf-team-edge
  ev bf-test-branch "$(sha_of v2.105.0)" 2026-11-18T00:18:35Z v2.105.0 bf-team-edge
  # One deploy older than 24 hours and one about 2 hours old.
  ev bf-test-recent "$(sha_of v2.105.0)" 2026-11-18T00:18:35Z v2.105.0 bf-team-recent
  ev bf-test-recent "$(sha_of v2.106.0)" "$(jq -rn 'now - 7200 | floor | todateiso8601')" v2.106.0 bf-team-recent
} | jq -cs '{data: (sort_by(.attributes.finished_at) | reverse)}'   # Datadog default order: newest first
