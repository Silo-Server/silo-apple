# Auger for Apple TV

SwiftUI code lives in `iosApp/iosApp/`, tests in `iosApp/Tests/` and Top Shelf
in `iosApp/TopShelf/`. Keep changes scoped to the task. Check the server
contract for playback, sign-in and shared models.

## Build and test

For bug fixes, proceed without asking to open an issue. Link an existing
report when relevant. Apply submission rules to the pull request author.
Check [coordination requirements](CONTRIBUTING.md#before-you-start) for
shared contracts and large refactors.

Edit `iosApp/project.yml` and run `cd iosApp && xcodegen generate` after
target, source layout or signing changes. Bundle IDs, the app group and the
keychain group must agree across the app, Top Shelf and `SharedStorage`. Keep
local signing overrides, keys, team identifiers and Match URLs out of git.

This is a fork that keeps merging Silo Apple. The app is Auger and the server
is Silo. Leave upstream names in code alone and keep edits to upstream files
small. Text follows [the branding step](docs/i18n.md).

On a Mac, follow the [Xcode instructions](CONTRIBUTING.md#validate-your-change).
From Linux, use [mac-builder](docs/mac-builder.md).
Reuse the task’s simulator and signing entitlements. Unsigned builds prove
compilation only. Resolve routine build problems and ask before risking
protected state or choosing an ambiguous target. Build and run focused
XCTest checks for affected platforms.

To reach a screen, play an exact file or track, or change a setting on a running
Debug build, use [`scripts/silo-app`](docs/agent-automation.md) before taps.

Read [tvOS focus](docs/tvos-focus.md) before editing tvOS navigation, menus,
grids or custom controls. Use a stable native focus graph or a single
composite owner. Avoid manual directional changes on top of row focus.

Use focused XCTest cases for meaningful behavior and rendered checks for visual
changes. Repeat checks when code changes, a check fails or a risk remains.

## Cross-client parity

For behavior users notice, check Auger-Tizen and Silo's Apple app. Record gaps
[in the PR](CONTRIBUTING.md#cross-client-parity).
Before changing a visible surface, check [device coverage](CONTRIBUTING.md#show-visible-changes)
so you can capture the original behavior.

## Pull requests

For an authorized PR, follow [submission](CONTRIBUTING.md#open-the-pull-request)
and the [template](.github/PULL_REQUEST_TEMPLATE.md).
Keep private data and PR media out of git.
