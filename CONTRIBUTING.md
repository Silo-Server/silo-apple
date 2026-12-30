# Contributing to Auger for Apple TV

Auger is a fork of [Silo Apple](https://github.com/Silo-Server/silo-apple). Fix a
problem that also happens in Silo's own app there first, so both apps get it.
Problems with a Silo server belong in
[`silo-server`](https://github.com/Silo-Server/silo-server/issues/new/choose).

Report security vulnerabilities privately with **Report a vulnerability** on the
repository's Security tab.

## Before you start

Bug fixes do not need an issue. Ask before starting a new feature, a large refactor
or a change to the shared server contract.

Upstream changes are merged regularly. Keep edits to upstream files small, and leave
upstream type, file, target and asset names as they are. After an upstream merge, run
`scripts/brand-catalog` as [the translation guide](docs/i18n.md) describes.

## Development setup

Read [README.md](README.md) for prerequisites, signing setup, and build commands,
then read [AGENTS.md](AGENTS.md) for platform guidance.
Regenerate `iosApp/Silo.xcodeproj` from `iosApp/project.yml`; never hand-edit the
generated project.

## Validate your change

Build every affected platform and run the focused XCTest targets. A typical
iOS build and simulator test gate is:

```sh
cd iosApp
xcodegen generate
xcodebuild build \
  -project Silo.xcodeproj \
  -scheme Silo \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  CODE_SIGNING_ALLOWED=NO
xcodebuild test \
  -project Silo.xcodeproj \
  -scheme Silo \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-
```

Simulator tests use ad-hoc signing so Keychain-dependent tests have an application
identity; they do not require a distribution certificate.

The `Silo` scheme runs `SiloTests` on iOS. Run `SiloTVTests` with the `SiloTV`
scheme on a tvOS simulator. The `SiloMac` scheme runs the Watch Party suite in
`SiloMacTests` with `-destination 'platform=macOS'`. The Mac app needs a
development signing identity for its entitlements. Exercise visible changes
in each affected app.

## Show visible changes

Show before-and-after captures of the same Apple TV screen with the same data. Add a
short recording when motion, timing or focus matters. For a change nobody sees, give
the steps, the build or commit, and a short test result. Use invented or
public-domain media, and keep hostnames, account names and tokens out of captures.

## Open the pull request

Use a Conventional Commit title, fill in the pull request template, paste the actual
validation results and call out any server coordination.

### Cross-client parity

For behavior users can observe, check Auger for Samsung TV
([Auger-Tizen](https://github.com/threadalus/Auger-Tizen)) and Silo's Apple app.
Record gaps on the pull request's `Other clients:` line.

## Licensing of contributions

This project is licensed under `AGPL-3.0-or-later` with two additional
permissions: the App Store / DRM permission in
[APPSTORE-EXCEPTION.md](APPSTORE-EXCEPTION.md) and the platform library
permission in [PLATFORM-EXCEPTION.md](PLATFORM-EXCEPTION.md).

By submitting a contribution, you agree that it is licensed under those
same terms — the AGPL *including* both additional permissions — and that
the project may distribute builds containing your contribution through
application stores such as the Apple App Store and TestFlight as the App
Store permission describes. If you cannot agree to an additional
permission, say so in your pull request before it is merged.

You retain copyright in your contribution; no assignment is requested.

## Practical notes

- Platform guides are under `docs/`, including the
  [translation rules](docs/i18n.md) that CI checks.
- Third-party components and their licenses are inventoried in
  [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md); update it when a
  dependency changes.

## Instructions for coding agents

Read [AGENTS.md](AGENTS.md) before changing the repository. `CLAUDE.md` points to the
same guidance.
