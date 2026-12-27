// (c) 2014-2024 Ricci Adams
// MIT License (or) 1-clause BSD License

#import <Foundation/Foundation.h>

extern NSString * const TracksControllerDidModifyTracksNotificationName;

extern NSString *EmbraceLockedTrackPasteboardType;
extern NSString *EmbraceQueuedTrackPasteboardType;

@class Track, TrackTableView;

@interface TracksController : NSObject <NSTableViewDelegate, NSTableViewDataSource>

- (void) saveState;

- (void) copy:(id)sender;
- (void) paste:(id)sender;

- (Track *) firstQueuedTrack;
- (NSArray *) selectedTracks;

- (BOOL) addTracksWithURLs:(NSArray<NSURL *> *)urls;

- (void) removeAllTracks;
- (void) deselectAllTracks;
- (void) resetPlayedTracks;

- (void) revealTime:(id)sender;

- (void) toggleStopsAfterPlaying:(id)sender;
- (void) toggleIgnoreAutoGap:(id)sender;
- (void) changePlaybackRate:(id)sender;

// Speed of the selection. Absolute for the Speed submenu, relative for the +/- keys, which
// step each track from its own rate so a mixed selection keeps its relative offsets.
- (void) setPlaybackRateForSelectedTracks:(double)rate;
- (void) adjustPlaybackRateForSelectedTracksBy:(double)delta;

// YES when at least one selected track can still have its speed changed.
@property (nonatomic, readonly) BOOL canChangePlaybackRateForSelectedTracks;
- (void) toggleMarkAsPlayed:(id)sender;

- (void) detectDuplicates;

- (NSArray<NSString *> *) readableDraggedTypes;
- (NSDragOperation) validateDrop:(id <NSDraggingInfo>)info proposedRow:(NSInteger)row proposedDropOperation:(NSTableViewDropOperation)dropOperation;
- (BOOL) acceptDrop:(id <NSDraggingInfo>)info row:(NSInteger)row dropOperation:(NSTableViewDropOperation)dropOperation;

// Moves a run of neighbouring tracks to just before another track, or to the end of the list
// when beforeTrack is nil, without a drag. The rules are the ones a drag within the list
// follows: only tracks that have not started may move, and only to a place in front of
// another such track or to the end. -moveTracks:beforeTrack: returns NO, having changed
// nothing, when the move is not allowed or would leave the tracks where they are.
- (BOOL) canMoveTracks:(NSArray<Track *> *)tracks beforeTrack:(Track *)beforeTrack;
- (BOOL) moveTracks:(NSArray<Track *> *)tracks beforeTrack:(Track *)beforeTrack;

// YES from the moment rows of the list are picked up until they are dropped or let go.
@property (nonatomic, readonly, getter=isDragInProgress) BOOL dragInProgress;

// Marks tracks as played or as unplayed without a selection, by the rules the Mark as Played
// menu item follows: nothing is playing, the tracks are next to each other, and they sit at
// the line between what has played and what has not. Returns NO, having changed nothing,
// when that is not so or when the tracks are already as asked.
- (BOOL) canMarkTracks:(NSArray<Track *> *)tracks asPlayed:(BOOL)played;
- (BOOL) markTracks:(NSArray<Track *> *)tracks asPlayed:(BOOL)played;

- (void) didFinishTrack:(Track *)finishedTrack;
- (void) updatePlayingTrackCell;

- (Track *) trackAtIndex:(NSUInteger)index;
@property (nonatomic, readonly) NSArray *tracks;

@property (nonatomic, readonly) NSTimeInterval modificationTime;

- (IBAction) delete:(id)sender;


@end
