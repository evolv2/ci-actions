# ci-actions

Shared GitHub Actions for evolv2 repositories.

## buildkit

Sets up the buildx builder for an image build:

```yaml
- id: buildx
  uses: evolv2/ci-actions/buildkit@main
  with:
    name: eva-app
    fallback-image: evaplatform.azurecr.io/mirror/moby/buildkit:buildx-stable-1
```

On the eva-ci build runners it uses the shared BuildKit daemon (eva-server
`scripts/ci-runners/03-buildkit.yaml`). That daemon keeps its cache between
builds and runs only while builds do. Anywhere else, or if the daemon is not
up in time, the action creates a local docker-container builder as before.
When `steps.buildx.outputs.remote` is `true`, leave out
`--cache-to type=registry`: the daemon keeps the cache itself.

## reviewed-source

Fails the job when a release or a manual run would build, tag or deploy code
that did not go through a reviewed PR (eva-server
`docs/platform/release-and-deploy.md`, "Only reviewed code deploys"). On a
shallow checkout it fetches the history it needs.

```yaml
# On a release event, before the build: the release commit must be on main.
# Pin the action by full commit SHA: this repository is public and main
# is not protected.
- uses: evolv2/ci-actions/reviewed-source@<full-commit-sha>
  if: github.event_name == 'release'
  with:
    mode: release

# A manual run that tags the image with a typed version: only a release tag
# on exactly the commit being built.
- uses: evolv2/ci-actions/reviewed-source@<full-commit-sha>
  if: github.event_name == 'workflow_dispatch' && inputs.version != ''
  with:
    mode: build
    version: ${{ inputs.version }}

# A manual run that deploys an existing tag: a release on main, or a dev build
# when the target is a dev namespace.
- uses: evolv2/ci-actions/reviewed-source@<full-commit-sha>
  with:
    mode: deploy
    version: ${{ steps.target.outputs.version }}
    allow-dev: ${{ steps.target.outputs.namespace == 'dev' }}
```

## naar-klant

Delivers one version of a customer app to one environment, started by hand.
The rules live here once instead of in every app: `kies-versie.sh` picks and
checks the version, `publiceer.sh` publishes it and waits for the outcome.

```yaml
# .github/workflows/naar-klant.yml in the app, on workflow_dispatch only
permissions:
  contents: read
  statuses: write     # shows the outcome on the commit; nothing reads it back
concurrency: { group: naar-klant, cancel-in-progress: false }
jobs:
  naar-klant:
    runs-on: ${{ vars.DEPLOY_RUNNER || 'leafcloud' }}
    timeout-minutes: 30
    environment: klant-<namespace>   # holds that customer's key
    steps:
      - uses: evolv2/ci-actions/naar-klant@<full-commit-sha>
        with:
          app-id: <app>
          namespace: <namespace>
          eva-url: https://<namespace>.evolv2.ai
          publish-key: ${{ secrets.EVA_APP_PUBLISH_KEY }}
          test-key: ${{ secrets.EVA_APP_PUBLISH_KEY_TEST }}
          switch: ${{ vars.KLANT_UITROL }}
          commit: ${{ inputs.commit }}
          terug: ${{ inputs.terug }}
          opnieuw: ${{ inputs.opnieuw }}
```

It delivers only when all of this holds; an answer it cannot read counts as no:

- the commit is on the branch `dev` and its newest publish on the test
  installation succeeded, asked of that installation and of git, never read
  from a commit status (anyone with write access can set one);
- it contains everything the customer runs now, or `terug` is set;
- it did not fail at that customer before, or `opnieuw` is set;
- `KLANT_UITROL` is `aan` (any other value, also unset, closes the customer)
  and the workflow runs from the default branch.

**Before a customer's key goes into its Environment**, limit that Environment
to the default branch (Settings, Environments, Deployment branches). That is
the boundary: whoever can push a branch can change the workflow there, and with
it the check on the default branch in the script. Check it per app.

