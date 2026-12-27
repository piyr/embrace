// Asks whether Acon Digital Equalize 2's own window and its host stay in step, without
// showing anything on screen and without a person at the mouse:
//
//   1. Does the host's copy of a parameter (AUParameter) follow a change that did not come
//      through it? Does the plug-in itself always give the real value?
//   2. Does a change made in the plug-in's window reach the host?
//   3. Does the plug-in's window follow a change the host made?
//
//   clang -fobjc-arc -O1 -Wno-deprecated-declarations -framework Foundation -framework AppKit \
//     -framework AudioToolbox -framework AVFoundation -framework CoreAudioKit \
//     -o /tmp/eq_window_probe Harness/eq_window_probe.m
//
//   eq_window_probe saved.plist              question 1 only
//   eq_window_probe saved.plist scan         also lists where in the view a press takes hold
//   eq_window_probe saved.plist at X Y BAND  also questions 2 and 3, at the handle of BAND
//
// saved.plist is the "info" data of an entry of the app's "effects" default. X and Y are
// points from the top left of the plug-in's view, as `scan` prints them: the place where a
// press takes hold of both "Frequency N" and "Gain N" is band N's handle.
//
// The plug-in draws its window with OpenGL, which cannot be copied into a picture from
// outside, so the window is felt and not looked at. It is put far outside every screen and
// worked with made-up mouse events. Where a press takes hold of a band's handle says where
// the plug-in thinks that handle is: after the host moves the band, it is somewhere else.
//
// Three things had to be arranged for that, all inside this process:
//   - The plug-in asks for its application to come to the front at every mouse-down. That is
//     refused, or whoever is at this Mac would lose the keyboard to a window they cannot see.
//   - It asks the window server which window is under the mouse before it believes a click,
//     and the window server does not answer for a window off every screen. It is answered for.
//   - A change is put back as a host puts it, with the announcement that keeps every copy in
//     step, since the host's own copy may be the thing under test.

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudioKit/CoreAudioKit.h>
#import <objc/runtime.h>

static AUAudioUnit *sUnit;
static AudioUnit sOldUnit;
static NSMutableArray<NSString *> *sHeard;
static NSWindow *sProbeWindow;
static int sActivationsRefused;


#pragma mark - Keeping out of the way

static void sRefuseActivation(void)
{
    IMP refuseWithFlag = imp_implementationWithBlock(^(id me, BOOL flag) { sActivationsRefused++; });
    IMP refusePlain    = imp_implementationWithBlock(^(id me) { sActivationsRefused++; });
    IMP refuseOptions  = imp_implementationWithBlock(^BOOL(id me, NSUInteger options) { sActivationsRefused++; return NO; });

    Method method;

    if ((method = class_getInstanceMethod([NSApplication class], @selector(activateIgnoringOtherApps:)))) method_setImplementation(method, refuseWithFlag);
    if ((method = class_getInstanceMethod([NSApplication class], NSSelectorFromString(@"activate"))))     method_setImplementation(method, refusePlain);
    if ((method = class_getInstanceMethod([NSRunningApplication class], @selector(activateWithOptions:)))) method_setImplementation(method, refuseOptions);
}


static void sAnswerForProbeWindow(void)
{
    Method method = class_getClassMethod([NSWindow class], @selector(windowNumberAtPoint:belowWindowWithWindowNumber:));
    if (!method) return;

    NSInteger (*original)(id, SEL, NSPoint, NSInteger) = (void *)method_getImplementation(method);

    IMP replacement = imp_implementationWithBlock(^NSInteger(id me, NSPoint point, NSInteger below) {
        if (sProbeWindow && NSPointInRect(point, [sProbeWindow frame])) return [sProbeWindow windowNumber];
        return original(me, @selector(windowNumberAtPoint:belowWindowWithWindowNumber:), point, below);
    });

    method_setImplementation(method, replacement);
}


