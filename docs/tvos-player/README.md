# Apple Library Playback Documentation

Current architecture as of 2026-09-16: Silo's library-media implementation is
one AetherEngine route across iOS, tvOS, and macOS. Physical iOS devices and
Apple TV 4K declare the pinned engine/build manifest for online playback and
let Aether probe each source. Offline downloads and conservative Apple surfaces
retain bounded decoder attestation. The canonical product, ownership,
capability, privacy, legal, and validation contract is the
[AetherEngine-only replacement specification](aetherengine-replacement-spec.md).

## Playback claims

- Do not infer a verified format, HDR, Atmos, PiP, AirPlay, lifecycle, or release
  claim from a successful compile.
- Claim Dolby Vision or Atmos only after a physical device showed it. One result
  does not cover other profiles, containers, or subtitle setups.
- A TV can hide its Dolby Vision badge or leave it out after the first mode switch.
  Check the TV's signal information during playback.
- Only E-AC-3/JOC copied through keeps Atmos. Current builds play TrueHD Atmos and
  DTS:X as channels without heights. Do not call that Atmos or TrueHD passthrough.
- tvOS has no API for the system or TV volume. The phone remote's volume changes
  only the player's own gain.

## Current source entrypoints

- [`AetherPlaybackController.swift`](../../iosApp/iosApp/Screens/Player/AetherPlaybackController.swift)
  owns library-video loads and transport projection.
- [`AetherLoadSpec.swift`](../../iosApp/iosApp/Screens/Player/AetherLoadSpec.swift)
  maps Silo online/offline plans into Aether load inputs.
- [`PlaybackTimelineMapper.swift`](../../iosApp/iosApp/Screens/Player/ProtocolV3/PlaybackTimelineMapper.swift)
  maps the server, stream, and presentation time axes.
- [`PlayerViewModel.swift`](../../iosApp/iosApp/Screens/Player/PlayerViewModel.swift)
  retains Silo product/session behavior while delegating media execution to
  AetherEngine.
- [`AetherAudioPlaybackController.swift`](../../iosApp/iosApp/Screens/Audio/AetherAudioPlaybackController.swift)
  owns audiobook media execution through AetherEngine's audio path.

The removed PlayerCore, AVPlayerBackend, local-HLS/loopback, source-proxy,
direct Libav/libass, and legacy audiobook-engine files are not alternate
routes. Rollback is an older app build, not an in-process fallback.
Decorative media and trailers are outside the library-playback boundary
defined by the canonical specification.

## Archive

[05 - Historical route capability matrix](05-route-capability-matrix.md) describes
the removed player. It stays because silo-android's `PlaybackRoute.kt` cites it.
Other documents about that player are in git history.