Pin the action to the full sha of a commit on `main`, never a branch or tag.

`eva-url` equal to `test-url` tries a delivery, or a way back, on our own
installation; the last rule does not apply there.

The delivered commit is only read (manifest, prompts, changelog). None of its
scripts run, because the job holds the customer's key.

An app the platform signs itself (image under `apps/`) needs an image digest
with every publish. This action does not send one, so the platform refuses it.

## runs-on-guard

Fails when a workflow runs on a GitHub-hosted runner without a reason. Every
evolv2 job runs on our own runners (eva-ci), picked through a repository
variable: `${{ vars.CI_RUNNER || 'leafcloud' }}`, `CI_BUILD_RUNNER` for image
builds, `vars.DEPLOY_RUNNER` for jobs that hold a deploy or publish key.

```yaml
# .github/workflows/runs-on-guard.yml in a private repository
on: [pull_request]
permissions:
  contents: read
jobs:
  runs-on-guard:
    runs-on: ${{ vars.CI_RUNNER || 'leafcloud' }}
    timeout-minutes: 2
    steps:
      - uses: actions/checkout@<full-commit-sha>
        with:
          persist-credentials: false
      - uses: evolv2/ci-actions/runs-on-guard@<full-commit-sha>
```

The workflows are parsed as YAML (`guard.js`, js-yaml 4.1.0 vendored in
`vendor/`), per job; a job that `uses:` a reusable workflow is checked by that
repository's own guard.

- A hosted label (`ubuntu-*`, `windows-*`, `macos-*`, also `-arm`, `-large`,
  `-xlarge`; in `runs-on`, as `|| 'ubuntu-latest'` or in the matrix) needs
  `# hosted: <reason>` in the job or in the comment block above it. Reasons in
  use: a macOS/Windows release leg (we have only Linux runners), a public
  repository, an endpoint that refuses LeafCloud. A comparison such as
  `vars.CI_RUNNER == 'ubuntu-latest'` is not a label.
- In a public repository (this one) the reverse holds: an own runner
  (`leafcloud*`, `self-hosted`, a runner `group`, a `vars.*` label) is
  refused, reason or not, because anyone can open a PR there.
- `pull_request_target` with a checkout or fetch of PR code (`ref` on the PR
  head or `refs/pull/...`, `gh pr checkout`) on an own runner is refused.

What it cannot see: the value of a `vars.X` (a variable may hold a hosted
label), a label built with `format()`, reusable workflows in other
repositories. In a public repository it is a lint, not a boundary: a fork PR
can change the guard in the same PR. The boundary there is the runner group,
which must not allow public repositories. Tests: `node runs-on-guard/test.js`.

Why (27-11-2026): the org's Actions budget ran out and every job still on
GitHub-hosted stopped. This repository runs the guard on itself
(`.github/workflows/runs-on-guard.yml`).

## repo-scan

Scans the checked-out repository with Trivy (`trivy fs`, the same pinned
version as scan-sign): vulnerable dependencies in the lock files and secrets
committed in the files. Runs on the caller's own runner; no GitHub Advanced
Security.

```yaml
# .github/workflows/repo-scan.yml in a private repository
on:
  pull_request:
  push:
    branches: [dev, main]
permissions:
  contents: read
jobs:
  repo-scan:
    runs-on: ${{ vars.CI_RUNNER || 'leafcloud' }}
    timeout-minutes: 15
    steps:
      - uses: actions/checkout@<full-commit-sha>
        with:
          persist-credentials: false
      - uses: evolv2/ci-actions/repo-scan@<full-commit-sha>
        with:
          enforce: "false"   # report only until the existing findings are fixed
```

Findings go to the job summary: per vulnerability the package, versions and
ID; per secret only the rule, file and line, never the value. With
`enforce: "true"` the job fails on a vulnerability of `severity` (default
HIGH,CRITICAL) that has a fix, and on any secret. `skip-dirs` leaves out
directories such as test fixtures with fake keys.

