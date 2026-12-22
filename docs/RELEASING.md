# Releasing LeafLink

Merging a release pull request into `main` publishes the release. GitHub Actions builds the app, tags the commit, writes the notes and uploads the ZIP. A direct push cannot publish a release. Use a merge or squash commit for the release PR.

## With each change

Add a line to the Unreleased section of all three languages in [CHANGELOG.md](../CHANGELOG.md) when users will notice the change. These lines become the release notes.

## Make a release

1. Prepare it on a new branch from the latest `main`:

   ```bash
   git switch -c release/v2.2.1 origin/main
   python3 scripts/prepare_release.py prepare --bump patch   # or minor, major
   python3 scripts/prepare_release.py notes                  # read the notes
   ```

   This updates the version and build number in `mac/Info.plist` and moves the Unreleased lines under the new version in `CHANGELOG.md`. Commit both files. The branch name is only a convention.

2. Open a pull request and merge it when its checks pass.
3. When the macOS workflow passes on `main`, the [Release workflow](../.github/workflows/release.yml) publishes `LeafLink-X.Y.Z-macOS-universal.zip` with its SHA-256. Wait for it before you merge another release pull request.

**The first release** uses the version already in `mac/Info.plist` (2.2.0). Run `prepare --bump none` on `release/v2.2.0`.

## Test or retry

- **Dry run:** Actions → Release → Run workflow with `dry_run` checked builds the latest `main` and keeps the ZIP and notes as an artifact. Nothing is published. Do this after changing the workflow or the build scripts.
- If the tag already has a draft, review its notes and assets first. The workflow will stop and leave it intact.
- **Retry:** run the workflow without `dry_run`, or wait for the next passing run on `main`. If the macOS workflow failed on the release commit, re-run that first. If the code is at fault, fix it and release the next version.
- **GitHub refuses to create the tag** ("Resource not accessible by integration"): this can happen when workflow files changed on `main` after the release commit. Push the tag for the commit shown in the `check` job yourself, then retry.
- **Local package:** `bash mac/package.sh` writes the same ZIP to `build/release/`.

## Signing

Releases are ad hoc signed, like local builds, and need no certificate or secret. They are not notarized, so users must click **Open Anyway** for each version, and macOS may ask for folder access again after an update. Avoiding this requires an Apple Developer ID certificate and a notarization step in `mac/package.sh`.
