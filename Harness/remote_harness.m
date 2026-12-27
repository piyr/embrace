// Stand-in app for the phone remote: runs RemoteControl against a fake player so the server,
// the guard rules and the page can be exercised without CloseEmbrace or any audio.
//
//   remote_harness --port 8264 --token test --page /path/Remote.html [--unlock 120] [--simulate]
//                  [--equalizer saved.plist] [--changes 100]
//
// --changes is how many moves and marks can be taken back, so that a test can fill that list.
//
// The equalizer is a stand-in too, with the bands of the one this fork is used with, unless
// --equalizer names a saved state (the "info" data of an entry of the app's "effects" default,
// as a file). Then it is the real plug-in, loaded here and reached through RemoteEqualizer as
// the app reaches it.
//
// Lines on stdin drive the fake "Mac side":
//   volume 0.7     someone moved the slider on the Mac
//   rate 1.01      someone changed the speed on the Mac
//   busy 1|0       a fade is (not) in progress
//   context X|-    the playing track changed / nothing is playing
//   play 3         the track at index 3 is playing and the ones before it are played
//   drag 1|0       a drag is (not) in progress in the Mac's own list
//   macmove 9 2    someone dragged the track at index 9 to index 2 on the Mac
//   add            someone added a track to the end of the list on the Mac
//   macmark 3 2    someone marked the track at index 3 as played (2) or not (0) on the Mac
//   elapsed 100    the playing track has played for so many seconds (less than 0 is the gap before it)
//   issue 1|0      the output device has (no longer has) a problem
//   page X         the app has been replaced by one with another page, which it calls X
//   eq gain4 2.5   someone set that gain of the equalizer in its own window (or frequency4 120,
//                  or bypass4 1)
//   eqband 2 0|1   band 2 of the equalizer is (no longer) switched to no filter at all
//   eqgone 1|0     the equalizer is (no longer) out of the effect chain
//   eqoff 1|0      the app has (no longer has) its effects switched off for the track
//   eqrefuse 1|0   the equalizer does (no longer does) refuse to be written to
//   eqstuck 1|0    it takes what is written (no longer does) and does nothing with it
//   eqplug Gain_4 0.55   the real plug-in changes that parameter by itself, and tells nobody
//   eqdump         prints every parameter of the real plug-in, under its own names, as JSON
//   look           the remote looks at all of this now, and not at its next tick
//   block 3        hold the main thread for 3 seconds
//   stop           turn the remote off, as the Mac's switch would
//   restart        turn it back on
//   quit

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import "RemoteControl.h"
#import "RemoteEqualizer.h"

static const double sMaxVolume = 1.0 - (2.0 / 32767.0);

// The plug-in keeps a gain as a float from 0 to 1 that stands for -36 to +36 dB, and a
// frequency as one that stands for 20 Hz to 40 kHz, so a number that is written does not come
// back as quite the one that was sent. The stand-in does the same.
static double sGetStoredGain(double decibels)
{
    float stored = (float)fmax(0.0, fmin(1.0, 0.5 + (decibels / 72.0)));
    return -36.0 + (72.0 * (double)stored);
}


static double sGetStoredFrequency(double hertz)
{
    float stored = (float)fmax(0.0, fmin(1.0, (hertz > 0) ? (log(hertz / 20.0) / log(2000.0)) : 0));
    return 20.0 * pow(2000.0, (double)stored);
}


@interface FakeHost : NSObject <RemoteControlHost>
@property (nonatomic) double volume;
@property (nonatomic) double rate;
@property (nonatomic) BOOL busy;
@property (nonatomic) BOOL simulate;
@property (nonatomic) NSString *context;
@property (nonatomic) NSMutableArray<NSMutableDictionary *> *tracks;
@property (nonatomic) NSInteger playingIndex;
@property (nonatomic) double elapsed;
@property (nonatomic) BOOL dark;
@property (nonatomic) BOOL badState;
@property (nonatomic) BOOL dragging;
@property (nonatomic) BOOL issue;
@property (nonatomic, copy) NSString *pageName;
@property (nonatomic) BOOL fading;
@property (nonatomic) NSMutableDictionary<NSString *, NSNumber *> *marks;
@property (nonatomic, weak) RemoteControl *remote;

