# ReelMend release checklist

## What goes to a Mac user

Provide ReelMend.zip together with its matching source archive. The app
contains the converter, Core ML model, licenses, converter sources and build
recipe. Users can unzip it and copy the entire app into Applications. They
need an Apple silicon Mac running macOS 26 or later.

The standard local build is ad-hoc signed. It has no Developer ID or Apple
notarization ticket. Use your own signing and notarization setup for public
distribution. No signing credentials or account information ship here.

## Building and verifying

An Apple silicon Mac with Xcode is sufficient for the normal offline build.
The default build verifies the cached converter and source hashes. To compile
the converter from scratch, install Meson, Ninja and pkg-config for the build
host and use the second command below. Both paths use local files.

```sh
bash build.sh
REBUILD_FFMPEG=1 bash build.sh
```

The independent helper is built from the unmodified archives under
Vendor/FFmpeg. BUILD.txt and build-helper.sh describe the exact build.
Updating either dependency requires refreshing the archives, signatures,
SHA256SUMS, licenses, attribution and version references, then rebuilding
and refreshing the bundled cache. The following commands regenerate the cache after review.

```sh
mkdir -p Vendor/Prebuilt
bash Vendor/FFmpeg/build-helper.sh "$PWD/Vendor/Prebuilt/ffmpeg"
bash check-helper.sh "$PWD/Vendor/Prebuilt/ffmpeg"
(cd Vendor && shasum -a 256 Prebuilt/ffmpeg FFmpeg/SHA256SUMS FFmpeg/build-helper.sh > Prebuilt/SHA256SUMS)
```

## Prepare the source archive

Keep private recordings, references, reports and build products outside
the repository. Review the exact files and history before sharing them.
Create release archives from a reviewed commit in a clean checkout. From
the repository root, run

```sh
git status --short
git ls-tree -r --name-only HEAD
mkdir -p build
git archive --format=zip --prefix=ReelMend/ --output="build/ReelMend Source.zip" HEAD
bash Source/build.sh
```

Build from the same revision you archive. Include the root LICENSE and all
model, converter and attribution files. Check the extracted source archive
by building it offline. Inspect the app ZIP with `unzip -Z1 build/ReelMend.zip`
and confirm that the application contains only release resources.

## Public releases outside the Mac App Store

Run the following build commands from the Source directory. Use a local staging folder outside a sync provider. Set SIGN_IDENTITY to
your Developer ID Application identity. The build signs the helper before
the main bundle, uses the hardened runtime and requests a secure timestamp
for Developer ID builds. The release owner supplies their own signing identity.
The notary submission sends the application to Apple.

```sh
release=$(mktemp -d)
SIGN_IDENTITY="Developer ID Application: Publisher Name (TEAMID)" bash build.sh "$release"
xcrun notarytool submit "$release/ReelMend.zip" --keychain-profile "publisher-notary" --wait
```

Only after Apple reports Accepted, staple the ticket to the app, verify
the result and create a new ZIP including the ticket.

```sh
app="$release/ReelMend 1.9.2.app"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --strict --deep "$app"
spctl --assess --type execute --verbose "$app"
ditto -c -k --keepParent --sequesterRsrc "$app" "$release/ReelMend-public.zip"
```

Retain all notices and licenses. Publish the matching ReelMend Source.zip
alongside the app on the same download site. Include an attribution and
working source link on the download page. Suggested attribution follows.

> ReelMend is licensed under the GNU GPL, version 3 only. It includes [FFmpeg](https://ffmpeg.org/) under the [GNU Lesser
> General Public License v2.1 or later](https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html)
> and the BSD-licensed dav1d decoder. [Download the corresponding source](./ReelMend%20Source.zip).

Replace that link if the host uses a different filename. Confirm that the downloaded release opens on a second Mac before general distribution.

See [Apple notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
and [FFmpeg legal information](https://ffmpeg.org/legal.html).
