// Part of CloseEmbrace, a fork of Embrace by Ricci Adams
// MIT License (or) 1-clause BSD License

#import "RemoteManager.h"

#import "RemoteControl.h"
#import "RemoteEqualizer.h"
#import "AppDelegate.h"
#import "Effect.h"
#import "Player.h"
#import "Preferences.h"
#import "SetlistController.h"
#import "Track.h"
#import "TracksController.h"
#import "TrackTableCellView.h"
#import "TrackTableView.h"

#import <CommonCrypto/CommonDigest.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>

NSString * const RemoteManagerDidUpdateNotification = @"RemoteManagerDidUpdate";

// Launch arguments override all three without storing anything, which is how a test run
// leaves the real settings alone:  -remote-enabled YES -remote-key test -remote-port 8270
static NSString * const sEnabledKey = @"remote-enabled";
static NSString * const sKeyKey     = @"remote-key";
static NSString * const sPortKey    = @"remote-port";

static const NSInteger sDefaultPort = 8264;

// A tap is two percent of the slider, half of what the Mac's own volume keys move it by. That is
// about a decibel in the middle of it and half a decibel at the top (-[Player setVolume:] cubes it).
static const double sVolumeStep = 0.02;

// SetlistController takes a volume under 0.025 while playing to mean Stop. A phone must
// never be able to turn it down to that, so it cannot go anywhere near it.
static const double sVolumeFloor = 0.10;

static const double sRateSpan = 0.015;

// Six taps take a gain or a frequency of the equalizer as far as one unlock can: three
// decibels, or an octave. A tap has been measured to leave no click at any buffer in use here
// ("Changing the EQ while it plays" in CLAUDE.md).
static const double sEqualizerStepDecibels  = 0.5;
static const double sEqualizerSpanDecibels  = 3.0;
static const double sEqualizerLimitDecibels = 12.0;

static const double sEqualizerStepOctaves      = 1.0 / 6.0;
static const double sEqualizerSpanOctaves      = 1.0;
static const double sEqualizerLowestFrequency  = 20.0;
static const double sEqualizerHighestFrequency = 20000.0;

// The page locks itself 20 s after it was last touched. This is for one that has gone without a
// word, and is far longer: of tracks being picked out and a question being read the Mac hears nothing.
static const NSTimeInterval sUnlockDuration = 120.0;

static const NSUInteger sChangesKept = 100;

// A volume that something other than a phone moved this recently is being moved: a fade
// steps it twenty times a second, a drag of the Mac's slider almost as often.
static const NSTimeInterval sVolumeBusyInterval = 0.5;


static NSNumber *sGetBoolean(BOOL value)
{
    return value ? @YES : @NO;
}


static NSNumber *sGetNumber(double value)
{
    return isfinite(value) ? @(value) : @0;
}


static NSString *sMakeKey(void)
{
    // No 0, 1, l or o: the key is sometimes read off a screen and typed.
    static const char sAlphabet[] = "abcdefghijkmnpqrstuvwxyz23456789";

    NSMutableString *result = [NSMutableString string];

    for (NSInteger i = 0; i < 24; i++) {
        [result appendFormat:@"%c", sAlphabet[arc4random_uniform((uint32_t)(sizeof(sAlphabet) - 1))]];
    }

    return result;
}


// Tells one version of the page from another. A phone may still have the last one open.
static NSString *sGetNameOfPage(NSData *page)
{
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256([page bytes], (CC_LONG)[page length], digest);

    return [NSString stringWithFormat:@"%02x%02x%02x%02x", digest[0], digest[1], digest[2], digest[3]];
}


@interface RemoteManager () <RemoteControlHost, PlayerListener>
@end


@implementation RemoteManager {
    RemoteControl *_control;
    NSString      *_key;
    NSString      *_pageName;

    BOOL          _settingVolume;
    NSTimeInterval _lastForeignVolumeChange;

    RemoteEqualizer *_equalizer;
    NSHashTable<AUAudioUnit *> *_unusableEqualizerUnits;
}


+ (instancetype) sharedInstance
{
    static RemoteManager *sSharedInstance = nil;
    static dispatch_once_t onceToken;

    dispatch_once(&onceToken, ^{
        sSharedInstance = [[RemoteManager alloc] init];
    });

    return sSharedInstance;
}