// The stand-in equalizer: its bands as the page is sent them, each with whether it is in use,
// and its settings by name.
@property (nonatomic) NSMutableArray<NSMutableDictionary *> *bands;
@property (nonatomic) NSMutableDictionary<NSString *, NSNumber *> *gains;
@property (nonatomic) NSMutableDictionary<NSString *, NSNumber *> *frequencies;
@property (nonatomic) NSMutableDictionary<NSString *, NSNumber *> *switches;
@property (nonatomic) BOOL equalizerGone;
@property (nonatomic) BOOL equalizerOff;
@property (nonatomic) BOOL equalizerRefuses;
@property (nonatomic) BOOL equalizerStuck;
@property (nonatomic) RemoteEqualizer *realEqualizer;
@end


@implementation FakeHost

- (double) remoteControlVolume { return _volume; }

- (void) remoteControlSetVolume:(double)volume
{
    if (volume < 0) volume = 0;
    if (volume > sMaxVolume) volume = sMaxVolume;
    _volume = volume;
}

- (BOOL) remoteControlIsVolumeBusy { return _busy; }

- (double) remoteControlPlaybackRate { return _rate; }

- (void) remoteControlSetPlaybackRate:(double)rate
{
    if (rate < 0.97) rate = 0.97;
    if (rate > 1.03) rate = 1.03;
    _rate = rate;
}

- (NSString *) remoteControlPlaybackRateContext { return _context; }


- (NSDictionary *) remoteControlStatus
{
    if (_badState) return @{ @"issue": @(NAN) };

    BOOL playing = (_context != nil);
    NSInteger playingAt = playing ? [self _indexOfIdentifier:_context] : NSNotFound;
    NSDictionary *track = (playingAt != NSNotFound) ? [_tracks objectAtIndex:playingAt] : nil;

    NSMutableDictionary *status = [@{
        @"playing":    @(playing),
        @"issue":      @(_issue ? 1 : 0),
        @"current":    track ? [track objectForKey:@"id"] : [NSNull null],
        @"page":       _pageName ?: @"harness",
        @"look": @{
            @"dark": @(_dark), @"lines": @2, @"larger": @NO, @"shortens": @NO,
            @"speaker": @YES, @"stripes": @YES, @"dots": @NO, @"shape": @NO,
            @"playingColor": _dark ? @"#A6D0FF" : @"#1866E9",
            @"selectionColor": _dark ? @"#0058D0" : @"#0063E1"
        }
    } mutableCopy];

    if (track) {
        double duration = [[track objectForKey:@"seconds"] doubleValue];

        [status setObject:@(_elapsed)                              forKey:@"elapsed"];
        [status setObject:@(fmax(duration - fmax(_elapsed, 0), 0)) forKey:@"remaining"];
    }

    return status;
}


// As Track does: 0 queued, 1 playing, 2 played. A track is played when it is before the
// playing one, or when it has been marked so.
- (NSInteger) _statusAtIndex:(NSInteger)i
{
    NSString *identifier = [[_tracks objectAtIndex:i] objectForKey:@"id"];
    NSNumber *mark = [_marks objectForKey:identifier];

    if (_context && [identifier isEqual:_context]) return 1;
    if (mark) return [mark integerValue];

    return 0;
}


- (NSInteger) _indexOfIdentifier:(NSString *)identifier
{
    for (NSInteger i = 0; i < (NSInteger)[_tracks count]; i++) {
        if ([[[_tracks objectAtIndex:i] objectForKey:@"id"] isEqual:identifier]) return i;
    }

    return NSNotFound;
}


// The rows of these tracks if they are next to each other and in order, else nil.
- (NSIndexSet *) _runOfIdentifiers:(NSArray<NSString *> *)identifiers
{
    if (![identifiers count]) return nil;

    NSInteger first = [self _indexOfIdentifier:[identifiers firstObject]];
    if (first == NSNotFound || first + (NSInteger)[identifiers count] > (NSInteger)[_tracks count]) return nil;

    for (NSInteger i = 0; i < (NSInteger)[identifiers count]; i++) {
        if (![[[_tracks objectAtIndex:(first + i)] objectForKey:@"id"] isEqual:[identifiers objectAtIndex:i]]) return nil;
    }

    return [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(first, [identifiers count])];
}


// The rules of -[TracksController canMoveTracks:beforeTrack:].
- (BOOL) remoteControlCanMoveTracks:(NSArray<NSString *> *)identifiers beforeTrack:(NSString *)beforeIdentifier
{
    if (_dragging) return NO;

    NSIndexSet *rows = [self _runOfIdentifiers:identifiers];
    if (!rows) return NO;

    for (NSUInteger i = [rows firstIndex]; i <= [rows lastIndex]; i++) {
        if ([self _statusAtIndex:i] != 0) return NO;
    }

    if (beforeIdentifier) {
        NSInteger beforeIndex = [self _indexOfIdentifier:beforeIdentifier];
        if (beforeIndex == NSNotFound || [rows containsIndex:beforeIndex] || [self _statusAtIndex:beforeIndex] != 0) return NO;
    }

    return YES;
}


