// (c) 2014-2024 Ricci Adams
// MIT License (or) 1-clause BSD License

#import "Player.h"
#import "Track.h"
#import "Effect.h"
#import "AppDelegate.h"
#import "EffectType.h"
#import "Preferences.h"
#import "HugAudioDevice.h"
#import "HugAudioEngine.h"
#import "HugAudioSettings.h"
#import "HugAudioSource.h"
#import "HugAudioFile.h"
#import "HugUtils.h"

#import <pthread.h>
#import <signal.h>
#import <Accelerate/Accelerate.h>
#import <IOKit/pwr_mgt/IOPMLib.h>

static NSString * const sEffectsKey       = @"effects";
static NSString * const sPreAmpKey        = @"pre-amp";
static NSString * const sMatchLoudnessKey = @"match-loudness";
static NSString * const sVolumeKey        = @"volume";
static NSString * const sStereoLevelKey   = @"stereo-level";
static NSString * const sStereoBalanceKey = @"stereo-balance";

static double sMaxVolume = 1.0 - (2.0 / 32767.0);

const NSTimeInterval PlayerFadeDuration = 5.0;

// A sample rate change we asked for is given this long to show up on the device before it
// is reported as a failure and asked for again.
static const NSTimeInterval sOutputRateChangeTimeout = 5.0;

// See -_runOutputStartTest.
static const NSTimeInterval sOutputStartTestDelay = 1.0;
static const NSInteger      sOutputStartTestLimit = 3;


// How long a device is left alone after it appears, or after its sample rate has changed.
// See -_reconfigureOutput_attempt. coreaudiod took 224 ms to finish with the DAC this was
// written for; "-OutputSettleInterval <seconds>" on the command line overrides it for
// testing, and 0 restores the old behaviour of taking the device at once.
//
static NSTimeInterval sGetOutputSettleInterval(void)
{
    static NSTimeInterval sInterval = 1.0;
    static dispatch_once_t sOnceToken;

    dispatch_once(&sOnceToken, ^{
        NSString *argument = HugGetLaunchArgument(@"OutputSettleInterval");

        if (argument) {
            sInterval = MAX(0.0, [argument doubleValue]);
            EmbraceLog(@"Player", @"OutputSettleInterval is %g s for this launch", sInterval);
        }
    });

    return sInterval;
}


@interface Player ()
@property (nonatomic, strong) Track *currentTrack;
@property (nonatomic) NSString *timeElapsedString;
@property (nonatomic) NSString *timeRemainingString;
@property (nonatomic, copy) NSString *playbackRateString;
@property (nonatomic) float percentage;
@property (nonatomic) PlayerIssue issue;
@end


@implementation Player {
    Track         *_currentTrack;
    NSTimeInterval _currentPadding;

    HugAudioEngine *_engine;
    
    HugAudioDevice *_outputDevice;
    double          _outputSampleRate;
    UInt32          _outputFrames;
    BOOL            _outputHogMode;
    BOOL            _outputResetsVolume;
    
    AudioDeviceID _listeningDeviceID;

    // Output state, all owned by -_reconfigureOutput_attempt. _outputConfigured is the only
    // thing that says the engine is set up for _outputDevice; an issue of None does not.
    BOOL            _outputConfigured;
    AudioDeviceID   _configuredDeviceID;
    NSTimeInterval  _reportedArrivalTime;

    NSTimeInterval  _outputSettleDeadline;
    BOOL            _outputRateChangePending;
    BOOL            _outputRateChangeTimedOut;
    double          _outputRateChangeTarget;
    NSTimeInterval  _outputRateChangeTime;

    HugAudioDevice *_failedStartDevice;
    AudioDeviceID   _failedStartDeviceID;

    BOOL            _outputStartTestWanted;
    NSInteger       _outputStartTestCount;
    NSTimeInterval  _outputStartTestTime;

    BOOL         _hadChangeDuringPlayback;

    NSInteger    _setupAndStartPlayback_failureCount;

    id<NSObject> _processActivityToken;

    NSHashTable *_listeners;
    
    NSTimer      *_fadeTimer;
    double        _volumeBeforeFade;

    NSTimeInterval _roundedTimeElapsed;
    NSTimeInterval _roundedTimeRemaining;

    double          _playbackRate;
    double          _activePlaybackRate;
    NSTimer        *_rateRampTimer;
}


+ (id) sharedInstance
{
    static Player *sSharedInstance = nil;
    static dispatch_once_t onceToken;

    dispatch_once(&onceToken, ^{
        sSharedInstance = [[Player alloc] init];
    });

    return sSharedInstance;
}


+ (NSSet *) keyPathsForValuesAffectingValueForKey:(NSString *)key
{
    NSSet *keyPaths = [super keyPathsForValuesAffectingValueForKey:key];
    NSArray *affectingKeys = nil;
 
    if ([key isEqualToString:@"playing"]) {
        affectingKeys = @[ @"currentTrack" ];
    }

    if (affectingKeys) {
        keyPaths = [keyPaths setByAddingObjectsFromArray:affectingKeys];
    }
 
    return keyPaths;
}


- (id) init
{
    if ((self = [super init])) {
        EmbraceLog(@"Player", @"-init");

        _volume = -1;
        _engine = [[HugAudioEngine alloc] init];
        
        _playbackRate = 1.0;
        _activePlaybackRate = 1.0;
        
        __weak id weakSelf = self;
        [_engine setUpdateBlock:^{ [weakSelf _handleEngineUpdate]; }];
        
        [self _loadState];
    }
    
    return self;
}


- (void) observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context
{
    if (object == _outputDevice) {
        // "objectID" rather than "connected": a device that is unplugged and plugged back in
        // while the main thread is busy shows up as one refresh in which the ID changes and
        // "connected" never does, and it is a new HAL object all the same.
        //
        if ([keyPath isEqualToString:@"objectID"]) {
            AudioObjectID oldID = [[change objectForKey:NSKeyValueChangeOldKey] unsignedIntValue];
            AudioObjectID newID = [[change objectForKey:NSKeyValueChangeNewKey] unsignedIntValue];

            if (!newID) {
                EmbraceLog(@"Player", @"Calling -hardStop due to %@ -isConnected returning false", _outputDevice);

                [self hardStop];
                [self _reconfigureOutput];

            } else {
                EmbraceLog(@"Player", @"%@ arrived as object %lu (was %lu)", _outputDevice, (unsigned long)newID, (unsigned long)oldID);

                // Replaced without ever reading as disconnected. Whatever was playing was
                // playing through the old object.
                //
                if (oldID) [self hardStop];

                _outputStartTestWanted = YES;
                _outputStartTestCount  = 0;

                if (![self isPlaying]) {
                    [self _reconfigureOutput];
                }
            }
        }
    }
}


