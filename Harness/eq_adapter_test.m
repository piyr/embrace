// Tests RemoteEqualizer against a stand-in for the plug-in: an audio unit that is no more than a
// tree of parameters with the names, the scales and the texts of Equalize 2, any of which can be
// made to differ. It says what remote_test.py --equalizer cannot, with only the one real plug-in
// to ask: that another plug-in, or another layout of this one, is not offered to a phone, and what
// is shown of every kind of filter. Needs neither the plug-in nor an audio device.
//
//   clang -fobjc-arc -I Source -framework Foundation -framework AudioToolbox \
//     -o eq_adapter_test Harness/eq_adapter_test.m Source/RemoteEqualizer.m && ./eq_adapter_test

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import "RemoteEqualizer.h"

static int sChecks = 0;
static int sFailed = 0;


static void sCheck(BOOL condition, NSString *label, id detail)
{
    sChecks++;
    if (condition) return;

    sFailed++;
    printf("  FAIL  %s  %s\n", [label UTF8String], detail ? [[detail description] UTF8String] : "");
}


@interface FakeUnit : AUAudioUnit
@property (nonatomic) AudioComponentDescription fakeDescription;
@property (nonatomic) AUParameterTree *fakeTree;

// What each parameter holds, by its name, and the names in the order they were written to.
@property (nonatomic) NSMutableDictionary<NSString *, NSNumber *> *held;
@property (nonatomic) NSMutableArray<NSString *> *written;
@end


@implementation FakeUnit

- (AudioComponentDescription) componentDescription { return _fakeDescription; }
- (AUParameterTree *) parameterTree { return _fakeTree; }


// Puts these values in, without that counting as written.
- (void) hold:(NSDictionary<NSString *, NSNumber *> *)values
{
    for (AUParameter *parameter in [_fakeTree allParameters]) {
        NSNumber *value = [values objectForKey:[parameter displayName]];
        if (value) [parameter setValue:[value floatValue]];
    }

    [_written removeAllObjects];
}

@end


// How the stand-in differs from the plug-in: parameters it has not got, one that runs to 100, and
// its text for a value, or nil for the usual one.
typedef NSString *(^FakeText)(NSString *name, double value);

static NSArray<NSString *> *sKinds(void)
{
    return @[ @"Low shelf", @"Peak", @"High shelf", @"Low cut", @"Notch", @"Band pass", @"High cut", @"Tilt", @"Disabled", @"Sweep" ];
}


static BOOL sIsGain(NSString *name)
{
    return [name hasPrefix:@"Gain"] || [name isEqualToString:@"Master gain"];
}


static NSString *sGetUsualText(NSString *name, double value)
{
    if (sIsGain(name))                  return [NSString stringWithFormat:@"%.1f dB",      -36.0 + (72.0 * value)];
    if ([name hasPrefix:@"Frequency"])  return [NSString stringWithFormat:@"%.1f Hz",      20.0 * pow(2000.0, value)];
    if ([name hasPrefix:@"Band width"]) return [NSString stringWithFormat:@"%.2f Oct.",    10.0 * value];
    if ([name hasPrefix:@"Slope"])      return [NSString stringWithFormat:@"%.1f dB/Oct.", 100.0 * value];
    if ([name hasPrefix:@"Resonance"])  return [NSString stringWithFormat:@"%.1f dB",      24.0 * value];

    return [NSString stringWithFormat:@"%g", value];
}