static BOOL sIsOffEveryScreen(NSWindow *window)
{
    for (NSScreen *screen in [NSScreen screens]) {
        if (NSIntersectsRect([screen frame], [window frame])) return NO;
    }

    return YES;
}


static void sIdle(double seconds)
{
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}


#pragma mark - Values

static AUParameter *sNamed(NSString *name)
{
    for (AUParameter *parameter in [[sUnit parameterTree] allParameters]) {
        if ([[parameter displayName] isEqualToString:name]) return parameter;
    }

    printf("no parameter %s\n", [name UTF8String]);
    fflush(stdout);
    _exit(2);
}


// Equalize 2 crashes when asked for the text of a value without being given the value.
static NSString *sText(AUParameter *parameter, AUValue value)
{
    return [parameter stringFromValue:&value];
}


// The value as the plug-in itself gives it, past anything the host's copy may remember.
static AUValue sTruth(AUParameter *parameter)
{
    AudioUnitParameterValue value = NAN;
    AudioUnitGetParameter(sOldUnit, (AudioUnitParameterID)[parameter address], kAudioUnitScope_Global, 0, &value);
    return value;
}


static void sReport(NSString *label, AUParameter *parameter)
{
    AUValue copy = [parameter value], truth = sTruth(parameter);

    printf("  %-36s host's copy %-10s plug-in %-10s %s   heard: %s\n", [label UTF8String],
        [sText(parameter, copy) UTF8String], [sText(parameter, truth) UTF8String],
        fabsf(copy - truth) < 1e-6 ? "same  " : "DIFFER",
        [sHeard count] ? [[sHeard componentsJoinedByString:@", "] UTF8String] : "nothing");

    [sHeard removeAllObjects];
}


// Sets a value in the plug-in without going through the host's copy. With `announce` it also
// does what a plug-in's own window does after it has changed a value: it tells whoever is
// listening to the unit.
static void sSetBehind(AUParameterAddress address, AUValue value, BOOL announce)
{
    AudioUnitSetParameter(sOldUnit, (AudioUnitParameterID)address, kAudioUnitScope_Global, 0, value, 0);

    if (announce) {
        AudioUnitEvent event = {0};

        event.mEventType = kAudioUnitEvent_ParameterValueChange;
        event.mArgument.mParameter.mAudioUnit   = sOldUnit;
        event.mArgument.mParameter.mParameterID = (AudioUnitParameterID)address;
        event.mArgument.mParameter.mScope       = kAudioUnitScope_Global;
        event.mArgument.mParameter.mElement     = 0;

        AUEventListenerNotify(NULL, NULL, &event);
    }
}


static void sPutBack(NSDictionary<NSNumber *, NSNumber *> *changed)
{
    for (NSNumber *address in changed) {
        sSetBehind([address unsignedLongLongValue], [[changed objectForKey:address] floatValue], YES);
    }

    sIdle(0.4);
}


#pragma mark - Working the view without seeing it

static NSView *sFindViewWithPrefix(NSView *view, NSString *prefix)
{
    if ([NSStringFromClass([view class]) hasPrefix:prefix]) return view;

    for (NSView *subview in [view subviews]) {
        NSView *found = sFindViewWithPrefix(subview, prefix);
        if (found) return found;
    }

    return nil;
}


static NSEvent *sMouse(NSView *target, NSEventType type, double x, double y)
{
    // Points are given from the top left of the view; a window's count from its bottom left.
    NSPoint inView   = [target isFlipped] ? NSMakePoint(x, y) : NSMakePoint(x, [target bounds].size.height - y);
    NSPoint inWindow = [target convertPoint:inView toView:nil];

    return [NSEvent mouseEventWithType:type location:inWindow modifierFlags:0
        timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[[target window] windowNumber]
        context:nil eventNumber:0 clickCount:1 pressure:(type == NSEventTypeLeftMouseUp ? 0 : 1)];
}