#pragma mark - Private Methods

- (void) _loadState
{
    NSMutableArray *effects = [NSMutableArray array];

    NSArray *states = [[NSUserDefaults standardUserDefaults] objectForKey:sEffectsKey];
    if ([states isKindOfClass:[NSArray class]]) {
        for (NSDictionary *state in states) {
            Effect *effect = [Effect effectWithStateDictionary:state];
            if (effect) [effects addObject:effect];
        }
    }

    NSNumber *matchLoudnessNumber = [[NSUserDefaults standardUserDefaults] objectForKey:sMatchLoudnessKey];
    if ([matchLoudnessNumber isKindOfClass:[NSNumber class]]) {
        [self setMatchLoudnessLevel:[matchLoudnessNumber doubleValue]];
    } else {
        [self setMatchLoudnessLevel:0];
    }

    NSNumber *preAmpNumber = [[NSUserDefaults standardUserDefaults] objectForKey:sPreAmpKey];
    if ([preAmpNumber isKindOfClass:[NSNumber class]]) {
        [self setPreAmpLevel:[preAmpNumber doubleValue]];
    } else {
        [self setPreAmpLevel:0];
    }

    NSNumber *stereoLevel = [[NSUserDefaults standardUserDefaults] objectForKey:sStereoLevelKey];
    if ([stereoLevel isKindOfClass:[NSNumber class]]) {
        [self setStereoLevel:[stereoLevel doubleValue]];
    } else {
        [self setStereoLevel:1.0];
    }

    NSNumber *stereoBalance = [[NSUserDefaults standardUserDefaults] objectForKey:sStereoBalanceKey];
    if ([stereoBalance isKindOfClass:[NSNumber class]]) {
        [self setStereoBalance:[stereoBalance doubleValue]];
    } else {
        [self setStereoBalance:0.5];
    }
    
    [self setEffects:effects];

    NSNumber *volume = [[NSUserDefaults standardUserDefaults] objectForKey:sVolumeKey];
    if (!volume) volume = @0.96;
    [self setVolume:[volume doubleValue]];
}


- (void) _updateTimeStrings
{
    if ([self isPlaying] && [_currentTrack didAnalyzeLoudness]) {
        [self setTimeElapsedString:GetStringForTime(_roundedTimeElapsed)];
        [self setTimeRemainingString:GetStringForTime(_roundedTimeRemaining)];
    } else {
        [self setTimeElapsedString:nil];
        [self setTimeRemainingString:nil];
    }
    
    if ([self isPlaying]) {
        [self setPlaybackRateString:GetStringForPlaybackRate(_activePlaybackRate)];
    } else {
        [self setPlaybackRateString:@""];
    }
}


- (void) _handleEngineUpdate
{
    HugPlaybackStatus playbackStatus = [_engine playbackStatus];
    
    _leftMeterData    = [_engine leftMeterData];
    _rightMeterData   = [_engine rightMeterData];
    _dangerPeak       = [_engine dangerLevel];
    _lastOverloadTime = [_engine lastOverloadTime];

    BOOL done = NO;
    TrackStatus status = TrackStatusPlaying;

    if (playbackStatus == HugPlaybackStatusFinished) {
        done = YES;

        status = TrackStatusPlayed;

        _timeElapsed   = [_currentTrack playDuration];
        _timeRemaining = 0;

    } else if (playbackStatus == HugPlaybackStatusPreparing) {
        status = TrackStatusPreparing;

        _timeElapsed   = -_currentPadding;
        _timeRemaining = [_currentTrack playDuration];

    } else {
        status = TrackStatusPlaying;

        _timeElapsed   = [_engine timeElapsed];
        _timeRemaining = [_engine timeRemaining];
    }

    double percentage = 0;

    NSTimeInterval roundedTimeElapsed;
    NSTimeInterval roundedTimeRemaining;

    // When timeElapsed is negative, we are either Preparing or Waiting with a padding.
    // timeRemaining will be the track duration. Hence, our duration math doesn't work.
    //
    if (_timeElapsed < 0) {
        roundedTimeElapsed   = floor(_timeElapsed);
        roundedTimeRemaining = round(_timeRemaining);
    
    } else {
        NSTimeInterval duration = _timeElapsed + _timeRemaining;
        NSTimeInterval roundedDuration = round(duration);

        NSTimeInterval timeMultiplier = duration > 0 ? (roundedDuration / duration) : 0;

        roundedTimeElapsed   = floor(_timeElapsed * timeMultiplier);
        roundedTimeRemaining = roundedDuration - roundedTimeElapsed;

        if (duration > 0) {
            percentage = _timeElapsed / duration;
        }
    }

    _roundedTimeElapsed   = roundedTimeElapsed;
    _roundedTimeRemaining = roundedTimeRemaining;
    [self _updateTimeStrings];

    [self setPercentage:percentage];

    [_currentTrack setTrackStatus:status];

    for (id<PlayerListener> listener in _listeners) {
        [listener playerDidTick:self];
    }

    if (done && !_preventNextTrack) {
        [self playNextTrack];
    }
}


- (void) _updateLoudnessAndPreAmp
{
    EmbraceLog(@"Player", @"-_updateLoudnessAndPreAmp");

    if (![_currentTrack didAnalyzeLoudness]) {
        return;
    }

    double trackLoudness = [_currentTrack trackLoudness];
    double trackPeak     = [_currentTrack trackPeak];

    double preamp     = _preAmpLevel;
    double replayGain = (-18.0 - trackLoudness);

    if (replayGain < -51.0) {
        replayGain = -51.0;
    } else if (replayGain > 51.0) {
        replayGain = 51.0;
    }
    
    replayGain *= _matchLoudnessLevel;

    double	multiplier	= pow(10, (replayGain + preamp) / 20);
    double	sample		= trackPeak * multiplier;
    double	magnitude	= fabs(sample);

    if (magnitude >= sMaxVolume) {
        preamp = (20 * log10f(1.0 / trackPeak)) - replayGain;
    }

    double preGain = preamp + replayGain;

    EmbraceLog(@"Player", @"updating preGain to %g, trackLoudness=%g, trackPeak=%g, replayGain=%g", preGain, trackLoudness, trackPeak, replayGain);

    // Convert from dB to linear
    preGain = pow(10, preGain / 20);
    
    [_engine updatePreGain:preGain];
}


