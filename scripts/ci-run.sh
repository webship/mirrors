#!/usr/bin/env bash
# Start the checks pipeline of mirrored repos on gitlab.com or bitbucket.org.
#
# The CI files in the repos never run on a push: the free minutes are shared by
# every Webship repo on each platform. This script is how they run: by hand
# (REPOS=...) or in turn (ROTATE=n: n repos a day, the next ones each day).
#
# Bitbucket: Pipelines stays off on the mirrors, so a mirror push never starts
# one. This script switches it on to start a run, waits for the run, and
# switches it off again.
#
# Environment:
#   PLATFORM              gitlab | bitbucket
#   REPOS                 space-separated names; empty = rotation
#   ROTATE                repos per rotation run (default 1)
#   EVERY                 run the rotation only every EVERY-th day (default 1)
#   WAIT                  1 = wait for each pipeline and fail when one fails
#   REF                   a branch to run instead of each repo's default branch (with REPOS)
#   GITLAB_TOKEN, BITBUCKET_TOKEN, BITBUCKET_EMAIL, GH_TOKEN, ORG,
#   GITLAB_GROUP, BITBUCKET_WORKSPACE, PATTERN   as in mirror.sh

set -uo pipefail

ORG=${ORG:-webship}
GITLAB_GROUP=${GITLAB_GROUP:-webship}
BITBUCKET_WORKSPACE=${BITBUCKET_WORKSPACE:-webshipco}
PATTERN=${PATTERN:-'^(workspace.*|webship-js|.*-steps|mirrors)$'}
PLATFORM=${PLATFORM:?gitlab or bitbucket}
REPOS=${REPOS:-}
ROTATE=${ROTATE:-1}
EVERY=${EVERY:-1}
WAIT=${WAIT:-0}
REF=${REF:-}
SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/stdout}

WORK=$(mktemp -d)
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

case "$PLATFORM" in
  gitlab)
    [ -n "${GITLAB_TOKEN:-}" ] || { echo "GITLAB_TOKEN is not set" >&2; exit 2; }
    printf 'PRIVATE-TOKEN: %s\n' "$GITLAB_TOKEN" > "$WORK/gitlab.header"
    CI_FILE=.gitlab-ci.yml ;;
  bitbucket)
    [ -n "${BITBUCKET_TOKEN:-}" ] && [ -n "${BITBUCKET_EMAIL:-}" ] || { echo "BITBUCKET_TOKEN or BITBUCKET_EMAIL is not set" >&2; exit 2; }
    printf 'user = "%s:%s"\n' "$BITBUCKET_EMAIL" "$BITBUCKET_TOKEN" > "$WORK/bitbucket.curl"
    CI_FILE=bitbucket-pipelines.yml ;;
  *) echo "PLATFORM must be gitlab or bitbucket" >&2; exit 2 ;;
esac

