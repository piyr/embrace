// (c) 2014-2026 Ricci Adams
// MIT License (or) 1-clause BSD License

#import "SetlistController.h"

#import "HugAudioDevice.h"

#import "Track.h"
#import "EffectType.h"
#import "Effect.h"
#import "Player.h"
#import "AppDelegate.h"
#import "ExportManager.h"
#import "MusicAppManager.h"
#import "TrackTableCellView.h"
#import "WaveformView.h"
#import "HairlineView.h"
#import "InnerShadowView.h"
#import "EmbraceWindow.h"
#import "MenuLabelView.h"
#import "NoDropImageView.h"
#import "Preferences.h"
#import "SetlistButton.h"
#import "SetlistDangerView.h"
#import "SetlistMeterView.h"
#import "SetlistPlayBar.h"
#import "SetlistSlider.h"
#import "TipArrowFloater.h"
#import "TrackTableView.h"
#import "TracksController.h"

#import <AVFoundation/AVFoundation.h>

static NSString * const sMinimumSilenceKey = @"minimum-silence";
static NSString * const sSavedAtKey = @"saved-at";
static NSString * const sFadeStopPreviousVolumeDelay = @"fade-stop-previous-volume-delay";

static NSInteger sAutoGapMinimum = 0;
static NSInteger sAutoGapMaximum = 16;

// From when the fade of a cortina starts until the next track does.
static const NSTimeInterval sCortinaResumeInterval = 10.0;


static BOOL sIsCortina(Track *track)
{
    NSString *genre = [track genre];

    // -caseInsensitiveCompare: on a nil genre returns 0, which is NSOrderedSame, so the
    // length check is what rules out a track with no genre -- and no track at all.
    //
    return [genre length] && ([genre caseInsensitiveCompare:@"Cortina"] == NSOrderedSame);
}


@interface SetlistController () <NSTableViewDelegate, NSTableViewDataSource, NSMenuItemValidation, PlayerListener, PlayerTrackProvider, ApplicationEventListener, SetlistSliderDragDelegate>

@property (nonatomic, strong, readwrite) IBOutlet TracksController *tracksController;

@property (nonatomic, strong) IBOutlet NSView *dragSongsView;

@property (nonatomic, strong) IBOutlet NSMenu        *gearMenu;
@property (nonatomic, strong) IBOutlet MenuLabelView *gearMenuLabelView;
@property (nonatomic, weak)   IBOutlet NSMenuItem    *gearMenuLabelSeparator;
@property (nonatomic, weak)   IBOutlet NSMenuItem    *gearMenuLabelItem;

@property (nonatomic, strong) IBOutlet NSMenu        *tableMenu;
@property (nonatomic, strong) IBOutlet MenuLabelView *tableMenuLabelView;
@property (nonatomic, weak)   IBOutlet NSMenuItem    *tableMenuLabelSeparator;
@property (nonatomic, weak)   IBOutlet NSMenuItem    *tableMenuLabelItem;

@property (nonatomic, weak)   IBOutlet NSTextField       *playOffsetField;
@property (nonatomic, weak)   IBOutlet NSTextField       *playRemainingField;
@property (nonatomic, weak)   IBOutlet SetlistButton     *playButton;
@property (nonatomic, weak)   IBOutlet SetlistButton     *gearButton;
@property (nonatomic, weak)   IBOutlet SetlistDangerView *dangerView;
@property (nonatomic, weak)   IBOutlet SetlistMeterView  *meterView;
@property (nonatomic, weak)   IBOutlet SetlistPlayBar    *playBar;
@property (nonatomic, weak)   IBOutlet SetlistSlider     *volumeSlider;

@property (nonatomic, weak)   IBOutlet InnerShadowView *topInnerShadowView;
@property (nonatomic, weak)   IBOutlet InnerShadowView *bottomInnerShadowView;
@property (nonatomic, weak)   IBOutlet NSScrollView    *scrollView;
@property (nonatomic, weak)   IBOutlet NSView          *footerView;
@property (nonatomic, weak)   IBOutlet HairlineView    *bottomSeparator;
@property (nonatomic, weak)   IBOutlet NoDropImageView *autoGapIcon;
@property (nonatomic, weak)   IBOutlet SetlistSlider   *autoGapSlider;
@property (nonatomic, weak)   IBOutlet NSTextField     *autoGapField;

@end

@implementation SetlistController {
    TipArrowFloater *_volumeTooLowFloater;

    BOOL       _commandDown;
    double     _volumeBeforeDrag;
    double     _volumeBeforeKeyboard;
    BOOL       _confirmStop;
    BOOL       _willCalculateStartAndEndTimes;
    BOOL       _willCalculateStartAndEndTimesSoon;
    __weak Track *_startedTrack;

    NSTimer   *_cortinaStopTimer;
    NSTimer   *_cortinaPlayTimer;
    BOOL       _isAutoFadingCortina;
    NSInteger  _cortinaPlayRetryCount;

    BOOL       _showingIssueAlert;
}


- (id) initWithWindow:(NSWindow *)window
{
    if ((self = [super initWithWindow:window])) {
        [self _loadState];
    }

    return self;
}


- (void) dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [[Player sharedInstance] removeObserver:self forKeyPath:@"currentTrack"];
    [self _cancelCortinaTimers];
}


- (NSString *) windowNibName
{
    return @"SetlistWindow";
}


- (void) windowDidLoad
{
    [super windowDidLoad];

    EmbraceWindow *window = (EmbraceWindow *)[self window];
   
    [window setTitlebarAppearsTransparent:YES];
    [window setTitleVisibility:NSWindowTitleHidden];
    [window setMovableByWindowBackground:YES];
    [window setTitle:@""];
    [[window standardWindowButton:NSWindowMiniaturizeButton] setHidden:YES];
    [[window standardWindowButton:NSWindowZoomButton]        setHidden:YES];

    [window addListener:[self dangerView]];
    [window addListener:[self meterView]];
    [window addListener:[self gearButton]];
    [window addListener:[self playButton]];
    [window addListener:[self volumeSlider]];
    [window addListener:[self playBar]];

    [[self playButton] setIcon:SetlistButtonIconPlay];
    [[self gearButton] setIcon:SetlistButtonIconGear];

    [[self autoGapIcon] setTintColor:[NSColor labelColor]];

    [self _insertPlaybackRateItemIntoMenu:[self tableMenu]];
    [self _insertPlaybackRateItemIntoMenu:[self gearMenu]];


    // Add titlebar visual effect view
    {
        NSView *contentView = [[self window] contentView];
        NSScrollView *scrollView = [self scrollView];
        
        NSRect scrollFrame = [scrollView convertRect:[scrollView bounds] toView:contentView];
        
        NSRect headerFrame = [contentView bounds];
        headerFrame.origin.y = NSMaxY(scrollFrame);
        headerFrame.size.height = headerFrame.size.height - headerFrame.origin.y;
        
        NSVisualEffectView *effectView = [[NSVisualEffectView alloc] initWithFrame:headerFrame];
        
        [effectView setMaterial:NSVisualEffectMaterialTitlebar];
        [effectView setBlendingMode:NSVisualEffectBlendingModeWithinWindow];
        [effectView setAutoresizingMask:NSViewWidthSizable|NSViewMinYMargin];
        
        [contentView addSubview:effectView positioned:NSWindowBelow relativeTo:nil];
    }

    [[self topInnerShadowView] setLayoutAttribute:NSLayoutAttributeTop];
    [[self bottomInnerShadowView] setLayoutAttribute:NSLayoutAttributeBottom];

    // Match PlayBar inactive color (used for top separator)
    [[self bottomSeparator] setBorderColor:[NSColor colorNamed:@"SetlistSeparator"]];
    [[self bottomSeparator] setLayoutAttribute:NSLayoutAttributeTop];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_handlePreferencesDidChange:)            name:PreferencesDidChangeNotification                object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_handleTracksControllerDidModifyTracks:) name:TracksControllerDidModifyTracksNotificationName object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_handleTrackDidModifyDuration:)          name:TrackDidModifyDurationNotificationName  object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_handleTrackDidModifyTitle:)             name:TrackDidModifyTitleNotificationName             object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_handleTrackDidModifyExternalURL:)       name:TrackDidModifyExternalURLNotificationName       object:nil];

    [self _handlePreferencesDidChange:nil];

    [self setPlayer:[Player sharedInstance]];
    [self _setupPlayer];

    if ([self gearMenu]) {
        [[self gearMenu] addItem:[NSMenuItem separatorItem]];
        
        NSMenuItem *speedUpItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Speed Up (+0.5%)", nil)
                                                             action:@selector(increasePlaybackSpeed:)
                                                      keyEquivalent:@""];
        [speedUpItem setTarget:self];
        [[self gearMenu] addItem:speedUpItem];
        
        NSMenuItem *speedDownItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Slow Down (-0.5%)", nil)
                                                               action:@selector(decreasePlaybackSpeed:)
                                                        keyEquivalent:@""];
        [speedDownItem setTarget:self];
        [[self gearMenu] addItem:speedDownItem];
        
        NSMenuItem *resetSpeedItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Reset Speed", nil)
                                                                action:@selector(resetPlaybackSpeed:)
                                                         keyEquivalent:@""];
        [resetSpeedItem setTarget:self];
        [[self gearMenu] addItem:resetSpeedItem];
    }

    [[self volumeSlider] setDragDelegate:self];
    [self _updateDragSongsView];

    NSFont *font = [[self autoGapField] font];
    font = [NSFont monospacedDigitSystemFontOfSize:[font pointSize] weight:NSFontWeightMedium];
    [[self autoGapField] setFont:font];

    font = [[self playOffsetField] font];
    font = [NSFont monospacedDigitSystemFontOfSize:[font pointSize] weight:NSFontWeightMedium];
    [[self playOffsetField] setFont:font];

    font = [[self playRemainingField] font];
    font = [NSFont monospacedDigitSystemFontOfSize:[font pointSize] weight:NSFontWeightMedium];
    [[self playRemainingField] setFont:font];

    [window setExcludedFromWindowsMenu:YES];

    [window registerForDraggedTypes:[[self tracksController] readableDraggedTypes]];

    [(Application *)NSApp registerEventListener:self];
}


