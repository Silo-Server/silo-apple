# Auger for Apple TV

Auger is an independent, third-party Apple TV client for the [Silo](https://github.com/Silo-Server/silo-server) self-hosted media server. It is based on Silo Apple and is not made by, operated by, sponsored by, or affiliated with Silo Media L.L.C.

## Build

Prerequisites are Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen). A running Silo server is needed for sign-in, browsing, and playback validation.

Generate the Xcode project and build the tvOS target in the simulator:

```sh
cd iosApp
xcodegen generate
xcodebuild build \
  -project Silo.xcodeproj \
  -scheme SiloTV \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K (3rd generation)' \
  CODE_SIGN_IDENTITY='' CODE_SIGNING_ALLOWED=NO
```

Run the focused tests with the same project and destination:

```sh
xcodebuild test \
  -project Silo.xcodeproj \
  -scheme SiloTV \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K (3rd generation)'
```

## Repository layout

- `iosApp/iosApp/` contains the shared SwiftUI app code.
- `iosApp/TopShelf/` contains the Apple TV Top Shelf extension.
- `iosApp/Tests/` contains XCTest tests.
- `iosApp/project.yml` is the XcodeGen project source of truth.
- `docs/tvos-player/` contains Apple TV playback notes.

## License and trademarks

Auger is licensed under `AGPL-3.0-or-later` with the additional permissions in [APPSTORE-EXCEPTION.md](APPSTORE-EXCEPTION.md) and [PLATFORM-EXCEPTION.md](PLATFORM-EXCEPTION.md). The source remains Silo's code, so the Silo copyright and license notices are preserved.

The Auger name and identity belong to this project. Silo and the Silo logo are trademarks of Silo Media L.L.C. Auger uses the Silo name only to identify the server it connects to and does not present itself as an official Silo app. See [TRADEMARK.md](TRADEMARK.md).

Third-party dependencies retain their own licenses. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
