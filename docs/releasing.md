# Releasing - For maintainers only

This document explains how to publish opentelemetry-operations-js Node modules.
Each package has [independent
versioning](https://github.com/lerna/lerna#independent-mode) as some are
unstable (pre 1.0) while others are stable. Ensure that you’re following semver
when choosing a version numbers (conventional commits helps here).

- [Example PR #139](https://github.com/GoogleCloudPlatform/opentelemetry-operations-js/pull/139)
- [Example Tag v0.4.0](https://github.com/GoogleCloudPlatform/opentelemetry-operations-js/releases/tag/v0.4.0)

## Update to latest locally

Use `git fetch` and `git checkout origin/main` to ensure you’re on the latest commit. Make sure
you have no unstaged changes. Ideally, also use `git clean -dfx` to remove all ignored and
untracked files. Finally, run `npm install` to get local development tools like lerna.

## Create a new branch

Create a new branch from the current commit for the release proposal PR.

## Use Lerna to prepare each package for release

You can generally rely on lerna's [conventional
commits](https://www.conventionalcommits.org/en/v1.0.0/) support to correctly
choose the next version number for each package when releasing.

Bump the package versions based on conventional commits with:

```bash
npx lerna version \
  --no-private \
  --conventional-commits \
  --no-push \
  --no-git-tag-version
```

Alternatively, bump major/minor/patch with

```bash
npx lerna version \
  minor \
  --no-private \
  --no-push \
  --no-git-tag-version
```

Be sure to check the lerna's output when it prompts if everything is correct,
making sure the bumped versions are what you expected. In the event that they
are not, re-run the command without `--conventional-commits` or `minor`
command and lerna will interactively ask you to input the correct bumps for
each individual package. You may need to do this when first releasing a 0.X
package as 1.0.0.

## Run `npm install && npm run compile && npm run update-snapshot-tests`

Don't forget this step! This will build everything, and regenerate the `src/version.ts` files
in each subpackage. Updating the version files will actually change the user agent string the
exporters use, so you will need to `update-snapshot-tests` to update snapshot/golden tests with
the new expected user agent. The user agent should be the **only** change to the snapshots.

## Create a new commit

Create a new commit with the title: `chore: X release proposal` where `X` is one
or more of the released package names and versions e.g. `chore: trace-exporter
1.0.0 release proposal`. Since each package is versioned independently in the
monorepo and you may be releasing more than one of them, it is hard to give
exact guidance here.

## Create a Draft GitHub Release

On [GitHub
Releases](https://github.com/GoogleCloudPlatform/opentelemetry-operations-js/releases),
start creating a release named with the [`X`](#create-a-new-commit) portion of
the release proposal PR's name. Generate a description for the release by
clicking the "Auto-generate release notes" button (feel free to edit it with
more details).

Save it as a draft–don’t publish it yet. Set the release to create a new tag
which is snake-cased version of `X` from above. This won't create a tag until
you publish.

## Create a new PR

Push the branch to GitHub and create a new PR with that exact name. You can use
Github CLI to do this easily with `gh pr create -f`. The commit body should just
be a link to the *draft* release created
[above](#create-a-draft-github-release). Someone who can access draft notes
should approve it, looking in particular for test passing, and whether the draft
notes are satisfactory.

## Merge and pull

Once approved, merge the PR, and pull the changes locally. Ensure that `HEAD` is
pointing at the commit for the merged release proposal PR. To make sure
everything is clean for the release, once again run:

```bash
git clean -dfx
npm install
```

## Publish all packages

Publish the packages via Google's **OSS Exit Gate** (replacing Wombat Dressing
Room).

### Option 1: GitHub Actions with OIDC (recommended)

Trigger the **Release npm packages** workflow (`.github/workflows/release.yml`)
from the **Actions** tab on `main` (`workflow_dispatch`). The workflow
authenticates to OSS Exit Gate using GitHub Actions OIDC (Workload Identity
Federation) — no local `gcloud auth login` or stored npm tokens are required.

1. Run once with `dry_run: true` (the default) to verify package detection,
   compilation, tests, and tarball packing.
2. Re-run with `dry_run: false` and the target `npm_tag` (`latest`, `next`, or
   `beta`) to stage the unpublished packages to Artifact Registry and trigger
   publication to npm via OSS Exit Gate.

### Option 2: Manual local release

Alternatively, you can publish from a local checkout using an account
authorized as a builder/triggerer for `otel-operations-js/npm`:

```bash
gcloud auth login
```

Preview which unpublished package versions will be staged (optional):

```bash
bash scripts/publish-exit-gate.sh --dry-run
```

Build, stage the unpublished packages to Artifact Registry
(`https://us-npm.pkg.dev/oss-exit-gate-prod/otel-operations-js--npm/`), and
upload the release manifest to GCS to trigger publication to npm:

```bash
bash scripts/publish-exit-gate.sh
```

## Create tags for each package

To make the monorepo easier to navigate, we create an individual tag for each
released package version. To create the tags, run:

```bash
npm run create-release-tags
```

This script will also output a command to push the tags to origin, which you
should run when you're confident everything is correct.

## Publish the GitHub Release

Publish the GitHub release, ensuring that the tag points to the newly landed
commit corresponding to release proposal.
