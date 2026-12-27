// Part of CloseEmbrace, a fork of Embrace by Ricci Adams
// MIT License (or) 1-clause BSD License

#import "RemoteEqualizer.h"

static NSString * const sMasterName = @"master";

// Which of a band's settings shape its sound depends on the kind of filter it is. Found by
// changing each in turn with a tone going through the plug-in. The slope shapes all of them.
typedef NS_OPTIONS(NSUInteger, RemoteEqualizerUses) {
    RemoteEqualizerUsesFrequency = 1 << 0,
    RemoteEqualizerUsesGain      = 1 << 1,
    RemoteEqualizerUsesWidth     = 1 << 2,
    RemoteEqualizerUsesResonance = 1 << 3
};

static NSString * const sDisabledFilterType = @"Disabled";

// Equalize 2 takes no notice of a move of less than 0.05 dB or 0.05 Hz. A value that near is
// reached by way of one this far from it, in the same units. Written in one turn of the run
// loop, the two are heard as the one glide.
static const double sDetour = 0.2;

// A value that was taken can read back a step or two of a float away from what was written.
static const AUValue sWrittenTolerance = 3e-7f;


// What a parameter that runs from 0 to 1 stands for: a gain in decibels, on a straight line, or
// a frequency in hertz, on one that has as many octaves to every step.
typedef struct {
    double low;
    double high;
    BOOL   isLogarithmic;
} RemoteEqualizerScale;


static RemoteEqualizerUses sGetUsesOfFilterType(NSString *name)
{
    static NSDictionary<NSString *, NSNumber *> *sMap = nil;
    static dispatch_once_t sOnceToken;

    dispatch_once(&sOnceToken, ^{
        sMap = @{
            @"Low shelf":  @( RemoteEqualizerUsesFrequency | RemoteEqualizerUsesGain | RemoteEqualizerUsesResonance ),
            @"Peak":       @( RemoteEqualizerUsesFrequency | RemoteEqualizerUsesGain | RemoteEqualizerUsesWidth ),
            @"High shelf": @( RemoteEqualizerUsesFrequency | RemoteEqualizerUsesGain | RemoteEqualizerUsesResonance ),
            @"Low cut":    @( RemoteEqualizerUsesFrequency | RemoteEqualizerUsesResonance ),
            @"Notch":      @( RemoteEqualizerUsesFrequency | RemoteEqualizerUsesWidth ),
            @"Band pass":  @( RemoteEqualizerUsesFrequency | RemoteEqualizerUsesWidth ),
            @"High cut":   @( RemoteEqualizerUsesFrequency | RemoteEqualizerUsesResonance ),
            @"Tilt":       @( RemoteEqualizerUsesFrequency | RemoteEqualizerUsesGain )
        };
    });

    // A kind of filter that is not known has nothing a phone may change but its switch.
    return [[sMap objectForKey:name] unsignedIntegerValue];
}


static double sGetValueAtFraction(RemoteEqualizerScale scale, double fraction)
{
    if (scale.isLogarithmic) return scale.low * pow(scale.high / scale.low, fraction);

    return scale.low + ((scale.high - scale.low) * fraction);
}


static double sGetFractionOfValue(RemoteEqualizerScale scale, double value)
{
    double fraction;

    if (scale.isLogarithmic) {
        fraction = (value > 0) ? (log(value / scale.low) / log(scale.high / scale.low)) : 0;
    } else {
        fraction = (value - scale.low) / (scale.high - scale.low);
    }

    return fmax(0.0, fmin(1.0, fraction));
}


// The number in a text such as "-7.2 dB" or "500.0 Hz", or NaN if that is not what it is.
static double sGetNumberFromText(NSString *text, NSString *unit)
{
    NSScanner *scanner = [NSScanner scannerWithString:text];
    double value = 0;

    if (![scanner scanDouble:&value]) return NAN;

    NSString *rest = [[text substringFromIndex:[scanner scanLocation]] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];

    return [rest isEqualToString:unit] ? value : NAN;
}


