# vps-deploy

Two things for apps that deploy to a VPS through its deploy gate: the deploy job (a reusable GitHub Actions
workflow) and the commit check (`commit-check`, a composite action their guard and build jobs run).

It makes one SSH connection with the app's deploy key and sends one line, `deploy <target>`, plus the
compose file's SHA-256 for an app whose repo keeps its compose. The registry token and actor go on stdin,
never in argv. The server's host keys are pinned in this repo (`known_hosts`), so the job never trusts a
host key on first use. Everything else (which image, which migration, whether this key may touch
`<target>` at all) is decided on the server, which refuses anything but that one line.

It is a whole job, not a step, on purpose. A job that calls a reusable workflow can't add steps to it,
so the deploy key never shares a job with the build: no dependency's install script and no other action
runs where the key is.

## Usage

Run the commit check in a first job, build and push the image in the next, then call this workflow as the
last. The full template, test job included, is in the infrastructure repo's docs.

```yaml
# One deploy at a time per branch, build included; a newer push waits rather than cutting one off.
concurrency:
  group: deploy-${{ github.ref }}
  cancel-in-progress: false

jobs:
  guard:
    if: github.ref == 'refs/heads/main' || github.ref == 'refs/heads/prod'
    runs-on: ${{ github.event.repository.private && 'nas' || 'ubuntu-latest' }}
    permissions:
      contents: read
    steps:
      - uses: tayl0r/vps-deploy/commit-check@<commit SHA of the latest release> # vX.Y.Z

  build:
    needs: guard
    runs-on: ${{ github.event.repository.private && 'nas' || 'ubuntu-latest' }}
    permissions:
      contents: read
      packages: write
    steps:
      - uses: tayl0r/vps-deploy/commit-check@<commit SHA of the latest release> # vX.Y.Z
      # ... check out, build and push the image ...

  deploy:
    needs: build
    permissions:
      contents: read
      packages: read
    uses: tayl0r/vps-deploy/.github/workflows/deploy.yml@<commit SHA of the latest release> # vX.Y.Z
    with:
      target: ${{ github.ref_name == 'prod' && 'myapp' || 'myapp-dev' }}
      # compose: deploy/myapp-dev/docker-compose.yml   # only for an app whose repo keeps its compose
    secrets:
      VPS_HOST: ${{ secrets.VPS_HOST }}
      VPS_DEPLOY_USER: ${{ secrets.VPS_DEPLOY_USER }}
      VPS_DEPLOY_KEY: ${{ secrets.VPS_DEPLOY_KEY }}
```

Work the target out from the branch in the calling job, never from an output of the build job: whatever
runs in the build could set that output.

Pin every use of this repo (the deploy job and both commit-check steps) at the same release: its tag's full commit
SHA, with the tag in a comment, never a movable tag.
That commit is on this repo's `main`, which takes changes only through reviewed PRs. Never pin any other commit:
the deploy job runs with your deploy key, and the commit check runs in the job that pushes your image.

## Runners

The deploy job picks its runner from the calling repo's visibility, and the build job above does the same:
a private repo's jobs run on a self-hosted runner labelled `nas`, registered on that repo; a public repo's
run on GitHub's runners. A private caller with no `nas` runner registered sees its jobs wait in the queue.

## Inputs and secrets

| Input | Required | Meaning |
|---|---|---|
| `target` | yes | The deployment to update: `<app>` (prod) or `<app>-dev` |
| `compose` | no | Path, from the repository root, to the repo's compose for this deployment; its SHA-256 is sent so the server can refuse a deploy when its own copy differs. Required for an app whose repo keeps its compose |

The three secrets, `VPS_HOST`, `VPS_DEPLOY_USER` and `VPS_DEPLOY_KEY`, are required. They live in the app
repo's `vps` environment, which only `main` and `prod` may use. The job sets that environment itself (a
calling job can't); the caller still passes each secret by name. The server pulls the image with the run's
own token.

## Exit codes