- (instancetype) init
{
    if ((self = [super init])) {
        _unusableEqualizerUnits = [NSHashTable weakObjectsHashTable];

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

        _port = [defaults integerForKey:sPortKey];
        if (_port < 1024 || _port > 65535) _port = sDefaultPort;

        _key = [defaults stringForKey:sKeyKey];

        _enabled = [defaults boolForKey:sEnabledKey];
        if (_enabled) [self _start];
    }

    return self;
}


#pragma mark - Private Methods

- (void) _start
{
    if (![_key length]) {
        _key = sMakeKey();
        [[NSUserDefaults standardUserDefaults] setObject:_key forKey:sKeyKey];
    }

    if (!_control) {
        // Read once, here. The provider below runs on the network queue for every page load,
        // and nothing there may wait on a disk.
        NSURL  *pageURL = [[NSBundle mainBundle] URLForResource:@"Remote" withExtension:@"html"];
        NSData *page    = pageURL ? [NSData dataWithContentsOfURL:pageURL] : nil;

        if (!page) {
            EmbraceLog(@"Remote", @"Remote.html is missing from the bundle, so the remote stays off");
            return;
        }

        _pageName = sGetNameOfPage(page);

        RemoteControlLimits limits = { 0 };

        limits.volumeStep         = sVolumeStep;
        limits.volumeFloor        = sVolumeFloor;
        limits.rateStep           = TrackPlaybackRateStep;
        limits.rateSpan           = sRateSpan;
        limits.rateMinimum        = TrackPlaybackRateMinimum;
        limits.rateMaximum        = TrackPlaybackRateMaximum;
        limits.unlockDuration     = sUnlockDuration;
        limits.changesKept        = sChangesKept;

        limits.equalizerStepDecibels  = sEqualizerStepDecibels;
        limits.equalizerSpanDecibels  = sEqualizerSpanDecibels;
        limits.equalizerLimitDecibels = sEqualizerLimitDecibels;

        limits.equalizerStepOctaves      = sEqualizerStepOctaves;
        limits.equalizerSpanOctaves      = sEqualizerSpanOctaves;
        limits.equalizerLowestFrequency  = sEqualizerLowestFrequency;
        limits.equalizerHighestFrequency = sEqualizerHighestFrequency;

        _control = [[RemoteControl alloc] initWithHost:self limits:limits];

        [_control setPageProvider:^{
            return page;
        }];
    }

    EmbraceLog(@"Remote", @"starting on port %ld", (long)_port);

    [_control setToken:_key];
    [[Player sharedInstance] addListener:self];
    [_control startOnPort:(uint16_t)_port];
}


- (void) _stop
{
    EmbraceLog(@"Remote", @"stopping");

    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_noteStatusChanged) object:nil];

    [_control stop];
    [[Player sharedInstance] removeListener:self];

    _equalizer = nil;
}


- (void) _postDidUpdate
{
    [[NSNotificationCenter defaultCenter] postNotificationName:RemoteManagerDidUpdateNotification object:self];
}


// The Player calls its listeners from the middle of whatever it is doing. Looking at it then
// could catch it half way through a track change, so the look is put off until it is done.
- (void) _noteStatusChangedSoon
{
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_noteStatusChanged) object:nil];
    [self performSelector:@selector(_noteStatusChanged) withObject:nil afterDelay:0 inModes:@[ NSRunLoopCommonModes ]];
}


- (void) _noteStatusChanged
{
    [_control noteStatusChanged];
}


- (SetlistController *) _setlistController
{
    return [GetAppDelegate() setlistController];
}


- (TracksController *) _tracksController
{
    return [[self _setlistController] tracksController];
}


- (NSArray<Track *> *) _tracks
{
    return [[self _tracksController] tracks];
}


- (Track *) _trackWithIdentifier:(NSString *)identifier
{
    if (!identifier) return nil;

    for (Track *track in [self _tracks]) {
        if ([[[track UUID] UUIDString] isEqualToString:identifier]) return track;
    }

    return nil;
}


