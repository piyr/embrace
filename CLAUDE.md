# CLAUDE.md

Notes for working on this fork of Embrace. Focused on things that are not obvious from
reading the code — particularly the audio graph invariants and how to debug it.

## Build

```
xcodebuild -project Embrace.xcodeproj -scheme Embrace -configuration Release build CODE_SIGNING_ALLOWED=NO
```

Targets: `Embrace` (product name `CloseEmbrace`), `CrashPad`, `EmbraceWorker`. Configurations:
Debug, Profile, Release, Submission.

Release distribution is archive + export with the **Developer ID Application** certificate —
the project is configured for *Apple Development*, which cannot be notarised, so the export
step is what upgrades the signature. `Build/Archive.sh` is an Xcode archive post-action that
does export → notarise → staple → `scp` to a server. It needs `Private/Archive.plist`
(`team-id`, `certificate`, `keychain-profile`, `upload-to`, `public-url`), which is not in the
repo. Note its last step **publishes the build**; don't run it casually.

## The audio graph

Render order, built in `-[HugAudioEngine _reconnectGraph]`:

```
source input block  ->  AUNewTimePitch  ->  effect units  ->  meter/limiter block  ->  output
```

**The invariant that keeps getting broken:** everything *above* the time-pitch unit is called
with however many frames that unit decides to pull, which is `ceil(deviceBuffer * rate)` —
**more than the device buffer whenever the rate is above 1.0**. Anything upstream must be
sized with `HugGetMaxInternalFrameCount()` (`HugAudioSettings.h`), not with the device buffer
size. That covers the pre-gain ramper, the stereo field, and the source's scratch buffers.
Everything *below* the unit (volume ramper, level meters, limiter) sees exactly the device
buffer size.

Other non-obvious wiring:

- The volume ramper runs **before** the limiter, so the volume slider decides whether the
  limiter engages at all. Below roughly 0.90 it never does.
- Status packets are timestamped with the moment their audio will be *heard* and held by
  `-_readRingBuffers` until then. `downstreamLatency` (time-pitch + effects) is added so
  end-of-track is not reported early.
- **`[AUNewTimePitch latency]` is not the real latency.** It reports 85.3 ms at 96 kHz, but
  the unit's actual delay grows while the rate is off 1.0 (about 2800 frames per minute at
  1.02, saturating at 28592 frames = 298 ms; 0.97 pins there too, 0.98 settles at 7188) and
  is kept when the rate returns to 1.0. Only `-reset` restores it. Track changes therefore
  wait for *observed* silence (`silentRenderCount`, measured ahead of the volume ramper)
  rather than for `downstreamLatency` to elapse.
- The rate and the effect bypass for a track travel with the file into `-playAudioFile:` and
  are applied only after that drain, while every unit is processing silence. Nothing else
  should write to the units at a track boundary; `-updatePlaybackRate:` is for live ramps.
- `-[AUAudioUnit reset]` is only safe when the output unit is stopped, i.e. in
  `-_reallyStopHardware`. The hardware keeps running for 30 seconds after `-stopPlayback`.
- The output unit is started in one place, `-[HugAudioEngine _startOutput]`, which times and
  logs every start and stops the hardware again if the start fails. Stopped means idle:
  `-_reallyStopHardware` leaves no source attached, so a start that sends nothing new
  (`-testOutputStart`) renders silence.
- `-[Player play]` can refuse. `_outputConfigured`, not `issue == PlayerIssueNone`, is what
  says the engine is set up for the device, and a reconfigure pass that ends early always
  ends with an issue raised and a retry scheduled. A retry never runs under a current track.
- Nothing rebuilds the units on its own: `reset` is the only automatic recovery. Controls >
  Rebuild Audio Engine (Option-Command-R, stopped only) replaces the time-pitch unit and
  reallocates the effects. If a bad sound survives a stop and restart but clears with a
  rebuild, the fault was in-process unit state; if it survives the rebuild, look at the
  device and HAL path.

## Debugging the engine

**`downstream latency is N ms` in the log fingerprints the time-pitch unit's configured
sample rate.** AUNewTimePitch reports 92.9 ms at 44.1 kHz, 85.3 at 48/96 kHz, 42.7 at
192 kHz, plus each effect's latency. If that number does not change across a sample rate
switch, the units were not reconfigured.

**Standalone harnesses are the fastest way to answer audio questions.** The `Hug*` primitives
have few dependencies and link against a test `main` directly:

```
clang -fobjc-arc -I Source -include Source/Prefix.pch \
  -framework Foundation -framework AppKit -framework Accelerate -framework AudioToolbox \
  -o t t.m Source/HugLimiter.m
```