api() { # method url [json]
  local m=$1 u=$2 d=${3:-}
  if [ "$PLATFORM" = gitlab ]; then
    curl -sS -X "$m" -H @"$WORK/gitlab.header" -H 'Content-Type: application/json' ${d:+--data "$d"} -w '\n%{http_code}' "https://gitlab.com/api/v4$u"
  else
    curl -sS -X "$m" -K "$WORK/bitbucket.curl" -H 'Content-Type: application/json' ${d:+--data "$d"} -w '\n%{http_code}' "https://api.bitbucket.org/2.0$u"
  fi
}
code_of() { tail -n1 <<<"$1"; }
body_of() { sed '$d' <<<"$1"; }
field() { python3 -c 'import json,sys
d=json.load(sys.stdin)
for k in sys.argv[1].split("."): d=d.get(k) if isinstance(d, dict) else None
print("" if d is None else d)' "$1"; }

pipelines_switch() { # name true|false
  local r; r=$(api PUT "/repositories/$BITBUCKET_WORKSPACE/$1/pipelines_config" "{\"enabled\":$2}")
  [ "$(code_of "$r")" = 200 ] || echo "bitbucket pipelines $1 -> $2: HTTP $(code_of "$r")" >&2
}

# The repos that carry the CI file on their GitHub default branch.
gh repo list "$ORG" --limit 2000 --visibility public --no-archived \
  --json name,isEmpty,defaultBranchRef \
  --jq '.[] | select(.isEmpty | not) | [.name, .defaultBranchRef.name] | @tsv' \
  | awk -F'\t' -v re="$PATTERN" '$1 ~ re' | sort > "$WORK/all"

if [ -n "$REPOS" ]; then
  for r in $REPOS; do awk -F'\t' -v n="$r" '$1 == n' "$WORK/all"; done > "$WORK/pick"
else
  day=$(( $(date -u +%s) / 86400 ))
  if (( day % EVERY != 0 )); then echo "Not a rotation day for $PLATFORM (every $EVERY days)."; exit 0; fi
  while IFS=$'\t' read -r n def; do
    gh api "repos/$ORG/$n/contents/$CI_FILE?ref=$def" --silent 2>/dev/null && printf '%s\t%s\n' "$n" "$def"
  done < "$WORK/all" > "$WORK/with-ci"
  total=$(wc -l < "$WORK/with-ci")
  [ "$total" -gt 0 ] || { echo "No repo carries $CI_FILE yet."; exit 0; }
  start=$(( (day / EVERY * ROTATE) % total ))
  awk -v s="$start" -v k="$ROTATE" -v t="$total" '{ i = NR - 1; if ((i - s + t) % t < k) print }' "$WORK/with-ci" > "$WORK/pick"
fi

{ echo "| Repo | Platform | Pipeline | Result |"; echo "| --- | --- | --- | --- |"; } > "$WORK/table"
FAILED=0
while IFS=$'\t' read -r n def; do
  [ -n "$REF" ] && def=$REF
  if [ "$PLATFORM" = gitlab ]; then
    r=$(api POST "/projects/${GITLAB_GROUP}%2F${n}/pipeline" "{\"ref\":\"$def\"}")
    id=$(body_of "$r" | field id); url=$(body_of "$r" | field web_url)
  else
    pipelines_switch "$n" true
    r=$(api POST "/repositories/$BITBUCKET_WORKSPACE/$n/pipelines/" "{\"target\":{\"type\":\"pipeline_ref_target\",\"ref_type\":\"branch\",\"ref_name\":\"$def\",\"selector\":{\"type\":\"custom\",\"pattern\":\"checks\"}}}")
    id=$(body_of "$r" | field uuid | sed 's/{/%7B/; s/}/%7D/'); num=$(body_of "$r" | field build_number)
    url="https://bitbucket.org/$BITBUCKET_WORKSPACE/$n/pipelines/results/$num"
  fi
  if [ -z "$id" ]; then
    echo "| $n | $PLATFORM | — | start failed: HTTP $(code_of "$r") $(body_of "$r" | head -c 200 | tr '\n|' '  ') |" >> "$WORK/table"
    [ "$PLATFORM" = bitbucket ] && pipelines_switch "$n" false
    FAILED=1; continue
  fi
  result=started
  if [ "$WAIT" = 1 ] || [ "$PLATFORM" = bitbucket ]; then
    for _ in $(seq 1 90); do
      sleep 20
      if [ "$PLATFORM" = gitlab ]; then
        result=$(body_of "$(api GET "/projects/${GITLAB_GROUP}%2F${n}/pipelines/$id")" | field status)
        case "$result" in success|failed|canceled|skipped) break ;; esac
      else
        s=$(body_of "$(api GET "/repositories/$BITBUCKET_WORKSPACE/$n/pipelines/$id")")
        [ "$(field state.name <<<"$s")" = COMPLETED ] && { result=$(field state.result.name <<<"$s"); break; }
        result=$(field state.name <<<"$s")
      fi
    done
    [ "$PLATFORM" = bitbucket ] && pipelines_switch "$n" false
    case "$result" in success|SUCCESSFUL) ;; *) FAILED=1 ;; esac
  fi
  echo "| $n | $PLATFORM | $url | $result |" >> "$WORK/table"
done < "$WORK/pick"

cat "$WORK/table" >> "$SUMMARY"
[ "$SUMMARY" = /dev/stdout ] || cat "$WORK/table"
exit $FAILED