- (void) _updateFermata
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_global_queue(0, 0), ^{
        [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@"com.iccir.Fermata.Update" object:nil userInfo:nil options:NSDistributedNotificationDeliverImmediately];
    });
}


- (void) _sendDistributedNotification
{
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        // This is public API, use "com.iccir.Embrace" even if our bundle ID is "com.ricciadams.opensource.Embrace"
        [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@"com.iccir.Embrace.playerUpdate" object:nil userInfo:nil options:NSDistributedNotificationDeliverImmediately];
    });
}


- (void) _takePowerAssertions
{
    if (!_processActivityToken) {
        NSActivityOptions options = NSActivityUserInitiated | NSActivityIdleDisplaySleepDisabled | NSActivityLatencyCritical;
        _processActivityToken = [[NSProcessInfo processInfo] beginActivityWithOptions:options reason:@"Embrace is playing audio"];

        [self _updateFermata];
    }
}


- (void) _clearPowerAssertions
{
    if (_processActivityToken) {
        [[NSProcessInfo processInfo] endActivity:_processActivityToken];
        _processActivityToken = nil;

        [self _updateFermata];
    }
}


#pragma mark - Audio Device Notifications

static OSStatus sHandleAudioDevicePropertyChanged(AudioObjectID inObjectID, UInt32 inNumberAddresses, const AudioObjectPropertyAddress inAddresses[], void *inClientData)
{
    Player *player = (__bridge Player *)inClientData;

    for (NSInteger i = 0; i < inNumberAddresses; i++) {
        AudioObjectPropertyAddress address = inAddresses[i];

        if (address.mSelector == kAudioDevicePropertyIOStoppedAbnormally) {
            dispatch_async(dispatch_get_main_queue(), ^{
                EmbraceLog(@"Player", @"kAudioDevicePropertyIOStoppedAbnormally on audio device %ld", (long)inObjectID);
                [player _handleAudioDeviceIOStoppedAbnormally];
            });

        } else if (address.mSelector == kAudioDevicePropertyDeviceHasChanged) {
            dispatch_async(dispatch_get_main_queue(), ^{
                EmbraceLog(@"Player", @"kAudioDevicePropertyDeviceHasChanged on audio device %ld", (long)inObjectID);
                [player _handleAudioDeviceHasChanged];
                [player _handleAudioDeviceWasReconfigured];
            });

        } else if (address.mSelector == kAudioDevicePropertyNominalSampleRate) {
            dispatch_async(dispatch_get_main_queue(), ^{
                EmbraceLog(@"Player", @"kAudioDevicePropertyNominalSampleRate changed on audio device %ld", (long)inObjectID);
                [player _handleAudioDeviceHasChanged];
                [player _handleAudioDeviceWasReconfigured];
            });

        } else if (address.mSelector == kAudioDevicePropertyHogMode) {
            dispatch_async(dispatch_get_main_queue(), ^{
                EmbraceLog(@"Player", @"kAudioDevicePropertyHogMode changed on audio device %ld", (long)inObjectID);
                [player _handleAudioDeviceHasChanged];
            });
        }
    }

    return noErr;
}


- (void) _handleAudioDeviceIOStoppedAbnormally
{
    NSLog(@"_handleAudioDeviceIOStoppedAbnormally");
}


- (void) _handleAudioDeviceHasChanged
{
    PlayerInterruptionReason reason = PlayerInterruptionReasonNone;
    
    if ([_outputDevice isHoggedByAnotherProcess]) {
        reason = PlayerInterruptionReasonHoggedByOtherProcess;

    } else if ([_outputDevice nominalSampleRate] != _outputSampleRate) {
        reason = PlayerInterruptionReasonSampleRateChanged;

    } else if ([_outputDevice frameSize] != _outputFrames) {
        reason = PlayerInterruptionReasonFramesChanged;
    }
    
    if (!_hadChangeDuringPlayback && (reason != PlayerInterruptionReasonNone)) {
        for (id<PlayerListener> listener in _listeners) {
            [listener player:self didInterruptPlaybackWithReason:reason];
        }

        _hadChangeDuringPlayback = YES;
    }
}


// The system reconfigured the device after we had finished setting it up. Nothing is wrong
// with its settings, or -_handleAudioDeviceHasChanged would have said so, but this is what
// a device looks like from here when we took it before the system was done with it, and
// that is how our IO on it gets left paused. These two notifications have been logged once
// since August 2026: one second after the pass that preceded the first failed start.
//
- (void) _handleAudioDeviceWasReconfigured
{
    if (_currentTrack || !_outputConfigured || (_issue != PlayerIssueNone)) return;

    if ([_outputDevice isHoggedByAnotherProcess] ||
        ([_outputDevice nominalSampleRate] != _outputSampleRate) ||
        ([_outputDevice frameSize] != _outputFrames))
    {
        return;
    }

    // Our own test, should it ever cause one of these, must not cause another test.
    if (([[NSProcessInfo processInfo] systemUptime] - _outputStartTestTime) < 0.5) return;

    EmbraceLog(@"Player", @"%@ was reconfigured after being set up, will check that it still starts", _outputDevice);

    _outputStartTestWanted = YES;
    [self _scheduleOutputStartTest];
}


#pragma mark - Graph

