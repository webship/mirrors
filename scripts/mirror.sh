#!/usr/bin/env bash
# Mirror the Webship repos from GitHub to gitlab.com and bitbucket.org.
#
# GitHub is the main repo. The mirrors are read-only copies: their description
# sends issues and pull requests back to GitHub.
#
# Push, never delete: only refs/heads/* and refs/tags/* are pushed, without
# --prune and without --mirror, so a ref the target has and GitHub does not
# stays. Tags and release branches (the default branch and every <n>.x branch)
# are pushed without force: a rejection there means a tag moved or someone
# wrote to a mirror, and the run reports it. Other branches (issue branches,
# which GitHub rebases) are pushed with force.
#
# No mirror push starts a pipeline: GitLab pushes carry -o ci.skip, and
# Bitbucket Pipelines stays switched off on the mirrors (see ci-run.sh).
#
# Environment:
#   GITLAB_TOKEN           personal access token (api, write_repository) of a member of GITLAB_GROUP
#   BITBUCKET_TOKEN        Atlassian API token with Bitbucket scopes
#   BITBUCKET_EMAIL        the Atlassian account email (REST basic auth)
#   GH_TOKEN               any token that can list the public repos of ORG (the workflow's own token)
#   ORG                    GitHub organisation (webship)
#   GITLAB_GROUP           gitlab.com group path (webship)
#   BITBUCKET_WORKSPACE    bitbucket.org workspace (webshipco)
#   PATTERN                repo names to mirror (extended regex)
#   REPOS                  space-separated names; empty means every matching repo
#   TARGETS                "gitlab bitbucket", or one of them
#   DRY_RUN                1 = report what would change, write nothing
#
# On gitlab.com the token's user (the Webship account) also stars every project
# and sets its notification level to watch, about one project per 15 seconds.
#
# Secrets never reach a command line: git reads them through GIT_ASKPASS, curl
# through config and header files in a 0700 work folder that is removed at exit.

set -uo pipefail

ORG=${ORG:-webship}
GITLAB_GROUP=${GITLAB_GROUP:-webship}
BITBUCKET_WORKSPACE=${BITBUCKET_WORKSPACE:-webshipco}
PATTERN=${PATTERN:-'^(workspace.*|webship-js|.*-steps|mirrors)$'}
REPOS=${REPOS:-}
TARGETS=${TARGETS:-gitlab bitbucket}
DRY_RUN=${DRY_RUN:-0}
SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/stdout}

WORK=$(mktemp -d)
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

has_target() { [[ " $TARGETS " == *" $1 "* ]]; }

# --- credentials -------------------------------------------------------------
if has_target gitlab; then
  [ -n "${GITLAB_TOKEN:-}" ] || { echo "GITLAB_TOKEN is not set" >&2; exit 2; }
  printf 'PRIVATE-TOKEN: %s\n' "$GITLAB_TOKEN" > "$WORK/gitlab.header"
fi
if has_target bitbucket; then
  [ -n "${BITBUCKET_TOKEN:-}" ] && [ -n "${BITBUCKET_EMAIL:-}" ] || { echo "BITBUCKET_TOKEN or BITBUCKET_EMAIL is not set" >&2; exit 2; }
  printf 'user = "%s:%s"\n' "$BITBUCKET_EMAIL" "$BITBUCKET_TOKEN" > "$WORK/bitbucket.curl"
fi
cat > "$WORK/askpass" <<'EOF'
#!/bin/sh
case "$1" in
  *gitlab.com*) printf '%s\n' "$GITLAB_TOKEN" ;;
  *bitbucket.org*) printf '%s\n' "$BITBUCKET_TOKEN" ;;
  *) printf '\n' ;;
esac
EOF
chmod 700 "$WORK/askpass"
export GIT_ASKPASS="$WORK/askpass" GIT_TERMINAL_PROMPT=0

git_() { git -c credential.helper= -c core.askPass="$WORK/askpass" "$@"; }

