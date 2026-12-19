Silo Open-Source Acknowledgements
================================

This Silo build includes the components listed below. Their complete license
texts are bundled beside this file and are available from Settings > About >
Acknowledgements.

AetherEngine
  Revision: 16ee9d866a6dd48f7a171a23736936d9873db37a (upstream release
  7.82.0 and upstream main through commit 9f61a88a, plus Silo patches for
  subtitle renditions, source timing, primary ASS routing with normalized
  secondary/PiP text, refreshable authorization for native HLS, sidecar
  subtitles and fonts, truncated sidecar refetch, dense subtitle catch-up,
  audio-switch tracking, playback recovery, resuming forward-only
  sources, relayed media timing, faster cold starts, and route-driven
  dynamic-range state reporting, plus the upstream fix for zero duration
  ASS and SSA events from 9ed9577c)
  Silo also preserves PGS contrast on white backgrounds, keeps long text
  cues across seeks and assigns distinct names to HLS subtitles.
  License: GNU LGPL version 3 with the upstream Apple Store / DRM exception
  Source (modified, as built): https://github.com/Silo-Server/AetherEngine/tree/16ee9d866a6dd48f7a171a23736936d9873db37a
  Upstream base: https://github.com/superuser404notfound/AetherEngine/tree/9f61a88afb1e87543cc8d7cab4e8b39397266d19
  Rebuild: use Package.swift and the source tree at the Silo revision above.
  The default traits exclude TrueHD Atmos and DTS:X object rendering,
  Dolby Vision dual layer composition, still reshaping and FEL curves.
  LibTrueHD is not linked.

Anime4K
  AetherEngine's Metal shaders include the weights for Upscale CNN x2 (S)
  and Restore CNN (S).
  License: MIT, Copyright (c) 2019-2021 bloc97
  Source: https://github.com/bloc97/Anime4K/tree/7684e9586f8dcc738af08a1cdceb024cc184f426

FFmpegBuild and embedded media frameworks
  Revision: 1a76a7b839aaf3c1ae226e081c789767b8008084 (release 4.1.4)
  Source and rebuild script: https://github.com/superuser404notfound/FFmpegBuild/tree/1a76a7b839aaf3c1ae226e081c789767b8008084

  Components built by that revision:
  - FFmpeg n9.1, currently 74e4393595cf2b5857f0da925c4e0dd74ea306e5:
    LGPL-2.1-or-later
  - dav1d 1.5.5, currently 6c7bee685677fd997a431302be4fea8ea4017606:
    BSD-2-Clause
  - zimg release-3.0.6, currently
    f819b14e8f39d1282400b0d9543e8ef73c1b2bbd: WTFPL-2.0
  - libzvbi v0.2.46, currently
    34bb6f660c5c1bacd4a66cc7b22311e4ca3c1ab5: LGPL-2.0-or-later,
    conveyed under LGPL-2.1;
    src/ure.c retains its MIT notice

  The exact build is configured without --enable-gpl, --enable-version3, or
  nonfree components. FFmpegBuild removes the three GPL libzvbi source files
  before compilation and publishes the replacement stubs and patches in its
  build.sh and patches/, including the patch that lets FFmpeg's dca decoder
  read DTS:X heights. On arm64, the patches apply FFmpeg's LGPL header
  corrections for the AC-3 and CRC source files.
  The app embeds these nine libraries as separate dynamic
  frameworks: AetherLibavcodec, AetherLibavformat, AetherLibavutil,
  AetherLibswresample, AetherLibswscale, AetherLibavfilter, AetherLibdav1d,
  AetherLibzimg, and AetherLibzvbi.

  "Currently" records the commits FFmpegBuild 4.1.4's BUILD-INFO.txt lists
  for those tags.
  FFmpegBuild's script records tag names rather than immutable upstream
  commit IDs; the dereferenced commits recorded here pin the exact sources if
  those tags ever move.