- (BOOL) remoteControlMoveTracks:(NSArray<NSString *> *)identifiers beforeTrack:(NSString *)beforeIdentifier
{
    if (![self remoteControlCanMoveTracks:identifiers beforeTrack:beforeIdentifier]) return NO;

    NSIndexSet *rows = [self _runOfIdentifiers:identifiers];
    NSInteger   row  = beforeIdentifier ? [self _indexOfIdentifier:beforeIdentifier] : (NSInteger)[_tracks count];

    if (row >= (NSInteger)[rows firstIndex] && row <= (NSInteger)[rows lastIndex] + 1) return NO;

    NSArray *moving = [_tracks objectsAtIndexes:rows];
    [_tracks removeObjectsAtIndexes:rows];

    NSInteger at = beforeIdentifier ? [self _indexOfIdentifier:beforeIdentifier] : (NSInteger)[_tracks count];
    [_tracks insertObjects:moving atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(at, [moving count])]];

    return YES;
}


// The rules of -[TracksController canMarkTracks:asPlayed:].
- (BOOL) remoteControlCanMarkTracks:(NSArray<NSString *> *)identifiers asPlayed:(BOOL)played
{
    if (_context) return NO;

    NSIndexSet *rows = [self _runOfIdentifiers:identifiers];
    if (!rows) return NO;

    NSInteger first = [rows firstIndex], last = [rows lastIndex], count = [_tracks count];

    BOOL isPreviousPlayed = (first == 0) || ([self _statusAtIndex:(first - 1)] == 2);
    BOOL isNextPlayed     = (last + 1 < count) && ([self _statusAtIndex:(last + 1)] == 2);

    if (isPreviousPlayed == isNextPlayed) return NO;

    BOOL allPlayed = YES;
    for (NSInteger i = first; i <= last; i++) {
        if ([self _statusAtIndex:i] != 2) allPlayed = NO;
    }

    return played ? !allPlayed : allPlayed;
}


- (BOOL) remoteControlMarkTracks:(NSArray<NSString *> *)identifiers asPlayed:(BOOL)played
{
    if (![self remoteControlCanMarkTracks:identifiers asPlayed:played]) return NO;

    for (NSString *identifier in identifiers) {
        [_marks setObject:@(played ? 2 : 0) forKey:identifier];
    }

    return YES;
}


- (NSString *) _firstQueued
{
    for (NSInteger i = 0; i < (NSInteger)[_tracks count]; i++) {
        if ([self _statusAtIndex:i] == 0) return [[_tracks objectAtIndex:i] objectForKey:@"id"];
    }

    return nil;
}


- (NSString *) remoteControlTrackToStart
{
    if (_context || _issue) return nil;
    return [self _firstQueued];
}


- (NSString *) remoteControlTrackToStop { return _context; }


- (BOOL) remoteControlStart
{
    NSString *next = [self remoteControlTrackToStart];
    if (!next) return NO;

    [self setContext:next];
    [self setPlayingIndex:[self _indexOfIdentifier:next]];
    [self setElapsed:0];

    return YES;
}


// The app fades for five seconds and then stops. Here the fade is a flag and a short wait.
- (BOOL) remoteControlStop
{
    if (!_context) return NO;

    // As in the app: a second Stop during the fade changes nothing and is not an error.
    if (_fading) return YES;

    _fading = YES;
    _busy   = YES;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_context) [self->_marks setObject:@2 forKey:self->_context];

        self->_context = nil;
        self->_fading  = NO;
        self->_busy    = NO;

        // As RemoteManager does when the Player says it has stopped.
        [self->_remote noteStatusChanged];
    });

    return YES;
}


- (BOOL) remoteControlIsOrderBusy { return _dragging; }


