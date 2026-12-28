# Drive the app from a script

`scripts/silo-app` controls a Debug build on iPhone, iPad and Apple TV: open a
title, play one exact file with one exact track, change a setting, read what is
on screen. Use it to reach the state you want to look at. Then use taps, remote
presses and screenshots for the part you are testing.

```sh
export SILO_APP_HOST=<ssh alias of the Mac>   # leave out when already on it
export SILO_APP_SIM=<simulator UDID>          # or SILO_APP_DEVICE=<device name>

scripts/silo-app launch --profile Alex
scripts/silo-app find "big buck bunny"        # titles and their IDs
scripts/silo-app versions <id>                # files, audio and subtitle tracks
scripts/silo-app play <id> --file 123 --audio ja --sub off --at 10:00
scripts/silo-app state
```

On a real device, press Home before `launch`. Restarting Silo while it is open
counts as a crash, and the next person to open it is asked for a report.

A command replies when its effect has happened, with one line of JSON on
standard output. `play` returns once the first frame is up, `audio` once the
track has switched. You need no `sleep` between commands. A failure prints
`{"error": ..., "message": ...}` on standard error:

| Exit | Meaning |
| --- | --- |
| 1 | The app refused, or the result did not arrive in time. The message lists valid choices where there are any. |
| 2 | Wrong arguments. |
| 3 | The app or the device could not be reached. Silo answers only while it is open on screen or playing. |

## Commands

`silo-app --help` lists them, `silo-app <command> --help` explains one.

- **Start:** `launch`, `login`, `profiles`, `profile`, `state`, `wait`, `dismiss`
- **Move:** `open`, `back`
- **Look up:** `find`, `episodes`, `libraries`, `versions`
- **Play:** `play`, `tracks`, `audio`, `sub`, `quality`, `seek`, `pause`, `resume`, `speed`,
  `volume`, `mute`, `aspect`, `sub-delay`, `sub-position`, `controls`, `skip`, `next`, `stop`
- **Settings:** `settings`, `get`, `set`, `reset`

`launch` restarts Silo with `-agentSkipPrompts`, which keeps the "Send a
diagnostics report?" prompt closed. In an app you started another way, look at
`covering` in `state` before you press anything: it names what would take the
press. `system` means a prompt from iOS or tvOS, such as the one that asks to
allow notifications. Answer that one with a tap. `dismiss` closes the diagnostics
prompt without sending.

`login` reads the password from `SILO_DEBUG_PASSWORD` or standard input. Never
put it in the arguments.

### Tracks

`--audio`, `--sub`, `audio` and `sub` take:

- an `id`. For `play` it comes from `versions`, during playback from `tracks`.
  The two lists number tracks differently.
- a language: `ja`, `jpn`. This picks the main track, not a commentary, forced
  or SDH one, when there is a choice.
- text from the title or flags: `commentary`.
- both: `en:sdh`, `en:forced`.
- `off`, for subtitles.

`--file` pins that version, as the version picker does. The player offers no other
qualities for some pinned files, and `quality` then says there are none.

### Settings

Keys are those of the server's settings contract, plus `device.*` for the ones
kept only on the device. `set` writes for this device where the setting allows
it. Some settings only exist for the whole profile, and then the change reaches
that person's other devices. The reply says where it was written, and `restore`
holds the arguments that undo it. Run them when you are done. `set --scope` refuses
a scope whose value a narrower one hides, since that value could not be put back.
`restore` works only on the profile that was changed. It does not notice a newer
change made on another device.

### Audiobooks

`play` opens an audiobook in its own player. It takes `pause`, `resume`, `seek`,
`speed`, `stop` and `wait`.

A book holds its recordings as editions, each with an ID of its own. `play` with
a book's ID plays the recording its Play button would. `versions` lists the
editions, and `play` takes any of their IDs.

### Saved player settings

`speed`, `aspect`, `sub-delay` and `sub-position` save their value the way the
player's own controls do. Put it back afterwards.

## Pressing real buttons

The commands call the code behind the buttons, so they prove nothing about
layout, taps or focus. Buttons have accessibility identifiers that stay the
same in every language:

| Identifier | Where |
| --- | --- |
| `toolbar.search`, `toolbar.profile` | Top bar |
| `tab.home`, `tab.library.movies` | Apple TV's top bar. iOS names its tab bar items itself, so use `open` or their labels there. |
| `card.<content id>` | Posters and episode cards |
| `detail.play`, `detail.version`, `detail.audio`, `detail.subtitles`, `detail.watchlist`, `detail.more` | Title page |
| `player.play-pause`, `player.skip-back`, `player.audio`, `player.subtitles`, `player.playback`, `player.close` | Player |
| `settings.<page>`, then the title's catalog key, such as `settings.control.resolution`. A choice adds its value: `settings.bufferingQuality.title.never` | Settings |

Give a new button one. Settings rows get theirs from the row component.

## How it works

`iosApp/iosApp/Agent` is compiled only into Debug builds of the iOS and tvOS
apps. The script writes `Library/Caches/SiloAgent/in/<id>.json` in the app's
container, and the app writes the reply to `out/<id>.json`. There is no open
port. On a simulator the container is a folder on the Mac. On a device the
script copies through `devicectl`, which takes 3 to 5 seconds per command.

To add a command, handle it in `AgentCommands`, wait for its effect before
returning, and add it to `build_parser` in the script. Call what the button
calls. Raise `AgentMailbox.version` and `PROTOCOL` together when an old script
would misread the new app.