@interface RemoteEqualizerBand : NSObject
@property (nonatomic) NSInteger number;
@property (nonatomic) AUParameter *type;
@property (nonatomic) AUParameter *frequency;
@property (nonatomic) AUParameter *gain;
@property (nonatomic) AUParameter *width;
@property (nonatomic) AUParameter *slope;
@property (nonatomic) AUParameter *bypass;

// These two may be missing.
@property (nonatomic) AUParameter *resonance;
@property (nonatomic) AUParameter *channel;

// As they were when the bands in use were last listed.
@property (nonatomic) NSString *typeName;
@property (nonatomic) AUValue frequencyValue;
@end


@implementation RemoteEqualizerBand

- (NSString *) gainName
{
    return [NSString stringWithFormat:@"gain%ld", (long)_number];
}


- (NSString *) frequencyName
{
    return [NSString stringWithFormat:@"frequency%ld", (long)_number];
}


- (NSString *) switchName
{
    return [NSString stringWithFormat:@"bypass%ld", (long)_number];
}

@end


@implementation RemoteEqualizer {
    AudioUnit    _oldUnit;
    AUParameter *_master;
    NSArray<RemoteEqualizerBand *> *_bands;

    RemoteEqualizerScale _gainScale;
    RemoteEqualizerScale _frequencyScale;
}


+ (BOOL) knowsAudioUnit:(AUAudioUnit *)audioUnit
{
    if (!audioUnit) return NO;

    AudioComponentDescription description = [audioUnit componentDescription];

    return description.componentType         == kAudioUnitType_Effect &&
           description.componentSubType      == 'EQU2' &&
           description.componentManufacturer == 'ACON';
}


+ (instancetype) equalizerWithAudioUnit:(AUAudioUnit *)audioUnit
{
    if (![self knowsAudioUnit:audioUnit]) return nil;

    return [[self alloc] _initWithAudioUnit:audioUnit];
}


- (instancetype) _initWithAudioUnit:(AUAudioUnit *)audioUnit
{
    if ((self = [super init])) {
        _audioUnit = audioUnit;

        if ([audioUnit isKindOfClass:[AUAudioUnitV2Bridge class]]) {
            _oldUnit = [(AUAudioUnitV2Bridge *)audioUnit audioUnit];
        }

        NSMutableDictionary<NSString *, AUParameter *> *parameters = [NSMutableDictionary dictionary];

        for (AUParameter *parameter in [[audioUnit parameterTree] allParameters]) {
            NSString *name = [parameter displayName];
            if (name) [parameters setObject:parameter forKey:name];
        }

        NSMutableArray<RemoteEqualizerBand *> *bands = [NSMutableArray array];
        BOOL isAsExpected = YES;

        for (NSInteger number = 1; number <= 64; number++) {
            AUParameter *(^find)(NSString *) = ^(NSString *kind) {
                return [parameters objectForKey:[NSString stringWithFormat:@"%@ %ld", kind, (long)number]];
            };

            RemoteEqualizerBand *band = [[RemoteEqualizerBand alloc] init];

            [band setNumber:number];
            [band setType:find(@"Filter type")];
            [band setFrequency:find(@"Frequency")];
            [band setGain:find(@"Gain")];
            [band setWidth:find(@"Band width")];
            [band setSlope:find(@"Slope")];
            [band setBypass:find(@"Bypass")];
            [band setResonance:find(@"Resonance")];
            [band setChannel:find(@"Channel mode")];

            if (![band type]) break;

            if (![band frequency] || ![band gain] || ![band width] || ![band slope] || ![band bypass]) {
                isAsExpected = NO;
                break;
            }

            [bands addObject:band];
        }

        _bands  = bands;
        _master = [parameters objectForKey:@"Master gain"];

        if (!isAsExpected || !_master || ![bands count] || ![self _readScales]) {
            self = nil;
            return nil;
        }
    }

    return self;
}