// The tracks with these identifiers, in the order given, or nil unless every one of them is
// in the list.
- (NSArray<Track *> *) _tracksWithIdentifiers:(NSArray<NSString *> *)identifiers
{
    NSMutableDictionary<NSString *, Track *> *map = [NSMutableDictionary dictionary];

    for (Track *track in [self _tracks]) {
        NSString *identifier = [[track UUID] UUIDString];
        if (identifier) [map setObject:track forKey:identifier];
    }

    NSMutableArray<Track *> *result = [NSMutableArray arrayWithCapacity:[identifiers count]];

    for (NSString *identifier in identifiers) {
        Track *track = [map objectForKey:identifier];
        if (!track) return nil;

        [result addObject:track];
    }

    return result;
}


// The equalizer a phone may change: the first one in the effect chain that is known. Looked
// for each time, since effects are added and removed on the Mac.
- (RemoteEqualizer *) _equalizer
{
    for (Effect *effect in [[Player sharedInstance] effects]) {
        AUAudioUnit *audioUnit = [effect audioUnit];

        if (![RemoteEqualizer knowsAudioUnit:audioUnit] || [_unusableEqualizerUnits containsObject:audioUnit]) continue;
        if (audioUnit == [_equalizer audioUnit]) return _equalizer;

        RemoteEqualizer *equalizer = [RemoteEqualizer equalizerWithAudioUnit:audioUnit];

        if (equalizer) {
            _equalizer = equalizer;
            return equalizer;
        }

        // Another version of the plug-in, most likely. Nothing is guessed about it.
        [_unusableEqualizerUnits addObject:audioUnit];
        EmbraceLog(@"Remote", @"the equalizer is not laid out as expected, so a phone is not offered it");
    }

    _equalizer = nil;

    return nil;
}


#pragma mark - RemoteControlHost

- (double) remoteControlVolume
{
    return [[Player sharedInstance] volume];
}


- (void) remoteControlSetVolume:(double)volume
{
    // The same call the Mac's own slider and the AppleScript "volume" property end in.
    _settingVolume = YES;
    [[Player sharedInstance] setVolume:volume];
    _settingVolume = NO;
}


- (BOOL) remoteControlIsVolumeBusy
{
    return ([NSDate timeIntervalSinceReferenceDate] - _lastForeignVolumeChange) < sVolumeBusyInterval;
}


- (double) remoteControlPlaybackRate
{
    return [[Player sharedInstance] playbackRate];
}


- (void) remoteControlSetPlaybackRate:(double)rate
{
    // The Speed Up and Slow Down menu items end in this call too: it ramps over three
    // seconds and the new speed stays with the track.
    [[Player sharedInstance] setPlaybackRate:rate];
}


- (NSString *) remoteControlPlaybackRateContext
{
    Player *player = [Player sharedInstance];
    Track  *track  = [player currentTrack];

    // Not while a track is being prepared. The engine applies a track's own speed at that
    // boundary, and nothing else should be writing to the units then.
    if (![player isPlaying] || [track trackStatus] != TrackStatusPlaying) return nil;

    return [[track UUID] UUIDString];
}


