// Part of CloseEmbrace, a fork of Embrace by Ricci Adams
// MIT License (or) 1-clause BSD License

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>

// What a phone may see and change of an equalizer in the effect chain. One plug-in is known:
// Acon Digital Equalize 2, the only one whose behaviour has been measured when it is written
// to while it plays ("Changing the EQ while it plays" in CLAUDE.md). What that found is kept
// to here:
//
// - Three kinds of setting are written and no other: a gain, a band's frequency, and a band's
//   own bypass. Each is heard as a glide of one render buffer, as long as no band is on Mid or
//   Side: the first of those to be switched on clicks. The unit's bypass is a hard cut and
//   belongs to the engine, and the phase mode and the latency move the sound in time.
// - Values are read from the plug-in. The AUParameter holds the host's copy of each, which
//   does not follow everything the plug-in does by itself.
// - Parameters are found by name. Their addresses follow no pattern.
// - The scales of the gains and of the frequencies are taken from the plug-in's own text for
//   them. If those are not as they were when this was written, a straight line in decibels and
//   one in octaves, there is no equalizer for a phone at all.
//
// No app headers, so that a test harness can put the real plug-in behind the real rules.

@interface RemoteEqualizer : NSObject

// Whether the unit is the plug-in that is known, going by what it says it is.
+ (BOOL) knowsAudioUnit:(AUAudioUnit *)audioUnit;

// nil unless the unit is the one that is known, laid out as it is expected to be.
+ (instancetype) equalizerWithAudioUnit:(AUAudioUnit *)audioUnit;

@property (nonatomic, readonly) AUAudioUnit *audioUnit;

// As RemoteControlHost's -remoteControlEqualizer, less what only the app knows: "name", the
// "bands" that are in use from the lowest frequency up, "master", "gains", "frequencies" and
// "switches". A gain is named "gain4" or "master", a frequency "frequency4" and a switch
// "bypass4", after the band's number. A band names those of its settings that are offered.
- (NSDictionary *) dictionaryRepresentation;

// As RemoteControlHost's -remoteControlSetEqualizerValues:. All of them or none: NO, having
// written nothing, if any of the names is not one a phone is being offered.
- (BOOL) setValues:(NSDictionary<NSString *, NSNumber *> *)values;

@end