#pragma mark - Private Methods

// The plug-in's own value. The AUParameter's is the host's copy of it.
- (AUValue) _valueOfParameter:(AUParameter *)parameter
{
    if (_oldUnit) {
        AudioUnitParameterValue value = 0;

        if (AudioUnitGetParameter(_oldUnit, (AudioUnitParameterID)[parameter address], kAudioUnitScope_Global, 0, &value) == noErr) {
            return value;
        }
    }

    return [parameter value];
}


// Equalize 2 crashes when it is asked for the text of a value without being handed one.
- (NSString *) _textOfParameter:(AUParameter *)parameter value:(AUValue)value
{
    NSString *text = [parameter stringFromValue:&value];
    return text ? text : @"";
}


- (NSString *) _textOfParameter:(AUParameter *)parameter
{
    return [self _textOfParameter:parameter value:[self _valueOfParameter:parameter]];
}


// For a parameter that is one of a list of choices: the one it is on.
- (NSString *) _choiceOfParameter:(AUParameter *)parameter
{
    NSArray<NSString *> *strings = [parameter valueStrings];
    AUValue value = [self _valueOfParameter:parameter];

    if (!isfinite(value)) return nil;

    NSInteger index = (NSInteger)lroundf(value);

    return (index >= 0 && index < (NSInteger)[strings count]) ? [strings objectAtIndex:index] : nil;
}


// The scale all of these parameters are on, going by the plug-in's own text for them. NO if
// they are not all on the same one, or it does not run as it is expected to.
- (BOOL) _readScale: (RemoteEqualizerScale *) outScale
       ofParameters: (NSArray<AUParameter *> *) parameters
               unit: (NSString *) unit
        logarithmic: (BOOL) isLogarithmic
{
    RemoteEqualizerScale scale = { NAN, NAN, isLogarithmic };

    for (AUParameter *parameter in parameters) {
        if ([parameter minValue] != 0 || [parameter maxValue] != 1) return NO;

        double low  = sGetNumberFromText([self _textOfParameter:parameter value:0], unit);
        double high = sGetNumberFromText([self _textOfParameter:parameter value:1], unit);

        if (isnan(scale.low)) {
            scale.low  = low;
            scale.high = high;
        }

        if (!(low == scale.low && high == scale.high && (high - low) > 1)) return NO;
        if (isLogarithmic && low <= 0) return NO;

        // As near as a text with one decimal can say.
        for (int quarter = 1; quarter < 4; quarter++) {
            double fraction = quarter / 4.0;
            double shown    = sGetNumberFromText([self _textOfParameter:parameter value:(AUValue)fraction], unit);

            if (!(fabs(shown - sGetValueAtFraction(scale, fraction)) <= 0.051)) return NO;
        }
    }

    *outScale = scale;

    return YES;
}


- (BOOL) _readScales
{
    NSMutableArray<AUParameter *> *gains       = [NSMutableArray arrayWithObject:_master];
    NSMutableArray<AUParameter *> *frequencies = [NSMutableArray array];

    for (RemoteEqualizerBand *band in _bands) {
        [gains       addObject:[band gain]];
        [frequencies addObject:[band frequency]];
    }

    return [self _readScale:&_gainScale      ofParameters:gains       unit:@"dB" logarithmic:NO] &&
           [self _readScale:&_frequencyScale ofParameters:frequencies unit:@"Hz" logarithmic:YES];
}


// The bands that are switched to some kind of filter, from the lowest frequency up, which is
// the order their handles stand in across the plug-in's own window.
- (NSArray<RemoteEqualizerBand *> *) _bandsInUse
{
    NSMutableArray<RemoteEqualizerBand *> *result = [NSMutableArray array];

    for (RemoteEqualizerBand *band in _bands) {
        NSString *typeName = [self _choiceOfParameter:[band type]];
        if (!typeName || [typeName isEqualToString:sDisabledFilterType]) continue;

        [band setTypeName:typeName];
        [band setFrequencyValue:[self _valueOfParameter:[band frequency]]];

        [result addObject:band];
    }

    [result sortUsingComparator:^NSComparisonResult(RemoteEqualizerBand *a, RemoteEqualizerBand *b) {
        if ([a frequencyValue] < [b frequencyValue]) return NSOrderedAscending;
        if ([a frequencyValue] > [b frequencyValue]) return NSOrderedDescending;

        return [@([a number]) compare:@([b number])];
    }];

    return result;
}