- (void) application:(Application *)application flagsChanged:(NSEvent *)event
{
    BOOL commandDown = ([event modifierFlags] & NSEventModifierFlagCommand) == NSEventModifierFlagCommand;
    
    if (_commandDown != commandDown) {
        if (commandDown) {
            _volumeBeforeKeyboard = [[Player sharedInstance] volume];
        } else {
            double volumeBeforeKeyboard = _volumeBeforeKeyboard;
            
            if (volumeBeforeKeyboard) {
                _volumeBeforeKeyboard = 0;
                [self _updatePlayButton];
                [self _doFadeStopIfNeededWithBeforeVolume:volumeBeforeKeyboard];
            }
        }

        _commandDown = commandDown;
    }
}


#pragma mark - Private Methods

- (NSDragOperation) draggingEntered:(id <NSDraggingInfo>)sender
{
    return [[self tracksController] validateDrop:sender proposedRow:-1 proposedDropOperation:NSTableViewDropOn];
}


- (BOOL) performDragOperation:(id <NSDraggingInfo>)sender
{
    return [[self tracksController] acceptDrop:sender row:-1 dropOperation:NSTableViewDropOn];
}


#pragma mark - Private Methods


- (void) _updatePlayButton
{
    PlaybackAction action  = [self preferredPlaybackAction];
    BOOL           enabled = [self isPreferredPlaybackActionEnabled];
    
    Player *player = [Player sharedInstance];

    NSString *tooltip  = nil;
    BOOL      outlined = NO;

    SetlistButtonIcon icon = SetlistButtonIconNone;

    SetlistButton *playButton = [self playButton];

    if (action == PlaybackActionShowIssue) {
        icon = SetlistButtonIconDeviceIssue;

        PlayerIssue issue = [player issue];

        if (issue == PlayerIssueDeviceMissing) {
            tooltip = NSLocalizedString(@"The selected output device is not connected", nil);
        } else if (issue == PlayerIssueDeviceHoggedByOtherProcess) {
            tooltip = NSLocalizedString(@"Another application is using the selected output device", nil);
        } else if (issue == PlayerIssueErrorConfiguringHogMode) {
            tooltip = NSLocalizedString(@"Failed to take exclusive access to the selected output device", nil);
        } else if (issue == PlayerIssueErrorConfiguringSampleRate) {
            tooltip = NSLocalizedString(@"The sample rate is not valid for the selected output device", nil);
        } else if (issue == PlayerIssueErrorConfiguringFrameSize) {
            tooltip = NSLocalizedString(@"The number of frames is not valid for the selected output device", nil);
        } else if (issue == PlayerIssueErrorStartingOutputDevice) {
            tooltip = NSLocalizedString(@"The selected output device did not start", nil);
        } else if (issue == PlayerIssueDeviceNotReady) {
            tooltip = NSLocalizedString(@"The selected output device is being set up", nil);
        } else {
            tooltip = NSLocalizedString(@"The selected output device could not be configured", nil);
        }

    } else if (action == PlaybackActionStop) {
        if ([player isPlaying] && [self _shouldVolumeInvokeFadeStop] && (_volumeBeforeDrag || _volumeBeforeKeyboard)) {
            outlined = YES;
        }

        icon = _confirmStop ? SetlistButtonIconReallyStop : SetlistButtonIconStop;
        enabled = YES;

    } else {
        icon = SetlistButtonIconPlay;

        Track *next = [[self tracksController] firstQueuedTrack];

        if (!next) {
            tooltip = NSLocalizedString(@"Add a track to enable playback", nil);
        }
    }

    [playButton setIcon:icon];
    [playButton setToolTip:tooltip];
    [playButton setOutlined:outlined];
    [playButton setEnabled:enabled];
}


- (void) _handlePreferencesDidChange:(NSNotification *)note
{
    Preferences *preferences = [Preferences sharedInstance];
    
    HugAudioDevice *device       = [preferences mainOutputAudioDevice];
    double          sampleRate   = [preferences mainOutputSampleRate];
    UInt32          frames       = [preferences mainOutputFrames];
    BOOL            hogMode      = [preferences mainOutputUsesHogMode];

    BOOL resetsVolume = hogMode && [preferences mainOutputResetsVolume];
    
    [[Player sharedInstance] updateOutputDevice:device sampleRate:sampleRate frames:frames hogMode:hogMode resetsVolume:resetsVolume];
    
    NSWindow *window = [self window];
    if ([preferences floatsOnTop]) {
        [window setLevel:NSFloatingWindowLevel];
        [window setCollectionBehavior:NSWindowCollectionBehaviorManaged|NSWindowCollectionBehaviorParticipatesInCycle];
        
    } else {
        [window setLevel:NSNormalWindowLevel];
        [window setCollectionBehavior:NSWindowCollectionBehaviorDefault];
    }
    
    [window display];

    // When a cortina is faded out is one of them.
    [self _calculateStartAndEndTimesSoon];
}


- (void) _handleTracksControllerDidModifyTracks:(NSNotification *)note
{
    [self _calculateStartAndEndTimes];
    [self _updatePlayButton];
    [self _updateDragSongsView];
}


- (void) _handleTrackDidModifyTitle:(NSNotification *)note
{
    DuplicateStatusMode duplicateStatusMode = [[Preferences sharedInstance] duplicateStatusMode];
    
    if (duplicateStatusMode == DuplicateStatusModeSameTitle || duplicateStatusMode == DuplicateStatusModeSimilarTitle) {
        [self detectDuplicates];
    }
}



- (void) _handleTrackDidModifyExternalURL:(NSNotification *)note
{
    [self detectDuplicates];
}