- (NSDictionary *) remoteControlStatus
{
    Player      *player      = [Player sharedInstance];
    Preferences *preferences = [Preferences sharedInstance];

    Track *track   = [player currentTrack];
    BOOL   playing = [player isPlaying];

    __block NSString *playingColor   = nil;
    __block NSString *selectionColor = nil;

    NSString *(^getString)(NSColor *) = ^NSString *(NSColor *color) {
        color = [color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        if (!color) return nil;

        return [NSString stringWithFormat:@"#%02lX%02lX%02lX",
            lround([color redComponent]   * 255.0),
            lround([color greenComponent] * 255.0),
            lround([color blueComponent]  * 255.0)];
    };

    PerformWithAppearance([NSApp effectiveAppearance], ^{
        playingColor   = getString(TrackTableViewGetPlayingTextColor());
        selectionColor = getString(TrackTableViewGetRowHighlightColor(YES));
    });

    NSMutableDictionary *look = [NSMutableDictionary dictionary];

    [look setObject:sGetBoolean(IsAppearanceDarkAqua(nil))               forKey:@"dark"];
    [look setObject:@([preferences numberOfLayoutLines])                 forKey:@"lines"];
    [look setObject:sGetBoolean([preferences usesLargerText])            forKey:@"larger"];
    [look setObject:sGetBoolean([preferences shortensPlayedTracks])      forKey:@"shortens"];
    [look setObject:sGetBoolean([preferences showsPlayingStatus])        forKey:@"speaker"];
    [look setObject:sGetBoolean([preferences showsLabelStripes])         forKey:@"stripes"];
    [look setObject:sGetBoolean([preferences showsLabelDots])            forKey:@"dots"];
    [look setObject:sGetBoolean([preferences showsStatusShape])          forKey:@"shape"];

    if (playingColor)   [look setObject:playingColor   forKey:@"playingColor"];
    if (selectionColor) [look setObject:selectionColor forKey:@"selectionColor"];

    NSString *currentID = [[track UUID] UUIDString];

    NSMutableDictionary *status = [NSMutableDictionary dictionary];

    [status setObject:sGetBoolean(playing)                        forKey:@"playing"];
    [status setObject:@([player issue])                           forKey:@"issue"];
    [status setObject:(currentID ? currentID : (id)[NSNull null]) forKey:@"current"];
    [status setObject:_pageName                                   forKey:@"page"];
    [status setObject:look                                        forKey:@"look"];

    if (playing && [track trackStatus] == TrackStatusPlaying) {
        NSTimeInterval remaining   = [player timeRemaining];
        NSDate        *fadeEndDate = [[self _setlistController] fadeEndDate];

        // Unlike the clock in the Set List window, which is that of the file, what is left here is
        // left to be heard: a cortina is mostly faded out long before its end.
        if (fadeEndDate) remaining = MIN(remaining, MAX([fadeEndDate timeIntervalSinceNow], 0));

        [status setObject:sGetNumber([player timeElapsed]) forKey:@"elapsed"];
        [status setObject:sGetNumber(remaining)            forKey:@"remaining"];
    }

    return status;
}


- (NSArray *) remoteControlTracks
{
    BOOL showsDuplicates = [[Preferences sharedInstance] showsDuplicateStatus];

    NSMutableArray *result = [NSMutableArray array];

    for (Track *track in [self _tracks]) {
        NSMutableDictionary *dictionary = [NSMutableDictionary dictionary];

        NSString *lineTwoLeft    = nil;
        NSString *lineTwoRight   = nil;
        NSString *lineThreeLeft  = nil;
        NSString *lineThreeRight = nil;

        // From the row view, so that the phone shows the lines that the Mac shows, names shortened.
        [TrackTableCellView getLineTwoLeft: &lineTwoLeft
                              lineTwoRight: &lineTwoRight
                             lineThreeLeft: &lineThreeLeft
                            lineThreeRight: &lineThreeRight
                                  forTrack: track
                                   compact: YES];

        NSString   *identifier = [[track UUID] UUIDString];
        NSString   *title      = [track title];
        TrackStatus status     = [track trackStatus];

        [dictionary setObject:(identifier ? identifier : @"") forKey:@"id"];
        [dictionary setObject:(title ? title : @"")           forKey:@"title"];
        [dictionary setObject:@(status)                       forKey:@"status"];

        [dictionary setObject:[TrackTableCellView durationStringForTrack:track] forKey:@"time"];

        if ([lineTwoLeft    length]) [dictionary setObject:lineTwoLeft    forKey:@"l2"];
        if ([lineTwoRight   length]) [dictionary setObject:lineTwoRight   forKey:@"r2"];
        if ([lineThreeLeft  length]) [dictionary setObject:lineThreeLeft  forKey:@"l3"];
        if ([lineThreeRight length]) [dictionary setObject:lineThreeRight forKey:@"r3"];

        TrackLabel label = [track trackLabel];
        if (label > TrackLabelNone && label <= TrackLabelPurple) {
            [dictionary setObject:@(label) forKey:@"label"];
        }

        if ([track stopsAfterPlaying])                  [dictionary setObject:@YES forKey:@"stop"];
        if ([track ignoresAutoGap])                     [dictionary setObject:@YES forKey:@"gap"];
        if (showsDuplicates && [track isDuplicate])     [dictionary setObject:@YES forKey:@"dup"];
        if ([track error])                              [dictionary setObject:@YES forKey:@"error"];

        // When it was played, or when it will end. Whole seconds, so that the list is not
        // sent to the phone again each time an estimate moves by a hair. While nothing is
        // playing the estimate is an interval from now, and is sent as one.
        if (status == TrackStatusPlayed) {
            NSDate *date = [track playedTimeDate];
            if (date) [dictionary setObject:@(round([date timeIntervalSince1970])) forKey:@"at"];

        } else {
            NSTimeInterval endTime = [track estimatedEndTime];

            if (endTime >= (60 * 60 * 24 * 7)) {
                NSDate *date = [track estimatedEndTimeDate];

                // The estimate knows nothing of a fade by Stop, and may be older than a cortina's.
                // What is left in the status goes by both.
                if (status == TrackStatusPreparing || status == TrackStatusPlaying) {
                    NSDate *fadeEndDate = [[self _setlistController] fadeEndDate];
                    if (fadeEndDate) date = [date earlierDate:fadeEndDate];
                }

                if (date) [dictionary setObject:@(round([date timeIntervalSince1970])) forKey:@"at"];

            } else if (endTime > 0) {
                [dictionary setObject:@(round(endTime)) forKey:@"in"];
            }
        }

        [result addObject:dictionary];
    }

    return result;
}


- (BOOL) remoteControlCanMoveTracks:(NSArray<NSString *> *)identifiers beforeTrack:(NSString *)beforeIdentifier
{
    NSArray<Track *> *tracks = [self _tracksWithIdentifiers:identifiers];
    Track *beforeTrack = [self _trackWithIdentifier:beforeIdentifier];

    // A place that was named and is not in the list is no place at all, and must not be
    // taken for the end of the list.
    if (!tracks || (beforeIdentifier && !beforeTrack)) return NO;

    return [[self _tracksController] canMoveTracks:tracks beforeTrack:beforeTrack];
}


- (BOOL) remoteControlMoveTracks:(NSArray<NSString *> *)identifiers beforeTrack:(NSString *)beforeIdentifier
{
    NSArray<Track *> *tracks = [self _tracksWithIdentifiers:identifiers];
    Track *beforeTrack = [self _trackWithIdentifier:beforeIdentifier];

    if (!tracks || (beforeIdentifier && !beforeTrack)) return NO;

    // What a drag within the Mac's own list ends in: the same rows move, the same
    // notification goes out, and the set list is saved the same way.
    return [[self _tracksController] moveTracks:tracks beforeTrack:beforeTrack];
}


- (BOOL) remoteControlIsOrderBusy
{
    return [[self _tracksController] isDragInProgress];
}


- (BOOL) remoteControlCanMarkTracks:(NSArray<NSString *> *)identifiers asPlayed:(BOOL)played
{
    NSArray<Track *> *tracks = [self _tracksWithIdentifiers:identifiers];
    return tracks && [[self _tracksController] canMarkTracks:tracks asPlayed:played];
}


- (BOOL) remoteControlMarkTracks:(NSArray<NSString *> *)identifiers asPlayed:(BOOL)played
{
    NSArray<Track *> *tracks = [self _tracksWithIdentifiers:identifiers];

    // What Mark as Played in the Mac's menu does, for these tracks in place of the selection.
    return tracks && [[self _setlistController] markTracks:tracks asPlayed:played];
}


- (NSString *) remoteControlTrackToStart
{
    SetlistController *controller = [self _setlistController];

    // Only when the Mac's own button is showing Play and can be pressed. With a problem on
    // the output device it shows that instead, and the problem is dealt with at the Mac.
    if ([controller preferredPlaybackAction] != PlaybackActionPlay) return nil;
    if (![controller isPreferredPlaybackActionEnabled])             return nil;

    return [[[[self _tracksController] firstQueuedTrack] UUID] UUIDString];
}


- (NSString *) remoteControlTrackToStop
{
    return [[[[Player sharedInstance] currentTrack] UUID] UUIDString];
}


- (BOOL) remoteControlStart
{
    return [[self _setlistController] startPlayback];
}


- (BOOL) remoteControlStop
{
    // The second click on the Mac's Stop button: a fade over five seconds, then the stop.
    return [[self _setlistController] stopPlaybackWithFade];
}


- (NSDictionary *) remoteControlEqualizer
{
    RemoteEqualizer *equalizer = [self _equalizer];
    if (!equalizer) return nil;

    NSMutableDictionary *result = [[equalizer dictionaryRepresentation] mutableCopy];

    // The engine switches the whole chain off for tracks of some genres, and the Bypass item
    // of an effect's window does the same by hand. The page says so: nothing changed on it
    // is heard until the chain is back on.
    [result setObject:sGetBoolean([[equalizer audioUnit] shouldBypassEffect]) forKey:@"off"];

    return result;
}


- (BOOL) remoteControlSetEqualizerValues:(NSDictionary<NSString *, NSNumber *> *)values
{
    // What a drag or a click in the plug-in's own window ends in: a write to a parameter of
    // the plug-in. Saved as that is, with the rest of the effects when the app quits.
    return [[self _equalizer] setValues:values];
}


- (void) remoteControl:(RemoteControl *)remoteControl didLogMessage:(NSString *)message
{
    EmbraceLog(@"Remote", @"%@", message);
}


- (void) remoteControlDidUpdate:(RemoteControl *)remoteControl
{
    [self _postDidUpdate];
}


#pragma mark - PlayerListener

- (void) player:(Player *)player didUpdatePlaying:(BOOL)playing
{
    [self _noteStatusChangedSoon];
}


- (void) player:(Player *)player didUpdateIssue:(PlayerIssue)issue
{
    [self _noteStatusChangedSoon];
}


- (void) player:(Player *)player didUpdateVolume:(double)volume
{
    if (!_settingVolume) {
        _lastForeignVolumeChange = [NSDate timeIntervalSinceReferenceDate];
    }
}


- (void) player:(Player *)player didInterruptPlaybackWithReason:(PlayerInterruptionReason)reason { }


- (void) player:(Player *)player didFinishTrack:(Track *)finishedTrack
{
    [self _noteStatusChangedSoon];
}


- (void) playerDidTick:(Player *)player { }


#pragma mark - Public Methods

- (void) resetKey
{
    _key = sMakeKey();
    [[NSUserDefaults standardUserDefaults] setObject:_key forKey:sKeyKey];

    EmbraceLog(@"Remote", @"the key was replaced");

    [_control setToken:_key];
    [self _postDidUpdate];
}


#pragma mark - Accessors

- (void) setEnabled:(BOOL)enabled
{
    if (_enabled == enabled) return;

    _enabled = enabled;
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:sEnabledKey];

    if (enabled) {
        [self _start];
    } else {
        [self _stop];
    }

    [self _postDidUpdate];
}


