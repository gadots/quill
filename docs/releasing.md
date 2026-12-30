# Releasing quill

A release is one click on GitHub. Everything else is automatic:
`.github/workflows/release.yml` builds the universal binary and Quill.app,
checks both, and attaches `Quill-macos.zip` (the app),
`quill-macos.tar.gz` and `quill-macos.tar.gz.sha256` to the release. The
README links to the zip and `scripts/install` downloads the other two.

## Before

1. `CHANGELOG.md` has a section for the new version (e.g. `## 0.1.0`) with
   what changed, merged on `master`.
2. The latest `ci` run on `master` passed, or you accept that it didn't run
   (GitHub's Macs are often short).

## Publish

On https://github.com/gadots/quill/releases/new:

| Field | Value |
|---|---|
| Choose a tag | type the new tag, e.g. `v0.1.0`, and pick **Create new tag: v0.1.0 on publish**. Lowercase `v`, three numbers. |
| Target | `master` |
| Release title | `quill 0.1.0` |
| Description | the version's section from `CHANGELOG.md` |
| Set as the latest release | ticked |

Click **Publish release**. Leave "Set as a pre-release" unticked: the install
script installs the *latest* release, and GitHub never counts a pre-release
as latest.

Don't upload any file by hand: the workflow attaches them.

## After

- Actions → **release** shows the build. It usually takes 15–25 minutes,
  longer if GitHub has no Mac free; `ci-retry` re-runs a dropped build by
  itself, for up to about two and a half hours.
- When it's green, the release lists `Quill-macos.zip`, `quill-macos.tar.gz` and its `.sha256`,
  and the workflow has already installed it once from GitHub with
  `scripts/install` to prove the download works.
- If the tag was wrong (capital `V`, missing number), the workflow fails on
  its first step and says so. Delete the release and its tag, then publish
  again with a correct tag.

- Update the Homebrew formula in a PR: in `Formula/quill.rb` set `url` and
  `version` to the new tag and `sha256` to the value in the release's
  `quill-macos.tar.gz.sha256`. The `homebrew` workflow installs it from a
  tap and runs its test.

## Build without releasing

Actions → **release** → **Run workflow** on any branch builds and checks
the same files and keeps them as a run artifact. No release is touched.