- (void) _handleTrackDidModifyDuration:(NSNotification *)note
{
    if (!_willCalculateStartAndEndTimes) {
        [self performSelector:@selector(_calculateStartAndEndTimes) withObject:nil afterDelay:10];
        _willCalculateStartAndEndTimes = YES;
    }
}


- (void) _loadState
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSInteger silence = [defaults integerForKey:sMinimumSilenceKey];
    [self setMinimumSilenceBetweenTracks:silence];
}


- (void) _updateDragSongsView
{
    BOOL hidden = [[[self tracksController] tracks] count] > 0;
    
    if (hidden) {
        [_dragSongsView setAlphaValue:1];

        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            [[_dragSongsView animator] setAlphaValue:0];
        } completionHandler:^{
            [_dragSongsView removeFromSuperview];
        }];

    } else {
        NSView *scrollView  = [self scrollView];
        NSRect  scrollFrame = [scrollView frame];
        
        NSRect dragFrame = [_dragSongsView frame];
        
        dragFrame.origin.x = NSMinX(scrollFrame) + round((NSWidth( scrollFrame) - NSWidth( dragFrame)) / 2);
        dragFrame.origin.y = NSMinY(scrollFrame) + round((NSHeight(scrollFrame) - NSHeight(dragFrame)) / 2);

        [_dragSongsView setAutoresizingMask:NSViewMinXMargin|NSViewMaxXMargin|NSViewMaxYMargin|NSViewMinYMargin];
        [_dragSongsView setFrame:dragFrame];

        [_dragSongsView setAlphaValue:1];
        [[scrollView superview] addSubview:_dragSongsView];
    }
}


- (void) _markAsSaved
{
    NSTimeInterval t = [NSDate timeIntervalSinceReferenceDate];
    [[NSUserDefaults standardUserDefaults] setObject:@(t) forKey:sSavedAtKey];
}


- (BOOL) _shouldVolumeInvokeFadeStop
{
    double volume = [[Player sharedInstance] volume];
    return volume < 0.025; // around -96dBFS
}


- (void) _doFadeStopIfNeededWithBeforeVolume:(double)beforeVolume
{
    EmbraceLogMethod();

    PlaybackAction action = [self preferredPlaybackAction];
    SetlistButton *playButton = [self playButton];
    
    if ([playButton isEnabled] && beforeVolume) {
        BOOL shouldInvokeFadeStop = [self _shouldVolumeInvokeFadeStop];
        
        if (action == PlaybackActionStop && shouldInvokeFadeStop) {
            [[self playButton] setIcon:SetlistButtonIconPlay animated:YES];
            [[Player sharedInstance] hardStop];
            
            double delayInSeconds = [[NSUserDefaults standardUserDefaults] doubleForKey:sFadeStopPreviousVolumeDelay];

            if (delayInSeconds > 0) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayInSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [[Player sharedInstance] setVolume:beforeVolume];
                });

            } else {
                [[Player sharedInstance] setVolume:beforeVolume];
            }
        }
    }
}


- (void) _clearConfirmStop
{
    EmbraceLogMethod();

    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_clearConfirmStop) object:nil];

    _confirmStop = NO;
    
    [[self playButton] setIcon:SetlistButtonIconStop animated:YES];
    [self _updatePlayButton];
}


- (void) _increaseOrDecreaseVolumeByAmount:(CGFloat)amount
{
    EmbraceLogMethod();

    Player *player = [Player sharedInstance];

    double oldVolume = [player volume];
    double newVolume = oldVolume + amount;

    if (newVolume > 1.0) newVolume = 1.0;
    if (newVolume < 0.0) newVolume = 0.0;

    [player setVolume:newVolume];
    [_volumeTooLowFloater hide];
}


// How long it is silent before a track that follows another one by itself. The rules are those of
// -player:getNextTrack:getPadding: and of -[Player playNextTrack].
//
- (NSTimeInterval) _gapBetweenTrack:(Track *)lastTrack andTrack:(Track *)track
{
    if (!lastTrack || [lastTrack ignoresAutoGap] || [lastTrack error]) return 0;

    NSTimeInterval minimumSilence = [self minimumSilenceBetweenTracks];

    NSTimeInterval gap = minimumSilence - [track silenceAtStart];
    if (gap < 0) gap = 0;

    if (minimumSilence > 0 && gap == 0) {
        gap = 1.0;
    }

    return gap;
}


- (void) _calculateStartAndEndTimes
{
    _willCalculateStartAndEndTimes     = NO;
    _willCalculateStartAndEndTimesSoon = NO;

    Player *player = [Player sharedInstance];

    // For a few seconds after a cortina was faded out nothing plays, but the next track is on its way.
    NSDate *resumeDate = [player isPlaying] ? nil : [_cortinaPlayTimer fireDate];

    NSTimeInterval now = ([player isPlaying] || resumeDate) ? [NSDate timeIntervalSinceReferenceDate] : 0.0;

    // When the next track takes over, in seconds from now, and from which one. From a cortina that
    // was faded out it does so without a gap, but not at once.
    NSTimeInterval time = resumeDate ? [resumeDate timeIntervalSinceNow] : 0;
    Track *lastTrack = nil;

    for (Track *track in [[self tracksController] tracks]) {
        TrackStatus status = [track trackStatus];

        // Both from `time`: when the track is over by itself, and when its fade starts if it has one.
        NSTimeInterval length    = 0;
        NSTimeInterval fadeStart = HUGE_VAL;

        NSTimeInterval expectedDuration = [track expectedDuration];

        if (status == TrackStatusPlayed) {
            continue;

        } else if (status == TrackStatusQueued) {
            NSTimeInterval duration = expectedDuration;
            if (!duration) duration = [track playDuration] / [track playbackRate];

            length = [self _gapBetweenTrack:lastTrack andTrack:track] + duration;

            // The timer runs from when the track is the current one, so the gap counts too.
            if (sIsCortina(track)) {
                fadeStart = [[Preferences sharedInstance] cortinaFadeInterval];
            }

        } else if ([track isEqual:[player currentTrack]]) {
            double rate = [player playbackRate];

            // Below zero in the gap before the track.
            NSTimeInterval elapsed   = [player timeElapsed];
            NSTimeInterval remaining = (status == TrackStatusPreparing) ? [track playDuration] : [player timeRemaining];

            if (expectedDuration) {
                length = expectedDuration - (elapsed / rate);
                if (length < 0) length = 0;
            } else {
                length = (remaining - MIN(elapsed, 0)) / rate;
            }

            if (_cortinaStopTimer) {
                fadeStart = [[_cortinaStopTimer fireDate] timeIntervalSinceNow];

            } else if (_cortinaPlayTimer) {
                NSTimeInterval resume = [[_cortinaPlayTimer fireDate] timeIntervalSinceNow];

                // It outlasts its cortina when that was over before its fade was. If this is another
                // cortina, it is given a timer of its own only once this one has fired.
                if ([player fadeEndDate]) {
                    fadeStart = resume - sCortinaResumeInterval;
                } else if (sIsCortina(track)) {
                    fadeStart = resume + [[Preferences sharedInstance] cortinaFadeInterval];
                }
            }

        } else {
            lastTrack = track;
            continue;
        }

        // One that is over before its fade is gives way to the next like any other, as a rule: the
        // fade is then cut to what is left of it, and which of the two ends comes first is chance.
        BOOL isFaded = (fadeStart + PlayerFadeDuration) < length;

        NSTimeInterval endTime = now + time + (isFaded ? (fadeStart + PlayerFadeDuration) : length);

        if (endTime) {
            [track setEstimatedEndTime:endTime];
        }

        time     += isFaded ? (fadeStart + sCortinaResumeInterval) : length;
        lastTrack = isFaded ? nil : track;
    }
}


// For what may be one of several changes in a row, or comes in the middle of something else. One that
// is waiting is not put off: a speed glides for three seconds, and says so all the way.
//
- (void) _calculateStartAndEndTimesSoon
{
    if (!_willCalculateStartAndEndTimesSoon) {
        [self performSelector:@selector(_calculateStartAndEndTimes) withObject:nil afterDelay:0.5];
        _willCalculateStartAndEndTimesSoon = YES;
    }
}


