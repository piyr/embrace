// Writes the levels that the meters in the Set List window go by to a file, thirty times a second,
// and how long the track has played, so that a test can tell what a change did to the sound. For a
// copy of the app that is started with it, as described in CLAUDE.md under the phone remote:
//
//   clang -dynamiclib -fobjc-arc -framework AppKit -o /tmp/level_probe.dylib Harness/level_probe.m
//   DYLD_INSERT_LIBRARIES=/tmp/level_probe.dylib LEVEL_FILE=/tmp/level .../MacOS/CloseEmbrace
//
// The file has the left and the right peak and the seconds played. The peaks are amplitudes from
// ahead of the limiter, so they can pass 1. They fall by 11.8 dB a second: read them once they have
// stopped moving. Only a copy built with CODE_SIGNING_ALLOWED=NO takes this, and only when it is
// started directly: macOS keeps it out of a signed one, and nice and nohup lose it on the way.

#import <AppKit/AppKit.h>

@interface NSObject (Player)
+ (id) sharedInstance;
@end


__attribute__((constructor)) static void sStart(void)
{
    const char *path = getenv("LEVEL_FILE");
    if (!path) return;

    NSString *file = [NSString stringWithUTF8String:path];

    NSTimer *timer = [NSTimer timerWithTimeInterval:(1.0 / 30.0) repeats:YES block:^(NSTimer *timer) {
        id player = [NSClassFromString(@"Player") sharedInstance];

        NSString *line = [NSString stringWithFormat:@"%.6g %.6g %.2f\n",
            [[player valueForKeyPath:@"leftMeterData.peakLevel"]  floatValue],
            [[player valueForKeyPath:@"rightMeterData.peakLevel"] floatValue],
            [[player valueForKeyPath:@"timeElapsed"] doubleValue]];

        [line writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }];

    // Not before the app has set itself up, and not only while no menu or alert is up.
    [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidFinishLaunchingNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    }];
}