// Band 1 is on Side and band 2 switched off. The odd ones have some resonance. Their frequencies
// are not in the order of their numbers.
static FakeUnit *sMakeUnit(NSArray<NSString *> *bands, NSArray<NSString *> *missing, NSString *tooLong, FakeText text)
{
    AudioComponentDescription description = { kAudioUnitType_Effect, 'EQU2', 'ACON', 0, 0 };
    FakeUnit *unit = [[FakeUnit alloc] initWithComponentDescription:description options:0 error:NULL];

    [unit setFakeDescription:description];
    [unit setHeld:[NSMutableDictionary dictionary]];
    [unit setWritten:[NSMutableArray array]];

    NSMutableArray<AUParameter *> *parameters = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *start = [NSMutableDictionary dictionary];

    void (^add)(NSString *, double, NSArray<NSString *> *) = ^(NSString *name, double value, NSArray<NSString *> *choices) {
        if ([missing containsObject:name]) return;

        AUParameterAddress address = 1000 + (7 * [parameters count]);
        AUValue max = [name isEqualToString:tooLong] ? 100 : (choices ? [choices count] - 1 : 1);

        [parameters addObject:[AUParameterTree createParameterWithIdentifier: [NSString stringWithFormat:@"p%llu", address]
                                                                        name: name
                                                                     address: address
                                                                         min: 0
                                                                         max: max
                                                                        unit: kAudioUnitParameterUnit_Generic
                                                                    unitName: nil
                                                                       flags: kAudioUnitParameterFlag_IsReadable | kAudioUnitParameterFlag_IsWritable
                                                                valueStrings: choices
                                                         dependentParameters: nil]];
        [start setObject:@(value) forKey:name];
    };

    [bands enumerateObjectsUsingBlock:^(NSString *kind, NSUInteger index, BOOL *stop) {
        NSUInteger n = index + 1;
        NSArray *onOff = @[ @"Off", @"On" ];

        NSString *(^ofBand)(NSString *) = ^(NSString *what) { return [NSString stringWithFormat:@"%@ %lu", what, (unsigned long)n]; };

        add(ofBand(@"Filter type"),  [sKinds() indexOfObject:kind],     sKinds());
        add(ofBand(@"Frequency"),    0.05 + (0.1 * ((n * 3) % 10)),     nil);
        add(ofBand(@"Gain"),         0.5 + (n / 72.0),                  nil);
        add(ofBand(@"Band width"),   0.01 * n,                          nil);
        add(ofBand(@"Slope"),        0.02 * n,                          nil);
        add(ofBand(@"Bypass"),       (n == 2) ? 1 : 0,                  onOff);
        add(ofBand(@"Solo"),         0,                                 onOff);
        add(ofBand(@"Resonance"),    (n % 2) ? 0.1 : 0,                 nil);
        add(ofBand(@"Channel mode"), (n == 1) ? 2 : 0,                  @[ @"Both", @"Mid", @"Side", @"Left", @"Right" ]);
    }];

    add(@"Master gain", 0.5, nil);

    AUParameterTree *tree = [AUParameterTree createTreeWithChildren:parameters];
    __weak FakeUnit *weakUnit = unit;

    [tree setImplementorValueProvider:^(AUParameter *parameter) {
        return [[[weakUnit held] objectForKey:[parameter displayName]] floatValue];
    }];

    [tree setImplementorValueObserver:^(AUParameter *parameter, AUValue value) {
        [[weakUnit held] setObject:@(value) forKey:[parameter displayName]];
        [[weakUnit written] addObject:[parameter displayName]];
    }];

    [tree setImplementorStringFromValueCallback:^(AUParameter *parameter, const AUValue *value) {
        NSString *name  = [parameter displayName];
        double    shown = value ? *value : [parameter value];
        NSString *other = text ? text(name, shown) : nil;

        return other ? other : sGetUsualText(name, shown);
    }];

    [unit setFakeTree:tree];
    [unit hold:start];

    return unit;
}


// Whether a phone would be offered this one.
static BOOL sIsOffered(NSArray<NSString *> *bands, NSArray<NSString *> *missing, NSString *tooLong, FakeText text)
{
    return [RemoteEqualizer equalizerWithAudioUnit:sMakeUnit(bands, missing, tooLong, text)] != nil;
}


