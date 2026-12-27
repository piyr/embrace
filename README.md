# CloseEmbrace

CloseEmbrace is a fork of [Embrace](https://github.com/iccir/Embrace), Ricci Adams's macOS
music player for social dance DJs, adapted for DJing Argentine tango. Upstream Embrace is
feature-complete and closed to contributions, so the changes live here.

Everything Embrace does is still here: one set list, gapless playback with an automatic gap
between tracks, loudness matching, an effects chain and AppleScript hooks. This page describes
only what is different.

## At a glance

| | Embrace | CloseEmbrace |
|---|---|---|
| Playback speed | Fixed | Per track, pitch preserved, ±3% in 0.5% steps |
| Cortinas | Ordinary tracks | Auto-fade after a set interval, effects bypassed, one-click cancel |
| Stopping | Immediate | Five-second fade on the second click, immediate on a double-click |
| Auto gap | Counts the outgoing track's trailing silence toward the gap | Trims trailing silence and measures the gap from the next track alone |
| Playlists | Drag and drop | Also openable from other apps, with a directive that sets a track's speed |
| Scripting | `metadata available`, `current track changed` | Adds a `setlist changed` event and a `bypasses effects` track property |
| Remote control | None | A page for a phone on the same network: the set list, volume, speed and the gains and frequencies of Equalize 2 in small guarded steps, and Play, Stop, bypassing the EQ, and moving or marking tracks, each asked about first |
| Track list | Labels on the right edge | Solarized labels on the left edge, album artist first, speed in the duration column |
| Metadata | FLAC tags via AudioToolbox only | AVFoundation too; album artist, year and BPM read from FLAC |
| Output device | Set up the moment it appears; a failed start still shows the track as playing | Left to settle, test-started on arrival; a failed start stops playback and offers a relaunch |
| Recovery | Reset on stop | Controls > Rebuild Audio Engine |

## Per-track playback speed

Tango DJs sometimes nudge a track's tempo. CloseEmbrace adds a pitch-preserving time-stretch
stage (Apple's `AUNewTimePitch`) to the audio graph, so speed can move up to 3% either way
without changing pitch.

- Each track carries its own speed, saved with the setlist. A track starts at its speed, and a
  live adjustment while it plays is written back, so the next time it plays it starts where you
  left it.
- A **Speed** submenu on the track context menu and the gear menu offers +3.0% to −3.0% in 0.5%
  steps, plus Normal. It works on a multiple selection.
- Controls menu: **Increase Speed** (⌘J), **Slow Down** (⌘K), **Reset Speed** (⌘0). They act on
  the setlist selection, so tracks can be set up before they play, and fall back to the playing
  track when nothing is selected. Live changes ramp over three seconds.
- The duration column shows the offset, for example `3:05 (+1.5%)`. The playing track shows the
  rate actually in effect.
- At exactly normal speed the time-stretch unit is bit-transparent, so unadjusted tracks pass
  through untouched.

## Cortinas

A cortina is the short non-tango cut between tandas. CloseEmbrace treats tracks whose genre is
`Cortina` specially.

- **Auto-fade.** When a cortina starts, a timer arms. When it fires, the cortina fades out over
  five seconds, and after five more of silence the next track starts. The interval is
  **Fade cortinas after** in Preferences > Advanced (default 80 seconds, range 5 to 600). While
  the timer is armed a stop button appears beside the cortina's duration; clicking it, or the
  play/pause button, cancels the automation.
- **End times.** The time at which a track is expected to end (**View > Reveal End Time**, ⌘T, or a
  tap on the phone remote) allows for the cortinas that will be faded out before it, as well as for
  the speed of each track and for the auto gap as it is set at the time.
- **Effects bypass.** Tracks in the genres listed under **Bypass effects for** in Preferences >
  Advanced (default `Cortina`) play with the effect chain bypassed, so an EQ tuned for old tango
  transfers does not colour modern cortina material. The bypass is switched at the track boundary
  while the graph is silent. A script can override it for one track through the new
  `bypasses effects` property, and the override is saved with the setlist.

## Fade stop

Stopping is a two-click action in Embrace: the first click arms the button, the second stops.
In CloseEmbrace the second click fades the track out over five seconds. A double-click stops
immediately. The AppleScript `stop` command fades too.

## Auto gap and trailing silence

Embrace pads the gap between tracks so that the outgoing track's trailing silence, the incoming
track's leading silence and the padding add up to the auto gap. CloseEmbrace stops each track
where its detected trailing silence begins and pads the gap from the incoming track's leading
silence alone. A track that ends with several seconds of silence no longer stretches the gap.

## Playlists and the Compas hand-off

CloseEmbrace is the playback half of a two-app workflow: sets are built in Compas, a companion
app, and handed over as an M3U playlist.

- `.m3u` and `.m3u8` files are declared as an openable document type, so another application, or
  `open` from a shell, can send a playlist to the running app. Drag and drop always worked;
  LaunchServices refused undeclared types.
- A `#EXT-COMPAS:rate=1.02` line before a playlist entry sets that track's speed on arrival,
  exactly as if it had been set by hand. The directive applies to the next entry only, is
  discarded if that entry is a folder or a nested playlist, and unknown keys or malformed values
  are ignored.
- [`Scripts/add_tracks.applescript`](Scripts/add_tracks.applescript) is a command-line helper that
  appends audio files or M3U playlists to the current setlist through AppleEvents.

## Phone remote

CloseEmbrace can serve a page that shows the set list on a phone and lets it work the controls
a DJ reaches for during a set. Nothing is installed on the phone: it opens a link.

- It is off until switched on in **CloseEmbrace > Phone Remote…** (⌘L), which shows a QR code for
  the phone to scan. Then it stays on, also the next time the app is opened, until it is switched
  off there. The phone has to be on the same network as the Mac. Where a venue's Wi-Fi keeps
  devices apart, joining the Mac to the phone's own hotspot works. The link carries a key, and
  **New Link…** replaces it. The connection is not encrypted, so it is for a network you trust.
- The page shows the set list in the Mac's light or dark appearance, in type large enough to read
  at arm's length. A track has the lines it has on the Mac, except that orchestra and singer go by
  their last names, and one who is both is named once. (Groups, and the artists of cortinas, keep
  their names whole.) Tapping a track shows when it ends or was played.
- The track that is playing shows how much of it is left. Its length moves to the line below, where
  the others have their genre, unless the list shows one line per track. A cortina that is going to
  be faded out has left what remains until then.
- Above the list are Play or Stop, the volume in percent of the Mac's slider, and **?**, which
  explains the page in a few lines.
- What it can do is in a menu that floats over the bottom of the page. A tap on the lower part of
  the page, or on the volume, brings it, and it goes away again at a tap or a scroll in the list, or
  when it is left alone.
- It can change nothing until it is unlocked by holding the lock in that menu, and it locks itself
  again after 20 seconds without a tap or when the page is put away.
- **Small steps happen at a tap.** Unlocked, the menu has **Volume**, which moves 2% a tap, as far
  as there is, and **Speed**, 0.5% a tap, only while a track is playing and at most 1.5% from where
  the unlock found it. A button that can go no further is grey. A phone does not lower the volume
  below 10%.
- **The equalizer.** With Acon Digital Equalize 2 among the effects, **Equalizer** in the menu
  shows its bands in place of the set list: each one in use, with its kind of filter, frequency,
  gain, width and slope as the plug-in gives them. A tap moves a gain by half a decibel or a
  frequency by a sixth of an octave, at most 3 dB or an octave in one unlock, and never past
  12 dB either way or outside 20 Hz to 20 kHz. **Bypass** switches the bands off, once it has
  asked, and **Switch on** brings back the ones it switched off. The plug-in glides from one
  setting to the next, so none of this clicks while a track plays, as long as no band is set to
  Mid or Side. Kind of filter, width and slope are changed on the Mac, as are other equalizers.
  What a phone changes stays: like a change made in the plug-in's own window it is saved with the
  effects when CloseEmbrace quits, a bypass included.
- **Anything bigger is asked about first.** The page says what it would do and waits for a yes,
  and the question lapses if the Mac moves on in the meantime:
  - *Stop and Play.* The button at the top left does what the Mac's Play button does. Stop fades
    out over five seconds, as the second click on the Mac's Stop does. Play starts the track the
    Mac would start.
  - *Moving tracks.* Hold a track to select it, tap the tracks next to it to select more, then
    hold and drag them to their new place. The rules are the Mac's own for a drag in the list:
    a track that has played or is playing stays put, and nothing goes ahead of it.
  - *Marking tracks as played or not played.* Select them the same way and use the button
    that appears. As with Mark as Played on the Mac, this works only while nothing is playing
    and only where the played tracks meet the ones still to come. Marking the track that was
    just stopped as not played is how to start it again.
- **Undo** takes back the last move or mark made from a phone, and pressed again the one before it.
  The order and the marks are then exactly as they were. The volume, the speed and the equalizer
  have none: a step the other way takes a step back, to where it started. Play and Stop are not
  undone, and nothing is once the remote has been switched off or CloseEmbrace has quit.
- The Mac wins. A change made on the Mac, in the plug-in's own window included, or a new track
  for the speed is what the phone measures from afterwards. A change to the list can be undone only
  while the list is still as that change left it: rearranging or marking tracks on the Mac ends
  that, and so does the start of a track the change involved. Adding and removing tracks cannot be
  done from a phone.
- Every change is logged with a `[Remote]` tag.
- The server stays off the audio path. Requests are answered from a snapshot on a low-priority
  queue; only a change reaches the main thread, where it calls what the Mac's own controls
  call, and one the main thread cannot get to within 1.5 seconds is dropped rather than applied
  late.

## AppleScript

- New `setlist changed` event, sent when tracks are reordered or removed. Additions do not send
  it, since they already send `metadata available`.
- New `bypasses effects` read/write track property.
- `stop` fades instead of stopping immediately.
- [`Scripts/SetlistAutomations.applescript`](Scripts/SetlistAutomations.applescript) is the
  handler script this fork is used with. It colours tracks by genre as metadata arrives (Cortina
  red, Milonga blue, Vals green) and sets the auto gap to 2 seconds before a cortina and 4
  seconds otherwise, looking one track ahead. Copy it into
  `~/Library/Application Support/CloseEmbrace/Scripts/` and choose it as the handler script in
  Preferences > Advanced.

## Track list

- Label colours use the Solarized palette.
- The coloured edge label moved from the right side of the row to the left.
- Album artist is shown before artist.
- The duration shows the speed offset when it is not normal.
- A cancel button appears on a cortina while its auto-fade timer is armed.
- Row icons are created once and shown or hidden, instead of being rebuilt while scrolling.
- Dropping several tracks between one another no longer doubles one of them and loses another. (It
  does upstream, when the tracks dragged are not next to each other.)

## Metadata

Embrace read FLAC tags only through AudioToolbox, which surfaces a fixed set of fields, so
album artist, year and BPM were missing from FLAC files. CloseEmbrace also runs the AVFoundation
parser on FLAC and AIFF files and recognises the Vorbis comment names those tags use
(`ALBUMARTIST`, `ALBUM ARTIST`, `DATE`, `BPM`), so the three fields are picked up from FLAC and
appear in the track list and to scripts.

## Audio engine fixes

Adding a time-stretch stage exposed several engine problems, most of them only reachable with
the setup this fork is used on: mono 96 kHz ALAC files on an external DAC at 96 or 192 kHz, hog
mode, 4096-frame buffers and a third-party EQ in the chain.

- Buffers upstream of the time-pitch unit are sized for its input pull, which is larger than the
  device buffer whenever the rate is above 1.0. This was a heap overflow, confirmed with
  AddressSanitizer.
- The sample rate converter's output capacity is restored on every render. Without that, a mono
  source at a mismatched sample rate produced garbage as soon as the speed was raised.
- Audio units are reconfigured when only the sample rate changes. A unit configured at 96 kHz used
  to keep running at 96 kHz after a switch to 192 kHz, inaudible at normal speed and screeching
  off it.
- Playback status is timestamped with when the audio is heard rather than rendered, so the end of
  a track is no longer reported about 90 ms early and the next track no longer clips the tail
  of the previous one.
- Track changes wait for observed silence rather than a predicted latency. The time-pitch unit's
  reported latency is not its real latency, which grows while the rate is off 1.0 and persists
  until the unit is reset.
- A track's rate and effect bypass are applied at the track boundary, after that drain, so no
  unit sees a change with audio in flight.
- The emergency limiter is reset between tracks. Its decay doubles on every re-trigger, so gain
  reduction from one track used to follow into the next.
- A ring buffer mapping leak of about 18 MB per engine at startup is fixed, and the effect reset
  list that was built backwards is corrected.
- A fade in progress is cancelled when the track ends on its own, and cortina timers no longer
  resume playback after a set has ended.

## Output device start-up

Embrace sets up the output device the moment it appears. When that lands while macOS is still
configuring the device, as it can when a USB DAC is plugged in with the app already running,
Core Audio can leave the app's IO on the device paused. Every Play then freezes the app for
seven seconds and shows a track as playing with nothing coming out, until the app is relaunched.
It has been seen once. CloseEmbrace guards against it at each step.

- **Settle.** A device that has just appeared, or whose sample rate has just changed, is left
  alone for a second before hog mode is taken and the output is pointed at it. Play is refused
  meanwhile, and a cortina's timed restart keeps trying for a few seconds.
- **Start test.** A second after a USB, Thunderbolt or FireWire device is set up, the output is
  started and stopped once with nothing playing, so a device that will not start is found when
  it is plugged in rather than at the first track.
- **Failed start.** If the output does not start, playback stops instead of carrying on in
  silence, and an alert offers **Relaunch**, which keeps the set list, played tracks and volume,
  or **Try Again**. The alert appears without a click, because most tracks are started by a
  timer. AppleScript's `play` returns an error while the output is not ready.

## Diagnostics and recovery

- **Controls > Rebuild Audio Engine** (⌥⌘R, while stopped) replaces the time-pitch unit and
  reallocates the effects, the same path a fresh launch takes. If a bad sound survives a stop
  and restart but clears with a rebuild, the fault was in-process unit state.
- Log lines carry the date and the time to the millisecond, in the form `log show --style compact`
  prints, so the app log and the system log read as one timeline. Every start of the output is
  timed and logged.
- The log records the rate each track starts at, whether the limiter engaged during a track, the
  downstream latency (which fingerprints the configured sample rate) and the largest frame
  counts seen on either side of the time-pitch unit. Logs are in
  `~/Library/Application Support/CloseEmbrace/Logs/`.
- [`CLAUDE.md`](CLAUDE.md) documents the audio graph invariants, the setup this fork targets and
  how to build standalone harnesses against the `Hug*` primitives.

## Building

Open `Embrace.xcodeproj` in Xcode and build the `Embrace` scheme, or from a shell:

```
xcodebuild -project Embrace.xcodeproj -scheme Embrace -configuration Release build CODE_SIGNING_ALLOWED=NO
```

The product is `CloseEmbrace.app` and requires macOS 12 or later. Embrace itself targets
macOS 11, which Xcode 27 can no longer build for; CloseEmbrace 4.1.0.0 is the last release that
runs there.

## Relationship to upstream

- Forked from Embrace 4.0.1 (build 1255, March 2026) and merged with upstream through Embrace 4.1
  (build 1261, August 2026).
- The bundle identifier is the one upstream uses for open-source builds,
  `com.ricciadams.opensource.Embrace`, so CloseEmbrace and an open-source build of Embrace read
  the same preferences. The official Embrace release uses a different identifier and is
  unaffected. Logs, scripts and other support files live under
  `~/Library/Application Support/CloseEmbrace/`.

## License

The original code is copyright Ricci Adams and is licensed under both the
[MIT License](LICENSE) **or** the
[1-clause BSD License](https://opensource.org/license/bsd-1-clause); you may choose either.
Changes in this fork are offered under the same terms.

`SPDX-License-Identifier: MIT OR BSD-1-Clause`