- (void) makeEqualizer
{
    NSArray *rows = @[
        // number, type, frequency, details, has a gain
        @[ @4, @"Peak",     @88.6,    @[ @"0.89 Oct.", @"17.0 dB/Oct." ], @YES ],
        @[ @2, @"Peak",     @1069.6,  @[ @"1.00 Oct.", @"12.0 dB/Oct." ], @YES ],
        @[ @3, @"High cut", @18334.8, @[ @"120.0 dB/Oct." ],              @NO  ]
    ];

    _bands       = [NSMutableArray array];
    _gains       = [NSMutableDictionary dictionary];
    _frequencies = [NSMutableDictionary dictionary];
    _switches    = [NSMutableDictionary dictionary];

    for (NSArray *row in rows) {
        NSString *gainName      = [NSString stringWithFormat:@"gain%@",      row[0]];
        NSString *frequencyName = [NSString stringWithFormat:@"frequency%@", row[0]];
        NSString *switchName    = [NSString stringWithFormat:@"bypass%@",    row[0]];

        NSMutableDictionary *band = [@{
            @"n": row[0], @"type": row[1], @"details": row[3], @"frequency": frequencyName, @"switch": switchName, @"used": @YES
        } mutableCopy];

        [_frequencies setObject:@(sGetStoredFrequency([row[2] doubleValue])) forKey:frequencyName];

        if ([row[4] boolValue]) {
            [band setObject:gainName forKey:@"gain"];
            [_gains setObject:@0.0 forKey:gainName];
        }

        [_switches setObject:@NO forKey:switchName];
        [_bands addObject:band];
    }

    [_gains setObject:@(sGetStoredGain(0.2)) forKey:@"master"];
}


// The settings of the bands that are in use, and the master gain.
- (NSDictionary *) _offered:(NSDictionary<NSString *, NSNumber *> *)settings key:(NSString *)key
{
    NSMutableDictionary *result = [NSMutableDictionary dictionary];

    for (NSDictionary *band in _bands) {
        NSString *name = [band objectForKey:key];

        if ([[band objectForKey:@"used"] boolValue] && name) {
            [result setObject:[settings objectForKey:name] forKey:name];
        }
    }

    if ([key isEqualToString:@"gain"]) [result setObject:[settings objectForKey:@"master"] forKey:@"master"];

    return result;
}


- (NSDictionary *) remoteControlEqualizer
{
    if (_equalizerGone) return nil;

    NSMutableDictionary *result;

    if (_realEqualizer) {
        result = [[_realEqualizer dictionaryRepresentation] mutableCopy];

    } else {
        NSMutableArray *bands = [NSMutableArray array];

        // From the lowest frequency up, as RemoteEqualizer gives them.
        NSArray *sorted = [_bands sortedArrayUsingComparator:^(NSDictionary *a, NSDictionary *b) {
            return [[self->_frequencies objectForKey:[a objectForKey:@"frequency"]] compare:[self->_frequencies objectForKey:[b objectForKey:@"frequency"]]];
        }];

        for (NSDictionary *band in sorted) {
            if (![[band objectForKey:@"used"] boolValue]) continue;

            NSMutableDictionary *shown = [band mutableCopy];
            [shown removeObjectForKey:@"used"];
            [bands addObject:shown];
        }

        result = [@{
            @"name":        @"Equalize 2",
            @"bands":       bands,
            @"master":      @"master",
            @"gains":       [self _offered:_gains       key:@"gain"],
            @"frequencies": [self _offered:_frequencies key:@"frequency"],
            @"switches":    [self _offered:_switches    key:@"switch"]
        } mutableCopy];
    }

    [result setObject:(_equalizerOff ? @YES : @NO) forKey:@"off"];

    return result;
}


- (BOOL) remoteControlSetEqualizerValues:(NSDictionary<NSString *, NSNumber *> *)values
{
    if (_equalizerGone || _equalizerRefuses || ![values count]) return NO;
    if (_equalizerStuck) return YES;

    if (_realEqualizer) return [_realEqualizer setValues:values];

    NSDictionary *gains       = [self _offered:_gains       key:@"gain"];
    NSDictionary *frequencies = [self _offered:_frequencies key:@"frequency"];
    NSDictionary *switches    = [self _offered:_switches    key:@"switch"];

    for (NSString *name in values) {
        if (![gains objectForKey:name] && ![frequencies objectForKey:name] && ![switches objectForKey:name]) return NO;
    }

    for (NSString *name in values) {
        double value = [[values objectForKey:name] doubleValue];

        if ([gains objectForKey:name]) {
            [_gains setObject:@(sGetStoredGain(value)) forKey:name];
        } else if ([frequencies objectForKey:name]) {
            [_frequencies setObject:@(sGetStoredFrequency(value)) forKey:name];
        } else {
            [_switches setObject:((value != 0) ? @YES : @NO) forKey:name];
        }
    }

    return YES;
}


// The two below reach the plug-in past RemoteEqualizer, which is what is being tested.

- (AudioUnit) _pluginUnit
{
    return [(AUAudioUnitV2Bridge *)[_realEqualizer audioUnit] audioUnit];
}


