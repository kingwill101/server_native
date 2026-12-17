# Publishing server_native

The [Firehose workflow](../.github/workflows/publish.yaml) validates the package
version, changelog, and publish dry run on pull requests to `main`. Pushing a
package version tag invokes publishing through GitHub OIDC, without a stored
pub.dev credential.

## One-time pub.dev setup

In the [package admin settings](https://pub.dev/packages/server_native/admin),
enable automated publishing from GitHub Actions:

- Repository: `kingwill101/server_native`
- Tag pattern: `server_native-v{{version}}`
- No GitHub environment is configured by this workflow.

See [Dart automated publishing](https://dart.dev/tools/pub/automated-publishing)
for the pub.dev configuration instructions. A package administrator must finish
this setup before the first tag-triggered publish.

## Release order

1. Update `pubspec.yaml` and the matching `CHANGELOG.md` entry.
2. For native changes, rebuild the bundled libraries and commit them:

   ```sh
   dart run native_prebuilt bundle
   ```

   This compiles `zig/` for linux-x64 and linux-arm64 (cross-compiled
   with Zig) into `binary/<target>/libserver_native_zig.so`, which ship
   inside the pub package. For documentation-only updates, retain the
   existing binaries.
3. Commit the rebuilt `binary/` artifacts with the change. Verify
   execution from an extracted package without Zig, including a
   `dart build cli` bundle (note: `dart compile exe` does not run build
   hooks and cannot embed the native asset).
4. Wait for the release PR checks, including Firehose validation, and merge.
5. Tag the merged release commit and push the tag. For this prerelease:

   ```sh
   git tag server_native-v1.0.0-dev.1 <merged-release-commit>
   git push origin server_native-v1.0.0-dev.1
   ```

**Pushing the package tag publishes to pub.dev.** Firehose checks that the tag,
pubspec, and changelog versions agree before running `dart pub publish --force`.
Its current implementation supports explicit prerelease tags such as
`server_native-v1.0.0-dev.1`.

After publication, keep the bundled binaries immutable. Runtime or binary
changes require a new package version with rebuilt `binary/` artifacts.
