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

`self-test.yml` proves it end to end on every push to main.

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
```

Cross-org use requires this repository to be public (on the GitHub Team plan
a private or internal action can only be used inside its own org). Its
workflows run on push to main and on manual dispatch only; no workflow runs
on `pull_request_target` or with PR code and a secret. The only secrets are
the ACR tokens of `scan-images`/`self-test` and, for `resign-digests`, the
platform signing key and a re-sign ACR token.

## resign-digests (workflow)

Re-signs images that are already in the registry with the current platform
cosign key, without rebuilding them. Made for the key rotation of 01-12-2026:
the cluster accepts the previous key only until 15-12-2026, and a rebuild
would give every running image a new digest, which the customer rollout and
the release train treat as a new version.

Run it from the Actions tab (or `gh workflow run resign-digests.yml --ref main
-f digests="..."`) with the digests of what runs, one per line or
space-separated, at most 50 per run:

```
evaplatform.azurecr.io/eva-server@sha256:<64 hex>
evaplatform.azurecr.io/apps/zentro@sha256:<64 hex>
```

- Only `evaplatform.azurecr.io/<repo>@sha256:<digest>` is accepted. A tag,
  another registry or more than 50 entries fails the run before anything is
  signed. It runs only from `main`.
- A digest is signed only if it already verifies with the previous or the
  current platform key (`keys/cosign-platform-previous.pub`,
  `keys/cosign-platform.pub`, copies of eva-server
  `k8s/leafcloud/kyverno/cosign-previous.pub` and `cosign.pub`).
- The SBOM attestation verified with the previous key is re-attested
  unchanged (same CycloneDX predicate). Only when there is none is the SBOM
  regenerated with the same Trivy pipeline as scan-sign. The job summary says
  per image which one happened.
- It writes only cosign signatures and attestations by digest (the
  `sha256-<digest>.sig`/`.att` tags, as scan-sign). It never pushes, copies
  or moves an image tag.
- Afterwards every digest is verified with the current key (signature and
  attestation); one failure fails the run.

It needs the org secrets `COSIGN_PRIVATE_KEY`/`COSIGN_PASSWORD` (only in the
signing step) and a repository secret pair `ACR_RESIGN_USERNAME`/
`ACR_RESIGN_PASSWORD`: an ACR token with content write on the repositories to
re-sign (the scan token is pull-only). Remove the previous key and this
workflow when the transition ends.