- (void) _reconfigureOutput_attempt
{
    // Properties that we will listen for
    //
    AudioObjectPropertyAddress ioStoppedPropertyAddress  = { kAudioDevicePropertyIOStoppedAbnormally, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMaster };
    AudioObjectPropertyAddress changedPropertyAddress    = { kAudioDevicePropertyDeviceHasChanged,    kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMaster };
    AudioObjectPropertyAddress sampleRatePropertyAddress = { kAudioDevicePropertyNominalSampleRate,   kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMaster };
    AudioObjectPropertyAddress hogModePropertyAddress    = { kAudioDevicePropertyHogMode,             kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMaster };

    // Remove old listeners
    //
    if (_listeningDeviceID) {
        AudioObjectRemovePropertyListener(_listeningDeviceID, &ioStoppedPropertyAddress,  sHandleAudioDevicePropertyChanged, (__bridge void *)self);
        AudioObjectRemovePropertyListener(_listeningDeviceID, &changedPropertyAddress,    sHandleAudioDevicePropertyChanged, (__bridge void *)self);
        AudioObjectRemovePropertyListener(_listeningDeviceID, &sampleRatePropertyAddress, sHandleAudioDevicePropertyChanged, (__bridge void *)self);
        AudioObjectRemovePropertyListener(_listeningDeviceID, &hogModePropertyAddress,    sHandleAudioDevicePropertyChanged, (__bridge void *)self);
    
        _listeningDeviceID = 0;
    }

    // Whatever this pass decides, a start test waiting on the previous one no longer applies.
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_runOutputStartTest) object:nil];

    __block BOOL ok = YES;
    __block PlayerIssue issue = PlayerIssueNone;
    
    void (^raiseIssue)(PlayerIssue) = ^(PlayerIssue i) {
        if (issue == PlayerIssueNone) issue = i;
        ok = NO;
    };

    AudioDeviceID  deviceID   = [_outputDevice objectID];
    NSTimeInterval now        = [[NSProcessInfo processInfo] systemUptime];
    NSTimeInterval retryDelay = 1;

    _outputConfigured = NO;

    // A failed start is held against one HAL object. Unplugging the device and plugging it
    // back in produces a new one, which is worth trying.
    //
    if (_failedStartDevice && (_failedStartDevice == _outputDevice) && (_failedStartDeviceID != deviceID)) {
        EmbraceLog(@"Player", @"%@ is now object %lu, forgetting the failed start of object %lu",
            _outputDevice, (unsigned long)deviceID, (unsigned long)_failedStartDeviceID);

        _failedStartDevice   = nil;
        _failedStartDeviceID = 0;
    }

    // The rule everything below serves: never take hog mode on a device, or point the output
    // unit at it, while the system may still be configuring it.
    //
    // coreaudiod publishes a device first and then restores its saved format, and it carries
    // out a sample rate change well after the device starts reporting the new rate. Each of
    // those pauses every client's IO on the device and resumes it at the end. Take hog mode
    // in between and coreaudiod resumes the new owner early, then skips the resume at the
    // end, which leaves this process's IO on the device paused for good: every later start
    // blocks for 7 seconds and fails with error 35, and only a new HAL object or a new
    // process clears it. See "Gotchas" in CLAUDE.md.
    //
    // Nothing reports that a change is still in flight, so this is a deadline, kept across
    // passes so that no caller can get around it by starting a fresh pass.
    //
    NSTimeInterval settleDeadline = _outputSettleDeadline;
    NSTimeInterval arrivalTime    = [_outputDevice arrivalTime];

    if (arrivalTime) {
        settleDeadline = MAX(settleDeadline, arrivalTime + sGetOutputSettleInterval());
    }

    if (![_outputDevice isConnected]) {
        raiseIssue(PlayerIssueDeviceMissing);

    } else if (_failedStartDevice && (_failedStartDevice == _outputDevice)) {
        raiseIssue(PlayerIssueErrorStartingOutputDevice);

    } else if (now < settleDeadline) {
        raiseIssue(PlayerIssueDeviceNotReady);
        retryDelay = (settleDeadline - now) + 0.01;

    } else if ([_outputDevice isHoggedByAnotherProcess]) {
        raiseIssue(PlayerIssueDeviceHoggedByOtherProcess);
    }

    _hadChangeDuringPlayback = NO;

    // In neither of these states is the device ours to touch. For a failed start that also
    // means hog mode stays where it is, so nothing else starts coming out of the device
    // while the alert is up.
    //
    BOOL leaveDeviceAlone = (issue == PlayerIssueErrorStartingOutputDevice) ||
                            (issue == PlayerIssueDeviceNotReady);

    if (!leaveDeviceAlone) {
        [_engine stopHardware];
    
        for (HugAudioDevice *device in [HugAudioDevice allDevices]) {
            [device releaseHogMode];
        }
    }

    if (ok) {
        double currentRate = [_outputDevice nominalSampleRate];

        if (!_outputSampleRate) {
            raiseIssue(PlayerIssueErrorConfiguringSampleRate);

        } else if (currentRate != _outputSampleRate) {
            BOOL isOffered = [[_outputDevice availableSampleRates] containsObject:@(_outputSampleRate)];

            BOOL isWaiting = _outputRateChangePending &&
                             (_outputRateChangeTarget == _outputSampleRate) &&
                             ((now - _outputRateChangeTime) < sOutputRateChangeTimeout);

            if (!isOffered) {
                raiseIssue(PlayerIssueErrorConfiguringSampleRate);

            } else if (isWaiting) {
                raiseIssue(_outputRateChangeTimedOut ? PlayerIssueErrorConfiguringSampleRate : PlayerIssueDeviceNotReady);

            } else {
                // Asked for once and then waited on. The change is carried out later, and
                // asking again while it is can only queue a second one behind it.
                //
                _outputRateChangeTimedOut = _outputRateChangePending && (_outputRateChangeTarget == _outputSampleRate);

                EmbraceLog(@"Player", @"changing sample rate of %@ from %g to %g%@", _outputDevice,
                    currentRate, _outputSampleRate, _outputRateChangeTimedOut ? @" again, the first request had no effect" : @"");

                [_outputDevice setNominalSampleRate:_outputSampleRate];

                _outputRateChangePending = YES;
                _outputRateChangeTarget  = _outputSampleRate;
                _outputRateChangeTime    = now;

                raiseIssue(_outputRateChangeTimedOut ? PlayerIssueErrorConfiguringSampleRate : PlayerIssueDeviceNotReady);
            }

        } else if (_outputRateChangePending) {
            // First pass to read back the rate we asked for. That is when the wait starts,
            // not when it ends: see the rule above.
            //
            _outputRateChangePending  = NO;
            _outputRateChangeTimedOut = NO;

            NSTimeInterval settleInterval = sGetOutputSettleInterval();

            if (settleInterval > 0) {
                _outputSettleDeadline = now + settleInterval;

                raiseIssue(PlayerIssueDeviceNotReady);
                retryDelay = settleInterval + 0.01;
            }
        }
    }

    if (ok) {
        [_outputDevice setFrameSize:_outputFrames];

        if (!_outputFrames || ([_outputDevice frameSize] != _outputFrames)) {
            raiseIssue(PlayerIssueErrorConfiguringFrameSize);
        }
    }

    if (ok) {
        if (arrivalTime && (arrivalTime != _reportedArrivalTime)) {
            _reportedArrivalTime = arrivalTime;
            EmbraceLog(@"Player", @"taking %@ %.0f ms after it arrived", _outputDevice, (now - arrivalTime) * 1000.0);
        }

        if (_outputHogMode) {
            if ([_outputDevice takeHogModeAndResetVolume:_outputResetsVolume]) {
                EmbraceLog(@"Player", @"_outputHogMode is YES, took hog mode.");

            } else {
                EmbraceLog(@"Player", @"-_outputHogMode is YES, but FAILED to take hog mode.");
                raiseIssue(PlayerIssueErrorConfiguringHogMode);
            }

        } else {
            EmbraceLog(@"Player", @"_outputHogMode is NO, not taking hog mode");
        }
    }
    
 
    // Register for new listeners
    //
    if (ok && deviceID) {
        AudioObjectAddPropertyListener(deviceID, &ioStoppedPropertyAddress,  sHandleAudioDevicePropertyChanged, (__bridge void *)self);
        AudioObjectAddPropertyListener(deviceID, &changedPropertyAddress,    sHandleAudioDevicePropertyChanged, (__bridge void *)self);
        AudioObjectAddPropertyListener(deviceID, &sampleRatePropertyAddress, sHandleAudioDevicePropertyChanged, (__bridge void *)self);
        AudioObjectAddPropertyListener(deviceID, &hogModePropertyAddress,    sHandleAudioDevicePropertyChanged, (__bridge void *)self);

        _listeningDeviceID = deviceID;
    }

    if (ok && deviceID) {
        ok = [_engine configureWithDeviceID:deviceID settings:@{
            HugAudioSettingSampleRate: @(_outputSampleRate),
            HugAudioSettingFrameSize:  @(_outputFrames)
        }];
        
        if (ok) {
            _outputConfigured   = YES;
            _configuredDeviceID = deviceID;
        } else {
            raiseIssue(PlayerIssueErrorConfiguringOutputDevice);
        }
    }

    if (issue != _issue) {
        EmbraceLog(@"Player", @"issue is %ld", (long) issue);

        [self setIssue:issue];

        for (id<PlayerListener> listener in _listeners) {
            [listener player:self didUpdateIssue:issue];
        }
    }

    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_reconfigureOutput_retry) object:nil];

    if (issue == PlayerIssueNone) {
        EmbraceLog(@"Player", @"_reconfigureOutput successful");
        [self _scheduleOutputStartTest];

    } else if (issue != PlayerIssueErrorStartingOutputDevice) {
        // A failed start is the one issue that another pass cannot clear.
        [self performSelector:@selector(_reconfigureOutput_retry) withObject:nil afterDelay:retryDelay];
    }
}


