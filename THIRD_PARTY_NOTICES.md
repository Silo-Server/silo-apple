# Third-Party Notices and Media Binary Provenance

This file describes third-party code shipped by the installable Silo Apple
applications. Build and release tools that do not ship in an application
bundle are outside its scope. Complete license texts are committed under
`iosApp/Resources/OpenSourceLicenses/`. The shared resource source configures
them for the iOS, tvOS, and macOS applications, with a local reader under
Settings > About > Acknowledgements. That reader opens with Silo's own AGPL
notice, `LICENSE`, and `APPSTORE-EXCEPTION.md`, and links the build's source
archive when a release lane stamped one (`SiloSourceURL`). Generated-project
and built-bundle verification is still required.

The authoritative dependency lock is
`iosApp/Silo.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.

## Shipped package products

| Component | Exact revision | Shipped form | License |
| --- | --- | --- | --- |
| AetherEngine 7.82.0 and upstream `main` through `9f61a88a` + Silo subtitle, HLS authorization and playback recovery patches, every optional component off | `1900f33bc7d5786b11a8a05dd8008944eae5a1cc` | Swift package target linked into each host app | LGPL-3.0-only with AetherEngine's Apple Store / DRM exception |
| FFmpegBuild 4.1.4 | `1a76a7b839aaf3c1ae226e081c789767b8008084` | Nine separately embedded dynamic frameworks | See the component table below |
| LibDovi 2.2.0 | `caff700968700467c089a3f38c8b4180620518b5` | Static `Dovi.xcframework` linked through AetherEngine | MIT packaging; embedded libdovi is MIT |
| Nuke and NukeUI 13.2.3 | `9e37a277bdb527bf3ae71156ded1423f495f5168` | Swift package targets linked into each host app | MIT |
| Silo Direct 0.1.0 | `59da316819d69d5604f9aa3537d8e168a5d11d9d` | Swift package targets and the static `SiloDirectC.xcframework` (a Go library) linked into each host app | BSD-3-Clause; the Go runtime and Go modules it links are listed in `SiloDirect-Third-Party-Notices.txt` |

SwiftPM also resolves SMBClient 0.3.1 because AetherEngine publishes an
optional `AetherEngineSMB` product. Silo depends only on the `AetherEngine`
product. `AetherEngineSMB` and SMBClient are not linked or copied into Silo's
app targets, so SMBClient is not a shipped component and its notice is not
included here.

## AetherEngine

Copyright (C) 2026 Vincent Herbst.

AetherEngine is licensed under GNU LGPL version 3 with its upstream Apple
Store / DRM exception. Silo builds a published fork revision: upstream release
`7.82.0` and upstream `main` through commit `9f61a88a`, plus Silo patches for complete native subtitle
renditions, source timing after a media reanchor, ASS subtitle routing, refreshable
authorization for native HLS, sidecar subtitles and font bundles, audio-switch
tracking and dynamic range reporting. The fork also includes the upstream
fix for zero duration ASS and SSA events from `9ed9577c`. Silo also preserves
PGS contrast on white backgrounds, keeps long text cues across seeks
and assigns distinct names to native HLS subtitle tracks. The fork also
updates decoder selection, startup, buffering, seeking and frame timing.

Upstream offers five optional components that may require additional patent
licenses. Silo disables all five by default, including `TrueHDObjectAudio`,
`DTSXObjectAudio`, `DualLayerDolbyVision`, `DolbyVisionStillReshaping` and
`DolbyVisionFelCurves`. Silo does not link LibTrueHD.
TrueHD Atmos and DTS:X play through the channel bridge, and the
TrueHD Atmos and DTS:X Playback setting is hidden. A unit test
(`AetherOptionalComponentsTests`) fails if any of them is built in. Raw ASS events stay on the
primary local overlay; secondary subtitles, secondary sidecars included, and software
PiP receive normalized text, and packaged HLS retains
its native text rendition for PiP and AirPlay. These modifications are
published under the LGPL at the exact source revision below. The bundled
acknowledgements include AetherEngine's complete license and exception plus
the GNU GPL version 3 text incorporated by LGPLv3.

- Exact source: <https://github.com/Silo-Server/AetherEngine/tree/1900f33bc7d5786b11a8a05dd8008944eae5a1cc>
  (engine pull requests: <https://github.com/Silo-Server/AetherEngine/pull/2>,
  <https://github.com/Silo-Server/AetherEngine/pull/6>,
  <https://github.com/Silo-Server/AetherEngine/pull/15>,
  <https://github.com/Silo-Server/AetherEngine/pull/16>,
  <https://github.com/Silo-Server/AetherEngine/pull/17>,
  <https://github.com/Silo-Server/AetherEngine/pull/18>,
  <https://github.com/Silo-Server/AetherEngine/pull/20>,
  <https://github.com/Silo-Server/AetherEngine/pull/21>,
  <https://github.com/Silo-Server/AetherEngine/pull/22>,
  <https://github.com/Silo-Server/AetherEngine/pull/23>,
  <https://github.com/Silo-Server/AetherEngine/pull/24>,
  <https://github.com/Silo-Server/AetherEngine/pull/25>,
  <https://github.com/Silo-Server/AetherEngine/pull/26>,
  <https://github.com/Silo-Server/AetherEngine/pull/27>,
  <https://github.com/Silo-Server/AetherEngine/pull/30>,
  <https://github.com/Silo-Server/AetherEngine/pull/31>,
  <https://github.com/Silo-Server/AetherEngine/pull/32>,
  <https://github.com/Silo-Server/AetherEngine/pull/33>,
  <https://github.com/Silo-Server/AetherEngine/pull/34>,
  <https://github.com/Silo-Server/AetherEngine/pull/35>,
  <https://github.com/Silo-Server/AetherEngine/pull/36>,
  <https://github.com/Silo-Server/AetherEngine/pull/37>,
  <https://github.com/Silo-Server/AetherEngine/pull/38>,
  <https://github.com/Silo-Server/AetherEngine/pull/39>,
  <https://github.com/Silo-Server/AetherEngine/pull/40>,
  <https://github.com/Silo-Server/AetherEngine/pull/41>,
  <https://github.com/Silo-Server/AetherEngine/pull/42>,
  <https://github.com/Silo-Server/AetherEngine/pull/43>)
- Upstream base: <https://github.com/superuser404notfound/AetherEngine/tree/9f61a88afb1e87543cc8d7cab4e8b39397266d19>
- Rebuild input: `Package.swift` and the source tree at that revision
- Bundled texts: `AetherEngine-LGPL-3.0-App-Store-Exception.txt`,
  `GPL-3.0.txt`

The exception permits Apple App Store and TestFlight distribution despite
store signing, DRM, and relinking restrictions. It does not waive source-code
obligations: the exact-revision link above must stay current for each release,
and any downstream modifications must be published under the LGPL. The exact
source revision linked above is that publication; keep it public for as long
as builds that link this revision are distributed.

### Anime4K

AetherEngine includes the weights for Anime4K's Upscale CNN x2 (S) and
Restore CNN (S) in its Metal shaders, even when the player uses another
scaler. The app bundles bloc97's MIT notice in `Anime4K-MIT.txt`.

- [Anime4K source](https://github.com/bloc97/Anime4K/tree/7684e9586f8dcc738af08a1cdceb024cc184f426)
- [Generated shaders and license](https://github.com/Silo-Server/AetherEngine/blob/1900f33bc7d5786b11a8a05dd8008944eae5a1cc/Sources/AetherEngine/Video/Metal/LineArtShaderSource.swift)

## FFmpegBuild and its component libraries

AetherEngine's `AetherEngine` product depends on FFmpegBuild's umbrella
product. The resolved FFmpegBuild manifest links all of these as separate
dynamic frameworks:

| Frameworks | Upstream input | License |
| --- | --- | --- |
| AetherLibavcodec, AetherLibavformat, AetherLibavutil, AetherLibswresample, AetherLibswscale, AetherLibavfilter | FFmpeg `n9.1` (currently `74e4393595cf2b5857f0da925c4e0dd74ea306e5`) | LGPL-2.1-or-later |
| AetherLibdav1d | dav1d `1.5.5` (currently `6c7bee685677fd997a431302be4fea8ea4017606`) | BSD-2-Clause |
| AetherLibzimg | zimg `release-3.0.6` (currently `f819b14e8f39d1282400b0d9543e8ef73c1b2bbd`) | WTFPL-2.0 |
| AetherLibzvbi | libzvbi `v0.2.46` (currently `34bb6f660c5c1bacd4a66cc7b22311e4ca3c1ab5`) | LGPL-2.0-or-later, conveyed under LGPL-2.1; `src/ure.c` is MIT |

FFmpegBuild 4.1.4 builds FFmpeg `n9.1` as shared libraries without enabling
GPL, version 3 or nonfree components. The arm64 patches apply FFmpeg’s LGPL
header corrections for [AC-3](https://github.com/FFmpeg/FFmpeg/commit/6fa44faf5d)
and [CRC](https://github.com/FFmpeg/FFmpeg/commit/2f2d6f21eb194ff127344c3b0d038f5069182cfa).
The build also removes three GPL source files from libzvbi (`packet-830.c`,
`pdc.c` and `exp-vtx.c`) and supplies the replacement stubs.

The pinned `build.sh` and `patches/` supply the rebuild recipe, including
the changes for DTS:X heights, Matroska seeking and VideoToolbox filters.
`BUILD-INFO.txt` records the upstream revisions in the table, the recipe
and patch hashes, the toolchain, the configure options and the binary
hashes. It records repository HEAD `739c70a8` at build time. Use the
packaging revision below to retrieve the published binaries and build
record.

- Exact packaging source and rebuild script:
  <https://github.com/superuser404notfound/FFmpegBuild/tree/1a76a7b839aaf3c1ae226e081c789767b8008084>
- Current upstream tag resolutions:
  [FFmpeg](https://github.com/FFmpeg/FFmpeg/tree/74e4393595cf2b5857f0da925c4e0dd74ea306e5),
  [dav1d](https://code.videolan.org/videolan/dav1d/-/tree/6c7bee685677fd997a431302be4fea8ea4017606),
  [zimg](https://github.com/sekrit-twc/zimg/tree/f819b14e8f39d1282400b0d9543e8ef73c1b2bbd),
  and [libzvbi](https://github.com/zapping-vbi/zvbi/tree/34bb6f660c5c1bacd4a66cc7b22311e4ca3c1ab5)
- Bundled texts: `FFmpegBuild-LGPL-2.1.txt`,
  `dav1d-BSD-2-Clause.txt`, `zimg-WTFPL.txt`, `libzvbi-ure-MIT.txt`

Verify the framework inventory and license configuration against each release archive.

## LibDovi and libdovi

LibDovi's packaging and rebuild script are MIT licensed, Copyright (c) 2026
Vincent Herbst. Its `Dovi.xcframework` contains the static `dolby_vision`
3.4.0 crate built from dovi_tool tag `libdovi-3.4.0`, exact upstream revision
`d1abe0e27ff2c7ab3339614d06db9f8a058af6b2`, under the MIT license,
Copyright (c) 2026 quietvoid.

LibDovi 2.2.0 applies the patches in its `patches/` directory to that tag
to add a polynomial mapping function to the C API. Preserve those patches
with the crate source when rebuilding the static library.
LibDovi's packaging `LICENSE` describes the embedded crate as dual MIT or
Apache-2.0, but the exact `libdovi-3.4.0` source's `LICENSE` and Cargo manifest
declare MIT. The bundled files reproduce the packaging license unmodified and
also include quietvoid's controlling MIT text; this notice uses MIT for the
embedded crate.

- Exact packaging source and rebuild script:
  <https://github.com/superuser404notfound/LibDovi/tree/caff700968700467c089a3f38c8b4180620518b5>
- Exact embedded crate source:
  <https://github.com/quietvoid/dovi_tool/tree/d1abe0e27ff2c7ab3339614d06db9f8a058af6b2/dolby_vision>
- Bundled texts: `LibDovi-Packaging-MIT.txt`, `libdovi-MIT.txt`

## Nuke and NukeUI

Nuke and NukeUI are distributed under the MIT license, Copyright (c)
2015-2026 Alexander Grebenyuk.

- Exact source:
  <https://github.com/kean/Nuke/tree/9e37a277bdb527bf3ae71156ded1423f495f5168>
- Bundled text: `Nuke-MIT.txt`

## Silo Direct

Silo Direct is distributed under the BSD-3-Clause license, Copyright (c) 2026,
Silo Media L.L.C. and contributors. Its Swift package carries
`SiloDirectC.xcframework`, a static Go library that SwiftPM fetches from the
0.1.0 release by URL and checksum. The release was built from commit
`4245db2a9ac7b8da4e2631b9e569c9b18c9aee4d`; the tagged commit adds only the
root `Package.swift`.

The library links the Go runtime and Go modules, among them its engine
`github.com/darthShadow/shunpike` v0.2.2 and patched forks of quic-go and
Tailscale. The release's notices list 26 modules for its Apple and Android
libraries together. Each is under a BSD, MIT, ISC or Apache-2.0 license; none
asks for its source to be offered. Their license and notice texts are bundled
as the release ships them.

- Exact source and rebuild script (`scripts/build-xcframework.sh`; `go.mod`
  and `go.sum` pin every module by version and checksum, and name Go 1.27.5 as
  the least toolchain):
  <https://github.com/Silo-Server/silo-direct/tree/59da316819d69d5604f9aa3537d8e168a5d11d9d>
- Bundled texts: `SiloDirect-BSD-3-Clause.txt`,
  `SiloDirect-Third-Party-Notices.txt`

## ThumbHash decoder

Silo includes an adapted copy of the ThumbHash Swift decoder, distributed
under the MIT license, Copyright (c) 2023 Evan Wallace. Only the image decode
path is retained; Silo adds bounds validation, cross-platform image creation,
and a bounded asynchronous cache around the reference algorithm.

- Exact source:
  <https://github.com/evanw/thumbhash/tree/a652ce6ed691242f459f468f0a8756cda3b90a82>
- Bundled text: `ThumbHash-MIT.txt`

## Runtime attributions

These services are not shipped in the app bundle, but the app shows their
data or artwork. Settings > About > Acknowledgements lists each one from
`ThirdPartyCredits.swift`; add an entry there when the app starts showing
another service.

- TMDB: rating badges and Requests artwork come from TMDB. Its API terms
  require the TMDB logo and the notice "This application uses TMDB and the
  TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB."
  in an About or Credits section. The logo's provenance is in
  `iosApp/iosApp/ThirdPartyLogos.xcassets/README.md`.

## Release checklist

The dynamically embedded FFmpeg libraries and the statically linked SwiftLibass
libraries use different rebuild paths. Before App Store, TestFlight, or other
external distribution:

1. verify the release archive embeds the FFmpegBuild libraries as separate
   dynamic frameworks and does not merge or statically link them into the app
   binary;
2. confirm the revisions in this file and in the bundled acknowledgements
   match what the release actually resolves in `Package.resolved`;
3. if AetherEngine or any LGPL component was modified, publish the modified
   source under its license before shipping;
4. publish the matching `Silo-source-<app-commit>.tar.gz` archive, with the app
   source, pinned Swift packages, SwiftLibass dependency sources, revision manifest,
   and rebuild instructions, before distributing a binary that links SwiftLibass.

## Local ASS rendering

Silo uses SwiftLibass 1.5.0 (MIT) for libass bindings. The app composites
the subtitle images locally on all three Apple platforms.
The native libraries are libass 0.17.3 (ISC), Fontconfig 2.15.0, FreeType 2.13.2
(FreeType License), FriBidi 1.0.14 (LGPL-2.1-or-later), HarfBuzz 8.5.0, and
libpng 1.6.43. Their full notices are bundled in `OpenSourceLicenses/`.
This product uses the FreeType project.

The native XCFrameworks contain static `.a` libraries and headers. Silo links
the libraries without embedding subtitle framework wrappers or generated stubs.

- SwiftLibass source and binary artifacts: <https://github.com/mihai8804858/swift-libass/tree/59ebafb826f1909c018bc1df10e16af3dc3ea1b7>
- Rebuild entry point: `build-libraries.sh` at that revision.
- The test-only `SiloASSFixture.ttf` is an original rectangular glyph
  generated by `iosApp/Tests/Fixtures/ASS/generate-font.py`; it is not shipped
  in the application.

### Source-based relinking

FriBidi is statically linked. LGPL 2.1 section 6(a) allows the work that uses
the library to be supplied as source code or object code so a recipient can
modify the library and relink the application. Silo uses the source-code path;
the app is distributed under the repository's AGPL license.

The TestFlight and sideload workflows publish a source archive to GitHub
Releases before their binary jobs run. TestFlight builds attach it to their
`vX.Y.Z-beta.B` prerelease and include its URL in the build's What to Test
notes; sideload builds attach it to their `v<version>-build.<run>` release.
Earlier TestFlight builds published it under `source-<app-commit>`.
External local TestFlight uploads require `SILO_RELEASE_SOURCE_URL` to point
to the matching published archive. Other distribution channels must publish
these materials and provide their location alongside the binary as well.

`scripts/ci/package-release-source.py` captures the committed app tree and
every resolved Swift package, plus immutable snapshots of SwiftLibass's six
native libraries recorded in `scripts/ci/swift-libass-sources.json`. The archive
includes a pinned ffmpeg-kit builder and a local build entry point that skips
its destructive checkout step, preserving a recipient's edits. `REBUILD.md`
explains how to build and relink through local package overrides. Signing
credentials and untracked configuration are excluded. `revisions.json` records
source revisions and checksums.

SwiftLibass's upstream script clones an unpinned ffmpeg-kit branch. The builder
and native source tags recorded here match its documented prebuilt versions;
upstream does not publish a manifest establishing byte-for-byte provenance of
those prebuilt libraries. The supplied rebuild inputs are pinned independently.
