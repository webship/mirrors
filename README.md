# Webship mirrors

Copies of the Webship repos on [gitlab.com/webship](https://gitlab.com/webship) and
[bitbucket.org/webshipco](https://bitbucket.org/webshipco), and the shared CI they run there.

GitHub is the main home of every repo. The mirrors are read-only copies: open issues and
pull requests on GitHub.

## What is mirrored

Every public, non-empty repo of github.com/webship whose name matches
`^(workspace.*|webship-js|.*-steps|mirrors)$`: Webship Workspace and its plugins, Webship-js,
the step packs, and this repo (the GitLab CI template is included from its mirror).

## How (`.github/workflows/mirror.yml`, `scripts/mirror.sh`)

Daily at 03:17 UTC, and by hand from the Actions tab (repos, targets, dry run).

- `git ls-remote` first: a repo whose branches and tags already match is skipped.
- A missing target repo is created (public, issues and merge requests off), and every mirror carries the
  description "Mirror of github.com/webship/&lt;name&gt;; issues and PRs on GitHub". Its default branch follows GitHub's.
- **Push, never delete.** Only `refs/heads/*` and `refs/tags/*` are pushed, without `--prune` or `--mirror`:
  a ref the target has and GitHub does not stays.
- Tags and release branches (the default branch, every `<n>.x`) are never forced: a rejection there is reported.
  Issue branches are forced, because GitHub rebases them.
- On gitlab.com the Webship account stars and watches every project (paced, about one per 15 s).
- A mirror push never starts a pipeline: GitLab gets `-o ci.skip`; Bitbucket Pipelines stays off on the mirrors
  (Bitbucket reads a push after it returns), and `scripts/ci-run.sh` switches it on only for a run it starts.

## CI on the mirrors

The repos carry two small files. Neither runs on a push.

- `.gitlab-ci.yml`: includes `ci/gitlab/checks.yml` from gitlab.com/webship/mirrors and names the repo's npm
  scripts in `WEBSHIP_CHECKS` (Workspace plugins `lint test`, step packs `test:dry test:examples`).
  Node 24, `npm ci`, the scripts, `bash -n` on shell scripts. No browser is downloaded.
- `bitbucket-pipelines.yml`: Bitbucket has no include, so the same steps sit inline in a custom pipeline `checks`.

`scripts/add-ci-files.sh <checkout>` writes both files from `ci/templates/`.

### Free minutes

gitlab.com Free gives 400 compute minutes a month per namespace; Bitbucket Free 50 build minutes a month per
workspace. `.github/workflows/ci-rotation.yml` keeps inside them:

| Platform | Rotation | Minutes a month |
| --- | --- | --- |
| gitlab.com | 4 repos a day | about 240 of 400 |
| bitbucket.org | 1 repo every other day | about 25 of 50 |

The rest is for runs started by hand: Actions → ci-rotation → Run workflow (platform, repos), or
"Run pipeline" on the platform itself.

## Settings

| Name | Kind | Use |
| --- | --- | --- |
| `MIRROR_GITLAB_TOKEN` | secret | gitlab.com personal access token (`api`, `write_repository`) of a member of the group |
| `MIRROR_BITBUCKET_TOKEN` | secret | Atlassian API token with Bitbucket scopes (repository read/write/admin, pipeline read/write/admin, workspace and project read) |
| `MIRROR_BITBUCKET_EMAIL` | secret | the Atlassian account email, for the REST API |
| `MIRROR_TARGETS` | variable | targets of the scheduled run (default `gitlab bitbucket`) |
| `MIRROR_CI_PLATFORMS` | variable | platforms of the CI rotation (default `gitlab bitbucket`) |
| `MIRROR_GITLAB_GROUP`, `MIRROR_BITBUCKET_WORKSPACE` | variable | target namespaces (default `webship`, `webshipco`) |

Both tokens expire within a year, and Atlassian revokes an API token unused for 90 days.
