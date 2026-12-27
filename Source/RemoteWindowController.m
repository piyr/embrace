// Part of CloseEmbrace, a fork of Embrace by Ricci Adams
// MIT License (or) 1-clause BSD License

#import "RemoteWindowController.h"
#import "RemoteManager.h"

#import <CoreImage/CoreImage.h>

static const CGFloat sContentWidth = 300;
static const CGFloat sCodeLength   = 220;


static NSImage *sMakeCodeImage(NSString *string, CGFloat length)
{
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];

    [filter setValue:[string dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"];
    [filter setValue:@"M" forKey:@"inputCorrectionLevel"];

    CIImage *output = [filter outputImage];
    if (!output) return nil;

    NSCIImageRep *representation = [NSCIImageRep imageRepWithCIImage:output];

    // Always dark on white, whatever the appearance: that is what a camera expects, and the
    // white around the code is part of what makes it readable.
    return [NSImage imageWithSize:NSMakeSize(length, length) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [[NSColor whiteColor] set];
        [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:8 yRadius:8] fill];

        [[NSGraphicsContext currentContext] setImageInterpolation:NSImageInterpolationNone];
        [representation drawInRect:NSInsetRect(rect, 12, 12)];

        return YES;
    }];
}


static NSTextField *sMakeLabel(NSString *string, CGFloat fontSize, NSColor *color)
{
    NSTextField *label = [NSTextField wrappingLabelWithString:string];

    [label setFont:[NSFont systemFontOfSize:fontSize]];
    [label setTextColor:color];
    [label setSelectable:NO];
    [label setPreferredMaxLayoutWidth:sContentWidth];
    [label setTranslatesAutoresizingMaskIntoConstraints:NO];

    return label;
}


@interface RemoteWindowController () <NSWindowDelegate>
@end


@implementation RemoteWindowController {
    NSButton      *_enableButton;
    NSImageView   *_codeView;
    NSTextField   *_hintField;
    NSPopUpButton *_addressPopUp;
    NSTextField   *_linkField;
    NSStackView   *_buttonRow;
    NSTextField   *_statusField;

    NSArray<NSString *> *_linkStrings;
    NSString *_selectedHost;
    NSTimer  *_timer;
}


- (instancetype) init
{
    NSWindow *window = [[NSWindow alloc] initWithContentRect: NSMakeRect(0, 0, sContentWidth + 40, 480)
                                                   styleMask: (NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                     backing: NSBackingStoreBuffered
                                                       defer: YES];

    if ((self = [super initWithWindow:window])) {
        [window setTitle:NSLocalizedString(@"Phone Remote", nil)];
        [window setReleasedWhenClosed:NO];
        [window setDelegate:self];

        [self _makeViews];

        [window center];
        [window setFrameAutosaveName:@"RemoteWindow"];

        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_handleRemoteManagerDidUpdate:) name:RemoteManagerDidUpdateNotification object:nil];
    }

    return self;
}


- (void) dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_timer invalidate];
}