`HugLimiter.m`, `HugLinearRamper.m`, `Utils.m` link cleanly. `Track.m` and the controllers do
not — too many dependencies. For constants defined in a file that won't link, grep the
definitions into a stub rather than retyping them, so the test uses the real values.

Audio units can be probed directly for latency, pull sizes, buffer contract and CPU without
running the app. Build buffer-overflow tests with `-fsanitize=address`.

**A freeze or silence when a track starts is in the unified log, not the app log.** The app
log shows `Error: AudioOutputUnitStart (35) after 7190 ms`; the reason is in

```
/usr/bin/log show --start "<date> <time>" --end "<date> <time>" --style compact --predicate \
  'process == "CloseEmbrace" AND (eventMessage CONTAINS "PauseIO" OR eventMessage CONTAINS "ResumeIO"
   OR eventMessage CONTAINS "IO is still disabled" OR eventMessage CONTAINS "Start failed")'
```

for the minute of the failure and for the minute the output device arrived. In
`PauseIO: <- a b c, id:N` the middle number is the HAL client's pause count for IO context N.
The context for the output device must be back at 0 once an arrival has settled; one that
ends at 1, after a `ResumeIO: -> 0 0 0`, is the fault described under Gotchas. The unified
log keeps about three days, so capture it the same day. App log timestamps are in the same
format so the two can be merged.

**Test switches** are launch arguments and are never stored:
`-HugSimulateStartFailure N[:ms]` makes the Nth output start of the launch fail after
blocking that long (2:7200 is the first Play after a passed start test), and
`-OutputSettleInterval <seconds>` overrides the settle wait (0 is the old behaviour). Pass
them with `open /full/path/CloseEmbrace.app --args ...`; several copies of the app share one
bundle identifier on this disk, so never by name.

**Logs:** `~/Library/Application Support/CloseEmbrace/Logs/`. Per-track analysis (including
`trackLoudness` and `trackPeak`) is in `.../Tracks/` as plists — useful for reasoning about
real gain staging rather than synthetic assumptions.

## Changing the EQ while it plays

Measured 2026-12-25 on Acon Digital Equalize 2 v2.1.1, loaded with the state the app had
saved and hosted the way `HugAudioEngine` hosts it. `Harness/eq_live_test.m` renders a tone
through the unit at the pace of playback, changes its settings from the main thread and
measures what each change leaves in the sound outside the tone; its header has the build
line and the changes it knows. The state it takes is one entry of the `effects` default:

```
defaults export com.ricciadams.opensource.Embrace - | python3 -c "import sys, plistlib; \
  open('/tmp/eq.plist', 'wb').write(plistlib.loads(sys.stdin.buffer.read())['effects'][0]['info'])"
eq_live_test --state /tmp/eq.plist --list
```

- **A change made through the plug-in's parameters is a glide of exactly one render buffer,**
  an S-curve that starts 50 to 150 ms after the write. Band gain, master gain, a band's own
  bypass, several parameters at once, values written back one by one and `setFullState:` all
  behave so, in all three phase modes. Rapid writes merge. So how clean a change is depends
  on the buffer. What a gain step leaves outside an 89 Hz tone at -12 dBFS peaks at:

  | Buffer | 1 dB step | 6 dB step |
  |---|---|---|
  | 4096 frames at 96 kHz (43 ms) | -106 dBFS | -88 dBFS |
  | 4096 at 192 kHz, 1024 at 44.1 kHz (21 to 23 ms) | -94 | -76 |
  | 1024 at 96 kHz (11 ms) | -81 | -63 |
  | 512 at 96 kHz (5 ms) | -67 | -48 |
  | 256 at 96 kHz (3 ms) | -52 | -36 |

  The same steps as a hard cut leave -36 and -18 dBFS. Each halving of the buffer costs 12 to
  15 dB, and a tone in the mid range reads 18 to 20 dB better throughout. A change of a decibel
  is clean at any buffer in use here; a bigger one is best made as steps of one.
- **A frequency moves as cleanly as a gain.** At 21 to 23 ms a buffer, with the band at +12 dB, a
  sixth of an octave leaves -80 dBFS or less around an 89 Hz tone inside it (a hard cut -23) and
  a whole octave in one go about -70 (a hard cut -11); around a tone at 1070 Hz they leave -101
  and -90. At 512 frames and 96 kHz the octave leaves -42. The high cut at 120 dB/Oct. taken
  past a 16 kHz tone leaves less than -120.
- **A band on Mid or Side clicks as it is switched on,** the first of them to be: for about a
  buffer the level doubles, -10 to -33 dBFS around a -12 dBFS tone. Bands on Both, Left and
  Right do not, and nor do gains and frequencies on any of them. With some bands on Mid or Side
  and others on Left or Right the unit's latency is 40 ms, and drops to 20, with a click, as the
  last of either kind is switched off.
