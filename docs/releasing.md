# Prepare a standalone release

## Public repository

Use a new public repository with a reviewed, history-free initial tree. Never push the development repository’s existing history. Confirm the owner, repository name, tap, license and distribution credentials before publishing.

Run `python3 -B tools/check-hygiene.py --export build/public-preview` to create a new local review copy. The check inspects every non-ignored working file, including new files, so review every file before publication. The [export attributes](../.gitattributes) omit generated qualification receipts and sibling-checkout drift checks from `git archive` exports. For a committed snapshot, extract `git archive HEAD` into a new directory. Do not copy the private `.git` directory. Run the [standalone checks](../CONTRIBUTING.md) again from a clean, independent checkout.

## Build and verify

Use an explicit version without the leading `v` for `prepare-build.py`. Keep the version and generated source hash consistent in the release commit. The tag workflow stages the selected version outside the checkout and builds an ad-hoc signed universal package. Example for a local rehearsal in a clean checkout, using the `Kilbex/MemoPier` slug:

```sh
MEMOPIER_REPOSITORY=Kilbex/MemoPier sh tools/package-release.sh 0.4.0
cd build/release
shasum -a 256 -c SHA256SUMS.txt
tar -xzf memopier-0.4.0-macos-universal.tar.gz
./memopier-0.4.0-macos-universal/bin/memopier verify-resources
./memopier-0.4.0-macos-universal/bin/memopier demo --json
```

The source archive carries a source-hash receipt. Inspect both Mach-O slices, the bundle manifest, notices and signatures. For Developer ID distribution, supply `MEMOPIER_SIGN_IDENTITY` and `MEMOPIER_NOTARY_PROFILE` on a provisioned Mac. Verify notarization before advertising it. Never commit credentials or publish a dirty rehearsal build.

The `v*` workflow prepares a **draft** release with an archive, source, bottle, rendered formula and checksums. Review the draft, platform requirements, signature status and community callout. Verify the generated formula against the actual release URLs and hashes, then place it in `Formula/memopier.rb` in the chosen tap. Test both bottle and source installs on fresh Macs. Refresh the downstream Herdway pin separately in its own reviewed release process.