// Presses at x,y, drags by dx,dy and lets go. Returns what the plug-in then says has changed,
// as "name: from -> to", and leaves the values there were in `changed`.
static NSString *sDrag(NSView *target, double x, double y, double dx, double dy, NSMutableDictionary<NSNumber *, NSNumber *> *changed)
{
    NSArray<AUParameter *> *parameters = [[sUnit parameterTree] allParameters];
    NSMutableArray<NSNumber *> *before = [NSMutableArray array];

    for (AUParameter *parameter in parameters) [before addObject:@(sTruth(parameter))];

    [target mouseDown:sMouse(target, NSEventTypeLeftMouseDown, x, y)];

    for (int i = 1; i <= 4; i++) {
        [target mouseDragged:sMouse(target, NSEventTypeLeftMouseDragged, x + dx * i / 4.0, y + dy * i / 4.0)];
    }

    [target mouseUp:sMouse(target, NSEventTypeLeftMouseUp, x + dx, y + dy)];
    sIdle(0.004);

    NSMutableArray<NSString *> *lines = [NSMutableArray array];

    for (NSUInteger i = 0; i < [parameters count]; i++) {
        AUParameter *parameter = [parameters objectAtIndex:i];
        AUValue was = [[before objectAtIndex:i] floatValue], now = sTruth(parameter);

        if (fabsf(was - now) > 1e-6) {
            [lines addObject:[NSString stringWithFormat:@"%@: %@ -> %@", [parameter displayName], sText(parameter, was), sText(parameter, now)]];
            [changed setObject:@(was) forKey:@([parameter address])];
        }
    }

    return [lines componentsJoinedByString:@"; "];
}