#pragma mark - Track Speed Menu

// Built in code rather than in the nib: it is thirteen near-identical items, and the step
// and range come from the same constants the live +/- controls use.
//
- (NSMenuItem *) _makePlaybackRateMenuItem
{
    NSMenu *submenu = [[NSMenu alloc] initWithTitle:NSLocalizedString(@"Speed", nil)];

    NSInteger maxTag = lround((TrackPlaybackRateMaximum - TrackPlaybackRateNormal) * 1000);
    NSInteger step   = lround(TrackPlaybackRateStep * 1000);

    for (NSInteger tag = maxTag; tag >= -maxTag; tag -= step) {
        if ((tag == 0) || (tag == -step)) {
            [submenu addItem:[NSMenuItem separatorItem]];
        }

        NSString *title = tag ?
            GetStringForPlaybackRate(TrackPlaybackRateNormal + (tag / 1000.0)) :
            NSLocalizedString(@"Normal", nil);

        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                      action:@selector(changePlaybackRate:)
                                               keyEquivalent:@""];
        [item setTag:tag];
        [item setTarget:self];

        [submenu addItem:item];
    }

    NSMenuItem *speedItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Speed", nil)
                                                       action:NULL
                                                keyEquivalent:@""];
    [speedItem setSubmenu:submenu];

    return speedItem;
}


- (void) _insertPlaybackRateItemIntoMenu:(NSMenu *)menu
{
    if (!menu) return;

    // Sits with the other per-track attributes, just below Ignore Auto Gap.
    NSInteger index = [menu numberOfItems] - 1;

    for (NSInteger i = 0; i < [menu numberOfItems]; i++) {
        if ([[menu itemAtIndex:i] action] == @selector(toggleIgnoreAutoGap:)) {
            index = i;
            break;
        }
    }

    [menu insertItem:[self _makePlaybackRateMenuItem] atIndex:(index + 1)];
}


#pragma mark - Cortina Auto-Fade

- (void) observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context
{
    // Deliberately not gated on -isPlaying. currentTrack going nil is exactly when playback
    // stopped, and that is the case where an armed cortina timer most needs cancelling.
    //
    if ([keyPath isEqualToString:@"currentTrack"]) {
        [self _checkCortinaStatus];
    }
}

- (void) _checkCortinaStatus
{
    // While _isAutoFadingCortina we are between the fade and the resume, and currentTrack is
    // nil on purpose -- the play timer is what gets us out, so leave the timers alone.
    //
    if (!_isAutoFadingCortina) {
        [self _cancelCortinaTimers];

        Track *currentTrack = [[Player sharedInstance] currentTrack];

        if (sIsCortina(currentTrack)) {
            // Read at arm time, so changing the preference during a cortina does not move a
            // deadline the DJ is already mixing against. It takes effect on the next one.
            //
            NSTimeInterval interval = [[Preferences sharedInstance] cortinaFadeInterval];

            EmbraceLog(@"SetlistController", @"Arming cortina stop timer for %g seconds", interval);

            [currentTrack setCortinaTimerActive:YES];
            _cortinaStopTimer = [NSTimer scheduledTimerWithTimeInterval:interval target:self selector:@selector(_handleCortinaStopTimer:) userInfo:nil repeats:NO];
        }
    }
}

- (void) _cancelCortinaTimers
{
    [_cortinaStopTimer invalidate];
    _cortinaStopTimer = nil;

    [_cortinaPlayTimer invalidate];
    _cortinaPlayTimer = nil;

    Track *currentTrack = [[Player sharedInstance] currentTrack];
    if ([currentTrack cortinaTimerActive]) {
        [currentTrack setCortinaTimerActive:NO];
    }
}

- (void) _handleCortinaStopTimer:(NSTimer *)timer
{
    _cortinaStopTimer = nil;

    Track *currentTrack = [[Player sharedInstance] currentTrack];
    [currentTrack setCortinaTimerActive:NO];

    // Nothing to fade means playback already stopped or moved on without us. Arming the
    // resume timer from here would start playback the user never asked for.
    //
    if (!currentTrack) {
        EmbraceLog(@"SetlistController", @"Cortina stop timer fired with no current track, ignoring");
        return;
    }

    _isAutoFadingCortina = YES;
    _cortinaPlayRetryCount = 0;

    [[Player sharedInstance] fadeStop];

    _cortinaPlayTimer = [NSTimer scheduledTimerWithTimeInterval:sCortinaResumeInterval target:self selector:@selector(_handleCortinaPlayTimer:) userInfo:nil repeats:NO];
}

- (void) _handleCortinaPlayTimer:(NSTimer *)timer
{
    _cortinaPlayTimer = nil;

    // The user can stop, clear, or start something else during the gap. Only resume if we
    // are still the reason playback is stopped.
    //
    if (!_isAutoFadingCortina) return;

    _isAutoFadingCortina = NO;

    if ([[Player sharedInstance] isPlaying]) {
        EmbraceLog(@"SetlistController", @"Cortina play timer fired while already playing, ignoring");

        // Whatever the user started during the gap never got checked, since _checkCortinaStatus
        // leaves state alone while _isAutoFadingCortina is set. Arm it now.
        //
        [self _checkCortinaStatus];
        [self _calculateStartAndEndTimesSoon];
        return;
    }

    EmbraceLog(@"SetlistController", @"Cortina play timer fired, resuming playback");

    if ([[Player sharedInstance] play]) return;

    // Nobody pressed anything, so nobody is watching for the result. A device that dropped
    // out during the gap and is back but still being set up gets a few more seconds. Any
    // other reason the output is not ready has to be put in front of whoever is in the room.
    // (A device that would not start has done that already, in -player:didUpdateIssue:.)
    //
    PlayerIssue issue = [[Player sharedInstance] issue];

    EmbraceLog(@"SetlistController", @"Cortina play timer could not resume playback, issue is %ld", (long)issue);

    if ((issue == PlayerIssueDeviceNotReady) && (_cortinaPlayRetryCount < 5)) {
        _cortinaPlayRetryCount++;
        _isAutoFadingCortina = YES;

        _cortinaPlayTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(_handleCortinaPlayTimer:) userInfo:nil repeats:NO];

    } else if ((issue != PlayerIssueNone) && (issue != PlayerIssueErrorStartingOutputDevice)) {
        [self performSelector:@selector(_showIssueAlertUnprompted) withObject:nil afterDelay:0];
    }

    // They were counting on it. Now, since later would be after the alert.
    [self _calculateStartAndEndTimes];
}

- (IBAction) cancelCortinaTimerForTrack:(id)sender
{
    Track *currentTrack = [[Player sharedInstance] currentTrack];
    if ([sender isEqual:currentTrack]) {
        [self _cancelCortinaTimers];
        _isAutoFadingCortina = NO;

        [self _calculateStartAndEndTimesSoon];
    }
}


#pragma mark - Public Methods

- (void) clear
{
    EmbraceLogReopenLogFile();
    EmbraceLog(@"SetlistController", @"-clear");

    [self _cancelCortinaTimers];
    _isAutoFadingCortina = NO;

    [[NSUserDefaults standardUserDefaults] removeObjectForKey:sSavedAtKey];

    [[self tracksController] removeAllTracks];
}


- (void) resetPlayedTracks
{
    EmbraceLogMethod();
    [[self tracksController] resetPlayedTracks];
}


- (BOOL) shouldPromptForClear
{
    NSTimeInterval modifiedAt = [[self tracksController] modificationTime];
    NSTimeInterval savedAt    = [[NSUserDefaults standardUserDefaults] doubleForKey:sSavedAtKey];
    
    NSInteger playedCount = 0;
    for (Track *track in [[self tracksController] tracks]) {
        if ([track trackStatus] == TrackStatusPlayed) {
            playedCount++;
            break;
        }
    }
    
    if ((modifiedAt > savedAt) && (playedCount > 0)) {
        return YES;
    }
    
    return NO;
}