- **Otherwise gains, frequencies and the bands' bypass leave the unit's latency alone:** 20.10 ms
  throughout. They also come back: stepping a gain up and writing the old number back leaves
  every one of the 115 parameters where it was. (A number that was set in the plug-in's own window
  may return one binary digit away: 1041.4153 Hz for 1041.4158.) With Gain-bandwidth link on that
  takes in the width it had changed, unless the width met its limit of 8 octaves on the way: a band
  of 5 octaves at -6 dB taken to 0 dB and back is 4 octaves wide.
- **A move of less than 0.05 dB or 0.05 Hz is ignored,** and reads back as the old value.
  `-[RemoteEqualizer setValues:]` gets there by way of a value 0.2 further off, written in the
  same turn of the run loop, which is heard as the one glide.
- **`shouldBypassEffect` is a hard cut at the next buffer:** -20 dBFS with one band at +6 dB.
  That is why the engine flips it only in the silence between tracks. The Bypass button in an
  effect's window and AppleScript's `bypassed` flip it whenever they are used. A bypass that
  is safe while a track plays is the bands' own `Bypass N` parameters, written together, as long
  as no band is on Mid or Side.
- **`Phase mode` moves the sound in time.** The unit's latency goes from 20 ms to 0 or
  120 ms as it is written, and `downstreamLatency` was built from the old figure. It and
  `Latency` belong to the plug-in's own window, with nothing playing.
- **The plug-in applies changes by the clock, from timers of its own on the main run loop.**
  Rendered faster than real time it shows no change at all, which a test would read as clean.
- **`[AUParameter value]` is the host's copy, not the plug-in's value.** It follows a write
  through the host, a `setFullState:`, and a change made in the plug-in's own window, which
  announces it (observers on the tree hear it one turn of the run loop later). It does not
  follow anything unannounced, such as the band width the plug-in narrows by itself with
  Gain-bandwidth link on. `AudioUnitGetParameter` on `[(AUAudioUnitV2Bridge *)unit audioUnit]`
  always gives the real value. The stale copy after `setFullState:` that
  `-[Effect _setFullState:]` works around did not show on this system.
- **The plug-in's window follows the host.** It draws with OpenGL and cannot be copied into
  a picture, so `Harness/eq_window_probe.m` checks by feel, with the window parked off every
  screen: after the host changes a band's gain or frequency, a press no longer finds the
  band's handle where it was, but above, below or beside it. Its header lists what that took.
- With the high-cut band bypassed the plug-in lets through a component of its own at half
  the sample rate, at -91 dBFS: steady, inaudible, and nothing to do with a change.

Which settings shape a band's sound depends on its kind of filter. The slope and the frequency
always do; the gain for the shelves, Peak and Tilt; the width for Peak, Notch and Band pass; the
resonance for the shelves and the cuts. `RemoteEqualizer` shows a phone those and no others.

Not measured: music in place of a tone, changes of width or filter type on a tone inside the
band, and the unit on the DAC. In the app's own graph, on the built-in speakers, every change
was seen on the level meter as it should be; what it left around the tone was not measured there.

## The phone remote

