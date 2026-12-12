# Silo Apple

SwiftUI code lives in `iosApp/iosApp/`, tests in `iosApp/Tests/` and Top Shelf
in `iosApp/TopShelf/`. Keep changes scoped to the task. Check the server
contract for playback, sign-in and shared models.

## Build and test

Edit `iosApp/project.yml` and run `cd iosApp && xcodegen generate` after
target, source layout or signing changes. Preserve bundle IDs and keychain
groups. Keep local signing overrides, keys, team identifiers and Match
URLs out of git.

Use [mac-builder](docs/mac-builder.md) for builds and simulator work.
Reuse the task’s simulator and signing entitlements. Unsigned builds prove
compilation only. Resolve routine build problems and ask before risking
protected state or choosing an ambiguous target. Follow the
[build and XCTest gate](CONTRIBUTING.md#validate-your-change) for affected
platforms.

Read [tvOS focus](docs/tvos-focus.md) before editing tvOS navigation, menus,
grids or custom controls. Use a stable native focus graph or a single
composite owner. Avoid manual directional changes on top of row focus.

Apple tests use XCTest under `iosApp/Tests/`. Add focused regression tests when
they meaningfully protect changed behavior; use rendered checks for visual changes.
Avoid tests that only mirror wording or implementation. Run relevant checks while
iterating and complete repository-required gates at their stated milestone.
Broaden or repeat testing only for new changes, failures, or unresolved risks.

## Cross-client parity

For behavior users notice, check Apple, Android, Roku and Web. Record a
reason for each unaffected client, including documented scope differences.
When the PR opens, search first, then update or file a parity issue for
each gap unless the user limits publication. Title new issues
`Parity: <behavior> (from Silo-Server/silo-apple#NNN)` and link the PR and
implementation. Record outcomes on `Other clients:`. If you can build
and verify that client, get developer authorization for its PR and link
it from the issue.

## Pull requests

Open a PR only on the developer’s request. Keep one concern per PR.
Follow [eligibility](CONTRIBUTING.md#pull-requests), the
[submission guide](CONTRIBUTING.md#open-the-pull-request) and
[template](.github/PULL_REQUEST_TEMPLATE.md). Use a Conventional Commit
title. Explain the problem, solution, evidence, risks and follow-ups in
plain language. End with the AI disclosure naming exact model, harness
and tools.

Before changing behavior users see, check the
[affected devices and evidence requirements](CONTRIBUTING.md#show-visible-changes).
Capture the same data before and after, including video for motion,
timing or focus. Account for each device. Keep private information and
PR media out of git. Use the authorized evidence channel. If publishing
exits 4, have the developer run `npx @silo-server/evidence login`. Never
approve that login or read its saved key.

When asked to monitor a PR, use the host's watch mechanism. Verify new
feedback against the current head. Fix confirmed issues, explain dismissals
and check outstanding reviews as well as CI before handing back.