- (BOOL) addTracksWithURLs:(NSArray<NSURL *> *)urls
{
    EmbraceLog(@"SetlistController", @"-addTracksWithURLs: %@", urls);
    return [[self tracksController] addTracksWithURLs:urls];
}



- (void) copyToPasteboard:(NSPasteboard *)pasteboard
{
    EmbraceLogMethod();
    
    NSArray  *tracks   = [[self tracksController] tracks];
    NSString *contents = [[ExportManager sharedInstance] stringWithFormat:ExportManagerFormatPlainText tracks:tracks];

    NSPasteboardItem *item = [[NSPasteboardItem alloc] initWithPasteboardPropertyList:contents ofType:NSPasteboardTypeString];

    [pasteboard clearContents];
    [pasteboard writeObjects:[NSArray arrayWithObject:item]];
}


- (void) exportToFile
{
    NSArray  *tracks = [[self tracksController] tracks];
    NSInteger result = [[ExportManager sharedInstance] runModalWithTracks:tracks];

    if (result == NSModalResponseOK) {
        [self _markAsSaved];
    }
}


- (void) exportToPlaylist
{
    EmbraceLogMethod();

    ExportManager *exportManager = [ExportManager sharedInstance];

    NSArray *tracks = [[self tracksController] tracks];

    NSString *suggestedName = [exportManager suggestedNameWithTracks:tracks];
    NSString *contents = [exportManager stringWithFormat:ExportManagerFormatM3U tracks:tracks];

    NSString *fileName = [suggestedName stringByAppendingPathExtension:@"m3u8"];
    NSString *UUIDString = [[NSUUID UUID] UUIDString];
    
    NSError *error = nil;

    NSString *toPath = [NSTemporaryDirectory() stringByAppendingPathComponent:UUIDString];

    if (!error && toPath) {
        [[NSFileManager defaultManager] createDirectoryAtPath:toPath withIntermediateDirectories:YES attributes:nil error:&error];
        toPath = [toPath stringByAppendingPathComponent:fileName];
    }

    if (!error && toPath) {
        [contents writeToFile:toPath atomically:YES encoding:NSUTF8StringEncoding error:&error];
    }

    if (!error && toPath) {
        NSWorkspace *workspace = [NSWorkspace sharedWorkspace];

        NSURL *musicAppURL = [workspace URLForApplicationWithBundleIdentifier:@"com.apple.Music"];
        NSURL *toPathURL = [NSURL fileURLWithPath:toPath];

        NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
        
        [configuration setAddsToRecentItems:NO];
        [configuration setActivates:NO];
        
        if (toPathURL) {
            [workspace openURLs:@[ toPathURL ] withApplicationAtURL:musicAppURL configuration:configuration completionHandler:nil];
        }
        
        [self _markAsSaved];
    }
}


- (void) detectDuplicates
{
    [_tracksController detectDuplicates];
}


- (PlaybackAction) preferredPlaybackAction
{
    Player *player = [Player sharedInstance];

    PlayerIssue issue = [player issue];

    if (issue != PlayerIssueNone) {
        return PlaybackActionShowIssue;
    
    } else if ([player isPlaying]) {
        return PlaybackActionStop;

    } else {
        return PlaybackActionPlay;
    }
}


- (BOOL) isPlaybackActionEnabled:(PlaybackAction)action
{
    if (action == PlaybackActionPlay) {
        Track *next = [[self tracksController] firstQueuedTrack];
        return next != nil;
    }
    
    return YES;
}


- (BOOL) isPreferredPlaybackActionEnabled
{
    return [self isPlaybackActionEnabled:[self preferredPlaybackAction]];
}


// For an issue nobody asked about: a start that failed when no one pressed Play (most tracks
// are started by the cortina timer, and the start test runs by itself when a device is
// plugged in), or a timer that could not resume.
//
// Always reached through -performSelector:withObject:afterDelay:. The Player reports an issue
// from inside its reconfigure pass, which can itself be inside a device list refresh, and a
// modal alert must not run there. Nor may it run from a block on the main queue: that would
// stop the queue being serviced until the alert is closed, and the device listeners with it.
//
- (void) _showIssueAlertUnprompted
{
    PlayerIssue issue = [[Player sharedInstance] issue];

    if ((issue == PlayerIssueNone) || (issue == PlayerIssueDeviceNotReady)) return;
    if (_showingIssueAlert) return;

    if (![NSApp isActive]) {
        [NSApp requestUserAttention:NSCriticalRequest];
    }

    NSBeep();

    [self showAlertForIssue:issue];
}


- (void) _runOutputStartFailureAlert
{
    HugAudioDevice *device = [[Preferences sharedInstance] mainOutputAudioDevice];
    NSString *deviceName = [device name];

    NSString *messageText = deviceName ?
        [NSString stringWithFormat:NSLocalizedString(@"%@ did not start.", nil), deviceName] :
        NSLocalizedString(@"The selected output device did not start.", nil);

    NSAlert *alert = [[NSAlert alloc] init];

    [alert setMessageText:messageText];
    [alert setAlertStyle:NSAlertStyleCritical];

    // Relaunching is the only cure that has been seen to work, so it leads.
    [alert setInformativeText:NSLocalizedString(
        @"Relaunch CloseEmbrace to play through this device. Your set list, played tracks and volume are kept, and it takes a few seconds.\n\n"
        @"Try Again tests the device without relaunching. That can take several seconds.\n\n"
        @"If the device still does not start after a relaunch, unplug it, wait a few seconds and reconnect it.", nil)];

    [alert addButtonWithTitle:NSLocalizedString(@"Relaunch",  nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Try Again", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel",    nil)];

    NSModalResponse response = [alert runModal];

    if (response == NSAlertFirstButtonReturn) {
        [GetAppDelegate() relaunch];

    } else if (response == NSAlertSecondButtonReturn) {
        [[Player sharedInstance] retryOutputStart];
    }
}


- (void) showAlertForIssue:(PlayerIssue)issue
{
    // Clears by itself within a second or two, and there is nothing to do about it meanwhile.
    if (issue == PlayerIssueDeviceNotReady) return;

    // Clicks and key presses made while the main thread was blocked in a failed start are
    // all delivered the moment it returns.
    if (_showingIssueAlert) return;

    if (issue == PlayerIssueErrorStartingOutputDevice) {
        _showingIssueAlert = YES;
        [self _runOutputStartFailureAlert];
        _showingIssueAlert = NO;

        return;
    }

    NSString *messageText     = nil;
    NSString *informativeText = nil;
    NSString *otherButton     = nil;

    HugAudioDevice *device = [[Preferences sharedInstance] mainOutputAudioDevice];
    NSString *deviceName = [device name];

    if (issue == PlayerIssueDeviceMissing) {
        messageText = NSLocalizedString(@"The selected output device is not connected.", nil);
        
        NSString *format = NSLocalizedString(@"Verify that \\U201c%@\\U201d is connected and powered on.", nil);

        informativeText = [NSString stringWithFormat:format, deviceName];
        otherButton = NSLocalizedString(@"Show Preferences", nil);

    } else if (issue == PlayerIssueDeviceHoggedByOtherProcess) {
        messageText = NSLocalizedString(@"Another application is using the selected output device.", nil);

        pid_t hogModeOwner = [device hogModeOwner];
        NSRunningApplication *owner = [NSRunningApplication runningApplicationWithProcessIdentifier:hogModeOwner];
        
        if (owner > 0) {
            NSString *format = NSLocalizedString(@"The application \\U201c%@\\U201d has exclusive access to \\U201c%@\\U201d.", nil);
            NSString *applicationName = [owner localizedName];
            
            informativeText = [NSString stringWithFormat:format, applicationName, deviceName];
        }

    } else if (issue == PlayerIssueErrorConfiguringHogMode) {
        messageText = NSLocalizedString(@"Failed to take exclusive access to the output device.", nil);
        otherButton = NSLocalizedString(@"Show Preferences", nil);

    } else if (issue == PlayerIssueErrorConfiguringSampleRate) {
        messageText = NSLocalizedString(@"The sample rate is not valid for the selected output device.", nil);
        otherButton = NSLocalizedString(@"Show Preferences", nil);

    } else if (issue == PlayerIssueErrorConfiguringFrameSize) {
        messageText = NSLocalizedString(@"The number of frames is not valid for the selected output device.", nil);
        otherButton = NSLocalizedString(@"Show Preferences", nil);

    } else {
        messageText = NSLocalizedString(@"The selected output device could not be configured.", nil);
        otherButton = NSLocalizedString(@"Show Preferences", nil);
    }

    NSAlert *alert = [[NSAlert alloc] init];
    
    [alert setMessageText:messageText];
    [alert setAlertStyle:NSAlertStyleCritical];
    [alert addButtonWithTitle:NSLocalizedString(@"OK", nil)];

    if (informativeText) [alert setInformativeText:informativeText];
    if (otherButton)     [alert addButtonWithTitle:otherButton];

    _showingIssueAlert = YES;
    NSModalResponse response = [alert runModal];
    _showingIssueAlert = NO;

    if (response == NSAlertSecondButtonReturn) {
        [GetAppDelegate() showPreferences];
    }
}