CloseEmbrace > Phone Remote… (Command-L) turns on a small HTTP server that serves one page to a
phone on the same network: the set list, guarded steps of volume, speed and the equalizer's gains
and frequencies, and five things the page asks about first (Play, Stop, moving tracks, marking them
as played or not, switching the equalizer's bands off or on). Off by default, and off means no
socket, no timer and no listener on the Player.

Four layers, each knowing only the one below:

```
RemoteWindowController   the switch, the QR code, the status line (built in code, no xib)
RemoteManager            the RemoteControlHost: the only place a phone reaches the Player
RemoteControl            the rules, the snapshot, the page; no app headers
RemoteHTTPServer         HTTP/1.1 over Network.framework; knows nothing else
```

and `RemoteEqualizer`, which `RemoteManager` asks about the EQ plug-in. It has no app headers
either, so the test harness can put the real plug-in behind the real rules.

`Resources/Remote.html` is the page, in one file. Its list is the Set List window's, drawn larger;
the top and the menu are the page's own. Three of the app's icons are in it as data URLs, between
the `art:begin` and `art:end` markers, put there by `python3 Build/EmbedRemoteArt.py`.

The lines of a track come from `+[TrackTableCellView getLineTwoLeft:…compact:]`, which the Mac's
rows use too. `compact` is for the phone: orchestra and singer by their last names (`GetLastNames`
in `Utils.m`), one who is both named once, and a cortina's artist whole, but not twice over.
`GetLastNames` shortens only what starts with a first name it knows, and nothing it is in doubt
about: no rule tells "Fervor de Buenos Aires" from a person, and a name that stays long does no
harm. A name it gets wrong goes into `Harness/last_names_test.m` first (its header has the build
line).

**What must stay true:**

- **Nothing on the network queue touches the Player, the tracks or the disk.** Requests are
  answered from a JSON snapshot. The main thread refreshes it once a second, and only while a
  phone has asked in the last ten seconds; `age` in each answer says how old it is.
- **Only a change hops to the main thread, and it carries a ticket.** If the main thread has
  not picked it up within 1.5 s the phone is told the Mac is busy and the change is dropped.
  A volume step that lands after a modal alert closes is worse than one that never lands.
- **A phone reaches the app only through what the Mac's own controls end in.** Values: `-[Player
  setVolume:]` and `-[Player setPlaybackRate:]`, the speed only while the track is
  `TrackStatusPlaying`, never while it is being prepared, when the engine is applying the track's
  own rate. Play and Stop: `-[SetlistController startPlayback]` and `-stopPlaybackWithFade`,
  which do what the Play button does, cortina timers included (left armed, one could bring the
  music back ten seconds after a Stop). Tracks: `-[TracksController moveTracks:beforeTrack:]` and
  `-markTracks:asPlayed:`, which share their row arithmetic and their rules with the drag and
  with Mark as Played. Marks go by way of `-[SetlistController markTracks:asPlayed:]`, since
  marking announces nothing and the Mac's Play button would stay as it was.
- **The app decides what is allowed, `RemoteControl` decides whether to ask it.** Locked until
  `unlock`; one change per request; every request that changes something names what it expects
  to find, and a repeated or late one is `stale`: a step the value (and a step of the speed the
  track too, `rateTrack` in the status, since the next track may well have the same speed), a
  `move` the order of the list (`orderKey`, a hash of the track identifiers), a `mark` how each
  track is marked, a `bypass` whether each band is off, `play` the track that would start and
  `stop` the track that is playing. An `undo` names the change it is to take back (below).
- **Only steps happen without a question.** Within one unlock a step of the speed or the equalizer
  keeps the value inside a span around where the unlock found it, or where the Mac has put it
  since. The volume had such a span and lost it when it had been used: it may go from the floor to
  the top in one unlock, by steps, and there is no other way for a phone to change it.
- **What takes a step back is a step the other way.** The volume, the speed and the equalizer have
  no undo, so this has to hold everywhere. The last step before the end of a range may be a short
  one (18334.8 Hz goes to 20000 and not to 20580), and a whole step back from there would end
  somewhere else. So `_lastSteps` has where the last step of each setting started, and the step the
  other way goes there, until the Mac moves the value or another track plays.
- **The page asks before it sends anything but a step or an undo.** That question, the page's lock,
  its 20 s timeout and its greyed buttons are conveniences: the rules above hold without them.
- **The page counts the 20 s, not the Mac.** They run from the last tap that was of use, and the Mac
  hears nothing of tracks being picked out or a question being read. Its own limit, 120 s from the
  last change (`sUnlockDuration`), is for a page that has gone without a word. At 30 s it cut off a
  careful move of three tracks.
- **The Mac wins.** `-_reconcileValues` and `-_reconcileEqualizer:` notice a value that is not
  where a phone left it and measure its span, or the volume's floor, again from there. The volume
  is left out while it is busy: a fade ends where it began, and following it would take the floor
  along. Nor does an unlock in the middle of one: `-_unlock` leaves `_last` alone for a volume that
  is on the move.
- **"Volume is busy" means something else moved it in the last half second.** A fade steps it
  twenty times a second. This needs nothing from the Player beyond `didUpdateVolume`, and it
  is what keeps a phone's volume out of the five seconds of a Stop.
- **The volume floor is 0.10** because `SetlistController` reads a volume under 0.025 while
  playing as Stop, also when the Command key is let go. One that was found under the floor can
  be raised, and lowered to where it was found until it has been above the floor.
- The volume steps by 0.02 of the slider, half of what the Mac's volume keys do, and the page shows
  it in percent. With `gain = slider³` that is just under 1 dB where the slider mostly stands, 0.5
  at the top and nearly 5 at the floor.
- **Taps are not lost, and do not linger.** Each step names the value it expects, so they go one at
  a time. A tap that comes while one is on its way waits for the answer (`sendStep`): with answers
  that take 60 to 250 ms, four in ten of a quick run used to go nowhere. It waits half a second at
  most, and a refusal drops those behind it, as does a tap on Stop, Play or Bypass, whose question
  comes up without waiting (`mayAsk`).
- **What is left of a track is what is left to be heard.** `remaining` ends with the fade that is
  under way or that a cortina's timer is going to start (`-[SetlistController fadeEndDate]`), where
  the Mac's own clock goes on with the file's. The status has it, and `elapsed`, once the track is
  `TrackStatusPlaying`. That takes in the auto gap before the music, where `elapsed` is below zero
  and all of the track is left. The page counts on from there by itself, less `age`, and rounds as
  `-[Player _handleEngineUpdate]` does, so that the two clocks agree. In the row it stands where
  the length was, and the length where `r2` was.
- **A phone has only the end times it is sent.** Command-T works them out anew on the Mac; a tap on
  a phone, or Option held over a row, shows the `estimatedEndTime` there is. So
  `-[SetlistController _calculateStartAndEndTimes]` runs as each track gets going
  (`-playerDidTick:`), at once when the list or the auto gap changes, half a second after a speed,
  Ignore Auto Gap, a mark, a preference or a cortina's timer called off, and ten seconds after a
  track's length becomes known. It has to follow what the player does, which is in three places:
  the gap in `-player:getNextTrack:getPadding:` and `-[Player playNextTrack]`, the speed in the
  track, and the cortina's timer, which runs from when the cortina becomes the current track and
  not from when it is heard, and lets the next track start ten seconds after the fade began,
  without a gap. A cortina with less than the five seconds of its fade left when that begins is
  over at about the same moment either way. At normal speed its own end mostly comes first (four
  times in five or more), and the next track follows after its gap, which is what the estimate
  assumes; slowed down, mostly the fade.
- **Play and Stop are not on the undo list.** A stopped track is marked as played by the app;
  marking it as not played and pressing Play is how to start it again, from a phone as on
  the Mac. `stop` during a fade is harmless: `-fadeStop` ignores it.
- **A move is of one run of tracks, given in list order,** and is undone by putting the run
  back in front of what it was in front of. `-moveTracks:beforeTrack:` refuses while
  `isDragInProgress`: a drag in the Mac's list remembers its rows by index, so nothing else
  may move rows until it is dropped.
- **Undo is about the list alone, newest change first.** `-_reconcileListWithTracks:` follows the
  changes back: each move must have left the order the next one found (`keyAfter`), each mark the
  marks the next one found, and the tracks a change depends on (`watched`: for a move, the run and
  the track it goes back in front of) must still be marked as it left them. One that does not fit
  goes, and takes no other with it: a mark leaves the order alone, so a move made before a mark
  can still be undone when the mark no longer can. So a move survives the start of an unrelated
  track, and ends when the Mac's list is rearranged or when one of its own tracks starts; a mark
  ends when anything plays, is marked or is moved on the Mac, since the app marks a track only
  where the played ones end (`orderKey` in the change).
- **Undo takes back what the page offered or nothing.** `undo.key` in the status names the change
  on offer, the request names it again, and if that is no longer so it answers `changed`. The page
  asks once a second for what the Mac looks at once a second, so it is up to two seconds behind;
  without this an Undo that the Mac had just overtaken took back the change behind it. The page has
  two such buttons, and what each says has to follow that key: the
  menu's changes its words with it, and the one beside "Moved …" goes when another change is on
  offer.
- **What the app would not take back is not offered.** A change goes on the undo list only if the
  app, asked right after it, would take it back (`-_appAllowsTakingBack:`), and stays there only
  while the list is as it was then. The last hundred are kept (`changesKept`). An undo restores the
  marks, not the time a track was played at: that is the app's, and is the time of the undo.
- **The equalizer is Equalize 2 or nothing.** `RemoteManager` takes the first one in the effect
  chain, and `RemoteEqualizer` checks that its parameters are there by name, with its gains on a
  straight line in decibels and its frequencies on one in octaves. (The ends of both are read
  from the plug-in's own text, whatever they are.) Of any other plug-in, or another layout, a
  phone is shown nothing at all. It writes gains, frequencies and the bands' own `Bypass N` and
  never the unit's bypass, `Phase mode` or `Latency`, and it reads from the plug-in itself, all
  for the reasons under "Changing the EQ while it plays". `off` in the state is the unit's
  bypass, which the page only reports.
- **Each gain and each frequency is a value like the speed.** A step names the value it
  expects, stays within a span of its own around where the unlock found it (3 dB, an octave),
  and does not leave ±12 dB or 20 Hz to 20 kHz. `RemoteControl` counts a frequency in octaves,
  so that a step is an addition for both; the host and the page have it in hertz.
- **Bypass from a phone is the bands' own switches, written together.** `restore` in the state
  is the bands a phone switched off that are still off, so that Switch on brings back those and
  not one that was off on the Mac to begin with. It is remembered only while the remote stays on:
  with every band off and nothing in `restore`, the page offers to switch all of them on, whoever
  switched them off. What a phone leaves behind, a bypass included, is saved with the other effects
  when the app quits, as a change made in the plug-in's own window is.
- **The menu is away unless it is wanted.** Where to go, the lock and, once that is open, the
  volume and the speed float over the bottom of the page (`#menu`). A tap on the lower part of the
  page brings the menu (`MENU_REACH`), as do a tap on the volume at the top, trying anything that
  needs the page unlocked, and opening the page or coming back to it. A tap anywhere else but in
  the top row sends it away and does nothing more, scrolling sends it away, and so does leaving it
  alone: for six seconds while the page is locked, until it locks itself while it is not. Unlocked
  with the menu away, a pill counts the seconds down. A question and a selection take the menu's
  place, and nothing does while tracks are in the air. `faceNow` is the one place that says which
  of these it is.