// The timer-driven pass. A pass begins by stopping the hardware, so it must never run under
// a playing track. -play refuses to start while one is pending, which should make this
// unreachable; it is here because the failure it prevents is a track shown as playing with
// nothing rendering it.
//
- (void) _reconfigureOutput_retry
{
    if (_currentTrack) {
        EmbraceLog(@"Player", @"%@ is current, putting off the output reconfigure", _currentTrack);
        [self performSelector:@selector(_reconfigureOutput_retry) withObject:nil afterDelay:1];
        return;
    }

    [self _reconfigureOutput_attempt];
}


- (void) _reconfigureOutput
{
    EmbraceLogMethod();

    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_reconfigureOutput_retry) object:nil];
    [self _reconfigureOutput_attempt];
}


#pragma mark - Output Start

// Called when AudioOutputUnitStart has failed on the configured device, from a track start
// or from the start test.
//
- (void) _handleOutputStartFailure
{
    _failedStartDevice     = _outputDevice;
    _failedStartDeviceID   = _configuredDeviceID;
    _outputStartTestWanted = NO;

    EmbraceLog(@"Player", @"%@ (object %lu) did not start, holding off until it reconnects or is retried",
        _outputDevice, (unsigned long)_failedStartDeviceID);

    // The pass finds the failure recorded above, raises the issue and leaves the device alone.
    [self _reconfigureOutput];
}


- (void) _scheduleOutputStartTest
{
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_runOutputStartTest) object:nil];

    if (_outputStartTestWanted) {
        [self performSelector:@selector(_runOutputStartTest) withObject:nil afterDelay:sOutputStartTestDelay];
    }
}


// Finds out whether a newly set up device will start while there is still time to do
// something about it, instead of at the first track. If our IO on the device has been left
// paused (see -_reconfigureOutput_attempt), this is where the 7 second block and the alert
// happen.
//
// It runs a moment after the pass rather than at the end of it, because the damage is done
// by the pass and only shows afterwards: on 2026-11-12 the pause count stuck 198 ms after
// the pass had returned. It runs again when the device is reconfigured under us.
//
- (void) _runOutputStartTest
{
    if (!_outputStartTestWanted) return;

    // Playing means a start has already succeeded.
    if (_currentTrack) {
        _outputStartTestWanted = NO;
        return;
    }

    // Otherwise a pass is pending, and reschedules this when it succeeds.
    if (!_outputConfigured || (_issue != PlayerIssueNone) || ([_outputDevice objectID] != _configuredDeviceID)) {
        return;
    }

    _outputStartTestWanted = NO;

    // Starting a Bluetooth or AirPlay output opens a connection to the far end, which is
    // more than a test should do, and the fault being looked for has only been seen over USB.
    //
    UInt32 transportType = [_outputDevice transportType];

    if ((transportType != kAudioDeviceTransportTypeUSB) &&
        (transportType != kAudioDeviceTransportTypeThunderbolt) &&
        (transportType != kAudioDeviceTransportTypeFireWire))
    {
        EmbraceLog(@"Player", @"not testing the start of %@, transport is %@", _outputDevice, HugGetStringForFourCharCode(transportType));
        return;
    }

    if (_outputStartTestCount >= sOutputStartTestLimit) {
        EmbraceLog(@"Player", @"not testing the start of %@ again, already tested %ld times since it arrived", _outputDevice, (long)_outputStartTestCount);
        return;
    }

    _outputStartTestCount++;

    OSStatus err = [_engine testOutputStart];

    _outputStartTestTime = [[NSProcessInfo processInfo] systemUptime];

    if (err == noErr) {
        EmbraceLog(@"Player", @"%@ passed the start test", _outputDevice);
    } else {
        [self _handleOutputStartFailure];
    }
}