// Every setting a phone is being offered, by name, in three lots.
- (void) _getGains: (NSMutableDictionary<NSString *, AUParameter *> *) gains
       frequencies: (NSMutableDictionary<NSString *, AUParameter *> *) frequencies
          switches: (NSMutableDictionary<NSString *, AUParameter *> *) switches
           ofBands: (NSArray<RemoteEqualizerBand *> *) bands
{
    for (RemoteEqualizerBand *band in bands) {
        RemoteEqualizerUses uses = sGetUsesOfFilterType([band typeName]);

        if (uses & RemoteEqualizerUsesGain)      [gains       setObject:[band gain]      forKey:[band gainName]];
        if (uses & RemoteEqualizerUsesFrequency) [frequencies setObject:[band frequency] forKey:[band frequencyName]];

        [switches setObject:[band bypass] forKey:[band switchName]];
    }

    [gains setObject:_master forKey:sMasterName];
}


#pragma mark - Public Methods

- (NSDictionary *) dictionaryRepresentation
{
    NSArray<RemoteEqualizerBand *> *inUse = [self _bandsInUse];

    NSMutableDictionary<NSString *, AUParameter *> *gainParameters      = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, AUParameter *> *frequencyParameters = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, AUParameter *> *switchParameters    = [NSMutableDictionary dictionary];

    [self _getGains:gainParameters frequencies:frequencyParameters switches:switchParameters ofBands:inUse];

    NSMutableDictionary<NSString *, NSNumber *> *gains       = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *frequencies = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *switches    = [NSMutableDictionary dictionary];

    for (NSString *name in gainParameters) {
        double decibels = sGetValueAtFraction(_gainScale, [self _valueOfParameter:[gainParameters objectForKey:name]]);
        if (isfinite(decibels)) [gains setObject:@(decibels) forKey:name];
    }

    for (NSString *name in frequencyParameters) {
        double hertz = sGetValueAtFraction(_frequencyScale, [self _valueOfParameter:[frequencyParameters objectForKey:name]]);
        if (isfinite(hertz)) [frequencies setObject:@(hertz) forKey:name];
    }

    for (NSString *name in switchParameters) {
        BOOL isOff = [self _valueOfParameter:[switchParameters objectForKey:name]] >= 0.5;
        [switches setObject:(isOff ? @YES : @NO) forKey:name];
    }

    NSMutableArray<NSDictionary *> *bands = [NSMutableArray array];

    for (RemoteEqualizerBand *band in inUse) {
        RemoteEqualizerUses uses = sGetUsesOfFilterType([band typeName]);

        NSMutableArray<NSString *> *details = [NSMutableArray array];

        // Of a kind of filter that is not known the frequency is shown and not offered.
        if (!(uses & RemoteEqualizerUsesFrequency)) {
            [details addObject:[self _textOfParameter:[band frequency]]];
        }

        if (uses & RemoteEqualizerUsesWidth) {
            [details addObject:[self _textOfParameter:[band width]]];
        }

        [details addObject:[self _textOfParameter:[band slope]]];

        // Said only when there is some: mostly there is none.
        if ((uses & RemoteEqualizerUsesResonance) && [band resonance] && [self _valueOfParameter:[band resonance]] > 0.002) {
            [details addObject:[NSString stringWithFormat:@"resonance %@", [self _textOfParameter:[band resonance]]]];
        }

        // Likewise only when the band is not working on both channels alike.
        if ([band channel] && [self _valueOfParameter:[band channel]] >= 0.5) {
            NSString *channel = [self _choiceOfParameter:[band channel]];
            if (channel) [details addObject:channel];
        }

        NSMutableDictionary *dictionary = [NSMutableDictionary dictionary];

        [dictionary setObject:@([band number])  forKey:@"n"];
        [dictionary setObject:[band typeName]   forKey:@"type"];
        [dictionary setObject:details           forKey:@"details"];
        [dictionary setObject:[band switchName] forKey:@"switch"];

        if ([gains objectForKey:[band gainName]]) {
            [dictionary setObject:[band gainName] forKey:@"gain"];
        }

        if ([frequencies objectForKey:[band frequencyName]]) {
            [dictionary setObject:[band frequencyName] forKey:@"frequency"];
        }

        [bands addObject:dictionary];
    }

    NSMutableDictionary *result = [NSMutableDictionary dictionary];

    [result setObject:@"Equalize 2" forKey:@"name"];
    [result setObject:bands         forKey:@"bands"];
    [result setObject:gains         forKey:@"gains"];
    [result setObject:frequencies   forKey:@"frequencies"];
    [result setObject:switches      forKey:@"switches"];

    if ([gains objectForKey:sMasterName]) {
        [result setObject:sMasterName forKey:@"master"];
    }

    return result;
}