- **The list is not redrawn while a finger is on it** (`refreshList`), in the air or not yet. A
  browser loses track of a touch whose row has gone from under it and never says that it ended,
  which left a drag that nothing could finish. What changed meanwhile is drawn when the finger is
  up, and a move is asked about only if it is still possible then.
- **The page never puts another button under a finger.** The menu, the banner and what the page
  has to say all lie over the list and the equalizer and push neither, and a tap on a message goes
  no further than the message. The equalizer's rows keep the order they had when it was opened,
  though the state lists the bands by frequency, and new figures are written into the rows there
  are. The menu's own buttons do share their places (a question's yes stands where the lock did),
  so for 0.6 s after they have changed they take no tap, and are drawn faintly, and for 0.35 s after
  the menu has come up (`renderMenu`). An undo of another change is another button. Undo always
  waits 0.6 s: it asks nothing, and stands where the pill was. Only the steps of the volume and the
  speed have a place to themselves, and take a tap as soon as the page is unlocked.
- **A tap counts for the button the finger came down on** (`beganOn`), whatever is there when it
  lifts: a long hold on the lock ends where Undo has come up. And a tap on what the menu or a
  question covered counts for nothing until 0.6 s after that has gone, or 0.35 s after a message has
  (`goneFrom`): it is the second half of a double tap, or was on its way to a question that lapsed.