static void sTestWhatIsOffered(void)
{
    NSArray *three = @[ @"Peak", @"Peak", @"High cut" ];

    sCheck(sIsOffered(three, nil, nil, nil), @"laid out as it is expected to be, it is offered", nil);

    // Another plug-in.
    FakeUnit *unit = sMakeUnit(three, nil, nil, nil);

    AudioComponentDescription others[] = {
        { kAudioUnitType_Effect,      'VERB', 'ACON',                         0, 0 },
        { kAudioUnitType_Effect,      'EQU2', 'ACME',                         0, 0 },
        { kAudioUnitType_MusicEffect, 'EQU2', 'ACON',                         0, 0 },
        { kAudioUnitType_Effect,      'nbeq', kAudioUnitManufacturer_Apple,   0, 0 }
    };

    for (size_t i = 0; i < sizeof(others) / sizeof(others[0]); i++) {
        [unit setFakeDescription:others[i]];
        sCheck(![RemoteEqualizer knowsAudioUnit:unit] && ![RemoteEqualizer equalizerWithAudioUnit:unit], @"another plug-in is not", @(i));
    }

    sCheck(![RemoteEqualizer knowsAudioUnit:nil] && ![RemoteEqualizer equalizerWithAudioUnit:nil], @"nor is none at all", nil);

    // Another layout.
    for (NSString *name in @[ @"Master gain", @"Frequency 2", @"Gain 2", @"Band width 2", @"Slope 2", @"Bypass 2" ]) {
        sCheck(!sIsOffered(three, @[ name ], nil, nil), @"nor one without a parameter that is written or shown", name);
    }

    sCheck(sIsOffered(three, @[ @"Resonance 1", @"Resonance 2", @"Resonance 3", @"Channel mode 1", @"Channel mode 2", @"Channel mode 3" ], nil, nil), @"the resonance and the channel mode may be missing", nil);
    sCheck(!sIsOffered(@[ ], nil, nil, nil), @"but not every band", nil);

    // Another scale.
    sCheck(!sIsOffered(three, nil, @"Gain 2", nil),      @"nor one with a gain that does not run from 0 to 1", nil);
    sCheck(!sIsOffered(three, nil, @"Frequency 3", nil), @"or such a frequency", nil);

    FakeText (^withGains)(BOOL, NSString *(^)(double)) = ^FakeText (BOOL onlyOne, NSString *(^getText)(double)) {
        return ^NSString *(NSString *name, double value) {
            BOOL applies = onlyOne ? [name isEqualToString:@"Gain 2"] : sIsGain(name);
            return applies ? getText(value) : nil;
        };
    };

    FakeText (^withFrequencies)(NSString *(^)(double)) = ^FakeText (NSString *(^getText)(double)) {
        return ^NSString *(NSString *name, double value) { return [name hasPrefix:@"Frequency"] ? getText(value) : nil; };
    };

    sCheck(!sIsOffered(three, nil, nil, withGains(YES, ^(double x) { return [NSString stringWithFormat:@"%.1f dB", -24 + (48 * x)]; })), @"nor one with a gain on another scale than the rest", nil);
    sCheck(!sIsOffered(three, nil, nil, withGains(NO,  ^(double x) { return [NSString stringWithFormat:@"%.1f dB", -36 + (72 * x * x)]; })), @"nor with the gains on a curve", nil);
    sCheck(!sIsOffered(three, nil, nil, withGains(NO,  ^(double x) { return @""; })), @"nor with nothing to say about them", nil);
    sCheck(!sIsOffered(three, nil, nil, withFrequencies(^(double x) { return [NSString stringWithFormat:@"%.1f Hz", 20 + (39980 * x)]; })), @"nor with the frequencies on a straight line", nil);
    sCheck(!sIsOffered(three, nil, nil, withFrequencies(^(double x) { return [NSString stringWithFormat:@"%.4f kHz", 0.02 * pow(2000, x)]; })), @"nor with them in kilohertz", nil);

    // A scale of the right shape is taken as it is, with whatever ends it has.
    FakeUnit *wide = sMakeUnit(three, nil, nil, withGains(NO, ^(double x) { return [NSString stringWithFormat:@"%.1f dB", -24 + (48 * x)]; }));
    RemoteEqualizer *equalizer = [RemoteEqualizer equalizerWithAudioUnit:wide];

    sCheck([equalizer setValues:@{ @"gain1": @12 }] && fabs([[[wide held] objectForKey:@"Gain 1"] doubleValue] - 0.75) < 1e-6, @"gains that all run from -24 to +24 dB are written on that scale", [[wide held] objectForKey:@"Gain 1"]);
}


