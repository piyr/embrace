// Part of CloseEmbrace, a fork of Embrace by Ricci Adams
// MIT License (or) 1-clause BSD License

#import <Foundation/Foundation.h>

// The phone remote, minus the app: it serves the page, hands out a cached copy of the state,
// and decides whether a change asked for by a phone is allowed. It talks to the rest of the
// app only through RemoteControlHost, so the rules can be exercised in a test harness with a
// stand-in host.
//
// Two things run here. Requests arrive on a private utility-priority queue and are answered
// there from a snapshot, without touching the main thread. Only a change (unlock, a step,
// undo) hops to the main thread, and one that cannot get there within a second or so is
// dropped rather than left to land late.
//
// What a phone may do is narrow on purpose:
//
// - Nothing until it has unlocked, and an unlock lapses by itself.
// - The volume and the speed move one step per request, and each request names the value it
//   expects to find, so a tap that is repeated or arrives late is refused instead of applied
//   twice. What takes a step back is a step the other way, also from the end of a range, where
//   a step may have been a short one.
// - Within one unlock the speed cannot be taken further than a fixed span from where that
//   unlock found it. Taking it further means unlocking again, deliberately. The volume has no
//   such span, only a floor.
// - Whatever else moves a value (the Mac's own controls, a new track for the speed) wins: the
//   span is measured again from there. A fade is waited out.
// - A move of tracks in the set list, marking tracks as played or not, and starting or stopping
//   playback are single requests too. Each names what it expects to find (the order of the list,
//   the tracks' marks, the track that would start or stop) and is refused if that is no longer
//   so. Whether any of them is allowed at all is the app's decision, by the rules its own
//   controls follow. The page asks before it sends one of these; that question is the page's,
//   and is not enforced here.
// - Moves and marks can be taken back, newest first, for as long as the list is as they left
//   it. An undo names the change it is to take back, so that it takes back that one or none.
// - The equalizer, when there is one, is so many more values: each gain and each frequency is
//   stepped as the volume is, inside a span of its own, and its bands are switched off and on
//   as tracks are marked. Which settings there are, and how to write one, is the host's
//   business.

@class RemoteControl;

typedef NS_ENUM(NSInteger, RemoteControlKind) {
    RemoteControlKindVolume = 0,
    RemoteControlKindRate   = 1,

    // Not numbers like the two above: a run of tracks moved, and tracks marked as played or
    // as not played.
    RemoteControlKindOrder  = 2,
    RemoteControlKindMarks  = 3
};

// How many of the kinds are plain values.
enum { RemoteControlKindCount = 2 };


typedef struct RemoteControlLimits {
    // On the slider's own scale, 0.0 to 1.0.
    double volumeStep;
    double volumeFloor;           // a phone never lowers the volume past this, unless it found
                                  // it there

    double rateStep;
    double rateSpan;
    double rateMinimum;
    double rateMaximum;

    // The equalizer. A phone never takes a gain further from zero than the limit, nor a
    // frequency past either end. One that is found out there can only be brought back.
    double equalizerStepDecibels;
    double equalizerSpanDecibels;
    double equalizerLimitDecibels;

    double equalizerStepOctaves;
    double equalizerSpanOctaves;
    double equalizerLowestFrequency;     // in hertz, as is the highest
    double equalizerHighestFrequency;

    NSTimeInterval unlockDuration;   // an unlock lapses this long after its last command

    // How many moves and marks are kept to be taken back.
    NSUInteger changesKept;
} RemoteControlLimits;


// Everything here is called on the main thread.
@protocol RemoteControlHost <NSObject>

- (double) remoteControlVolume;                    // 0.0 - 1.0, the slider's own scale
- (void)   remoteControlSetVolume:(double)volume;
- (BOOL)   remoteControlIsVolumeBusy;              // YES while something else is moving it

- (double) remoteControlPlaybackRate;
- (void)   remoteControlSetPlaybackRate:(double)rate;

// Names what the rate belongs to (the playing track). nil when there is nothing to change.
- (NSString *) remoteControlPlaybackRateContext;

// Both must be JSON-safe. The status is merged into what the page receives; the tracks are
// sent to it only when they have changed. Each track is a dictionary that carries its
// identifier under "id", and their order is the order of the set list.
- (NSDictionary *) remoteControlStatus;
- (NSArray *) remoteControlTracks;

// Moving a run of tracks, given in list order, to just before another track, or to the end
// when beforeIdentifier is nil. The first says whether the app's rules allow it, without
// regard to where the tracks are now. The second does it, and returns NO having changed
// nothing if it could not.
- (BOOL) remoteControlCanMoveTracks:(NSArray<NSString *> *)identifiers beforeTrack:(NSString *)beforeIdentifier;
- (BOOL) remoteControlMoveTracks:(NSArray<NSString *> *)identifiers beforeTrack:(NSString *)beforeIdentifier;

// YES while the list is being rearranged on the Mac itself, with a drag still in the air.
- (BOOL) remoteControlIsOrderBusy;

// Marking tracks as played or as not played. Each track's dictionary carries how it is marked
// under "status". As with moving: the first asks, the second does.
- (BOOL) remoteControlCanMarkTracks:(NSArray<NSString *> *)identifiers asPlayed:(BOOL)played;
- (BOOL) remoteControlMarkTracks:(NSArray<NSString *> *)identifiers asPlayed:(BOOL)played;

// Starting and stopping. The first two name the track that Play would start and the track
// that Stop would stop: nil when there is nothing to start (or the app would not start it),
// and nil when nothing is playing. The last two do it, and return NO if nothing came of it.
- (NSString *) remoteControlTrackToStart;
- (NSString *) remoteControlTrackToStop;
- (BOOL) remoteControlStart;
- (BOOL) remoteControlStop;

// The equalizer, or nil when there is none a phone may change. JSON-safe, and sent to the
// page as it is. Three of its entries are read here as well, each a dictionary from the name
// of a setting to what it is now: "gains", in decibels, "frequencies", in hertz, and
// "switches", YES for a band that is switched off. Those are all the settings a phone may
// change, and no name is in more than one of them.
- (NSDictionary *) remoteControlEqualizer;

// Writes these settings, named as above, together. NO, having written nothing, if it cannot
// write every one of them.
- (BOOL) remoteControlSetEqualizerValues:(NSDictionary<NSString *, NSNumber *> *)values;

@optional
- (void) remoteControl:(RemoteControl *)remoteControl didLogMessage:(NSString *)message;

// Something the settings window shows has changed: listening or not, locked or not.
- (void) remoteControlDidUpdate:(RemoteControl *)remoteControl;

@end


@interface RemoteControl : NSObject

- (instancetype) initWithHost:(id<RemoteControlHost>)host limits:(RemoteControlLimits)limits;

// Requests must carry this in an X-Remote-Key header. Set before starting.
@property (atomic, copy) NSString *token;

// Returns the page served at "/". Called on the network queue.
@property (atomic, copy) NSData *(^pageProvider)(void);

// Main thread.
- (void) startOnPort:(uint16_t)port;
- (void) stop;

// Main thread. Refreshes the snapshot now instead of at the next tick.
- (void) noteStatusChanged;

// Main thread, for the settings window.
@property (nonatomic, readonly, getter=isListening) BOOL listening;
@property (nonatomic, readonly) NSString *errorString;
@property (nonatomic, readonly, getter=isUnlocked) BOOL unlocked;
@property (nonatomic, readonly) NSDate *lastContactDate;

@end