- **A page left open notices another version of the app.** `page` in the status names the page the
  app has, and the page loads itself again when that name changes.

Settings are `remote-enabled`, `remote-key` and `remote-port` in the user defaults. As launch
arguments they override without being stored, which is how to try the remote against the real
app and leave its settings alone:

```
open /full/path/CloseEmbrace.app --args -remote-enabled YES -remote-key test -remote-port 8270
curl -H 'X-Remote-Key: test' http://127.0.0.1:8270/api/state
```

**Testing it without the app.** `RemoteControl.m` and `RemoteHTTPServer.m` link against
Foundation and Network alone, and `RemoteEqualizer.m` against AudioToolbox.
`Harness/remote_harness.m` is a stand-in app with a fake player and a fake equalizer, driven on
stdin (`volume 0.7`, `busy 1`, `context trackB`, `block 4`), and `Harness/remote_test.py` runs
about 530 checks against it: malformed and oversized requests, the key, every refusal, steps and
the way back from them, exact undo of moves and marks, what the Mac and what playing do to the undo
list, play and stop, timeouts, a blocked main thread, a flood of clients. More stdin verbs stand
in for the Mac: `play 3`, `elapsed 100`, `drag 1`, `macmove 9 2`, `macmark 3 2`, `add`, `issue 1`,
`eq frequency4 120`, `eqgone 1`. What they do shows at the next look, once a second or at once
with `look`. The undo list outlives a lock, so a section of the tests that counts entries starts
a new harness (`fresh()`), and the first read after a start only wakes the snapshot. A test that
sends `undo` need not name the change, nor one that steps the speed the track: `command()` and
`step()` do, as the page would. `--changes 3` gives the harness a short undo list, to fill it.

```
clang -fobjc-arc -I Source -framework Foundation -framework Network -framework AudioToolbox \
  -o /tmp/remote_harness Harness/remote_harness.m \
  Source/RemoteControl.m Source/RemoteHTTPServer.m Source/RemoteEqualizer.m
python3 Harness/remote_test.py /tmp/remote_harness            # add --quick to skip the slow timeouts
```

