// (c) 2014-2024 Ricci Adams
// MIT License (or) 1-clause BSD License

#import <Foundation/Foundation.h>

@protocol PlayerListener, PlayerTrackProvider;
@class Player, Track, Effect, HugAudioDevice, HugMeterData;

typedef NS_ENUM(NSInteger, PlayerIssue) {
    PlayerIssueNone = 0,
    PlayerIssueDeviceMissing,
    PlayerIssueDeviceHoggedByOtherProcess,
    PlayerIssueErrorConfiguringSampleRate,
    PlayerIssueErrorConfiguringFrameSize,
    PlayerIssueErrorConfiguringHogMode,
    PlayerIssueErrorConfiguringOutputDevice,

    // The device was configured but AudioOutputUnitStart failed on it. Stays until that HAL
    // object goes away, -retryOutputStart, or a relaunch: nothing a reconfigure does clears
    // what causes it, and each further attempt can block the main thread for seconds.
    PlayerIssueErrorStartingOutputDevice,

    // Transient. The device has only just appeared or had its sample rate changed, and is
    // being left alone until the system has finished configuring it.
    PlayerIssueDeviceNotReady
};

typedef NS_ENUM(NSInteger, PlayerInterruptionReason) {
    PlayerInterruptionReasonNone = 0,
    PlayerInterruptionReasonFramesChanged,
    PlayerInterruptionReasonSampleRateChanged,
    PlayerInterruptionReasonChannelLayoutChanged,
    PlayerInterruptionReasonHoggedByOtherProcess
};


extern volatile NSInteger PlayerShouldUseCrashPad;

extern const NSTimeInterval PlayerFadeDuration;   // Of -fadeStop

@interface Player : NSObject

+ (instancetype) sharedInstance;

// Returns NO if nothing was started. -issue says why when the output was not ready.
- (BOOL) play;

// Forgets a failed output start and tries the device again. Can block for several seconds
// if the device still will not start.
- (void) retryOutputStart;

- (void) hardSkip;
- (void) hardStop;
- (void) fadeStop;

// Rebuilds the audio units without waiting out the deferred hardware stop. Ignored while
// playing. See -[HugAudioEngine rebuildAudioUnits].
- (void) rebuildAudioEngine;

@property (nonatomic) double volume;

@property (nonatomic, strong) NSArray<Effect *> *effects;
- (void) saveEffectState;

@property (nonatomic) double playbackRate;
@property (nonatomic, copy, readonly) NSString *playbackRateString;

@property (nonatomic) BOOL preventNextTrack;

@property (nonatomic) double matchLoudnessLevel;
@property (nonatomic) double preAmpLevel;

@property (nonatomic) float stereoLevel;   // -1.0 = Reverse, 0.0 = Mono, +1.0 = Stereo
@property (nonatomic) float stereoBalance; // -1.0 = Left,                +1.0 = Right

- (void) updateOutputDevice: (HugAudioDevice *) outputDevice
                 sampleRate: (double) sampleRate
                     frames: (UInt32) frames
                    hogMode: (BOOL) hogMode
               resetsVolume: (BOOL) resetsVolume;
                   
@property (nonatomic, readonly) HugAudioDevice *outputDevice;
@property (nonatomic, readonly) double outputSampleRate;
@property (nonatomic, readonly) UInt32 outputFrames;
@property (nonatomic, readonly) BOOL outputHogMode;

// KVO-Observable
@property (nonatomic, readonly) Track *currentTrack;
@property (nonatomic, readonly) NSString *timeElapsedString;
@property (nonatomic, readonly) NSString *timeRemainingString;
@property (nonatomic, readonly, getter=isPlaying) BOOL playing;
@property (nonatomic, readonly) float percentage;
@property (nonatomic, readonly) PlayerIssue issue;

// Playback properties
@property (nonatomic, readonly) NSTimeInterval timeElapsed;
@property (nonatomic, readonly) NSTimeInterval timeRemaining;

// When the fade-out that is under way will have ended the track. Nil without one.
@property (nonatomic, readonly) NSDate *fadeEndDate;

@property (nonatomic, readonly) HugMeterData *leftMeterData;
@property (nonatomic, readonly) HugMeterData *rightMeterData;

@property (nonatomic, readonly) Float32 dangerAverage;
@property (nonatomic, readonly) Float32 dangerPeak;
@property (nonatomic, readonly) NSTimeInterval lastOverloadTime;

- (void) addListener:(id<PlayerListener>)listener;
- (void) removeListener:(id<PlayerListener>)listener;

@property (nonatomic, weak) id<PlayerTrackProvider> trackProvider;

@end

@protocol PlayerListener <NSObject>
- (void) player:(Player *)player didUpdatePlaying:(BOOL)playing;
- (void) player:(Player *)player didUpdateIssue:(PlayerIssue)issue;
- (void) player:(Player *)player didUpdateVolume:(double)volume;
- (void) player:(Player *)player didInterruptPlaybackWithReason:(PlayerInterruptionReason)reason;
- (void) player:(Player *)player didFinishTrack:(Track *)finishedTrack;
- (void) playerDidTick:(Player *)player;

@optional
- (void) player:(Player *)player didUpdatePlaybackRate:(double)rate;
@end

@protocol PlayerTrackProvider <NSObject>
- (void) player:(Player *)player getNextTrack:(Track **)outNextTrack getPadding:(NSTimeInterval *)outPadding;
@end