#pragma mark - Main

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);

    @autoreleasepool {
        if (argc < 2) {
            printf("usage: eq_window_probe saved.plist [scan | at X Y BAND]\n");
            _exit(2);
        }

        BOOL scan = (argc >= 3 && !strcmp(argv[2], "scan"));
        BOOL at   = (argc >= 6 && !strcmp(argv[2], "at"));

        sRefuseActivation();

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

        NSString *frontBefore = [[[NSWorkspace sharedWorkspace] frontmostApplication] localizedName];

        AudioComponentDescription description = { 'aufx', 'EQU2', 'ACON', 0, 0 };

        NSError *error = nil;
        sUnit = [[AUAudioUnit alloc] initWithComponentDescription:description error:&error];
        if (!sUnit) { printf("could not load the unit\n"); _exit(1); }

        (void)[sUnit fullState];

        NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        NSDictionary *state = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL] : nil;
        if (state) [sUnit setFullState:state];

        if (![sUnit isKindOfClass:[AUAudioUnitV2Bridge class]]) { printf("not an old-style unit behind a bridge\n"); _exit(1); }
        sOldUnit = [(AUAudioUnitV2Bridge *)sUnit audioUnit];

        sHeard = [NSMutableArray array];

        AUParameterTree *tree = [sUnit parameterTree];

        AUParameterObserverToken token = [tree tokenByAddingParameterObserver:^(AUParameterAddress address, AUValue value) {
            AUParameter *parameter = [tree parameterWithAddress:address];
            NSString *line = [NSString stringWithFormat:@"%@ = %@", [parameter displayName], sText(parameter, value)];

            if ([NSThread isMainThread]) {
                [sHeard addObject:line];
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{ [sHeard addObject:line]; });
            }
        }];

        AUParameter *gain  = sNamed(@"Gain 2");
        AUParameter *width = sNamed(@"Band width 2");
        AUParameter *link  = sNamed(@"Gain-bandwidth link");

        printf("1. the host's copy of a value, against the plug-in's own\n");
        sReport(@"to begin with", gain);

        sSetBehind([gain address], 0.6, NO);
        sIdle(0.5);
        sReport(@"set behind its back, unannounced", gain);

        sSetBehind([gain address], 0.5, NO);
        sIdle(0.5);
        sReport(@"set back the same way", gain);

        sSetBehind([gain address], 0.6, YES);
        sReport(@"set and announced, at once", gain);
        sIdle(0.5);
        sReport(@"half a second later", gain);

        sSetBehind([gain address], 0.5, YES);
        sIdle(0.5);
        sReport(@"set back and announced", gain);

        NSDictionary *plain = [sUnit fullState];
        [gain setValue:0.6 originator:NULL];
        sIdle(0.3);
        NSDictionary *raised = [sUnit fullState];
        [gain setValue:0.5 originator:NULL];
        sIdle(0.3);
        [sHeard removeAllObjects];

        [sUnit setFullState:raised];
        sReport(@"a whole state set, at once", gain);
        [sUnit setFullState:plain];
        sIdle(0.6);
        sReport(@"the first state set again", gain);

        // With the link on the plug-in narrows a band as its gain rises, by itself.
        [link setValue:1 originator:NULL];
        sIdle(0.3);
        [sHeard removeAllObjects];
        [gain setValue:0.7 originator:NULL];
        sIdle(0.6);
        sReport(@"gain raised with the link on: width", width);
        [gain setValue:0.5 originator:NULL];
        sIdle(0.4);
        [link setValue:0 originator:NULL];
        sIdle(0.4);
        sReport(@"all put back: width", width);
        [sHeard removeAllObjects];

        if (scan || at) {
            __block AUViewControllerBase *controller = nil;
            __block BOOL answered = NO;

            [sUnit requestViewControllerWithCompletionHandler:^(AUViewControllerBase *viewController) {
                controller = viewController;
                answered = YES;
            }];

            for (int i = 0; i < 100 && !answered; i++) sIdle(0.05);

            if (!controller) {
                printf("the plug-in gave no view\n");
                fflush(stdout);
                _exit(0);
            }

            NSSize size = [[controller view] frame].size;
            if (size.width < 10 || size.height < 10) size = [controller preferredContentSize];
            if (size.width < 10 || size.height < 10) size = NSMakeSize(800, 500);

            // A window far outside every screen: it counts as shown, so the plug-in treats
            // its view as live, and nobody sees it.
            NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(-9000, -9000, size.width, size.height)
                styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];

            [window setReleasedWhenClosed:NO];
            [window setContentViewController:controller];
            [window setFrameOrigin:NSMakePoint(-9000, -9000)];
            [window orderBack:nil];

            sIdle(1.5);

            if (!sIsOffEveryScreen(window)) {
                [window orderOut:nil];
                printf("the window would not stay off screen, so it was taken away again\n");
                fflush(stdout);
                _exit(0);
            }

            sProbeWindow = window;
            sAnswerForProbeWindow();

            NSView *view   = [controller view];
            NSView *target = sFindViewWithPrefix(view, @"JUCEView");

            printf("the plug-in's view is %.0f x %.0f points\n", [view bounds].size.width, [view bounds].size.height);

            if (!target) {
                printf("there is no view in it to press\n");
                fflush(stdout);
                _exit(0);
            }

            if (scan) {
                printf("where a press, dragged up 24 points, takes hold of something:\n");

                for (double y = 40; y <= [view bounds].size.height - 20; y += 10) {
                    for (double x = 20; x <= [view bounds].size.width - 20; x += 5) {
                        NSMutableDictionary *changed = [NSMutableDictionary dictionary];
                        NSString *what = sDrag(target, x, y, 0, -24, changed);

                        if ([what length]) {
                            printf("  at %3.0f,%3.0f: %s\n", x, y, [what UTF8String]);
                            sPutBack(changed);
                        }
                    }
                }
            }

            if (at) {
                double x = atof(argv[3]), y = atof(argv[4]);
                int band = atoi(argv[5]);

                AUParameter *bandGain = sNamed([NSString stringWithFormat:@"Gain %d", band]);
                NSString *marker = [NSString stringWithFormat:@"Gain %d:", band];

                printf("2. a change made in the plug-in's view, on band %d\n", band);
                [sHeard removeAllObjects];
                sReport(@"before", bandGain);

                NSMutableDictionary *changed = [NSMutableDictionary dictionary];
                NSString *what = sDrag(target, x, y, 0, -24, changed);
                printf("  pressed at %.0f,%.0f and dragged up 24 points: %s\n", x, y, [what length] ? [what UTF8String] : "nothing changed");

                sReport(@"at once", bandGain);
                sIdle(0.5);
                sReport(@"half a second later", bandGain);

                sPutBack(changed);
                [sHeard removeAllObjects];

                printf("3. a change made by the host\n");

                // The handle is where it was, so it can be taken hold of there again.
                changed = [NSMutableDictionary dictionary];
                what = sDrag(target, x, y, 0, -24, changed);
                printf("  with everything put back, at %.0f,%.0f: %s\n", x, y, [what containsString:marker] ? "takes hold of the handle again" : "NOT THE HANDLE");
                sPutBack(changed);

                // If the view follows the host, the handle is no longer here. After a rise in gain
                // it is above and after a drop below; a higher frequency is to the right, a lower
                // one to the left.
                void (^ask)(AUParameter *, double, NSString *, int, int, NSString *) =
                    ^(AUParameter *parameter, double by, NSString *title, int awayX, int awayY, NSString *way)
                {
                    AUValue original = sTruth(parameter);
                    AUValue moved    = (AUValue)(original + by);

                    sSetBehind([parameter address], moved, YES);
                    sIdle(0.8);

                    NSMutableDictionary *touched = [NSMutableDictionary dictionary];
                    NSString *found = sDrag(target, x, y, 0, -24, touched);

                    printf("  the host %s. At the old place: %s\n", [title UTF8String],
                        [found containsString:marker] ? "STILL TAKES HOLD OF THE HANDLE" : ([found length] ? [found UTF8String] : "nothing there any more"));

                    sPutBack(touched);
                    sSetBehind([parameter address], moved, YES);
                    sIdle(0.4);

                    double foundAt = NAN;

                    for (double away = 3; away <= 150 && isnan(foundAt); away += 3) {
                        touched = [NSMutableDictionary dictionary];
                        found   = sDrag(target, x + (awayX * away), y + (awayY * away), 0, -6, touched);

                        if ([found containsString:marker]) foundAt = away;

                        if ([found length]) {
                            sPutBack(touched);
                            sSetBehind([parameter address], moved, YES);
                            sIdle(0.3);
                        }
                    }

                    if (isnan(foundAt)) {
                        printf("    and it was not found %s that place either\n", [way UTF8String]);
                    } else {
                        printf("    the handle is now %.0f points %s it\n", foundAt, [way UTF8String]);
                    }

                    sSetBehind([parameter address], original, YES);
                    sIdle(0.5);
                };

                AUParameter *bandFrequency = sNamed([NSString stringWithFormat:@"Frequency %d", band]);
                double octave = 1.0 / log2(40000.0 / 20.0);

                ask(bandGain,       9.0 / 72.0, @"set the gain 9 dB higher",            0, -1, @"above");
                ask(bandGain,      -9.0 / 72.0, @"set the gain 9 dB lower",             0,  1, @"below");
                ask(bandFrequency,  octave,     @"set the frequency an octave higher",  1,  0, @"to the right of");
                ask(bandFrequency, -octave,     @"set the frequency an octave lower",  -1,  0, @"to the left of");

                [sHeard removeAllObjects];
                sReport(@"put back at the end", bandGain);
                sReport(@"put back at the end", bandFrequency);
            }

            [window orderOut:nil];

            printf("in front before: %s, after: %s; this process asked to come to the front %d times and was refused each time\n",
                [frontBefore UTF8String], [[[[NSWorkspace sharedWorkspace] frontmostApplication] localizedName] UTF8String], sActivationsRefused);
        }

        [tree removeParameterObserver:token];
    }

    // The plug-in races its own threads in exit-time finalizers; skip them.
    fflush(stdout);
    _exit(0);
}