`--equalizer saved.plist`, with a state saved as under "Changing the EQ while it plays", adds
about 120 checks that put the real plug-in in place of the fake one, and hold what is shown and
written against its own parameters; the harness takes the same argument. The parts of the script
need nothing from one another, so `--part basics` (`list`, `equalizer`, `undo`, `timeouts`, and
`plugin`, which needs `--equalizer` too), each with a `--port` of its own, run side by side in
half a minute. `--part list,equalizer,undo` takes three seconds.

What the one real plug-in cannot show, that another one or another layout of it is turned away,
is in a test of its own, which needs neither the plug-in nor the harness:

```
clang -fobjc-arc -I Source -framework Foundation -framework AudioToolbox \
  -o /tmp/eq_adapter_test Harness/eq_adapter_test.m Source/RemoteEqualizer.m && /tmp/eq_adapter_test
```

Build the harness again with `-fsanitize=address,undefined` and with `-fsanitize=thread` and run
the same tests; the script fails on any sanitizer report. With
`--simulate --page <copy of Remote.html>` the harness plays a fake set list, for working on the
page in a browser at `http://localhost:8264/#k=<token>`.

**Testing it against the real set list code without touching the real set list.** The bundle
identifiers all hang off one build setting, and the data folder follows the home directory,
so a second copy of the app can be given both to itself:

```
xcodebuild -project Embrace.xcodeproj -scheme Embrace -configuration Release build \
  CODE_SIGNING_ALLOWED=NO BUNDLE_IDENTIFIER_PREFIX=com.closeembrace.remotetest -derivedDataPath /tmp/dd-test
CFFIXED_USER_HOME=/tmp/testhome /tmp/dd-test/Build/Products/Release/CloseEmbrace.app/Contents/MacOS/CloseEmbrace \
  -remote-enabled YES -remote-key test -remote-port 8271 \
  -mainOutputAudioDevice '{DeviceUID=BuiltInSpeakerDevice;Name="MacBook Pro Speakers";}' &
open -g -a /tmp/dd-test/Build/Products/Release/CloseEmbrace.app Resources/Test\ Sounds/test_?.m4a
```

It starts with an empty set list, its own preferences domain and its own Application Support,
and the output argument keeps it off whatever device is in use. Files given on the command
line are dropped (they arrive before the set list exists), hence the `open`. The order the
table view is showing can be read back with System Events
(`value of static text 1 of UI element 1` of each row of `table 1 of scroll area 1`), which
is how a row move that left the view and the model disagreeing would show; with the screen
locked System Events sees no windows at all. Afterwards:
`defaults delete com.closeembrace.remotetest.Embrace`, `lsregister -u` the copy, and remove
both folders. (The preferences are written under the real home whatever `CFFIXED_USER_HOME`
says.)

It has no effects either. To have the EQ in it, copy the real ones into its preferences before
it is started:

```
defaults export com.ricciadams.opensource.Embrace - | python3 -c "import sys, plistlib; \
  plistlib.dump({'effects': plistlib.loads(sys.stdin.buffer.read())['effects']}, sys.stdout.buffer)" \
  | defaults import com.closeembrace.remotetest.Embrace -
```

Started with `Harness/level_probe.m` inserted, the way its header says, the copy writes what its
level meters show to a file, and that tells what a change to the EQ does to a tone inside a band.

Its rows show little but the artist. For the other columns, `defaults write
com.closeembrace.remotetest.Embrace showsAlbumArtist -bool YES` (`showsYear`, `showsGenre`) before
it is started; as launch arguments these are ignored.

Real playback can be tried the same way without a sound: add `-volume 0.1` (60 dB down) and
play generated tones of 30 Hz, which laptop speakers do not reproduce. They need a peak over
about 0.016: `-[Track _calculateSilence]` trims anything quieter as silence, and a tone that
is all silence has no length and ends as it starts. `-HugSimulateStartFailure 1:7200` then
shows a Play from a phone meeting the stuck output device: `refused` after 7.2 s, reads
answered throughout with a growing `age`, a step sent meanwhile `mac-busy`. Stop the copy with
`kill <pid>`: quitting a copy that is playing puts up a "quit while playing?" alert, and an
`osascript ... to quit` then waits two minutes for nobody.

## Gotchas found the hard way

- **`AudioConverterFillComplexBuffer` rewrites `mDataByteSize`** on its output buffers to the
  amount produced. Any buffer reused across renders must have its capacity restored first,
  otherwise it shrinks to whatever the first call requested and later, larger requests are
  silently short-filled — leaving stale audio in the tail.
- **Reconfigure guards must compare bus formats,** not just `renderResourcesAllocated` and
  `maximumFramesToRender`. A sample rate change leaves both of those untouched, so a unit will
  happily keep running at the wrong rate.