static void sTestWhatIsShown(FakeUnit *unit, RemoteEqualizer *equalizer)
{
    NSDictionary *shown = [equalizer dictionaryRepresentation];

    NSDictionary *gains       = [shown objectForKey:@"gains"];
    NSDictionary *frequencies = [shown objectForKey:@"frequencies"];
    NSDictionary *switches    = [shown objectForKey:@"switches"];

    NSMutableDictionary<NSNumber *, NSDictionary *> *bands = [NSMutableDictionary dictionary];
    NSMutableArray<NSNumber *> *heights = [NSMutableArray array];

    for (NSDictionary *band in [shown objectForKey:@"bands"]) {
        NSNumber *n = [band objectForKey:@"n"];

        [bands   setObject:band forKey:n];
        [heights addObject:[[unit held] objectForKey:[NSString stringWithFormat:@"Frequency %@", n]]];
    }

    sCheck([[shown objectForKey:@"master"] isEqual:@"master"] && fabs([[gains objectForKey:@"master"] doubleValue]) < 1e-9, @"the master gain is named, and is where it is", shown);
    sCheck([bands count] == 9 && ![bands objectForKey:@6], @"a band with no filter is not in use", [bands allKeys]);
    sCheck([heights isEqual:[heights sortedArrayUsingSelector:@selector(compare:)]], @"bands from the lowest frequency up", heights);

    // number: kind, whether it has a gain, whether its frequency is offered, its figures
    NSDictionary<NSNumber *, NSArray *> *expected = @{
        @1:  @[ @"Low shelf",  @YES, @YES, @[ @"2.0 dB/Oct.", @"resonance 2.4 dB", @"Side" ] ],
        @2:  @[ @"Peak",       @YES, @YES, @[ @"0.20 Oct.", @"4.0 dB/Oct." ] ],
        @3:  @[ @"High shelf", @YES, @YES, @[ @"6.0 dB/Oct.", @"resonance 2.4 dB" ] ],
        @4:  @[ @"Low cut",    @NO,  @YES, @[ @"8.0 dB/Oct." ] ],
        @5:  @[ @"Notch",      @NO,  @YES, @[ @"0.50 Oct.", @"10.0 dB/Oct." ] ],
        @7:  @[ @"Band pass",  @NO,  @YES, @[ @"0.70 Oct.", @"14.0 dB/Oct." ] ],
        @8:  @[ @"High cut",   @NO,  @YES, @[ @"16.0 dB/Oct." ] ],
        @9:  @[ @"Tilt",       @YES, @YES, @[ @"18.0 dB/Oct." ] ],

        // A kind of filter that is not known: its frequency is shown and not offered.
        @10: @[ @"Sweep",      @NO,  @NO,  @[ @"29.2 Hz", @"20.0 dB/Oct." ] ]
    };

    for (NSNumber *n in expected) {
        NSArray      *row  = [expected objectForKey:n];
        NSDictionary *band = [bands objectForKey:n];

        NSString *gainName      = [NSString stringWithFormat:@"gain%@",      n];
        NSString *frequencyName = [NSString stringWithFormat:@"frequency%@", n];
        NSString *switchName    = [NSString stringWithFormat:@"bypass%@",    n];

        BOOL hasGain      = [[band objectForKey:@"gain"]      isEqual:gainName];
        BOOL hasFrequency = [[band objectForKey:@"frequency"] isEqual:frequencyName];

        sCheck([[band objectForKey:@"type"] isEqual:row[0]], @"a band's kind", band);
        sCheck(hasGain      == [row[1] boolValue] && hasGain      == ([gains       objectForKey:gainName]      != nil), @"a gain is offered of a kind that has one", band);
        sCheck(hasFrequency == [row[2] boolValue] && hasFrequency == ([frequencies objectForKey:frequencyName] != nil), @"a frequency of a kind that is known", band);
        sCheck([[band objectForKey:@"details"] isEqual:row[3]], @"the figures that shape it, and no others", band);
        sCheck([[band objectForKey:@"switch"] isEqual:switchName] && [[switches objectForKey:switchName] isEqual:([n isEqual:@2] ? @YES : @NO)], @"and whether it is switched off", band);
    }

    sCheck(fabs([[gains objectForKey:@"gain3"] doubleValue] - 3.0) < 1e-4, @"a gain in decibels", gains);
    sCheck(fabs(([[frequencies objectForKey:@"frequency1"] doubleValue] / (20.0 * pow(2000, 0.35))) - 1) < 1e-5, @"a frequency in hertz", frequencies);
}