- (void) _makeViews
{
    _enableButton = [NSButton checkboxWithTitle: NSLocalizedString(@"Allow control from a phone", nil)
                                         target: self
                                         action: @selector(_toggleEnabled:)];

    NSTextField *explanation = sMakeLabel(
        NSLocalizedString(@"A phone on the same network can follow the set list and, once it is unlocked, change the volume and the speed, adjust Acon Digital Equalize\u00a02, start and stop the music, and move or mark tracks. The phone asks first before it does anything bigger than a small step.", nil),
        [NSFont smallSystemFontSize],
        [NSColor secondaryLabelColor]);

    _codeView = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, sCodeLength, sCodeLength)];
    [_codeView setImageScaling:NSImageScaleNone];
    [_codeView setTranslatesAutoresizingMaskIntoConstraints:NO];

    _hintField = sMakeLabel(@"", [NSFont smallSystemFontSize], [NSColor secondaryLabelColor]);
    [_hintField setAlignment:NSTextAlignmentCenter];

    _addressPopUp = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [_addressPopUp setControlSize:NSControlSizeSmall];
    [_addressPopUp setFont:[NSFont systemFontOfSize:[NSFont smallSystemFontSize]]];
    [_addressPopUp setTarget:self];
    [_addressPopUp setAction:@selector(_selectAddress:)];

    _linkField = [NSTextField labelWithString:@""];
    [_linkField setFont:[NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular]];
    [_linkField setTextColor:[NSColor secondaryLabelColor]];
    [_linkField setSelectable:YES];
    [_linkField setLineBreakMode:NSLineBreakByTruncatingMiddle];
    [_linkField setTranslatesAutoresizingMaskIntoConstraints:NO];

    NSButton *copyButton  = [NSButton buttonWithTitle:NSLocalizedString(@"Copy Link", nil) target:self action:@selector(_copyLink:)];
    NSButton *resetButton = [NSButton buttonWithTitle:NSLocalizedString(@"New Link\u2026", nil) target:self action:@selector(_resetKey:)];

    _buttonRow = [NSStackView stackViewWithViews:@[ copyButton, resetButton ]];
    [_buttonRow setOrientation:NSUserInterfaceLayoutOrientationHorizontal];
    [_buttonRow setSpacing:8];

    _statusField = sMakeLabel(@"", [NSFont smallSystemFontSize], [NSColor labelColor]);
    [_statusField setAlignment:NSTextAlignmentCenter];

    NSStackView *stack = [NSStackView stackViewWithViews:@[
        _enableButton, explanation, _codeView, _hintField, _addressPopUp, _linkField, _buttonRow, _statusField
    ]];

    [stack setOrientation:NSUserInterfaceLayoutOrientationVertical];
    [stack setAlignment:NSLayoutAttributeCenterX];
    [stack setSpacing:10];
    [stack setEdgeInsets:NSEdgeInsetsMake(18, 20, 18, 20)];
    [stack setTranslatesAutoresizingMaskIntoConstraints:NO];

    [stack setCustomSpacing:6  afterView:_enableButton];
    [stack setCustomSpacing:16 afterView:explanation];
    [stack setCustomSpacing:14 afterView:_buttonRow];

    // Views that are hidden give up their space, and the stack refuses to be taller than what
    // is left, so the window shrinks to the switch and its explanation while the remote is off.
    [stack setDetachesHiddenViews:YES];
    [stack setHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];

    NSView *contentView = [[self window] contentView];
    [contentView addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [[stack leadingAnchor]  constraintEqualToAnchor:[contentView leadingAnchor]],
        [[stack trailingAnchor] constraintEqualToAnchor:[contentView trailingAnchor]],
        [[stack topAnchor]      constraintEqualToAnchor:[contentView topAnchor]],
        [[stack bottomAnchor]   constraintEqualToAnchor:[contentView bottomAnchor]],

        [[stack widthAnchor] constraintEqualToConstant:(sContentWidth + 40)],

        [[_enableButton leadingAnchor] constraintEqualToAnchor:[stack leadingAnchor] constant:20],
        [[explanation   leadingAnchor] constraintEqualToAnchor:[stack leadingAnchor] constant:20],

        [[_codeView widthAnchor]  constraintEqualToConstant:sCodeLength],
        [[_codeView heightAnchor] constraintEqualToConstant:sCodeLength],

        [[_linkField   widthAnchor] constraintLessThanOrEqualToConstant:sContentWidth],
        [[_statusField widthAnchor] constraintEqualToConstant:sContentWidth],
        [[_hintField   widthAnchor] constraintEqualToConstant:sContentWidth]
    ]];
}


#pragma mark - Updating

- (NSString *) _hostOfLinkString:(NSString *)linkString
{
    return [[NSURL URLWithString:linkString] host];
}


- (NSString *) _selectedLinkString
{
    for (NSString *linkString in _linkStrings) {
        if ([[self _hostOfLinkString:linkString] isEqualToString:_selectedHost]) return linkString;
    }

    return [_linkStrings firstObject];
}


- (NSString *) _statusString
{
    RemoteManager *manager = [RemoteManager sharedInstance];

    if (![manager isListening]) {
        NSString *errorString = [manager errorString];

        if (errorString) {
            return [NSString stringWithFormat:NSLocalizedString(@"Port %ld could not be opened: %@", nil), (long)[manager port], errorString];
        } else {
            return NSLocalizedString(@"Starting\u2026", nil);
        }
    }

    if ([manager isUnlocked]) {
        return NSLocalizedString(@"A phone is unlocked and can make changes.", nil);
    }

    NSDate *lastContact = [manager lastContactDate];
    if (!lastContact) return NSLocalizedString(@"No phone has connected yet.", nil);

    NSTimeInterval ago = -[lastContact timeIntervalSinceNow];

    if (ago < 5) {
        return NSLocalizedString(@"A phone is connected.", nil);
    } else if (ago < 90) {
        return [NSString stringWithFormat:NSLocalizedString(@"Last heard from a phone %ld seconds ago.", nil), (long)ago];
    } else {
        return [NSString stringWithFormat:NSLocalizedString(@"Last heard from a phone %ld minutes ago.", nil), (long)(ago / 60)];
    }
}


