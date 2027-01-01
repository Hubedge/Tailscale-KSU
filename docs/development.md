# Development

## Tests and builds

Run the Python runtime, install, package, and release tests from the repository
root with [uv](https://docs.astral.sh/uv/getting-started/installation/):

```sh
uv run --locked pytest -n 4
```

uv selects Python from `.python-version`, downloads it if needed, and creates
`.venv` with the development dependencies pinned in `uv.lock`. CI runs the same
command; `--locked` fails if the lockfile needs updating. After deliberately
changing dependencies in `pyproject.toml`, run `uv lock` and commit both files.

The full suite runs on four pytest-xdist workers. Runtime tests use separate
temporary state directories and ephemeral ports; keep new fixtures isolated so
they can run concurrently. Use `uv run --locked pytest` for serial debugging.
Pytest runs quietly by default and captures test output. Use
`uv run --locked pytest -vv` for individual test names, `-s` for live output, or
a test path or `-k EXPRESSION` to select cases. Use plain assertions, fixtures for
setup and cleanup, and parametrization for independent cases when adding Python
tests.

Run frontend checks and rebuild the committed WebUI:

```sh
cd webroot-src
npm ci
npm run typecheck
npm test
npm run build
npm run test:browser
cd ..
```

For local verification and CI, keep the version fields in `module.prop`
unchanged. Use a temporary output directory for local checks if `dist/`
already contains a ZIP you want to keep. Before building a test ZIP for
flashing or preparing a release, follow the
[versioning rules](distribution/release-acceptance.md#versioning).

These commands build all three packages and verify the universal ZIP.

```sh
sh scripts/build-release.sh --output dist
python3 scripts/verify-package.py --zip dist/Tailscale-KSU-vVERSION.zip --arch all
```

Use the exact generated ZIP name and matching architecture (`all`, `arm`, or
`arm64`). The build and verification scripts need only standard-library Python;
uv manages the test environment. Runtime and lifecycle behavior tests need Linux
or WSL; Windows-only unit runs skip those cases. CI also checks shell syntax,
ShellCheck, browser behavior, all three package variants, and reproducible
package bytes.

The builder and ZIP verifier share the required files, path rules and file
modes in [package_layout.py](../scripts/package_layout.py). Update those rules
when adding or renaming a required file. The installer independently checks
the extracted files and each runtime generation against the bundle manifest.

## Binary dependencies

`files/binaries.json` pins upstream versions, download URLs, and archive hashes.
`files/manifest.sha256` pins the final payloads and `files/VERSION.txt`.
Executables are not stored in Git. The build fetches and verifies dependencies
into the ignored `.binary-cache/` directory; packages include binaries for
offline installation.

After a successful online build, build from verified cache without network:

```sh
sh scripts/build-release.sh --offline --output dist
```

Use `--cache-dir PATH` to choose a separate cache. For provenance, pin updates,
and cache recovery, see [binary dependencies](distribution/binary-dependencies.md).

## Documentation upkeep

Keep one `Unreleased` section at the top of [`CHANGELOG.txt`](../CHANGELOG.txt).
Describe the user-visible changes since the last stable release. Revise entries
as behavior evolves and remove superseded details. Keep upgrade instructions
that still matter to testers. Test builds share this section.

Record device results in a verification file only when the exact artifact,
evidence, and limitations are useful beyond the change itself.

## Distribution

See the [release guide](distribution/release-acceptance.md) for preparing
release notes, tagging, publication, and catalog submission.

KernelSU catalog metadata lives in `module.yaml`. Its asset pattern selects the
universal ZIP from releases that also contain architecture-specific packages.
Catalog metadata stays in the repository and is not included in module ZIPs.
Package verification checks ZIP limits, payload hashes, and installed bundle
manifests; draft preparation checks build provenance and release assets, and the
publication workflow verifies immutable release state and asset attestations.
Catalog listing and later synchronization use this repository's releases directly.