gl_api() { # method path [json]
  local m=$1 p=$2 d=${3:-}
  curl -sS -X "$m" -H @"$WORK/gitlab.header" -H 'Content-Type: application/json' \
    ${d:+--data "$d"} -w '\n%{http_code}' "https://gitlab.com/api/v4$p"
}
bb_api() { # method path [json]
  local m=$1 p=$2 d=${3:-}
  curl -sS -X "$m" -K "$WORK/bitbucket.curl" -H 'Content-Type: application/json' \
    ${d:+--data "$d"} -w '\n%{http_code}' "https://api.bitbucket.org/2.0$p"
}
code_of() { tail -n1 <<<"$1"; }
body_of() { sed '$d' <<<"$1"; }
json() { python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }

describe() { printf 'Mirror of github.com/%s/%s; issues and PRs on GitHub' "$ORG" "$1"; }

# --- target repos ------------------------------------------------------------
GITLAB_NS_ID=
gitlab_ensure() { # name default_branch -> 0 ready, 1 failed
  local n=$1 desc r c
  desc=$(describe "$n")
  r=$(gl_api GET "/projects/${GITLAB_GROUP}%2F${n}"); c=$(code_of "$r")
  if [ "$c" = 404 ]; then
    [ "$DRY_RUN" = 1 ] && { echo "would create gitlab.com/$GITLAB_GROUP/$n"; return 0; }
    if [ -z "$GITLAB_NS_ID" ]; then
      GITLAB_NS_ID=$(body_of "$(gl_api GET "/groups/${GITLAB_GROUP}")" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
    fi
    r=$(gl_api POST /projects "{\"name\":\"$n\",\"path\":\"$n\",\"namespace_id\":$GITLAB_NS_ID,\"visibility\":\"public\",\"description\":$(json "$desc"),\"issues_access_level\":\"disabled\",\"merge_requests_access_level\":\"disabled\",\"wiki_access_level\":\"disabled\",\"snippets_access_level\":\"disabled\",\"builds_access_level\":\"enabled\",\"initialize_with_readme\":false}")
    c=$(code_of "$r")
    [ "$c" = 201 ] || { echo "gitlab create $n: HTTP $c $(body_of "$r" | head -c 300)"; return 1; }
    echo "created gitlab.com/$GITLAB_GROUP/$n"
  elif [ "$c" = 200 ]; then
    if [ "$(body_of "$r" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("description") or "")')" != "$desc" ] && [ "$DRY_RUN" != 1 ]; then
      r=$(gl_api PUT "/projects/${GITLAB_GROUP}%2F${n}" "{\"description\":$(json "$desc")}")
      echo "gitlab description $n: HTTP $(code_of "$r")"
    fi
  else
    echo "gitlab lookup $n: HTTP $c"; return 1
  fi
}
# The Webship GitLab account (the token's user) stars and watches every project
# of the group, paced: a project that needed a change is followed by a pause.
GITLAB_FOLLOW_PAUSE=${GITLAB_FOLLOW_PAUSE:-15}
gitlab_follow() { # name
  [ "$DRY_RUN" = 1 ] && return 0
  local n=$1 r c changed=0 level
  r=$(gl_api POST "/projects/${GITLAB_GROUP}%2F${n}/star"); c=$(code_of "$r")
  case "$c" in 201) changed=1; echo "gitlab starred $n" ;; 304) ;; *) echo "gitlab star $n: HTTP $c" ;; esac
  level=$(body_of "$(gl_api GET "/projects/${GITLAB_GROUP}%2F${n}/notification_settings")" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("level",""))
except Exception: print("")')
  if [ "$level" != watch ]; then
    r=$(gl_api PUT "/projects/${GITLAB_GROUP}%2F${n}/notification_settings?level=watch"); c=$(code_of "$r")
    [ "$c" = 200 ] && { changed=1; echo "gitlab watching $n"; } || echo "gitlab watch $n: HTTP $c"
  fi
  [ "$changed" = 1 ] && sleep "$GITLAB_FOLLOW_PAUSE"
  return 0
}

