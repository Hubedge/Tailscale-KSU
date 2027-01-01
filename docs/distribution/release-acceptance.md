# Releasing

The tag workflow builds and verifies packages, then prepares a draft GitHub
release. The maintainer reviews that specific release and clicks **Publish
release** to approve distribution. This applies to stable and prerelease tags.

## Versioning

Choose the version in [`module.prop`](../../module.prop) before building a
package for flashing or publication. All architecture variants of the same
build share both fields.

- For a test build, append `-beta.N` to the intended stable `version`. Start at
  `-beta.1` and increment `N` for each changed test build. Local testing
  requires no tag or GitHub release.
- For the stable release, use the intended `X.Y.Z` without the suffix.
- Increase `versionCode` strictly across all test builds issued for flashing
  and all releases, including the transition from the last beta to stable.
  The [installer](../../scripts/activate-runtime.sh) rejects a different
  runtime bundle at the same or a lower code. Rebuilding or reinstalling the
  identical bundle keeps both fields unchanged.

For example, two test builds and their stable release could use these values.

| Build | `version` | `versionCode` |
| --- | --- | --- |
| First test | `2.1.8-beta.1` | `20100008` |
| Revised test | `2.1.8-beta.2` | `20100009` |
| Stable | `2.1.8` | `20100010` |

## Prepare a version

Limit compatibility claims to the exact artifacts and devices tested.

1. Confirm both fields follow the [versioning rules](#versioning).
2. Review [`CHANGELOG.txt`](../../CHANGELOG.txt). For a prerelease, keep the
   changes under `Unreleased`. For a stable release, finalize the notes under
   `vX.Y.Z` matching the tag and start a fresh `Unreleased` section above it.
3. Run the checks and build packages described in
   [development](../development.md#tests-and-builds). Review the exact candidate
   ZIPs before publication.
4. Obtain maintainer acceptance for the exact tested version. Install the
   candidate on a device when device validation is part of the release claim;
   record the observed results. Reboot tests require explicit authorization.

## Tag and publish

Commit the prepared source on `main`. Push that commit and tag it with `v`
followed by the exact version from the committed `module.prop`.

```sh
tag="v$(git show HEAD:module.prop | sed -n 's/^version=//p')"
git push origin main && git tag "$tag" && git push origin "$tag"
```

The tag workflow runs the checks, builds universal, ARM, and ARM64 packages in
`dist/` on the GitHub Actions Ubuntu runner, and verifies reproducible bytes.
It uploads each ZIP as a separate workflow artifact so each variant can be
downloaded individually. The preparation job downloads those
verified artifacts into its own `dist/`, checks their provenance, uploads them
to a draft, and verifies their digests. The preparation job uses the
`source-release` environment; any protection rules configured there apply.

Open the draft on the GitHub Releases page after **Prepare Verified Source
Release** succeeds. Review the three ZIPs. The workflow copies the entire
`CHANGELOG.txt` into the draft. Edit the body to cover only this release,
including any upgrade steps and known limitations. Retries preserve those
edits. Complete any remaining acceptance checks against these exact assets
before publishing.

Confirm that stable releases are marked as the latest release and prerelease
tags such as `v2.2.0-beta.1` are marked as prereleases. Click **Publish release**
when ready. This action replaces the former `STABLE_RELEASE_APPROVED` variable,
which can be removed from repository settings.

Publication triggers **Verify Published Source Release**, which checks the
published state, prerelease status, immutability, asset digests, and GitHub asset
attestations. Check that this workflow succeeds. These checks occur after the
release becomes public; they do not delay KernelSU synchronization. Release notes
remain editable after publication; immutable tags and assets cannot be changed.

To resume failed draft preparation, run **Prepare Verified Source Release** with
the original tag and successful build run ID. It checks existing assets before
uploading only missing files to a draft, and leaves a complete published release
unchanged. It fails on conflicting assets rather than replacing them. Build
artifacts expire after 14 days; if needed, rerun the original tag build to obtain
a new successful run ID for the same commit.

To retry publication verification, rerun the failed workflow or run **Verify
Published Source Release** with the published tag. Do not move a published tag
or replace its assets. A corrected package needs a new version and higher
`versionCode`.

## One-time repository and catalog setup

KernelSU Modules reads releases directly from the public source repository.
For `Hubedge/Tailscale-KSU`, enable release immutability before publishing.
The workflow can verify this setting with `SOURCE_RELEASE_READ_TOKEN`, or an
administrator can confirm it with `SOURCE_IMMUTABILITY_CONFIRMED=true`.

Install the KernelSU Modules GitHub App for the repository and commit
`module.yaml` to the default branch. Its `release.assetPattern` selects the
universal ZIP; architecture-specific packages remain available on GitHub.

Publish an accepted stable draft using the procedure above,
then pass Precheck and Submit in the
[KernelSU Developer Portal](https://developers.kernelsu.org/docs/getting-started).
The submitting GitHub account must be at least one year old. Initial listing
requires review. After listing, new eligible stable releases and the manager's
catalog-hosted update feed synchronize automatically; no repeat submission is
needed. Prereleases are recorded but are not offered as stable updates.

The catalog-hosted update feed becomes available after listing with a valid
stable release. No separate distribution repository or store write token is
needed. Repository administration, App installation, and Portal submission
require the maintainer's GitHub account.