- (BOOL) setValues:(NSDictionary<NSString *, NSNumber *> *)values
{
    if (![values count]) return NO;

    NSMutableDictionary<NSString *, AUParameter *> *gains       = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, AUParameter *> *frequencies = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, AUParameter *> *switches    = [NSMutableDictionary dictionary];

    [self _getGains:gains frequencies:frequencies switches:switches ofBands:[self _bandsInUse]];

    // Worked out in full before anything is written, so that it is all of them or none.
    NSMutableArray<AUParameter *> *parameters = [NSMutableArray array];
    NSMutableArray<NSNumber *>    *numbers    = [NSMutableArray array];
    NSMutableArray<NSNumber *>    *detours    = [NSMutableArray array];

    for (NSString *name in values) {
        NSNumber *number = [values objectForKey:name];
        if (![number isKindOfClass:[NSNumber class]]) return NO;

        double wanted = [number doubleValue];
        if (!isfinite(wanted)) return NO;

        AUParameter *parameter = nil;
        AUValue value  = 0;
        AUValue detour = 0;

        // The detour is towards the middle of the scale, where there is always room for it.
        if ((parameter = [gains objectForKey:name])) {
            value  = (AUValue)sGetFractionOfValue(_gainScale, wanted);
            detour = (AUValue)sGetFractionOfValue(_gainScale, wanted + ((wanted > 0) ? -sDetour : sDetour));

        } else if ((parameter = [frequencies objectForKey:name])) {
            value  = (AUValue)sGetFractionOfValue(_frequencyScale, wanted);
            detour = (AUValue)sGetFractionOfValue(_frequencyScale, wanted + ((wanted > 1000) ? -sDetour : sDetour));

        } else if ((parameter = [switches objectForKey:name])) {
            value  = (wanted != 0) ? 1 : 0;
            detour = value;

        } else {
            return NO;
        }

        [parameters addObject:parameter];
        [numbers    addObject:@(value)];
        [detours    addObject:@(detour)];
    }

    for (NSUInteger i = 0; i < [parameters count]; i++) {
        AUParameter *parameter = [parameters objectAtIndex:i];
        AUValue value = [[numbers objectAtIndex:i] floatValue];

        // Only on a change: a write that changes nothing still reaches a plug-in that is playing.
        if ([self _valueOfParameter:parameter] == value) continue;

        [parameter setValue:value originator:NULL];

        if (fabsf([self _valueOfParameter:parameter] - value) > sWrittenTolerance) {
            [parameter setValue:[[detours objectAtIndex:i] floatValue] originator:NULL];
            [parameter setValue:value originator:NULL];
        }
    }

    return YES;
}


@end