- (void) _setupAndStartPlayback
{
    EmbraceLogMethod();
    
    Track *track = _currentTrack;
    NSTimeInterval padding = _currentPadding;

    if ([track isResolvingURLs]) {
        EmbraceLog(@"Player", @"%@ isn't ready due to URL resolution", track);
        [self performSelector:@selector(_setupAndStartPlayback) withObject:nil afterDelay:0.1];
        return;
    }

    if (![track didAnalyzeLoudness] && ![track error]) {
        EmbraceLog(@"Player", @"%@ isn't ready, calling startPriorityAnalysis", track);

        [track startPriorityAnalysis];
        [self performSelector:@selector(_setupAndStartPlayback) withObject:nil afterDelay:0.1];
        return;
    }

    NSURL *fileURL = [track internalURL];
    if (!fileURL) {
        EmbraceLog(@"Player", @"No URL for %@!", track);
        [self hardStop];
        return;
    }
    
    HugAudioFile *file = [[HugAudioFile alloc] initWithFileURL:fileURL];
    if (![file open]) {
        EmbraceLog(@"Player", @"Couldn't open %@", file);
        [self hardStop];
        return;
    }

    [self _updateLoudnessAndPreAmp];

    BOOL bypassesEffects = [track bypassesEffects];

    EmbraceLog(@"Player", @"starting %@ at rate %g, effects %@", track, _playbackRate, bypassesEffects ? @"bypassed" : @"active");

    OSStatus startError = noErr;

    BOOL ok = [_engine playAudioFile: file
                           startTime: [track startTime]
                            stopTime: [track effectiveStopTime]
                             padding: padding
                                rate: _playbackRate
                     bypassesEffects: bypassesEffects
                    outputStartError: &startError];

    if (!ok) {
        EmbraceLog(@"Player", @"Couldn't play %@", file);
        [self hardStop];

        // After -hardStop, so that listeners hear that we stopped before they hear why.
        if (startError != noErr) {
            [self _handleOutputStartFailure];
        }
    }

    [self _sendDistributedNotification];
}


#pragma mark - Public Methods

- (void) saveEffectState
{
    NSMutableArray *effectsStateArray = [NSMutableArray arrayWithCapacity:[_effects count]];
    
    for (Effect *effect in _effects) {
        NSDictionary *dictionary = [effect stateDictionary];
        if (dictionary) [effectsStateArray addObject:dictionary];
    }

    [[NSUserDefaults standardUserDefaults] setObject:effectsStateArray forKey:sEffectsKey];
}


- (void) playNextTrack
{
    EmbraceLog(@"Player", @"-playNextTrack");

    // A fade-stop can still be running if the track reached its end before the fade did.
    // Left alone, the timer would keep ramping down over the track we are about to start
    // and then hard stop it a moment later.
    //
    BOOL wasFading = [self _cancelFade];

    Track *nextTrack = nil;
    NSTimeInterval padding = 0;

    if (![_currentTrack stopsAfterPlaying]) {
        [_trackProvider player:self getNextTrack:&nextTrack getPadding:&padding];
    }
    
    if ([_currentTrack ignoresAutoGap]) {
        padding = 0;
    }
    
    // Padding should never be over 15.  If it is, "Auto Stop" is on.
    if (padding >= 60) {
        nextTrack = nil;
    }
    
    if (nextTrack) {
        if (_currentTrack) {
            for (id<PlayerListener> listener in _listeners) {
                [listener player:self didFinishTrack:_currentTrack];
            }
        }
        [self setCurrentTrack:nextTrack];
        _currentPadding = padding;

        [self _setupAndStartPlayback];

    } else {
        EmbraceLog(@"Player", @"Calling -hardStop due to nil nextTrack");
        [self hardStop];
    }

    if (wasFading) [self setVolume:_volumeBeforeFade];
}


- (BOOL) play
{
    EmbraceLog(@"Player", @"-play");

    if (_currentTrack) return YES;

    [self _reconfigureOutput];

    // Going ahead would start a track on an output this pass did not set up, and the retry
    // the pass scheduled would then stop the hardware under it. Not every caller looks at
    // -issue first: the cortina timer and AppleScript come straight here.
    //
    if (!_outputConfigured) {
        EmbraceLog(@"Player", @"-play refused, the output is not ready (issue %ld)", (long)_issue);
        return NO;
    }

    // The start that follows is the test.
    _outputStartTestWanted = NO;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_runOutputStartTest) object:nil];

    [self playNextTrack];
    
    if (_currentTrack) {

        for (id<PlayerListener> listener in _listeners) {
            [listener player:self didUpdatePlaying:YES];
        }
        
        [self _takePowerAssertions];
    }

    return (_currentTrack != nil);
}


- (void) retryOutputStart
{
    EmbraceLog(@"Player", @"-retryOutputStart");

    if (_currentTrack) return;

    _failedStartDevice     = nil;
    _failedStartDeviceID   = 0;
    _outputStartTestWanted = YES;
    _outputStartTestCount  = 0;

    [self _reconfigureOutput];

    // Asked for, so now and not after the usual wait.
    if (_outputConfigured) {
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_runOutputStartTest) object:nil];
        [self _runOutputStartTest];
    }
}


- (void) hardSkip
{
    EmbraceLog(@"Player", @"-hardSkip");

    if (!_currentTrack) return;

    BOOL wasFading = [self _cancelFade];

    Track *nextTrack = nil;
    NSTimeInterval padding = 0;

    [_currentTrack setTrackStatus:TrackStatusPlayed];
    [_currentTrack setStopsAfterPlaying:NO];
    [_currentTrack setIgnoresAutoGap:NO];

    [_trackProvider player:self getNextTrack:&nextTrack getPadding:&padding];
    
    if (nextTrack) {
        for (id<PlayerListener> listener in _listeners) {
            [listener player:self didFinishTrack:_currentTrack];
        }
        [self setCurrentTrack:nextTrack];
        _currentPadding = 0;

        [self _setupAndStartPlayback];

    } else {
        EmbraceLog(@"Player", @"Calling -hardStop due to nil nextTrack");
        [self hardStop];
    }

    if (wasFading) [self setVolume:_volumeBeforeFade];
}