static void sTestWhatIsWritten(FakeUnit *unit, RemoteEqualizer *equalizer)
{
    NSDictionary<NSString *, NSNumber *> *before = [[unit held] copy];

    // Writes these, checks that the unit's parameters then hold what they are to and that no other
    // has changed, and puts them back.
    void (^write)(NSDictionary *, NSDictionary *, NSString *) = ^(NSDictionary *values, NSDictionary *changes, NSString *label) {
        BOOL ok = [equalizer setValues:values] && [[NSSet setWithArray:[unit written]] isEqual:[NSSet setWithArray:[changes allKeys]]];

        for (NSString *name in before) {
            NSNumber *wanted = [changes objectForKey:name];
            if (!wanted) wanted = [before objectForKey:name];

            if (fabs([[[unit held] objectForKey:name] doubleValue] - [wanted doubleValue]) > 1e-6) ok = NO;
        }

        sCheck(ok, label, [unit written]);
        [unit hold:before];
    };

    write(@{ @"gain3": @-6.0 },          @{ @"Gain 3":      @(0.5 - (6.0 / 72.0)) },       @"a gain is written to its own band, and nothing else is");
    write(@{ @"frequency4": @1000.0 },   @{ @"Frequency 4": @(log(50.0) / log(2000.0)) },  @"so is a frequency");
    write(@{ @"master": @6.0 },          @{ @"Master gain": @(0.5 + (6.0 / 72.0)) },       @"and the master gain");
    write(@{ @"bypass1": @1, @"bypass2": @0, @"bypass4": @1 }, @{ @"Bypass 1": @1, @"Bypass 2": @0, @"Bypass 4": @1 }, @"and switches, several together, one of them the other way");
    write(@{ @"gain3": @3.0, @"bypass2": @1, @"gain1": @2.0 }, @{ @"Gain 1": @(0.5 + (2.0 / 72.0)) }, @"what is so already is not written again");

    NSArray<NSArray *> *refused = @[
        @[ @{ @"gain3": @1, @"gain4":       @1 },     @"a gain that a low cut has not got" ],
        @[ @{ @"gain3": @1, @"gain6":       @1 },     @"a band that is not in use" ],
        @[ @{ @"gain3": @1, @"frequency10": @100 },   @"the frequency of a kind that is not known" ],
        @[ @{ @"gain3": @1, @"Phase mode":  @1 },     @"a setting a phone is not offered" ],
        @[ @{ @"gain3": @1, @"gain1":       @(NAN) }, @"no number" ],
        @[ @{ @"gain3": @1, @"gain1":       @"2" },   @"a text" ],
        @[ @{ },                                      @"nothing" ]
    ];

    for (NSArray *row in refused) {
        BOOL ok = [equalizer setValues:row[0]];

        sCheck(!ok && ![[unit written] count], [@"none of them is written with one of them " stringByAppendingString:row[1]], [unit written]);
        [unit hold:before];
    }
}


int main(void)
{
    @autoreleasepool {
        sTestWhatIsOffered();

        FakeUnit *unit = sMakeUnit(@[ @"Low shelf", @"Peak", @"High shelf", @"Low cut", @"Notch", @"Disabled", @"Band pass", @"High cut", @"Tilt", @"Sweep" ], nil, nil, nil);
        RemoteEqualizer *equalizer = [RemoteEqualizer equalizerWithAudioUnit:unit];

        sTestWhatIsShown(unit, equalizer);
        sTestWhatIsWritten(unit, equalizer);
    }

    printf("%d checks, %d failed\n", sChecks, sFailed);

    return sFailed ? 1 : 0;
}
