// (c) 2014-2024 Ricci Adams
// MIT License (or) 1-clause BSD License

#import <Foundation/Foundation.h>

@class Track;

@interface TrackTableCellView : NSTableCellView

// The text a row shows for a track under the current preferences: its four secondary fields,
// and its duration with the speed after it. The phone remote shows the same fields, but has less
// room for them. Compact, orchestra and singer go by their last names, except for a cortina, which
// is often by a band, and one who is both is named once.
+ (void) getLineTwoLeft: (NSString **) outLineTwoLeft
           lineTwoRight: (NSString **) outLineTwoRight
          lineThreeLeft: (NSString **) outLineThreeLeft
         lineThreeRight: (NSString **) outLineThreeRight
               forTrack: (Track *) track
                compact: (BOOL) compact;

+ (NSString *) durationStringForTrack:(Track *)track;

- (void) revealTime;
- (void) updateColors;
- (void) updateDurationDisplay;

@property (nonatomic, readonly) Track *track;

@property (nonatomic, assign, getter=isExpandedPlayedTrack) BOOL expandedPlayedTrack;

@end