- **AUNewTimePitch is transparent at rate 1.0** (measured bit-accurate: peak −0.00 dB). This
  masks misconfiguration — a unit stuck at the wrong sample rate sounds perfect until the
  speed moves off normal and the phase vocoder starts working from the wrong numbers.
- **AUNewTimePitch overshoots peaks when speeding up** — up to +3.5 dB at +3% on dense tonal
  material — because it rewrites phase relationships between partials. Energy is unchanged;
  crest factor is not. Percussive material goes the other way and loses peak. This trips the
  emergency limiter, whose decay doubles on re-trigger up to 16 seconds, so it must be reset
  between tracks.
- **Taking hog mode on a device the system is still configuring leaves this process's IO on
  it paused for good.** coreaudiod publishes a device and then restores its saved format
  (224 ms on the iBasso, which STALLs a mute request three times), and it carries out a
  sample rate change well after the device starts reporting the new rate. Around each change
  it pauses every client's IO and resumes it at the end. If hog mode is taken in between,
  the new owner is resumed early and the resume at the end is skipped; the HAL client clamps
  its pause count at zero, so one pause is left unmatched. Every later
  `AudioOutputUnitStart` on that device object then blocks its caller for 7.2 s and returns
  35 without reaching coreaudiod. Stop and play, hog release and retake, and reconfiguring
  the output unit do not clear it; a new process does. This is why
  `-[Player _reconfigureOutput_attempt]` holds a settle deadline, why a start test follows
  an arrival, and why a failed start becomes `PlayerIssueErrorStartingOutputDevice` instead
  of being retried. Seen once (2026-11-12), on the only occasion in three months of logs
  that the selected DAC was plugged in with the app already running.
- **After a failed `AudioOutputUnitStart` the output unit still reports `IsRunning`** until
  it is stopped, which sends every `-_isRunning` branch in the engine the wrong way.
- **A modal alert started from a block on the main queue stops that queue being serviced**
  until it closes, and the device listeners are delivered there. Present one with
  `-performSelector:withObject:afterDelay:` instead, and never from inside a reconfigure
  pass, which can be running inside a device list refresh.
- **`@(expression)` is not a JSON boolean.** A comparison boxes as an integer, and a `BOOL`
  as a char on Intel, so the page receives 0 or 1 where it expects false or true. Box with
  `value ? @YES : @NO`. `NSJSONSerialization` also raises on NaN and infinity, so anything
  numeric that goes to a phone is checked with `isfinite` first.
- **A file read can wait on a permission prompt.** A harness that read the page from
  `~/Documents` on its network queue stopped answering altogether: macOS was holding the read
  behind a "would like to access files in your Documents folder" prompt. The app reads the
  page once, from its bundle, on the main thread.
- **Copying a new build over a binary that has been run gets the next launch killed** (exit
  137) on Apple Silicon, because the signature cached for that file no longer matches. Remove
  the old file first.
- **A `CODE_SIGNING_ALLOWED=NO` build is a new program to macOS each time it is rebuilt.**
  Launched against the real home it asks again for access to the Music library, in a pop-up
  that waits for a person. The isolated copy described under the phone remote does not.
- **`screencapture -l <window id>` fails with "could not create image from window" while the
  screen is locked.** For a window you own, render the view into a bitmap instead.
- **`[nil caseInsensitiveCompare:]` returns 0, which is `NSOrderedSame`.** A nil genre
  compares equal to everything. Length-check first.
- Menu items created in `AppDelegate` are validated by **`AppDelegate`**, not by the
  controller that implements the action. Validation must be forwarded explicitly.

## The deployment target this fork is used with

Worth knowing because it exercises paths most setups never touch:

- **Mono, 96 kHz ALAC** files, played on an external DAC at 96 or **192 kHz**, hog mode on,
  4096-frame buffers. Mono plus a sample rate mismatch is the rarest path in `HugAudioSource`
  — the input block converts into a reused scratch buffer instead of the unit's own. If
  something sounds wrong, look there first.
- A third-party EQ (Acon Digital Equalize 2) is in the effect chain, contributing ~20 ms of
  latency that is constant across sample rates.
- Tango transfers are normalised close to full scale: peaks 0.70–1.00 with 0–3 dB of native
  headroom, loudness −25.6 to −10.9 LUFS. Consequently the peak guard in
  `-_updateLoudnessAndPreAmp` pins many tracks at exactly 0 dBFS, leaving nothing for
  downstream overshoot, and Match Loudness cannot fully equalise them — the ceiling caps the
  boost the quiet ones need.

## Conventions

Match the surrounding style: two blank lines between methods, `-` prefixed private methods,
`s`-prefixed file-static C functions, `Hug*` for the audio layer (portable, no AppKit).
Comments explain *why*, and are used sparingly.