- (BOOL) isListening
{
    return _enabled && [_control isListening];
}


- (BOOL) isUnlocked
{
    return _enabled && [_control isUnlocked];
}


- (NSString *) errorString
{
    return _enabled ? [_control errorString] : nil;
}


- (NSDate *) lastContactDate
{
    return [_control lastContactDate];
}


- (NSArray<NSString *> *) linkStrings
{
    NSMutableArray *assigned  = [NSMutableArray array];
    NSMutableArray *selfGiven = [NSMutableArray array];

    struct ifaddrs *addresses = NULL;

    if (getifaddrs(&addresses) == 0) {
        for (struct ifaddrs *address = addresses; address; address = address->ifa_next) {
            if (!address->ifa_addr || address->ifa_addr->sa_family != AF_INET) continue;

            unsigned int flags = address->ifa_flags;
            if (!(flags & IFF_UP) || !(flags & IFF_RUNNING) || (flags & IFF_LOOPBACK)) continue;

            char buffer[INET_ADDRSTRLEN];
            struct sockaddr_in *in = (struct sockaddr_in *)address->ifa_addr;
            if (!inet_ntop(AF_INET, &in->sin_addr, buffer, sizeof(buffer))) continue;

            NSString *host = @(buffer);
            NSString *link = [NSString stringWithFormat:@"http://%@:%ld/#k=%@", host, (long)_port, _key ? _key : @""];

            // 169.254 is what an interface gives itself when nothing answered it. A phone is
            // rarely on the other end of one, so those go last.
            if ([host hasPrefix:@"169.254."]) {
                [selfGiven addObject:link];
            } else {
                [assigned addObject:link];
            }
        }

        freeifaddrs(addresses);
    }

    return [assigned arrayByAddingObjectsFromArray:selfGiven];
}


@end