// Abandons a fade in progress. Callers restore _volumeBeforeFade only after they have set
// up whatever comes next: by then the engine has muted the graph, so the restore lands in
// silence instead of briefly bringing the outgoing track back up.
//
- (BOOL) _cancelFade
{
    if (!_fadeTimer) return NO;

    [_fadeTimer invalidate];
    _fadeTimer = nil;

    return YES;
}


- (void) hardStop
{
    EmbraceLog(@"Player", @"-hardStop");

    BOOL wasFading = [self _cancelFade];

    if (!_currentTrack) {
        if (wasFading) {
            [self setVolume:_volumeBeforeFade];
        }
        return;
    }

    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_setupAndStartPlayback) object:nil];
    _setupAndStartPlayback_failureCount = 0;

    if ([_currentTrack trackStatus] == TrackStatusPreparing) {
        EmbraceLog(@"Player", @"Remarking %@ as queued due to status of preparing", _currentTrack);
        [_currentTrack setTrackStatus:TrackStatusQueued];

    } else if ([self _shouldRemarkAsQueued]) {
        EmbraceLog(@"Player", @"Remarking %@ as queued due to _timeElapsed of %g", _currentTrack, _timeElapsed);
        [_currentTrack setTrackStatus:TrackStatusQueued];

    } else {
        EmbraceLog(@"Player", @"Marking %@ as played", _currentTrack);

        [_currentTrack setTrackStatus:TrackStatusPlayed];
        [_currentTrack setStopsAfterPlaying:NO];
        [_currentTrack setIgnoresAutoGap:NO];
    }

    for (id<PlayerListener> listener in _listeners) {
        [listener player:self didFinishTrack:_currentTrack];
    }
    [self setCurrentTrack:nil];

    [_engine stopPlayback];

    if (wasFading) {
        [self setVolume:_volumeBeforeFade];
    }

    _leftMeterData = _rightMeterData = nil;
    
    for (id<PlayerListener> listener in _listeners) {
        [listener player:self didUpdatePlaying:NO];
    }

    [self _sendDistributedNotification];
    [self _clearPowerAssertions];
}


- (void) rebuildAudioEngine
{
    EmbraceLog(@"Player", @"-rebuildAudioEngine");

    if ([self isPlaying]) {
        EmbraceLog(@"Player", @"ignoring -rebuildAudioEngine while playing");
        return;
    }

    [_engine rebuildAudioUnits];
}


- (void) fadeStop
{
    EmbraceLog(@"Player", @"-fadeStop");

    if (!_currentTrack || _fadeTimer) return;

    _volumeBeforeFade = [self volume];
    
    NSTimeInterval fadeDuration = PlayerFadeDuration;
    if (_timeRemaining < fadeDuration) {
        fadeDuration = _timeRemaining;
    }

    if (fadeDuration <= 0.1) {
        [self hardStop];
        return;
    }

    _fadeTimer = [NSTimer timerWithTimeInterval:0.05
                                         target:self
                                       selector:@selector(_handleFadeTimer:)
                                       userInfo:@{@"duration": @(fadeDuration), @"start": [NSDate date]}
                                        repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_fadeTimer forMode:NSRunLoopCommonModes];
}


- (void) _handleFadeTimer:(NSTimer *)timer
{
    NSDictionary *userInfo = [timer userInfo];
    NSTimeInterval duration = [userInfo[@"duration"] doubleValue];
    NSDate *start = userInfo[@"start"];
    
    NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:start];
    double progress = elapsed / duration;

    if (progress >= 1.0) {
        [self setVolume:0.0];
        [self hardStop];
    } else {
        double curve = 1.0 - progress;
        double newVolume = _volumeBeforeFade * curve;
        [self setVolume:newVolume];
    }
}


- (NSDate *) fadeEndDate
{
    NSDictionary *userInfo = [_fadeTimer userInfo];
    return [userInfo[@"start"] dateByAddingTimeInterval:[userInfo[@"duration"] doubleValue]];
}


- (BOOL) _shouldRemarkAsQueued
{
    NSTimeInterval playDuration = [_currentTrack playDuration];

    if (playDuration > 10.0) {
        return _timeElapsed < 5.0;
    } else {
        return NO;
    }
}


- (void) updateOutputDevice: (HugAudioDevice *) outputDevice
                 sampleRate: (double) sampleRate
                     frames: (UInt32) frames
                    hogMode: (BOOL) hogMode
               resetsVolume: (BOOL) resetsVolume
{
    EmbraceLog(@"Player", @"updateOutputDevice:%@ sampleRate:%lf frames:%lu hogMode:%ld", outputDevice, sampleRate, (unsigned long)frames, (long)hogMode);

    if (_outputDevice       != outputDevice ||
        _outputSampleRate   != sampleRate   ||
        _outputFrames       != frames       ||
        _outputHogMode      != hogMode      ||
        _outputResetsVolume != resetsVolume)
    {
        if (_outputDevice != outputDevice) {
            [_outputDevice removeObserver:self forKeyPath:@"objectID"];
            
            _outputDevice = outputDevice;
            [_outputDevice addObserver:self forKeyPath:@"objectID" options:(NSKeyValueObservingOptionOld | NSKeyValueObservingOptionNew) context:NULL];

            // What was pending was pending on the previous device. This one keeps its own
            // arrival time, and has yet to be started by us.
            //
            _outputSettleDeadline     = 0;
            _outputRateChangePending  = NO;
            _outputRateChangeTimedOut = NO;

            _outputStartTestWanted = YES;
            _outputStartTestCount  = 0;
        }

        _outputSampleRate   = sampleRate;
        _outputFrames       = frames;
        _outputHogMode      = hogMode;
        _outputResetsVolume = resetsVolume;

        [self _reconfigureOutput];
    }
}


- (void) addListener:(id<PlayerListener>)listener
{
    if (!_listeners) _listeners = [NSHashTable weakObjectsHashTable];
    if (listener) [_listeners addObject:listener];
}


- (void) removeListener:(id<PlayerListener>)listener
{
    [_listeners removeObject:listener];
}


#pragma mark - Accessors