// Written into the plug-in, so that the host's copy of the value is left behind.
- (void) changePluginParameter:(NSString *)name to:(float)value
{
    for (AUParameter *parameter in [[[_realEqualizer audioUnit] parameterTree] allParameters]) {
        if (![[parameter displayName] isEqualToString:name]) continue;
        AudioUnitSetParameter([self _pluginUnit], (AudioUnitParameterID)[parameter address], kAudioUnitScope_Global, 0, value, 0);
    }
}


// Each parameter's number as the plug-in holds it, and the text it gives for that.
- (NSString *) pluginParametersAsJSON
{
    NSMutableDictionary *result = [NSMutableDictionary dictionary];

    for (AUParameter *parameter in [[[_realEqualizer audioUnit] parameterTree] allParameters]) {
        AudioUnitParameterValue value = 0;
        AudioUnitGetParameter([self _pluginUnit], (AudioUnitParameterID)[parameter address], kAudioUnitScope_Global, 0, &value);

        NSString *text = [parameter stringFromValue:&value];
        [result setObject:@[ @(value), text ? text : @"" ] forKey:[parameter displayName]];
    }

    NSData *data = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingSortedKeys error:NULL];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}


- (NSArray *) remoteControlTracks
{
    NSMutableArray *result = [NSMutableArray array];

    for (NSInteger i = 0; i < (NSInteger)[_tracks count]; i++) {
        NSMutableDictionary *track = [[_tracks objectAtIndex:i] mutableCopy];
        double seconds = [[track objectForKey:@"seconds"] doubleValue];
        [track removeObjectForKey:@"seconds"];

        NSInteger status = [self _statusAtIndex:i];
        [track setObject:@(status) forKey:@"status"];

        double rate = (status == 1) ? _rate : [[track objectForKey:@"rate"] doubleValue];
        [track removeObjectForKey:@"rate"];

        NSString *time = [NSString stringWithFormat:@"%d:%02d", (int)(seconds / 60), ((int)seconds) % 60];
        if (fabs(rate - 1.0) > 0.0025) time = [time stringByAppendingFormat:@" (%+.1f%%)", (rate - 1.0) * 100.0];
        [track setObject:time forKey:@"time"];

        [result addObject:track];
    }

    return result;
}


- (void) remoteControl:(RemoteControl *)remoteControl didLogMessage:(NSString *)message
{
    fprintf(stderr, "[Remote] %s\n", [message UTF8String]);
}


- (void) remoteControlDidUpdate:(RemoteControl *)remoteControl
{
    fprintf(stderr, "[State] listening=%d unlocked=%d error=%s\n",
        [remoteControl isListening], [remoteControl isUnlocked], [[remoteControl errorString] UTF8String] ?: "-");
}

@end


