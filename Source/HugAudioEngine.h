// (c) 2018-2024 Ricci Adams
// MIT License (or) 1-clause BSD License

#import <Foundation/Foundation.h>
#import "HugAudioSource.h"

@class TrackScheduler, HugMeterData;

@interface HugAudioEngine : NSObject

- (BOOL) configureWithDeviceID:(AudioDeviceID)deviceID settings:(NSDictionary *)settings;

// Everything the graph needs for the track travels with the file. The rate and the effect
// bypass are applied only once the graph has drained the previous track, so no unit sees a
// state change with audio in flight. -updatePlaybackRate: remains for live changes.
//
// Returns NO if nothing is playing afterwards. When the reason is that the output device
// would not start, outStartError holds what AudioOutputUnitStart returned; otherwise noErr.
//
- (BOOL) playAudioFile: (HugAudioFile *) file
             startTime: (NSTimeInterval) startTime
              stopTime: (NSTimeInterval) stopTime
               padding: (NSTimeInterval) padding
                  rate: (double) rate
       bypassesEffects: (BOOL) bypassesEffects
      outputStartError: (OSStatus *) outStartError;

// Starts the configured output with nothing attached and stops it again, to find out
// whether the device will start at all. Returns what AudioOutputUnitStart returned. Blocks
// for a few milliseconds normally and for about 7 seconds when Core Audio has left this
// process's IO on the device paused. Stops the hardware first; not for use while playing.
- (OSStatus) testOutputStart;

// Stops playback of the audio file
- (void) stopPlayback;

// Stops the actual audio hardware
- (void) stopHardware;

// Stops the hardware, replaces the time-pitch unit with a fresh instance and reallocates the
// effects' render resources, then reconnects the graph. Recovery from unit state that a
// -reset does not clear; only meaningful while nothing is playing.
- (void) rebuildAudioUnits;

// Full-scale, linear, 1.0 = 0dBFS
- (void) updatePreGain:(float)preGain;

// Full-scale, linear, 1.0 = 0dBFS
- (void) updateVolume:(float)volume;

// -1.0 = reverse, 0.0 = mono, 1.0 = normal stereo
- (void) updateStereoWidth:(float)stereoWidth;

// -1.0 = left, 0.0 = center, 1.0 = right
- (void) updateStereoBalance:(float)stereoBalance;

- (void) updatePlaybackRate:(double)rate;

- (void) updateEffectAudioUnits:(NSArray<AUAudioUnit *> *)effectAudioUnits;

// Graph -> Player
@property (nonatomic, copy) void (^updateBlock)();

@property (nonatomic, readonly) HugPlaybackStatus playbackStatus;
@property (nonatomic, readonly) NSTimeInterval timeElapsed;
@property (nonatomic, readonly) NSTimeInterval timeRemaining;

@property (nonatomic, readonly) HugMeterData *leftMeterData;
@property (nonatomic, readonly) HugMeterData *rightMeterData;

@property (nonatomic, readonly) float dangerLevel;

@property (nonatomic, readonly) NSTimeInterval lastOverloadTime;

@end