- (void) handleNonSpaceKeyDown
{
    if (_confirmStop) {
        [self _clearConfirmStop];
    }
}



#pragma mark - IBActions

// What the Play button does when it shows Play, for a caller that is not the button.
- (BOOL) startPlayback
{
    EmbraceLogMethod();

    if ([self preferredPlaybackAction] != PlaybackActionPlay) return NO;
    if (![self isPreferredPlaybackActionEnabled])             return NO;

    [self _cancelCortinaTimers];
    _isAutoFadingCortina = NO;

    return [[Player sharedInstance] play];
}


// What the second click on Stop does. The cortina timers are cancelled first, as a click
// cancels them: left armed, one of them could fire during the fade and bring the music back
// ten seconds after it had been stopped.
- (BOOL) stopPlaybackWithFade
{
    EmbraceLogMethod();

    if (![[Player sharedInstance] isPlaying]) return NO;

    [self _cancelCortinaTimers];
    _isAutoFadingCortina = NO;

    if (_confirmStop) [self _clearConfirmStop];

    [[Player sharedInstance] fadeStop];
    [_volumeTooLowFloater hide];

    return YES;
}


- (NSDate *) fadeEndDate
{
    NSDate *fadeEndDate = [[Player sharedInstance] fadeEndDate];
    if (fadeEndDate) return fadeEndDate;

    return [[_cortinaStopTimer fireDate] dateByAddingTimeInterval:PlayerFadeDuration];
}


- (IBAction) performPreferredPlaybackAction:(id)sender
{
    EmbraceLogMethod();

    [self _cancelCortinaTimers];
    _isAutoFadingCortina = NO;

    [self _calculateStartAndEndTimesSoon];

    PlaybackAction action = [self preferredPlaybackAction];

    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_clearConfirmStop) object:nil];

    if (action == PlaybackActionShowIssue) {
        [self showAlertForIssue:[[Player sharedInstance] issue]];

    } else if (action == PlaybackActionStop) {
        EmbraceLog(@"SetlistController", @"Performing PlaybackActionStop, _confirmStop is %ld", (long)_confirmStop);

        if (!_confirmStop) {
            _confirmStop = YES;

            [[self playButton] setIcon:SetlistButtonIconReallyStop animated:YES];
            
            [self _updatePlayButton];
            [self performSelector:@selector(_clearConfirmStop) withObject:nil afterDelay:2];

        } else {
            NSEvent *currentEvent = [NSApp currentEvent];
            NSEventType type = [currentEvent type];
            
            BOOL isDoubleClick = NO;

            EmbraceLog(@"SetlistController", @"About to -hardStop with event: %@", currentEvent);

            if ((type == NSEventTypeLeftMouseDown) || (type == NSEventTypeRightMouseDown) || (type == NSEventTypeOtherMouseDown)) {
                isDoubleClick = [currentEvent clickCount] >= 2;
            }
        
            if (!isDoubleClick) {
                _confirmStop = NO;
                [[Player sharedInstance] fadeStop];
            } else {
                [[Player sharedInstance] hardStop];
            }

            [_volumeTooLowFloater hide];
        }

    } else {
        [[Player sharedInstance] play];

        if ([[Player sharedInstance] volume] < 0.25) {
            if (!_volumeTooLowFloater) _volumeTooLowFloater = [[TipArrowFloater alloc] init];
            [_volumeTooLowFloater showWithView:_volumeSlider rect:[_volumeSlider knobRect]];
        }
    }
}


- (IBAction) increaseVolume:(id)sender
{
    EmbraceLogMethod();
    [self _increaseOrDecreaseVolumeByAmount:0.04];
}


- (IBAction) decreaseVolume:(id)sender
{
    EmbraceLogMethod();
    [self _increaseOrDecreaseVolumeByAmount:-0.04];
}


- (IBAction) increaseAutoGap:(id)sender
{
    EmbraceLogMethod();
    NSInteger value = [self minimumSilenceBetweenTracks] + 1;
    if (value > sAutoGapMaximum) value = sAutoGapMaximum;
    [self setMinimumSilenceBetweenTracks:value];
}


// The speed keys follow the setlist selection, the way every other per-track command does,
// so a track can be set up before it plays. With nothing selected they fall back to whatever
// is playing, which is the behaviour they had before. A selected track that happens to be
// playing gets both: its stored speed changes and the live rate ramps.
//
- (BOOL) _playbackSpeedTargetsSelection
{
    return [[self tracksController] canChangePlaybackRateForSelectedTracks];
}


// A delta of 0 means Reset, which is available whenever something is off normal speed.
//
- (BOOL) _playbackRate:(double)rate hasRoomForDelta:(double)delta
{
    // Stepping by 0.005 accumulates a little error, so a rate that has effectively reached a
    // limit can still compare strictly inside it. Anything within this of the limit counts as
    // being there -- far below one step, far above the drift.
    //
    const double epsilon = 1e-9;

    if (delta > 0) return (TrackPlaybackRateMaximum - rate) > epsilon;
    if (delta < 0) return (rate - TrackPlaybackRateMinimum) > epsilon;

    return fabs(rate - TrackPlaybackRateNormal) >= (TrackPlaybackRateStep / 2.0);
}


- (BOOL) _validatePlaybackSpeedChangeWithDelta:(double)delta
{
    if ([self _playbackSpeedTargetsSelection]) {
        for (Track *track in [[self tracksController] selectedTracks]) {
            if ([track trackStatus] == TrackStatusPlayed) continue;

            if ([self _playbackRate:[track playbackRate] hasRoomForDelta:delta]) return YES;
        }

        return NO;
    }

    Player *player = [Player sharedInstance];
    if (![player isPlaying]) return NO;

    return [self _playbackRate:[player playbackRate] hasRoomForDelta:delta];
}


- (IBAction) increasePlaybackSpeed:(id)sender
{
    EmbraceLogMethod();
    [self _adjustPlaybackSpeedBy:TrackPlaybackRateStep];
}


- (IBAction) decreasePlaybackSpeed:(id)sender
{
    EmbraceLogMethod();
    [self _adjustPlaybackSpeedBy:-TrackPlaybackRateStep];
}


- (void) _adjustPlaybackSpeedBy:(double)delta
{
    if ([self _playbackSpeedTargetsSelection]) {
        [[self tracksController] adjustPlaybackRateForSelectedTracksBy:delta];
        [self _calculateStartAndEndTimesSoon];
    } else {
        [[Player sharedInstance] setPlaybackRate:([[Player sharedInstance] playbackRate] + delta)];
    }
}