LibDovi / libdovi
  Packaging revision: caff700968700467c089a3f38c8b4180620518b5
  (release 2.2.0)
  Packaging license: MIT
  Packaging source and rebuild script: https://github.com/superuser404notfound/LibDovi/tree/caff700968700467c089a3f38c8b4180620518b5
  Embedded crate: dolby_vision 3.4.0 from dovi_tool tag libdovi-3.4.0,
  revision d1abe0e27ff2c7ab3339614d06db9f8a058af6b2, under MIT
  Crate source: https://github.com/quietvoid/dovi_tool/tree/d1abe0e27ff2c7ab3339614d06db9f8a058af6b2/dolby_vision
  LibDovi 2.2.0 applies patches to that tag to add polynomial mapping to
  the C API. The packaging source above includes the patches.
  The packaging license calls the crate dual MIT/Apache, while this exact
  crate tag declares MIT in its LICENSE and Cargo manifest. Both the unchanged
  packaging license and quietvoid's controlling MIT text are included here.

Nuke and NukeUI
  Revision: 9e37a277bdb527bf3ae71156ded1423f495f5168 (release 13.2.3)
  License: MIT
  Source: https://github.com/kean/Nuke/tree/9e37a277bdb527bf3ae71156ded1423f495f5168

ThumbHash decoder
  Revision: a652ce6ed691242f459f468f0a8756cda3b90a82
  License: MIT
  Source: https://github.com/evanw/thumbhash/tree/a652ce6ed691242f459f468f0a8756cda3b90a82
  Silo includes an adapted copy of the reference Swift decode path with input
  validation, cross-platform image creation, and a bounded asynchronous cache.

SMBClient 0.3.1 is present in SwiftPM's resolution graph only because
AetherEngine publishes a separate optional AetherEngineSMB product. Silo links
the AetherEngine product, not AetherEngineSMB, so SMBClient is not included in
these shipped-component notices.

Source availability
-------------------

The links above identify the exact source and rebuild inputs for this build,
including each component's rebuild script and patches at the pinned revision.
They are this build's corresponding-source pointer; keep them matched to the
revisions each release actually resolves.

SwiftLibass and local ASS rendering
  SwiftLibass 1.5.0 (MIT)
  Source and rebuild script: https://github.com/mihai8804858/swift-libass/tree/59ebafb826f1909c018bc1df10e16af3dc3ea1b7
  libass 0.17.3: ISC
  Fontconfig 2.15.0: permissive notices in Fontconfig.txt
  FreeType 2.13.2: FreeType License; this product uses the FreeType project
  FriBidi 1.0.14: LGPL-2.1-or-later
  HarfBuzz 8.5.0: notices in HarfBuzz.txt
  libpng 1.6.43: PNG Reference Library License
  Complete license texts are bundled alongside this overview.

  SwiftLibass ships these as static libraries and headers in XCFrameworks.
  It does not embed separate subtitle framework bundles in the application.
  Its upstream builder uses an unpinned ffmpeg-kit checkout. Our source archive
  records a builder revision and native source tags matching its documented
  versions; upstream does not publish byte-for-byte binary build provenance.

  FriBidi is statically linked. App and library source, a revision
  manifest, and instructions for rebuilding with a modified library are
  published as Silo-source-<app-commit>.tar.gz at:
  https://github.com/Silo-Server/silo-apple/releases
  Each TestFlight build places the archive on its vX.Y.Z-beta.<build>
  release (earlier builds used a source-<app-commit> release), and each
  sideload build on its own release. The TestFlight build's
  What to Test notes include the exact archive URL. Builds from the release
  and sideload workflows also show it at the top of these acknowledgements
  and behind Settings > About > Source Code on iPhone and iPad; other builds
  link the repository. No original release signing keys are needed to
  rebuild for a simulator; physical-device builds use the recipient's
  signing identity.

Silo Sync v2 cryptography
-------------------------

Portable C sources from the PQ Code Package project, version 2.1.0.
  https://github.com/pq-code-package/mldsa-native/tree/c9999d77599a9f0f0281ad745ad59a83f177b22c/mldsa
  https://github.com/pq-code-package/mlkem-native/tree/4d69d6b0358e678e3a694ea1bb8404a41770f68e/mlkem

Copyright (c) The mldsa-native project authors
Copyright (c) The mlkem-native project authors
Copyright (c) 2020 Dougall Johnson
Copyright (c) 2022 Arm Limited
SPDX-License-Identifier: MIT

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