- (void) setCurrentTrack:(Track *)currentTrack
{
    if (_currentTrack != currentTrack) {
        _currentTrack = currentTrack;
        [_currentTrack setTrackStatus:TrackStatusPreparing];

        _timeElapsed = 0;

        // Each track starts at its own speed -- either set in the setlist, or left behind by
        // a live adjustment the last time it played.
        //
        [self _setPlaybackRateImmediately:
            currentTrack ? [currentTrack playbackRate] : TrackPlaybackRateNormal];
    }
}


- (double) playbackRate
{
    return _playbackRate;
}


- (void) setPlaybackRate:(double)rate
{
    if (rate < TrackPlaybackRateMinimum) rate = TrackPlaybackRateMinimum;
    if (rate > TrackPlaybackRateMaximum) rate = TrackPlaybackRateMaximum;

    if (_playbackRate != rate) {
        EmbraceLog(@"Player", @"playback rate ramping %g -> %g for %@", _activePlaybackRate, rate, _currentTrack);

        _playbackRate = rate;

        // Sticky: a live adjustment becomes the track's own speed, so playing it again later
        // starts where you left it. -_setPlaybackRateImmediately: deliberately does not do
        // this -- that is the path a track's stored speed is loaded through, and writing back
        // from there would be circular.
        //
        [_currentTrack setPlaybackRate:rate];

        [self _startPlaybackRateRampTo:rate];
    }
}


- (void) _startPlaybackRateRampTo:(double)targetRate
{
    [_rateRampTimer invalidate];
    
    double startRate = _activePlaybackRate;
    NSTimeInterval duration = 3.0;
    NSTimeInterval interval = 0.05;
    NSInteger totalSteps = (NSInteger)(duration / interval);
    __block NSInteger currentStep = 0;
    
    __weak typeof(self) weakSelf = self;
    _rateRampTimer = [NSTimer scheduledTimerWithTimeInterval:interval repeats:YES block:^(NSTimer *timer) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) {
            [timer invalidate];
            return;
        }
        
        currentStep++;
        double progress = (double)currentStep / (double)totalSteps;
        if (progress >= 1.0) {
            progress = 1.0;
            [timer invalidate];
            strongSelf->_rateRampTimer = nil;
        }
        
        double nextRate = startRate + (targetRate - startRate) * progress;
        strongSelf->_activePlaybackRate = nextRate;
        [strongSelf->_engine updatePlaybackRate:nextRate];
        [strongSelf _updateTimeStrings];
        
        for (id<PlayerListener> listener in strongSelf->_listeners) {
            if ([listener respondsToSelector:@selector(player:didUpdatePlaybackRate:)]) {
                [listener player:strongSelf didUpdatePlaybackRate:nextRate];
            }
        }
    }];
}


// Adopts a track's rate as the current one without touching the engine. The engine gets the
// rate from -_setupAndStartPlayback, which hands it over with the file so it is applied only
// once the previous track has drained -- at this point that track is usually still audible.
//
- (void) _setPlaybackRateImmediately:(double)rate
{
    if (rate < TrackPlaybackRateMinimum) rate = TrackPlaybackRateMinimum;
    if (rate > TrackPlaybackRateMaximum) rate = TrackPlaybackRateMaximum;

    EmbraceLog(@"Player", @"playback rate set immediately to %g (was %g/%g) for %@",
        rate, _playbackRate, _activePlaybackRate, _currentTrack);

    [_rateRampTimer invalidate];
    _rateRampTimer = nil;

    _playbackRate = rate;
    _activePlaybackRate = rate;
    [self _updateTimeStrings];

    for (id<PlayerListener> listener in _listeners) {
        if ([listener respondsToSelector:@selector(player:didUpdatePlaybackRate:)]) {
            [listener player:self didUpdatePlaybackRate:rate];
        }
    }
}


- (void) setPreAmpLevel:(double)preAmpLevel
{
    if (_preAmpLevel != preAmpLevel) {
        _preAmpLevel = preAmpLevel;
        [[NSUserDefaults standardUserDefaults] setObject:@(preAmpLevel) forKey:sPreAmpKey];
        [self _updateLoudnessAndPreAmp];
    }
}


- (void) setMatchLoudnessLevel:(double)matchLoudnessLevel
{
    if (_matchLoudnessLevel != matchLoudnessLevel) {
        _matchLoudnessLevel = matchLoudnessLevel;
        [[NSUserDefaults standardUserDefaults] setObject:@(matchLoudnessLevel) forKey:sMatchLoudnessKey];
        [self _updateLoudnessAndPreAmp];
    }
}


- (void) setStereoLevel:(float)stereoLevel
{
    if (_stereoLevel != stereoLevel) {
        _stereoLevel = stereoLevel;
        [[NSUserDefaults standardUserDefaults] setObject:@(stereoLevel) forKey:sStereoLevelKey];

        [_engine updateStereoWidth:stereoLevel];
    }
}


- (void) setStereoBalance:(float)stereoBalance
{
    if (_stereoBalance != stereoBalance) {
        _stereoBalance = stereoBalance;
        [[NSUserDefaults standardUserDefaults] setObject:@(stereoBalance) forKey:sStereoBalanceKey];

        // Convert input range of [ 0.0, 1.0 ] to [ -1.0, 1.0 ]
        [_engine updateStereoBalance:((stereoBalance * 2) - 1.0)];
    }
}


- (void) setEffects:(NSArray *)effects
{
    if (_effects == effects) return;

    NSMutableArray *audioUnits = [NSMutableArray array];
    for (Effect *effect in effects) {
        AUAudioUnit *audioUnit = [effect audioUnit];
        if (audioUnit) [audioUnits addObject:audioUnit];
    }

    _effects = effects;

    [_engine updateEffectAudioUnits:audioUnits];

    [self saveEffectState];
}


- (void) setVolume:(double)volume
{
    if (volume < 0) volume = 0;
    if (volume > sMaxVolume) volume = sMaxVolume;

    if (_volume != volume) {
        _volume = volume;
        [[NSUserDefaults standardUserDefaults] setDouble:_volume forKey:sVolumeKey];

        double graphVolume = volume * sMaxVolume;
        if (graphVolume > sMaxVolume) graphVolume = sMaxVolume;
        
        graphVolume = graphVolume * graphVolume * graphVolume;
        [_engine updateVolume:graphVolume];
        
        for (id<PlayerListener> listener in _listeners) {
            [listener player:self didUpdateVolume:_volume];
        }
    }
}


- (BOOL) isPlaying
{
    return _currentTrack != nil;
}


@end