- (IBAction) resetPlaybackSpeed:(id)sender
{
    EmbraceLogMethod();

    if ([self _playbackSpeedTargetsSelection]) {
        [[self tracksController] setPlaybackRateForSelectedTracks:TrackPlaybackRateNormal];
        [self _calculateStartAndEndTimesSoon];
    } else {
        [[Player sharedInstance] setPlaybackRate:TrackPlaybackRateNormal];
    }
}


- (IBAction) decreaseAutoGap:(id)sender
{
    EmbraceLogMethod();
    NSInteger value = [self minimumSilenceBetweenTracks] - 1;
    if (value < sAutoGapMinimum) value = sAutoGapMinimum;
    [self setMinimumSilenceBetweenTracks:value];
}


- (IBAction) changeVolume:(id)sender
{
    EmbraceLogMethod();
    [sender setNeedsDisplay];
}


- (IBAction) copy:(id)sender
{
    EmbraceLogMethod();
    [[self tracksController] copy:sender];
}


- (IBAction) paste:(id)sender
{
    EmbraceLogMethod();
    [[self tracksController] paste:sender];
}


- (IBAction) delete:(id)sender
{
    EmbraceLogMethod();
    [[self tracksController] delete:sender];
}


- (void) changeLabel:(id)sender
{
    NSInteger selectedTag = [sender selectedTag];
    
    if (selectedTag >= TrackLabelNone && selectedTag <= TrackLabelPurple) {
        for (Track *track in [[self tracksController] selectedTracks]) {
            [track setTrackLabel:selectedTag];
        }
    }
}


- (void) revealTime:(id)sender
{
    EmbraceLogMethod();

    NSArray *tracks = [[self tracksController] selectedTracks];
    if ([tracks count] == 0) return;

    [self _calculateStartAndEndTimes];

    [[self tracksController] revealTime:self];
}


- (IBAction) toggleStopsAfterPlaying:(id)sender
{
    EmbraceLogMethod();
    [[self tracksController] toggleStopsAfterPlaying:self];
    [self _updatePlayButton];
}


- (IBAction) toggleIgnoreAutoGap:(id)sender
{
    EmbraceLogMethod();
    [[self tracksController] toggleIgnoreAutoGap:self];
    [self _updatePlayButton];
    [self _calculateStartAndEndTimesSoon];
}


- (IBAction) toggleMarkAsPlayed:(id)sender
{
    EmbraceLogMethod();
    [[self tracksController] toggleMarkAsPlayed:self];
    [self _updatePlayButton];
    [self _calculateStartAndEndTimesSoon];
}


// Marking tracks is no change to the list, and announces nothing. So the times and the Play
// button are brought up to date here: there may be something to play again, or nothing any more.
- (BOOL) markTracks:(NSArray<Track *> *)tracks asPlayed:(BOOL)played
{
    EmbraceLogMethod();

    if (![[self tracksController] markTracks:tracks asPlayed:played]) return NO;

    [self _calculateStartAndEndTimes];
    [self _updatePlayButton];

    return YES;
}


// Forwards sender rather than self: the rate lives in the menu item's tag.
//
- (IBAction) changePlaybackRate:(id)sender
{
    EmbraceLogMethod();
    [[self tracksController] changePlaybackRate:sender];
    [self _calculateStartAndEndTimesSoon];
}


- (IBAction) showGearMenu:(id)sender
{
    EmbraceLogMethod();

    NSButton *gearButton = [self gearButton];

    NSRect bounds = [gearButton bounds];
    NSPoint point = NSMakePoint(1, CGRectGetMaxY(bounds) + 6);
    [[gearButton menu] popUpMenuPositioningItem:nil atLocation:point inView:gearButton];
}


- (IBAction) showEffects:(id)sender
{
    [GetAppDelegate() showEffectsWindow];
}


- (IBAction) showCurrentTrack:(id)sender
{
    [GetAppDelegate() showCurrentTrack];
}


#pragma mark - Delegates

- (BOOL) validateMenuItem:(NSMenuItem *)menuItem
{
    SEL action = [menuItem action];

    if (action == @selector(copy:)   ||
        action == @selector(paste:)  ||
        action == @selector(delete:) ||
        action == @selector(toggleMarkAsPlayed:) ||
        action == @selector(toggleStopsAfterPlaying:) ||
        action == @selector(toggleIgnoreAutoGap:) ||
        action == @selector(changePlaybackRate:) ||
        action == @selector(revealTime:))
    {
        return [[self tracksController] validateMenuItem:menuItem];
    }

    if (action == @selector(increasePlaybackSpeed:)) {
        return [self _validatePlaybackSpeedChangeWithDelta:TrackPlaybackRateStep];
    }
    if (action == @selector(decreasePlaybackSpeed:)) {
        return [self _validatePlaybackSpeedChangeWithDelta:-TrackPlaybackRateStep];
    }
    if (action == @selector(resetPlaybackSpeed:)) {
        return [self _validatePlaybackSpeedChangeWithDelta:0];
    }
    
    return YES;
}


- (void) menuWillOpen:(NSMenu *)menu
{
    BOOL showLabels = [[Preferences sharedInstance] showsLabelDots] ||
                      [[Preferences sharedInstance] showsLabelStripes];

    NSMutableSet *selectedLabels = [NSMutableSet set];
    TrackLabel    trackLabel     = TrackLabelNone;
    
    for (Track *track in [[self tracksController] selectedTracks]) {
        [selectedLabels addObject:@([track trackLabel])];
    }

    NSInteger selectedLabelsCount = [selectedLabels count];
    if (selectedLabelsCount > 1) {
        trackLabel = TrackLabelMultiple;
    } else if (selectedLabelsCount == 1) {
        trackLabel = [[selectedLabels anyObject] integerValue];
    } else if (selectedLabelsCount == 0) {
        trackLabel = TrackLabelNone;
        showLabels = NO;
    }
    
    if ([menu isEqual:[self gearMenu]]) {
        [[self gearMenuLabelSeparator] setHidden:!showLabels];
        [[self gearMenuLabelItem] setHidden:!showLabels];
        [[self gearMenuLabelItem] setView:showLabels ? [self gearMenuLabelView] : nil];

        [[self gearMenuLabelView] setSelectedTag:trackLabel];
    
    } else if ([menu isEqual:[self tableMenu]]) {
        [[self tableMenuLabelSeparator] setHidden:!showLabels];
        [[self tableMenuLabelItem] setHidden:!showLabels];
        [[self tableMenuLabelItem] setView:showLabels ? [self tableMenuLabelView] : nil];
       
        [[self tableMenuLabelView] setSelectedTag:trackLabel];
    }
}


- (void) sliderDidStartDrag:(SetlistSlider *)slider
{
    if (slider == _volumeSlider) {
        _volumeBeforeDrag = [slider doubleValue];

        [self _updatePlayButton];
        [_volumeTooLowFloater hide];
    }
}


- (void) sliderDidEndDrag:(SetlistSlider *)slider
{
    if (slider == _volumeSlider) {
        CGFloat volumeBeforeDrag = _volumeBeforeDrag;

        if (volumeBeforeDrag) {
            _volumeBeforeDrag = 0;
            [self _updatePlayButton];
            [self _doFadeStopIfNeededWithBeforeVolume:volumeBeforeDrag];
        }
    }
}


- (BOOL) window:(EmbraceWindow *)window cancelOperation:(id)sender
{
    NSArray *selectedTracks = [[self tracksController] selectedTracks];
    
    if ([selectedTracks count] > 0) {
        [[self tracksController] deselectAllTracks];
        return YES;
    }

    return NO;
}


#pragma mark - Player

- (void) _setupPlayer
{
    Player *player = [Player sharedInstance];

    [player addListener:self];
    [player setTrackProvider:self];
    [player addObserver:self forKeyPath:@"currentTrack" options:0 context:nil];

    [self player:player didUpdatePlaying:NO];

    // The Player configured its output before we were listening.
    [self player:player didUpdateIssue:[player issue]];
}