gitlab_default_branch() { # name branch
  [ "$DRY_RUN" = 1 ] && return 0
  local r; r=$(gl_api PUT "/projects/${GITLAB_GROUP}%2F$1" "{\"default_branch\":\"$2\"}")
  [ "$(code_of "$r")" = 200 ] || echo "gitlab default branch $1: HTTP $(code_of "$r")"
}

bitbucket_ensure() { # name -> 0 ready, 1 failed
  local n=$1 desc r c
  desc=$(describe "$n")
  r=$(bb_api GET "/repositories/$BITBUCKET_WORKSPACE/$n"); c=$(code_of "$r")
  if [ "$c" = 404 ]; then
    [ "$DRY_RUN" = 1 ] && { echo "would create bitbucket.org/$BITBUCKET_WORKSPACE/$n"; return 0; }
    r=$(bb_api POST "/repositories/$BITBUCKET_WORKSPACE/$n" "{\"scm\":\"git\",\"is_private\":false,\"fork_policy\":\"allow_forks\",\"description\":$(json "$desc"),\"has_issues\":false,\"has_wiki\":false}")
    c=$(code_of "$r")
    [ "$c" = 200 ] || [ "$c" = 201 ] || { echo "bitbucket create $n: HTTP $c $(body_of "$r" | head -c 300)"; return 1; }
    echo "created bitbucket.org/$BITBUCKET_WORKSPACE/$n"
  elif [ "$c" = 200 ]; then
    if [ "$(body_of "$r" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("description") or "")')" != "$desc" ] && [ "$DRY_RUN" != 1 ]; then
      r=$(bb_api PUT "/repositories/$BITBUCKET_WORKSPACE/$n" "{\"description\":$(json "$desc")}")
      echo "bitbucket description $n: HTTP $(code_of "$r")"
    fi
  else
    echo "bitbucket lookup $n: HTTP $c"; return 1
  fi
}
bitbucket_pipelines() { # name true|false -> prints the previous state
  local r; r=$(bb_api GET "/repositories/$BITBUCKET_WORKSPACE/$1/pipelines_config")
  local was; was=$(body_of "$r" | python3 -c 'import json,sys
try: print(str(json.load(sys.stdin).get("enabled", False)).lower())
except Exception: print("false")')
  if [ "$DRY_RUN" != 1 ] && [ "$was" != "$2" ]; then
    r=$(bb_api PUT "/repositories/$BITBUCKET_WORKSPACE/$1/pipelines_config" "{\"enabled\":$2}")
    [ "$(code_of "$r")" = 200 ] || echo "bitbucket pipelines $1 -> $2: HTTP $(code_of "$r")" >&2
  fi
  echo "$was"
}
bitbucket_default_branch() { # name branch
  [ "$DRY_RUN" = 1 ] && return 0
  local r; r=$(bb_api PUT "/repositories/$BITBUCKET_WORKSPACE/$1" "{\"mainbranch\":{\"type\":\"branch\",\"name\":\"$2\"}}")
  [ "$(code_of "$r")" = 200 ] || echo "bitbucket main branch $1: HTTP $(code_of "$r")"
}

# --- refs --------------------------------------------------------------------
refs_of() { # url -> "sha ref" lines for heads and tags, sorted
  git_ ls-remote --heads --tags "$1" 2>/dev/null | grep -v '\^{}$' | awk '{print $1" "$2}' | sort -k2
}

# refspecs for what GitHub has and the target lacks or holds at another commit
refspecs() { # github_refs target_refs default_branch
  python3 - "$1" "$2" "$3" <<'EOF'
import re, sys
gh = dict(reversed(l.split()) for l in open(sys.argv[1]) if l.strip())
tg = dict(reversed(l.split()) for l in open(sys.argv[2]) if l.strip())
default = sys.argv[3]
for ref, sha in sorted(gh.items()):
    if tg.get(ref) == sha:
        continue
    keep = ref.startswith('refs/tags/') or ref == 'refs/heads/' + default or re.fullmatch(r'refs/heads/[0-9][0-9.]*\.x', ref)
    print(('' if keep else '+') + ref + ':' + ref)
EOF
}

push_target() { # name platform url default_branch
  local n=$1 p=$2 url=$3 def=$4 specs out rc
  refs_of "$url" > "$WORK/$n.$p.refs"
  refspecs "$WORK/$n.gh.refs" "$WORK/$n.$p.refs" "$def" > "$WORK/$n.$p.specs"
  if [ ! -s "$WORK/$n.$p.specs" ]; then echo "| $n | $p | up to date |" >> "$WORK/table"; return 0; fi
  local count; count=$(wc -l < "$WORK/$n.$p.specs")
  if [ "$DRY_RUN" = 1 ]; then echo "| $n | $p | would push $count refs |" >> "$WORK/table"; return 0; fi
  if [ ! -d "$WORK/$n.git" ]; then
    git init -q --bare "$WORK/$n.git"
    git_ -C "$WORK/$n.git" fetch -q --no-tags "https://github.com/$ORG/$n.git" '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*' || { echo "| $n | $p | GitHub fetch failed |" >> "$WORK/table"; return 1; }
  fi
  local opts=()
  [ "$p" = gitlab ] && opts=(-o ci.skip)
  # A push must not start a Bitbucket pipeline. Bitbucket reads a push after the
  # push returns, so Pipelines stays off on the mirrors; ci-run.sh switches it on
  # only to start a run and off again when the run ends.
  [ "$p" = bitbucket ] && bitbucket_pipelines "$n" false > /dev/null
  mapfile -t specs < "$WORK/$n.$p.specs"
  out=$(git_ -C "$WORK/$n.git" push --porcelain "${opts[@]}" "$url" "${specs[@]}" 2>&1); rc=$?
  local rejected; rejected=$(grep -E '^!' <<<"$out" | awk '{print $2}' | tr '\n' ' ')
  if [ $rc -eq 0 ]; then
    echo "| $n | $p | pushed $count refs |" >> "$WORK/table"
  else
    echo "| $n | $p | **rejected:** ${rejected:-see log} |" >> "$WORK/table"
    sed -E 's#https://[^@ ]*@#https://#g' <<<"$out" | tail -n 20
    FAILED=1
  fi
}

# --- main --------------------------------------------------------------------
FAILED=0
gh repo list "$ORG" --limit 2000 --visibility public --no-archived \
  --json name,isEmpty,defaultBranchRef \
  --jq '.[] | select(.isEmpty | not) | [.name, .defaultBranchRef.name] | @tsv' \
  | awk -F'\t' -v re="$PATTERN" '$1 ~ re' | sort > "$WORK/repos"
if [ -n "$REPOS" ]; then
  for r in $REPOS; do awk -F'\t' -v n="$r" '$1 == n' "$WORK/repos"; done > "$WORK/repos.wanted"
  mv "$WORK/repos.wanted" "$WORK/repos"
fi
echo "Repos: $(wc -l < "$WORK/repos")  targets: $TARGETS  dry run: $DRY_RUN"
{ echo "| Repo | Target | Result |"; echo "| --- | --- | --- |"; } > "$WORK/table"

while IFS=$'\t' read -r n def; do
  refs_of "https://github.com/$ORG/$n.git" > "$WORK/$n.gh.refs"
  [ -s "$WORK/$n.gh.refs" ] || { echo "| $n | github | no refs read |" >> "$WORK/table"; FAILED=1; continue; }
  if has_target gitlab; then
    if gitlab_ensure "$n"; then
      push_target "$n" gitlab "https://oauth2@gitlab.com/$GITLAB_GROUP/$n.git" "$def" && gitlab_default_branch "$n" "$def"
      gitlab_follow "$n"
    else FAILED=1; fi
  fi
  if has_target bitbucket; then
    if bitbucket_ensure "$n"; then
      push_target "$n" bitbucket "https://x-bitbucket-api-token-auth@bitbucket.org/$BITBUCKET_WORKSPACE/$n.git" "$def" && bitbucket_default_branch "$n" "$def"
    else FAILED=1; fi
  fi
  rm -rf "$WORK/$n.git"
done < "$WORK/repos"

cat "$WORK/table" >> "$SUMMARY"
[ "$SUMMARY" = /dev/stdout ] || cat "$WORK/table"
exit $FAILED