static NSMutableArray *sMakeTracks(void)
{
    NSArray *rows = @[
        // title, line 2 left, line 2 right, seconds, label, rate, flags
        @[ @"El Último Café",                @"Podestá – 2013",                   @"Tango",   @258, @0, @1.0,   @""      ],
        @[ @"Malena",                        @"Demare – Instrumental – 1968",     @"Tango",   @122, @0, @1.0,   @""      ],
        @[ @"Milonga sentimental",           @"Manzi – Instrumental – 1969",      @"Milonga", @92,  @5, @1.0,   @""      ],
        @[ @"The Pink Panther Theme",        @"Henry Mancini – 2014",             @"Cortina", @156, @1, @1.0,   @"dup"   ],
        @[ @"Tigre viejo",                   @"Fresedo – Instrumental – 1934",    @"Tango",   @188, @0, @1.02,  @""      ],
        @[ @"Arrabalero",                    @"Fresedo – Instrumental – 1939",    @"Tango",   @155, @0, @1.02,  @""      ],
        @[ @"Mariposita",                    @"Fresedo – Instrumental – 1941",    @"Tango",   @146, @0, @1.0,   @""      ],
        @[ @"Viva La Vida",                  @"Coldplay – 2000",                  @"Cortina", @241, @1, @1.0,   @"stop"  ],
        @[ @"A media luz",                   @"Rodríguez – Moreno – 1940",        @"Tango",   @124, @0, @0.99,  @""      ],
        @[ @"Cómo se pierde la vida",        @"Rodríguez – Moreno – 1940",        @"Tango",   @141, @0, @1.0,   @""      ],
        @[ @"Danza maligna",                 @"Rodríguez – Moreno – 1940",        @"Tango",   @141, @0, @1.01,  @""      ],
        @[ @"Come On Eileen",                @"Dexys – 1982",                     @"Cortina", @282, @1, @1.0,   @""      ],
        @[ @"Cuatro compases",               @"Caló – Berón – 1942",              @"Tango",   @158, @0, @1.03,  @""      ],
        @[ @"Jamás retornarás",              @"Caló – Berón – 1942",              @"Tango",   @147, @0, @1.0,   @"gap"   ],
        @[ @"Qué te importa que te llore",   @"Caló – Berón – 1942",              @"Tango",   @155, @0, @1.0,   @""      ],
        @[ @"She Just Wants To Dance",       @"Keb' Mo' – 1994",                  @"Cortina", @203, @1, @1.0,   @""      ],
        @[ @"Marisabel",                     @"Tanturi – Castillo – 1942",        @"Vals",    @143, @4, @1.0,   @""      ],
        @[ @"La serenata / Mi amor",         @"Tanturi – Castillo – 1941",        @"Vals",    @151, @4, @1.0,   @""      ],
        @[ @"Recuerdo",                      @"Tanturi – Castillo – 1941",        @"Vals",    @144, @4, @1.0,   @"error" ],
        @[ @"Una Calle Nos Separa",          @"Nestor En Bloque – 2022",          @"Cortina", @211, @1, @1.0,   @""      ],
        @[ @"Felicia",                       @"D'Arienzo – Instrumental – 1939",  @"Tango",   @171, @0, @1.01,  @""      ],
        @[ @"No me lo digas",                @"D'Arienzo – Instrumental – 1939",  @"Tango",   @141, @0, @1.0,   @""      ],
        @[ @"Por qué razón",                 @"D'Arienzo – Instrumental – 1939",  @"Tango",   @186, @0, @1.01,  @""      ],
        @[ @"Blue Suede Shoes",              @"Elvis Presley – 2020",             @"Cortina", @118, @1, @1.0,   @""      ],
        @[ @"Barrio de tango",               @"Troilo – Fiorentino – 1942",       @"Tango",   @193, @0, @1.0,   @""      ]
    ];

    NSMutableArray *tracks = [NSMutableArray array];
    NSTimeInterval at = [[NSDate date] timeIntervalSince1970] - 900;
    NSInteger index = 0;

    for (NSArray *row in rows) {
        NSMutableDictionary *track = [NSMutableDictionary dictionary];

        [track setObject:[NSString stringWithFormat:@"track-%ld", (long)index++] forKey:@"id"];
        [track setObject:row[0] forKey:@"title"];
        [track setObject:row[1] forKey:@"l2"];
        [track setObject:row[2] forKey:@"r2"];
        [track setObject:row[3] forKey:@"seconds"];
        if ([row[4] integerValue]) [track setObject:row[4] forKey:@"label"];
        [track setObject:row[5] forKey:@"rate"];

        NSString *flags = row[6];
        if ([flags isEqualToString:@"dup"])   [track setObject:@YES forKey:@"dup"];
        if ([flags isEqualToString:@"stop"])  [track setObject:@YES forKey:@"stop"];
        if ([flags isEqualToString:@"gap"])   [track setObject:@YES forKey:@"gap"];
        if ([flags isEqualToString:@"error"]) [track setObject:@YES forKey:@"error"];

        at += [row[3] doubleValue] + 4;
        [track setObject:@(floor(at)) forKey:@"at"];

        [tracks addObject:track];
    }

    return tracks;
}