- (void) player:(Player *)player didUpdatePlaying:(BOOL)playing
{
    EmbraceLog(@"SetlistController", @"player:didUpdatePlaying:%ld", (long)playing);

    if (playing) {
        [self _checkCortinaStatus];

        [[self dangerView] setMetering:YES];
        [[self meterView] setMetering:YES];
        [[self playBar] setPlaying:YES];
        
        [[self playOffsetField]    setHidden:NO];
        [[self playRemainingField] setHidden:NO];
        
    } else {
        if (!_isAutoFadingCortina) {
            [self _cancelCortinaTimers];
        }

        [[self playOffsetField] setStringValue:GetStringForTime(0)];
        [[self playRemainingField] setStringValue:GetStringForTime(0)];

        [[self playOffsetField]    setHidden:YES];
        [[self playRemainingField] setHidden:YES];

        [[self playBar] setPercentage:0];
        [[self playBar] setPlaying:NO];

        [[self dangerView] setMetering:NO];
        [[self meterView] setMetering:NO];
    }

    _startedTrack = nil;

    [self _updatePlayButton];
    [self _calculateStartAndEndTimes];
}


- (void) player:(Player *)player didUpdatePlaybackRate:(double)rate
{
    [[self tracksController] updatePlayingTrackCell];
    [self _calculateStartAndEndTimesSoon];
}


- (void) player:(Player *)player didUpdateIssue:(PlayerIssue)issue
{
    [self _updatePlayButton];

    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_showIssueAlertUnprompted) object:nil];

    if (issue == PlayerIssueErrorStartingOutputDevice) {
        [self performSelector:@selector(_showIssueAlertUnprompted) withObject:nil afterDelay:0];
    }
}


- (void) player:(Player *)player didUpdateVolume:(double)volume
{
    [self _updatePlayButton];
}


- (void) player:(Player *)player didInterruptPlaybackWithReason:(PlayerInterruptionReason)reason
{
    [self _cancelCortinaTimers];
    _isAutoFadingCortina = NO;

    [self _calculateStartAndEndTimes];

    NSString *messageText = NSLocalizedString(@"Another application interrupted playback.", nil);

    HugAudioDevice *device = [[Preferences sharedInstance] mainOutputAudioDevice];
    NSString *deviceName = [device name];

    if (reason == PlayerInterruptionReasonHoggedByOtherProcess) {
        pid_t hogModeOwner = [device hogModeOwner];
        NSRunningApplication *owner = hogModeOwner > 0 ? [NSRunningApplication runningApplicationWithProcessIdentifier:hogModeOwner] : 0;
        
        if (owner) {
            NSString *format = NSLocalizedString(@"%@ interrupted playback by taking exclusive access to \\U201c%@\\U201d.", nil);
            NSString *applicationName = [owner localizedName];
            messageText = [NSString stringWithFormat:format, applicationName, deviceName];

        } else {
            NSString *format = NSLocalizedString(@"Another application interrupted playback by taking exclusive access to \\U201c%@\\U201d.", nil);
            messageText = [NSString stringWithFormat:format, deviceName];
        }

    } else if (reason == PlayerInterruptionReasonSampleRateChanged ||
               reason == PlayerInterruptionReasonFramesChanged     ||
               reason == PlayerInterruptionReasonChannelLayoutChanged)
    {
        NSString *format = NSLocalizedString(@"Another application interrupted playback by changing the configuration of \\U201c%@\\U201d.", nil);
        messageText = [NSString stringWithFormat:format, deviceName];
    }

    NSAlert *alert = [[NSAlert alloc] init];
    
    [alert setMessageText:messageText];
    [alert setAlertStyle:NSAlertStyleCritical];
    [alert setInformativeText:NSLocalizedString(@"You can prevent this by quitting other applications when using Embrace, or by giving Embrace exclusive access in Preferences.", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"OK", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Show Preferences", nil)];

    if ([alert runModal] == NSAlertSecondButtonReturn) {
        [GetAppDelegate() showPreferences];
    }
}


- (void) playerDidTick:(Player *)player
{
    NSTimeInterval timeElapsed   = [player timeElapsed];
    NSTimeInterval timeRemaining = [player timeRemaining];

    Float32        dangerPeak       = [player dangerPeak];
    NSTimeInterval lastOverloadTime = [player lastOverloadTime];
    
    NSTimeInterval duration = timeElapsed + timeRemaining;
    if (!duration) duration = 1;
    
    double percentage = 0;
    if (timeElapsed > 0) {
        percentage = timeElapsed / duration;
    }

    if (![player isPlaying]) {
        percentage = 0;
    }

    [[self playBar] setPercentage:percentage];

    [[self dangerView] addDangerPeak:dangerPeak lastOverloadTime:lastOverloadTime];

    [[self meterView] setLeftMeterData:[player leftMeterData]
                        rightMeterData:[player rightMeterData]];
    
    [self _updatePlayButton];

    // Anew as each track gets going: its gap and its speed are known by then, and what the last
    // one took more or less than was thought. A phone has nothing but these times to go by.
    Track *currentTrack = [player currentTrack];

    if (([currentTrack trackStatus] == TrackStatusPlaying) && (currentTrack != _startedTrack)) {
        _startedTrack = currentTrack;
        [self _calculateStartAndEndTimes];
    }
}


- (void) player:(Player *)player getNextTrack:(Track **)outNextTrack getPadding:(NSTimeInterval *)outPadding
{
    Track *currentTrack = [player currentTrack];

    [[self tracksController] saveState];

    Track *trackToPlay = [[self tracksController] firstQueuedTrack];
    NSTimeInterval padding = 0;
    
    NSInteger minimumSilence = [self minimumSilenceBetweenTracks];
   
    if ((minimumSilence == sAutoGapMaximum) && currentTrack) {
        padding = HUGE_VAL;

    } else if (currentTrack && trackToPlay) {
        NSTimeInterval nextTrackSilence = [trackToPlay silenceAtStart];
        padding = minimumSilence - nextTrackSilence;
        if (padding < 0) padding = 0;
        
        if (minimumSilence > 0 && padding == 0) {
            padding = 1.0;
        }
        
        if ([currentTrack error]) {
            padding = 0;
        }
    }

    EmbraceLog(@"SetlistController", @"-player:getNextTrack:getPadding:, currentTrack=%@, nextTrack=%@, padding=%g", currentTrack, trackToPlay, padding);
    
    *outNextTrack = trackToPlay;
    *outPadding   = padding;
}


- (void) player:(Player *)player didFinishTrack:(Track *)finishedTrack
{
    [[self tracksController] didFinishTrack:finishedTrack];
}


- (void) setMinimumSilenceBetweenTracks:(NSInteger)minimumSilenceBetweenTracks
{
    if (minimumSilenceBetweenTracks > sAutoGapMaximum) minimumSilenceBetweenTracks = sAutoGapMaximum;
    if (minimumSilenceBetweenTracks < sAutoGapMinimum) minimumSilenceBetweenTracks = sAutoGapMinimum;

    if (_minimumSilenceBetweenTracks != minimumSilenceBetweenTracks) {
        [self willChangeValueForKey:@"autoGapTimeString"];

        _minimumSilenceBetweenTracks = minimumSilenceBetweenTracks;

        [[NSUserDefaults standardUserDefaults] setInteger:minimumSilenceBetweenTracks forKey:sMinimumSilenceKey];
        [self _calculateStartAndEndTimes];

        [self didChangeValueForKey:@"autoGapTimeString"];
    }
}


- (NSString *) autoGapTimeString
{
    if (_minimumSilenceBetweenTracks == sAutoGapMinimum) {
        return NSLocalizedString(@"Off", nil);
    } else if (_minimumSilenceBetweenTracks == sAutoGapMaximum) {
        return NSLocalizedString(@"Stop", nil);
    } else {
        return GetStringForTime(_minimumSilenceBetweenTracks);
    }
}


@end
