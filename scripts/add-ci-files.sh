#!/usr/bin/env bash
# Write .gitlab-ci.yml and bitbucket-pipelines.yml into a checkout of a Webship repo.
# Usage: add-ci-files.sh <checkout> [checks]
# The checks default to what the repo's package.json offers:
#   lint + test (Workspace plugins), test:dry + test:examples (step packs), else test.
set -euo pipefail
dir=$1
here=$(cd "$(dirname "$0")/.." && pwd)
repo=$(basename "$(git -C "$dir" remote get-url origin)" .git)
checks=${2:-$(python3 - "$dir/package.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])).get('scripts') or {}
if 'test:examples' in s:
    print(' '.join(k for k in ('test:dry', 'test:examples') if k in s))
else:
    print(' '.join(k for k in ('lint', 'test') if k in s))
PY
)}
[ -n "$checks" ] || { echo "$repo: no npm script to run" >&2; exit 1; }
install='npm install --no-audit --no-fund'
[ -f "$dir/package-lock.json" ] && install='npm ci --no-audit --no-fund'
runs=$(for c in $checks; do printf '            - npm run %s\n' "$c"; done)
sed -e "s|{{REPO}}|$repo|g" -e "s|{{CHECKS}}|$checks|g" "$here/ci/templates/gitlab-ci.yml" > "$dir/.gitlab-ci.yml"
python3 - "$here/ci/templates/bitbucket-pipelines.yml" "$dir/bitbucket-pipelines.yml" "$repo" "$install" "$runs" <<'PY'
import sys
src, dst, repo, install, runs = sys.argv[1:]
t = open(src).read().replace('{{REPO}}', repo).replace('{{INSTALL}}', install).replace('{{RUNS}}\n', runs + '\n')
open(dst, 'w').write(t)
PY
echo "$repo: $checks"
