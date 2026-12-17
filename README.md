# Silo Apple

Native Apple clients for the [Silo](https://github.com/Silo-Server/silo-server) self-hosted media server.

This repo builds iOS, tvOS, and the early macOS target. It preserves the existing Apple bundle IDs, keychain groups, and signing IDs for TestFlight and install continuity, but user-facing names, docs, and server references now use Silo.

## Download

Silo for iPhone, iPad, and Apple TV is on the App Store:

**[Get Silo on the App Store](https://apps.apple.com/app/silo-media-player/id6784878771)**

To try fixes and features before they reach the App Store, join the beta:

**[Join the Silo TestFlight beta](https://testflight.apple.com/join/XZy8cu5q)**

## Screenshots

### iOS

<p>
  <img src="project-images/app-store/iphone/01-library.jpg" width="260" alt="iOS home screen with Continue Watching and Trending on Server rows" />
  <img src="project-images/app-store/iphone/02-details.jpg" width="260" alt="iOS movie detail with rating, genres, and Resume button" />
  <img src="project-images/app-store/iphone/03-progress.jpg" width="260" alt="iOS series detail with version, audio, and subtitle details and the season's episodes" />
  <img src="project-images/app-store/iphone/04-browse.jpg" width="260" alt="iOS movies library grid with sort and filter controls" />
  <img src="project-images/app-store/iphone/05-tracks.jpg" width="260" alt="iOS audio track picker on a movie detail page" />
  <img src="project-images/app-store/iphone/06-profiles.jpg" width="260" alt="iOS profile picker with a kids profile" />
</p>

### tvOS

<p>
  <img src="project-images/app-store/apple-tv/01-library.jpg" width="400" alt="tvOS home screen with a featured title and Continue Watching row" />
  <img src="project-images/app-store/apple-tv/02-details.jpg" width="400" alt="tvOS movie detail with playback details and cast" />
  <img src="project-images/app-store/apple-tv/03-progress.jpg" width="400" alt="tvOS series detail with Resume and the season's episodes" />
  <img src="project-images/app-store/apple-tv/04-profiles.jpg" width="400" alt="tvOS profile picker" />
</p>

## Watch Party

Enable Watch Party under Extra Features in Settings. On Apple TV open
Settings > Server. On Mac open Settings > General. Open your profile menu
to host a party or join with a code. On Mac the profile is at the bottom
of the sidebar.

When the host picks a series, the picker focuses the suggested episode.
Continue Together uses shared progress and Continue Watching shows the
current profile’s picks. With a compatible server and players, a ten second
countdown lets everyone load the next episode. The host can play now,
cancel, change titles or choose to wait between episodes. The Everyone
playback setting also lets guests seek and skip intros and recaps.

## Layout

- `iosApp/iosApp/` - shared SwiftUI app code for iOS, tvOS, and macOS
- `iosApp/TopShelf/` - tvOS Top Shelf extension
- `iosApp/Tests/` - XCTest targets
- `iosApp/Resources/` - shared Apple resources
- `iosApp/Signing/` - checked-in signing defaults plus local override sample
- `iosApp/project.yml` - XcodeGen project source of truth
- `fastlane/` - iOS/tvOS release automation
- `docs/tvos-player/` - Apple TV playback notes

## Prerequisites

- Xcode 26+
- `xcodegen`
- Go, to build the Silo Direct bundle (see Build)
- Ruby 3.2 with Bundler for release automation
- A running Silo server for local auth, browsing, and playback validation

## Build

The apps link the [Silo Direct](https://github.com/Silo-Server/silo-direct)
bundle, which has no published release yet. Build it once from the commit the
script pins. It needs macOS, takes a few minutes, and writes the gitignored
`iosApp/.silo-direct`:

```sh
scripts/silo-direct-local.sh
```

Generate the Xcode project from the checked-in XcodeGen spec:

```sh
cd iosApp
xcodegen generate
open Silo.xcodeproj
```

Build without local signing:

```sh
cd iosApp
xcodebuild build \
  -project Silo.xcodeproj \
  -scheme Silo \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  CODE_SIGN_IDENTITY='' CODE_SIGNING_ALLOWED=NO

xcodebuild build \
  -project Silo.xcodeproj \
  -scheme SiloTV \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K (3rd generation)' \
  CODE_SIGN_IDENTITY='' CODE_SIGNING_ALLOWED=NO

xcodebuild build \
  -project Silo.xcodeproj \
  -scheme SiloMac \
  -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY='' CODE_SIGNING_ALLOWED=NO
```

## VS Code

The checked-in `.vscode` configuration provides recommended extensions,
unsigned build tasks, ad-hoc-signed simulator test tasks, and SweetPad integration for building, running,
debugging, simulator management, and Swift code intelligence without using the
Xcode UI.

1. Install Xcode and select its command-line toolchain:

   ```sh
   sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
   sudo xcodebuild -runFirstLaunch
   ```

2. Install XcodeGen:

   ```sh
   brew install xcodegen
   ```

3. Open the repository root in VS Code and accept its extension
   recommendations.
4. Run `Tasks: Run Task` → `Silo: Generate Xcode project`.
5. In the SweetPad sidebar, select a scheme and an installed destination.
6. Run `SweetPad: Set up Swift code intelligence (BSP)` once from the command
   palette, then open a Swift file. The generated `buildServer.json` is
   machine-specific and intentionally ignored.

Use `Cmd+Shift+B` for the default unsigned iOS build. Use the Testing sidebar
or `Tasks: Run Test Task` for XCTest. The test task prompts for a simulator
destination so each developer can use an installed device without committing
machine-specific configuration.

SweetPad uses Xcode's compiler, SDKs, signing tools, and simulators under the
hood, so the full Xcode application remains required even when its UI is not
part of the daily workflow.

## Signing

Local signing overrides are intentionally ignored.

1. Copy `iosApp/Signing/Local.xcconfig.sample` to `iosApp/Signing/Local.xcconfig`.
2. Override bundle identifiers, entitlements, or development team values as needed.
3. Run `xcodegen generate` from `iosApp/`.

Personal Apple Developer teams cannot join the production App Group, so Top Shelf rows stay empty under that setup.

## Release Flow

Fastlane lanes are defined in `fastlane/Fastfile`. All Apple IDs, team IDs, signing repo URLs, and App Store Connect credentials must come from CI environment variables.

## Contributing

Right now, the most helpful way to contribute is a clear, accurate issue. We
implement and review changes through our own workflow, and pull request volume
has outgrown what we can review carefully, so a good issue usually helps us
more than a pull request.

Feature ideas go in
[Discussions → Ideas](https://github.com/Silo-Server/silo-apple/discussions/categories/ideas),
not issues.

Pull requests are still welcome from contributors who've had one merged in a
Silo repository, or when a maintainer asks for one; a feature pull request also
needs an issue in this repository that a maintainer has labeled `accepted`.
Other pull requests are closed automatically without review; when a maintainer
asked for one, they reopen it. [CONTRIBUTING.md](CONTRIBUTING.md) explains what
makes an issue useful.

## License & Trademarks

Silo Apple is licensed under `AGPL-3.0-or-later` with an additional
permission under AGPL section 7 allowing distribution through the Apple App
Store and TestFlight despite those platforms' signing, DRM, and
redistribution terms. See [LICENSE](LICENSE) and
[APPSTORE-EXCEPTION.md](APPSTORE-EXCEPTION.md). A second additional
permission allows combining it with platform SDKs; see
[PLATFORM-EXCEPTION.md](PLATFORM-EXCEPTION.md).

The **Silo name, logo, and wordmark are trademarks of Silo Media L.L.C.** and
are **not** covered by the AGPL. You're free to fork and redistribute the code,
but forks and redistributions must not use the Silo brand as their identity and
must remove or replace the brand assets. Publishing a Silo-branded app to an app
store requires written permission. See [TRADEMARK.md](TRADEMARK.md) for what's
permitted — including referential use like "compatible with Silo."

The screenshots in this README show film and TV artwork that belongs to its
respective owners and is not covered by the AGPL.

Media playback is built on [AetherEngine](https://github.com/superuser404notfound/AetherEngine)
by Vincent Herbst, used under LGPL-3.0 with its Apple Store / DRM exception.
AetherEngine, FFmpeg, Nuke, fastlane, and other third-party dependencies retain their own licenses. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