- (void) _update
{
    RemoteManager *manager = [RemoteManager sharedInstance];
    BOOL enabled = [manager isEnabled];

    [_enableButton setState:(enabled ? NSControlStateValueOn : NSControlStateValueOff)];

    // A link to a port that could not be opened is no use to anyone.
    BOOL usable = enabled && ![manager errorString];

    _linkStrings = usable ? [manager linkStrings] : nil;

    NSString *linkString = [self _selectedLinkString];
    BOOL hasLink = (linkString != nil);

    [_codeView     setHidden:!hasLink];
    [_linkField    setHidden:!hasLink];
    [_buttonRow    setHidden:!hasLink];
    [_addressPopUp setHidden:([_linkStrings count] < 2)];
    [_hintField    setHidden:!usable];
    [_statusField  setHidden:!enabled];

    if (hasLink) {
        // Redrawn only when it changes: this runs once a second while the window is open.
        if (![linkString isEqualToString:[_linkField stringValue]]) {
            [_codeView setImage:sMakeCodeImage(linkString, sCodeLength)];
            [_linkField setStringValue:linkString];
        }

        [_hintField setStringValue:NSLocalizedString(@"Scan this with the phone\u2019s camera. The phone has to be on the same network as this Mac.", nil)];

    } else {
        [_linkField setStringValue:@""];
        [_hintField setStringValue:NSLocalizedString(@"This Mac is not on a network a phone could reach it over.", nil)];
    }

    if ([_linkStrings count] >= 2) {
        NSMutableArray *hosts = [NSMutableArray array];
        for (NSString *each in _linkStrings) {
            NSString *host = [self _hostOfLinkString:each];
            if (host) [hosts addObject:host];
        }

        if (![[_addressPopUp itemTitles] isEqualToArray:hosts]) {
            [_addressPopUp removeAllItems];
            [_addressPopUp addItemsWithTitles:hosts];
        }

        [_addressPopUp selectItemWithTitle:[self _hostOfLinkString:linkString]];
    }

    [_statusField setStringValue:(enabled ? [self _statusString] : @"")];

    [self _sizeWindowToFit];
}


// The window is as tall as what it is showing. Its top edge stays where it is.
- (void) _sizeWindowToFit
{
    NSWindow *window      = [self window];
    NSView   *contentView = [window contentView];

    NSSize fittingSize = [contentView fittingSize];
    if (fittingSize.width <= 0 || fittingSize.height <= 0) return;

    NSRect oldFrame = [window frame];
    NSRect newFrame = [window frameRectForContentRect:NSMakeRect(0, 0, fittingSize.width, fittingSize.height)];

    newFrame.origin.x = oldFrame.origin.x;
    newFrame.origin.y = NSMaxY(oldFrame) - newFrame.size.height;

    if (!NSEqualSizes(newFrame.size, oldFrame.size)) {
        [window setFrame:newFrame display:YES];
    }
}


- (void) _handleRemoteManagerDidUpdate:(NSNotification *)note
{
    [self _update];
}


#pragma mark - Actions

- (void) showWindow:(id)sender
{
    [self _update];

    if (!_timer) {
        __weak RemoteWindowController *weakSelf = self;

        // For the "last heard from" line, and for an address that changes when the Mac
        // joins another network.
        _timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
            [weakSelf _update];
        }];

        [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    }

    [super showWindow:sender];
}


- (void) windowWillClose:(NSNotification *)notification
{
    [_timer invalidate];
    _timer = nil;
}


- (void) _toggleEnabled:(id)sender
{
    EmbraceLogMethod();

    [[RemoteManager sharedInstance] setEnabled:([_enableButton state] == NSControlStateValueOn)];
    [self _update];
}


- (void) _selectAddress:(id)sender
{
    _selectedHost = [_addressPopUp titleOfSelectedItem];
    [self _update];
}


- (void) _copyLink:(id)sender
{
    NSString *linkString = [self _selectedLinkString];
    if (!linkString) return;

    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];

    [pasteboard clearContents];
    [pasteboard setString:linkString forType:NSPasteboardTypeString];
}


- (void) _resetKey:(id)sender
{
    EmbraceLogMethod();

    NSAlert *alert = [[NSAlert alloc] init];

    [alert setMessageText:NSLocalizedString(@"Make a new link?", nil)];
    [alert setInformativeText:NSLocalizedString(@"The link in use now stops working. Any phone that has it will have to scan the new code.", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"New Link", nil)];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)];

    // A sheet rather than -runModal: the main thread stays free for the player.
    [alert beginSheetModalForWindow:[self window] completionHandler:^(NSModalResponse returnCode) {
        if (returnCode == NSAlertFirstButtonReturn) {
            [[RemoteManager sharedInstance] resetKey];
        }
    }];
}


@end
