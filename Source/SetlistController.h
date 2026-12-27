// (c) 2014-2024 Ricci Adams
// MIT License (or) 1-clause BSD License

#import <Cocoa/Cocoa.h>
#import "Player.h"

@class TracksController;


typedef NS_ENUM(NSInteger, PlaybackAction) {
    PlaybackActionPlay = 0,
    PlaybackActionStop,
    PlaybackActionShowIssue
};


@interface SetlistController : NSWindowController

- (IBAction) performPreferredPlaybackAction:(id)sender;
- (PlaybackAction) preferredPlaybackAction;
- (BOOL) isPreferredPlaybackActionEnabled;

// Starting and stopping as the Play button does, without the button: used by the phone
// remote. -startPlayback returns NO when the button would not be showing Play, or nothing
// started. -stopPlaybackWithFade fades out over five seconds like the second click on Stop,
// and returns NO when nothing was playing.
- (BOOL) startPlayback;
- (BOOL) stopPlaybackWithFade;

// Marking these tracks as Mark as Played does the selection, for the phone remote. NO if they
// may not be marked so.
- (BOOL) markTracks:(NSArray<Track *> *)tracks asPlayed:(BOOL)played;

// When the current track will have been faded out: a fade is under way, or the timer of a cortina
// is going to start one. Nil if it is to be heard to its end.
- (NSDate *) fadeEndDate;

- (void) handleNonSpaceKeyDown;

- (IBAction) increaseVolume:(id)sender;
- (IBAction) decreaseVolume:(id)sender;
- (IBAction) increaseAutoGap:(id)sender;
- (IBAction) decreaseAutoGap:(id)sender;

- (IBAction) increasePlaybackSpeed:(id)sender;
- (IBAction) decreasePlaybackSpeed:(id)sender;
- (IBAction) resetPlaybackSpeed:(id)sender;

- (IBAction) showEffects:(id)sender;
- (IBAction) showCurrentTrack:(id)sender;

- (IBAction) changeVolume:(id)sender;
- (IBAction) delete:(id)sender;
- (IBAction) toggleStopsAfterPlaying:(id)sender;
- (IBAction) toggleMarkAsPlayed:(id)sender;
- (IBAction) showGearMenu:(id)sender;
- (IBAction) cancelCortinaTimerForTrack:(id)sender;

- (void) clear;
- (void) resetPlayedTracks;
- (BOOL) shouldPromptForClear;

- (BOOL) addTracksWithURLs:(NSArray<NSURL *> *)urls;

- (void) copyToPasteboard:(NSPasteboard *)pasteboard;
- (void) exportToFile;
- (void) exportToPlaylist;

- (void) detectDuplicates;

- (IBAction) changeLabel:(id)sender;

- (IBAction) revealTime:(id)sender;

- (void) showAlertForIssue:(PlayerIssue)issue;

@property (nonatomic) NSInteger minimumSilenceBetweenTracks;
@property (readonly) NSString *autoGapTimeString;

@property (nonatomic, weak) Player *player;
@property (nonatomic, strong, readonly) TracksController *tracksController;

@end