| Exit | Meaning |
|---|---|
| 0 | Deployed |
| 1 | The deploy didn't happen or failed. The message above says why: the job's own checks, the gate (for example, no compose checksum from an app that needs one), or the deploy itself, with the path of its log on the server |
| 2 | The deploy gate refused the command: `target` isn't one of this app's deployments |
| 3 | Compose drift: the server's compose differs from the repo's. Its admin installs the repo's copy, then the deploy is re-run |
| 75 | Another deploy of the same deployment ran for more than 10 minutes |
| 255 | SSH failed: connection, host key or deploy key. If the gate had already printed its `deploying` line, the deploy may still finish on the server: check its log there before re-running |

Each failure also prints one `::error` annotation saying which of these it was. A deploy whose image is
already pulled finishes on the server even if the job is cancelled. One cancelled earlier either still
finishes or stops before its migration (the run's registry token dies with the job), so read the gate's
log on the server to see which.

## The commit check (`commit-check`)

A step that refuses a deploy run whose commit shouldn't be built and deployed. In order:

1. **Branch.** Only `main` and `prod` deploy. guard's `if:` already skips any other ref; this makes a workflow that
   lost it stop rather than build an image that would sit on the tag for the next deploy to ship.
2. **On main (prod only).** `prod` is promoted from `main` by fast-forward, so a commit on `prod` that was never on
   `main` (a direct commit, a merged PR with base `prod`) is a mistake, and it's refused before any of its code runs.
   It catches a mistake, not a push meant to get around it: that commit's own workflow decides whether the step runs.
3. **Tip.** Only the branch's newest commit deploys. A re-run of an older run would rebuild that commit into the tag
   and deploy it over everything since.

Each refusal prints an `::error` saying why and what to do: usually, that the newest run deploys.

**Where it runs:** as guard's only step, and again as build's first step, before anything is pushed. Both, because
"Re-run failed jobs" skips a guard that passed, and a push can land while the tests run. Stopping in guard spares
an older run its tests. A push that lands after build's check lets that run deploy, and the newer run deploys over
it.

**Why a step, when the deploy is a job:** it takes no secret, so it can share a job with other code. It reads the
run's own token, so its job needs `contents: read`. The runner needs bash, curl 7.76 or later, and jq (GitHub's
runners have them).

**`paths`** (optional): for a workflow with a `paths:` trigger, where a push that touches none of them starts no
run, so the branch's tip may not have a run of its own. List the same paths, separated by spaces or newlines. A run
whose commit isn't the tip still goes on when each path is the same at both commits. A trailing `/**` is read as
the directory, so the list can hold the trigger's own entries:

```yaml
env:
  DEPLOY_PATHS: backend/** .github/workflows/deploy.yml   # the same entries as on.push.paths
# ...
      - uses: tayl0r/vps-deploy/commit-check@<commit SHA of the latest release> # vX.Y.Z
        with:
          paths: ${{ env.DEPLOY_PATHS }}
```

Each path must be a plain repo path (letters, digits, `. _ - /`, not starting with `/`, no `.` or `..` segment, and
no glob but a trailing `/**`), or every run is refused.

| Exit | Meaning |
|---|---|
| 0 | The run goes on |
| 1 | Refused, or GitHub's answer didn't parse; the `::error` says which |

Its test is `bash commit-check/test/run.sh`: every branch against a stubbed curl, then, with `LIVE_GH_TOKEN` set,
a few cases against this repo's own API. `check.yml` runs both on every push to `main`.

## Releasing

1. After the release's PR merges, take its merge commit and check it's on `main`:
   ```bash
   m=$(gh pr view <N> --json mergeCommit -q .mergeCommit.oid)
   gh api "repos/tayl0r/vps-deploy/compare/refs/heads/main...$m" --jq .status   # identical, or behind
   ```
2. Wait for `check` to pass on `$m`, then tag exactly that commit, and check the tag points at it (`gh` ignores
   `--target` when the tag already exists):
   ```bash
   gh release create vX.Y.Z --target "$m" --generate-notes
   gh api repos/tayl0r/vps-deploy/git/ref/tags/vX.Y.Z --jq '.object.type + " " + .object.sha'   # commit $m
   ```

Never tag a PR branch or a local commit: a squash merge never puts the PR's head on `main`. Never move or delete a
tag. A minor or patch reaches the apps through Dependabot. A major waits for a rollout done by hand, since the apps
ignore majors.

## The server side

The deploy gate, its accounts and its logs live in a private infrastructure repo. Deploy keys are issued
by the server's admin; nobody sets the secrets above by hand.