int main(int argc, char **argv)
{
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        setvbuf(stderr, NULL, _IONBF, 0);

        uint16_t  port     = 8264;
        NSString *token    = @"test";
        NSString *pagePath = nil;
        NSString *eqPath   = nil;
        double    unlock   = 120;
        NSInteger changes  = 100;
        BOOL      simulate = NO;
        BOOL      light    = NO;

        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--port")      && i + 1 < argc) port     = (uint16_t)atoi(argv[++i]);
            if (!strcmp(argv[i], "--token")     && i + 1 < argc) token    = @(argv[++i]);
            if (!strcmp(argv[i], "--page")      && i + 1 < argc) pagePath = @(argv[++i]);
            if (!strcmp(argv[i], "--equalizer") && i + 1 < argc) eqPath   = @(argv[++i]);
            if (!strcmp(argv[i], "--unlock")    && i + 1 < argc) unlock   = atof(argv[++i]);
            if (!strcmp(argv[i], "--changes")   && i + 1 < argc) changes  = atoi(argv[++i]);
            if (!strcmp(argv[i], "--simulate")) simulate = YES;
            if (!strcmp(argv[i], "--light"))    light = YES;
        }

        FakeHost *host = [[FakeHost alloc] init];
        [host setVolume:0.5515553544207320];
        [host setRate:1.0];
        [host setTracks:sMakeTracks()];
        [host setMarks:[NSMutableDictionary dictionary]];
        [host setDark:!light];
        [host setSimulate:simulate];
        [host makeEqualizer];

        if (eqPath) {
            AudioComponentDescription description = { kAudioUnitType_Effect, 'EQU2', 'ACON', 0, 0 };
            AUAudioUnit *unit = [[AUAudioUnit alloc] initWithComponentDescription:description error:NULL];

            NSData *data = [NSData dataWithContentsOfFile:eqPath];
            id state = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL] : nil;

            if ([state isKindOfClass:[NSDictionary class]]) [unit setFullState:state];

            [host setRealEqualizer:[RemoteEqualizer equalizerWithAudioUnit:unit]];

            if (![host realEqualizer] || ![state isKindOfClass:[NSDictionary class]]) {
                fprintf(stderr, "[Harness] the plug-in or its saved state could not be loaded\n");
                _exit(2);
            }
        }

        if (simulate) {
            for (NSInteger i = 0; i < 5; i++) {
                [[host marks] setObject:@2 forKey:[NSString stringWithFormat:@"track-%ld", (long)i]];
            }

            [host setContext:@"track-5"];
            [host setRate:1.02];
            [host setElapsed:61];
        }

        RemoteControlLimits limits = { 0 };
        limits.volumeStep         = 0.02;
        limits.volumeFloor        = 0.10;
        limits.rateStep           = 0.005;
        limits.rateSpan           = 0.015;
        limits.rateMinimum        = 0.97;
        limits.rateMaximum        = 1.03;
        limits.unlockDuration     = unlock;
        limits.changesKept        = changes;

        limits.equalizerStepDecibels  = 0.5;
        limits.equalizerSpanDecibels  = 3.0;
        limits.equalizerLimitDecibels = 12.0;

        limits.equalizerStepOctaves      = 1.0 / 6.0;
        limits.equalizerSpanOctaves      = 1.0;
        limits.equalizerLowestFrequency  = 20.0;
        limits.equalizerHighestFrequency = 20000.0;

        RemoteControl *remote = [[RemoteControl alloc] initWithHost:host limits:limits];
        [host setRemote:remote];
        [remote setToken:token];

        [remote setPageProvider:^NSData *{
            // Read every time, so the page can be edited while the harness runs.
            return pagePath ? [NSData dataWithContentsOfFile:pagePath] : [@"<!doctype html><title>harness</title>" dataUsingEncoding:NSUTF8StringEncoding];
        }];

        [remote startOnPort:port];

        if (simulate) {
            [NSTimer scheduledTimerWithTimeInterval:(1.0 / 30.0) repeats:YES block:^(NSTimer *timer) {
                if (![host context]) return;

                [host setElapsed:([host elapsed] + (1.0 / 30.0))];

                NSInteger playing = [host _indexOfIdentifier:[host context]];
                if (playing == NSNotFound) return;

                NSDictionary *track = [[host tracks] objectAtIndex:playing];
                if ([host elapsed] >= [[track objectForKey:@"seconds"] doubleValue]) {
                    [[host marks] setObject:@2 forKey:[host context]];

                    NSString *next = [host _firstQueued];
                    [host setElapsed:0];
                    [host setContext:next];
                    if (next) [host setRate:[[[[host tracks] objectAtIndex:[host _indexOfIdentifier:next]] objectForKey:@"rate"] doubleValue]];
                    [remote noteStatusChanged];
                }
            }];
        }

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            char line[256];

            while (fgets(line, sizeof(line), stdin)) {
                NSString *string = [@(line) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                NSArray  *words  = [string componentsSeparatedByString:@" "];
                NSString *verb   = [words firstObject];
                NSString *value  = [words count] > 1 ? [words objectAtIndex:1] : @"";

                dispatch_async(dispatch_get_main_queue(), ^{
                    if ([verb isEqualToString:@"volume"]) {
                        [host remoteControlSetVolume:[value doubleValue]];
                    } else if ([verb isEqualToString:@"rate"]) {
                        [host remoteControlSetPlaybackRate:[value doubleValue]];
                    } else if ([verb isEqualToString:@"busy"]) {
                        [host setBusy:[value boolValue]];
                    } else if ([verb isEqualToString:@"context"]) {
                        [host setContext:([value isEqualToString:@"-"] ? nil : value)];
                    } else if ([verb isEqualToString:@"play"]) {
                        // Everything before it is played, as if the list had been played up to it.
                        NSInteger index = [value integerValue];
                        for (NSInteger i = 0; i < index; i++) {
                            [[host marks] setObject:@2 forKey:[[[host tracks] objectAtIndex:i] objectForKey:@"id"]];
                        }
                        [host setElapsed:0];
                        [host setContext:[[[host tracks] objectAtIndex:index] objectForKey:@"id"]];
                    } else if ([verb isEqualToString:@"macmark"]) {
                        NSInteger index = [value integerValue];
                        NSInteger mark  = [words count] > 2 ? [[words objectAtIndex:2] integerValue] : 2;
                        [[host marks] setObject:@(mark) forKey:[[[host tracks] objectAtIndex:index] objectForKey:@"id"]];
                    } else if ([verb isEqualToString:@"page"]) {
                        [host setPageName:value];
                    } else if ([verb isEqualToString:@"elapsed"]) {
                        [host setElapsed:[value doubleValue]];
                    } else if ([verb isEqualToString:@"issue"]) {
                        [host setIssue:[value boolValue]];
                    } else if ([verb isEqualToString:@"eq"]) {
                        // Written as the plug-in's own window would: behind the remote's back.
                        NSNumber *number = @([words count] > 2 ? [[words objectAtIndex:2] doubleValue] : 0);
                        BOOL refuses = [host equalizerRefuses];

                        BOOL stuck = [host equalizerStuck];

                        [host setEqualizerRefuses:NO];
                        [host setEqualizerStuck:NO];
                        [host remoteControlSetEqualizerValues:@{ value: number }];
                        [host setEqualizerRefuses:refuses];
                        [host setEqualizerStuck:stuck];
                    } else if ([verb isEqualToString:@"eqband"]) {
                        BOOL used = [words count] > 2 ? [[words objectAtIndex:2] boolValue] : NO;

                        for (NSMutableDictionary *band in [host bands]) {
                            if ([[band objectForKey:@"n"] integerValue] == [value integerValue]) [band setObject:@(used) forKey:@"used"];
                        }
                    } else if ([verb isEqualToString:@"eqgone"]) {
                        [host setEqualizerGone:[value boolValue]];
                    } else if ([verb isEqualToString:@"eqoff"]) {
                        [host setEqualizerOff:[value boolValue]];
                    } else if ([verb isEqualToString:@"eqrefuse"]) {
                        [host setEqualizerRefuses:[value boolValue]];
                    } else if ([verb isEqualToString:@"eqstuck"]) {
                        [host setEqualizerStuck:[value boolValue]];
                    } else if ([verb isEqualToString:@"eqplug"]) {
                        float number = [words count] > 2 ? [[words objectAtIndex:2] floatValue] : 0;
                        [host changePluginParameter:[value stringByReplacingOccurrencesOfString:@"_" withString:@" "] to:number];
                    } else if ([verb isEqualToString:@"eqdump"]) {
                        printf("%s\n", [[host pluginParametersAsJSON] UTF8String]);
                    } else if ([verb isEqualToString:@"drag"]) {
                        [host setDragging:[value boolValue]];
                    } else if ([verb isEqualToString:@"macmove"]) {
                        NSInteger from = [value integerValue];
                        NSInteger to   = [words count] > 2 ? [[words objectAtIndex:2] integerValue] : 0;
                        NSMutableDictionary *track = [[host tracks] objectAtIndex:from];
                        [[host tracks] removeObjectAtIndex:from];
                        [[host tracks] insertObject:track atIndex:to];
                    } else if ([verb isEqualToString:@"add"]) {
                        NSMutableDictionary *track = [@{
                            @"id": [NSString stringWithFormat:@"track-added-%lu", (unsigned long)[[host tracks] count]],
                            @"title": @"Added on the Mac", @"l2": @"Someone", @"r2": @"Tango", @"seconds": @180, @"rate": @1.0
                        } mutableCopy];
                        [[host tracks] addObject:track];
                    } else if ([verb isEqualToString:@"bad"]) {
                        [host setBadState:[value boolValue]];
                    } else if ([verb isEqualToString:@"look"]) {
                        [remote noteStatusChanged];
                    } else if ([verb isEqualToString:@"block"]) {
                        fprintf(stderr, "[Harness] blocking the main thread for %s s\n", [value UTF8String]);
                        [NSThread sleepForTimeInterval:[value doubleValue]];
                    } else if ([verb isEqualToString:@"stop"]) {
                        [remote stop];
                    } else if ([verb isEqualToString:@"restart"]) {
                        [remote startOnPort:port];
                    } else if ([verb isEqualToString:@"quit"]) {
                        // Not exit(): the real plug-in can crash in what that runs on the way out.
                        _exit(0);
                    }

                    printf("ack %s\n", [string UTF8String]);
                });
            }
        });

        [[NSRunLoop mainRunLoop] run];
    }

    return 0;
}