## setup-gh

Puts a pinned GitHub CLI on PATH (sha256-checked; the Actions cache is only a
copy). Our own runners have no `gh`; a job that moves there from
`ubuntu-latest` and calls `gh` adds this step before it. On a runner that
already has gh it does nothing.

```yaml
- uses: evolv2/ci-actions/setup-gh@<full-commit-sha>
```

Bump: new version and its sum (from `gh_<v>_checksums.txt` of the release) in
the `pins` step; a release of at least 7 days old.

## scan-sign

Run right after an image is pushed to ACR (with `az acr login` done):

```yaml
- uses: evolv2/ci-actions/scan-sign@main
  with:
    image: evaplatform.azurecr.io/<name>
    tag: ${{ steps.version.outputs.version }}
    cosign-key: ${{ secrets.COSIGN_PRIVATE_KEY }}
    cosign-password: ${{ secrets.COSIGN_PASSWORD }}
```

It resolves the digest ACR indexes, scans it with Trivy (the job fails on a
CRITICAL vulnerability that has a fix; HIGH is listed in the job summary), and
signs the digest with cosign without the public transparency log. The cluster
admits only images signed with the evolv2 key (Kyverno policy in eva-server,
`k8s/leafcloud/kyverno/`).

**It fails closed** (since 07-12-2026, INC-02018). Before, an empty
`cosign-key` meant "scan only" without a word: support-intake and
efficientiescan were missing from the repository selection of the org secrets
`COSIGN_PRIVATE_KEY`/`COSIGN_PASSWORD`, so the sign step was skipped and their
unsigned images reached customer environments with a green build. Now:

- an empty `cosign-key` fails the step, before the scan;
- right after signing, the signature is verified against `verify-key` (default
  `scan-sign/cosign-platform.pub`, a copy of eva-server
  `k8s/leafcloud/kyverno/cosign.pub`), and the `sha256-<digest>.sig` tag must
  exist; a signature with another key fails here, not at admission;
- a Trivy report that lists no packages fails (with `enforce: "true"`): such
  a scan checked nothing;
- scan only is still possible, but explicit: `sign: "false"` with
  `sign-skip-reason`. It warns in the job summary, and output `signed` is
  `"false"`; a workflow must not publish or deploy from such a run.

**When the platform key rotates**, replace `scan-sign/cosign-platform.pub`
together with eva-server's `cosign.pub`, and bump the pin in the repos that
sign; otherwise every build fails at the verify step (fail closed, on purpose).

`self-test.yml` proves it end to end on every push to main, including the
fail-closed cases.

### From evolv2-apps (customer apps)

Customer-app repos live in the `evolv2-apps` org and hold no Azure identity:
they `docker login` with a token scoped to their own `apps/<app>` repository
and sign with the apps key (eva-server `docs/runbooks/evolv2-apps-org.md`).
They resolve the digest from the registry instead of through `az`, and pin
this action by commit SHA (the evolv2-apps Actions policy allows only that):

```yaml
- uses: evolv2/ci-actions/scan-sign@<commit-sha>
  with:
    image: evaplatform.azurecr.io/apps/<app>
    tag: ${{ steps.version.outputs.version }}
    digest-source: registry
    cosign-key: ${{ secrets.APPS_COSIGN_PRIVATE_KEY }}
    cosign-password: ${{ secrets.APPS_COSIGN_PASSWORD }}
    verify-key: <path to the apps public key>   # not the platform key
```

They sign with the apps key, so they must pass the apps public key as
`verify-key`; with the default (the platform key) the verify step fails.

Cross-org use requires this repository to be public (on the GitHub Team plan
a private or internal action can only be used inside its own org). It holds
no secrets; its workflows run on push to main and on manual dispatch only.
