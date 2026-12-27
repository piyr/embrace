// Part of CloseEmbrace, a fork of Embrace by Ricci Adams
// MIT License (or) 1-clause BSD License

#import "RemoteControl.h"
#import "RemoteHTTPServer.h"

#import <os/lock.h>
#import <stdatomic.h>
#import <time.h>

static const NSTimeInterval sSampleInterval  = 1.0;

// The snapshot is only kept fresh while a phone is asking for it.
static const NSTimeInterval sClientQuietTime = 10.0;

// How long a change waits for the main thread. A modal alert or a stalled device call can
// hold the main thread for many seconds; a volume step that lands after that would be a
// change nobody is expecting any more, so it is dropped and the phone is told.
static const NSTimeInterval sMainThreadPatience = 1.5;

static const double sEpsilon = 1e-6;

// The equalizer's numbers have been through a float on their way here, and one that is
// written and read back can come back a few millionths of a decibel away. For a frequency this
// is octaves: a few thousandths of a hertz in the bass, and 0.6 Hz at 18 kHz, where nobody
// hears it either. Much less than this and half a dozen taps would drift out of it.
static const double sEqualizerEpsilon = 5e-5;

static NSString * const sKeyHeader = @"x-remote-key";


static CFTimeInterval sGetUptime(void)
{
    return (CFTimeInterval)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}


static NSString *sMakeIdentifier(void)
{
    uint8_t bytes[8];
    arc4random_buf(bytes, sizeof(bytes));

    NSMutableString *result = [NSMutableString string];
    for (size_t i = 0; i < sizeof(bytes); i++) {
        [result appendFormat:@"%02x", bytes[i]];
    }

    return result;
}


// NSJSONSerialization raises on a NaN or an infinity, so nothing unchecked goes into it.
static NSNumber *sGetNumber(double value)
{
    return isfinite(value) ? @(value) : @0;
}


// @(expression) boxes a comparison as an integer, and a BOOL as a char on Intel, either of
// which reaches the page as 0 or 1 instead of false or true.
static NSNumber *sGetBoolean(BOOL value)
{
    return value ? @YES : @NO;
}


static NSData *sGetJSONData(id object)
{
    if (!object || ![NSJSONSerialization isValidJSONObject:object]) return nil;

    @try {
        return [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
    } @catch (NSException *exception) {
        return nil;
    }
}


static NSDictionary<NSString *, NSString *> *sGetJSONHeaders(void)
{
    return @{ @"Content-Type": @"application/json" };
}


// Compares without stopping at the first difference, so that timing says nothing about
// how much of a guessed key was right.
static BOOL sIsEqualKey(NSString *a, NSString *b)
{
    NSData *dataA = [a dataUsingEncoding:NSUTF8StringEncoding];
    NSData *dataB = [b dataUsingEncoding:NSUTF8StringEncoding];

    if (![dataA length] || [dataA length] != [dataB length]) return NO;

    const uint8_t *bytesA = [dataA bytes];
    const uint8_t *bytesB = [dataB bytes];

    uint8_t difference = 0;
    for (NSUInteger i = 0; i < [dataA length]; i++) {
        difference |= (bytesA[i] ^ bytesB[i]);
    }

    return difference == 0;
}


static NSString *sGetNameForKind(RemoteControlKind kind)
{
    switch (kind) {
    case RemoteControlKindVolume: return @"volume";
    case RemoteControlKindRate:   return @"rate";
    case RemoteControlKindOrder:  return @"order";
    case RemoteControlKindMarks:  return @"marks";
    }

    return @"";
}


// A short name for an order of tracks, so that a request can say which order it was made
// against without sending the whole list back. FNV-1a over the identifiers.
static NSString *sGetOrderKey(NSArray<NSString *> *order)
{
    uint64_t hash = 14695981039346656037ULL;

    for (NSString *identifier in order) {
        for (const char *c = [identifier UTF8String]; c && *c; c++) {
            hash ^= (uint8_t)*c;
            hash *= 1099511628211ULL;
        }

        // Between identifiers, so that "ab","c" and "a","bc" differ.
        hash ^= 0xFF;
        hash *= 1099511628211ULL;
    }

    return [NSString stringWithFormat:@"%016llx", hash];
}


// A list of identifiers from a request, or nil if it is not one.
static NSArray<NSString *> *sGetIdentifiers(id value)
{
    if (![value isKindOfClass:[NSArray class]]) return nil;
    if (![value count] || [value count] > 500)  return nil;

    for (id identifier in value) {
        if (![identifier isKindOfClass:[NSString class]]) return nil;
    }

    // The same track twice is not a run of tracks.
    return ([[NSSet setWithArray:value] count] == [value count]) ? value : nil;
}


// A name for how every track in the list is marked, whatever order they are in.
static NSString *sGetMarksKey(NSDictionary<NSString *, NSNumber *> *statuses)
{
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:[statuses count]];

    for (NSString *identifier in [[statuses allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        [parts addObject:[NSString stringWithFormat:@"%@=%@", identifier, [statuses objectForKey:identifier]]];
    }

    return sGetOrderKey(parts);
}


// The equalizer's settings come from the host in three lots.
static NSString * const sEqualizerGains       = @"gains";
static NSString * const sEqualizerFrequencies = @"frequencies";
static NSString * const sEqualizerSwitches    = @"switches";


// One lot of the equalizer's settings, or nil if the host gave none.
static NSDictionary *sGetEqualizerSettings(NSDictionary *equalizer, NSString *lot)
{
    id settings = [equalizer objectForKey:lot];
    return [settings isKindOfClass:[NSDictionary class]] ? settings : nil;
}


static BOOL sIsInEqualizerLot(NSDictionary *equalizer, NSString *lot, NSString *name)
{
    return [[sGetEqualizerSettings(equalizer, lot) objectForKey:name] isKindOfClass:[NSNumber class]];
}


// true or false and nothing else: a 1 from a page is a mistake somewhere, not a yes.
static BOOL sIsBoolean(id value)
{
    return (value == (__bridge id)kCFBooleanTrue) || (value == (__bridge id)kCFBooleanFalse);
}


// A change to the set list, with what taking it back needs. A step of the volume, the speed or
// the equalizer leaves none: a step the other way is what takes that back.
@interface RemoteControlChange : NSObject
@property (nonatomic) RemoteControlKind kind;

// No two changes have the same one.
@property (nonatomic) NSUInteger number;

// A move: the run of tracks that moved, the track it sat in front of (nil for the end of the
// list), and the names of the two orders. Putting the run back in front of fromBefore while the
// list is in the order keyAfter names restores keyBefore exactly.
//
// A change of marks: the tracks, whether they were marked as played, the names of the marks of the
// whole list before and after, and the name of the order the list was in. The app marks a track
// only where the played ones end, so whether it will do it again is a matter of the order.
@property (nonatomic) NSArray<NSString *> *tracks;
@property (nonatomic) NSString *fromBefore;
@property (nonatomic) NSString *keyBefore;
@property (nonatomic) NSString *keyAfter;
@property (nonatomic) BOOL played;
@property (nonatomic) NSString *orderKey;

// The tracks whose marks decide whether the change can still be taken back, with how each was
// marked before the change and after it. For a move the two are the same.
@property (nonatomic) NSArray<NSString *> *watched;
@property (nonatomic) NSArray<NSNumber *> *fromStatuses;
@property (nonatomic) NSArray<NSNumber *> *toStatuses;
@end


@implementation RemoteControlChange
@end


// A change is wanted by two parties: the main thread, to carry it out, and a timer, to give
// up on it. Whoever claims the ticket first is the only one that acts.
@interface RemoteControlTicket : NSObject
- (BOOL) claim;
@end


@implementation RemoteControlTicket {
    atomic_bool _claimed;
}

- (BOOL) claim
{
    return !atomic_exchange(&_claimed, true);
}

@end


@interface RemoteControl () <RemoteHTTPServerDelegate>
@end


@implementation RemoteControl {
    __weak id<RemoteControlHost> _host;
    RemoteControlLimits _limits;

    dispatch_queue_t  _queue;
    RemoteHTTPServer *_server;
    NSTimer          *_timer;

    // Main thread only

    BOOL      _listening;
    NSString *_errorString;

    NSString      *_sessionID;
    CFTimeInterval _sessionExpires;

    // _base is where the current unlock found each value; _last is where this object last
    // saw it. A value that is no longer at _last was moved by something else.
    double    _base[RemoteControlKindCount];
    double    _last[RemoteControlKindCount];
    NSString *_rateContext;

    // The last step of each value and setting, by name: where it started and where it ended.
    NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *_lastSteps;

    // What Undo can take back, oldest first.
    NSMutableArray<RemoteControlChange *> *_history;
    NSUInteger _lastNumber;

    // The equalizer's settings by name, as _base and _last are for the volume and the speed,
    // which of them are frequencies, and the bands a phone has switched off that are still off.
    NSMutableDictionary<NSString *, NSNumber *> *_equalizerBase;
    NSMutableDictionary<NSString *, NSNumber *> *_equalizerLast;
    NSSet<NSString *> *_equalizerFrequencies;
    NSMutableSet<NSString *> *_equalizerOff;

    NSData    *_sampledTracksJSON;
    NSUInteger _sampledTracksRevision;
    uint64_t   _sampleSerial;
    BOOL       _didLogUnusableState;

    // Guarded by _lock

    os_unfair_lock _lock;
    NSData        *_statusJSON;
    NSData        *_tracksJSON;
    NSUInteger     _tracksRevision;
    CFTimeInterval _statusTime;
    CFTimeInterval _lastRequestTime;
    CFTimeInterval _lastRefusalLogTime;
    NSDate        *_lastContactDate;
}


- (instancetype) initWithHost:(id<RemoteControlHost>)host limits:(RemoteControlLimits)limits
{
    if ((self = [super init])) {
        _host    = host;
        _limits  = limits;
        _lock    = OS_UNFAIR_LOCK_INIT;
        _history = [NSMutableArray array];

        _lastSteps = [NSMutableDictionary dictionary];

        _equalizerBase = [NSMutableDictionary dictionary];
        _equalizerLast = [NSMutableDictionary dictionary];
        _equalizerOff  = [NSMutableSet set];

        // Starts somewhere new on every launch, so a page left open across a relaunch never
        // mistakes its old list for the current one.
        _sampledTracksRevision = (NSUInteger)(time(NULL) & 0x3FFFFFFF);

        // Likewise ahead of anything an earlier launch can have handed out.
        _sampleSerial = (uint64_t)time(NULL) * 16;

        dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _queue = dispatch_queue_create("embrace.remote", attributes);
    }

    return self;
}


- (void) dealloc
{
    [_timer invalidate];
    [_server stop];
}


#pragma mark - Lifecycle

- (void) startOnPort:(uint16_t)port
{
    if (!_server) {
        _server = [[RemoteHTTPServer alloc] initWithQueue:_queue];
        [_server setDelegate:self];
    }

    [_server startOnPort:port];

    if (!_timer) {
        __weak RemoteControl *weakSelf = self;

        _timer = [NSTimer timerWithTimeInterval:sSampleInterval repeats:YES block:^(NSTimer *timer) {
            [weakSelf _tick];
        }];

        [_timer setTolerance:0.1];

        // Common modes, so the snapshot stays fresh under a menu, a drag or a modal alert.
        [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];

        id<RemoteControlHost> host = _host;
        _last[RemoteControlKindVolume] = [host remoteControlVolume];
        _last[RemoteControlKindRate]   = [host remoteControlPlaybackRate];
        _rateContext  = [host remoteControlPlaybackRateContext];
    }

    [self _sample];
}


- (void) stop
{
    [_server stop];

    [_timer invalidate];
    _timer = nil;

    [self _endSessionWithReason:@"the remote was turned off"];
    [_history removeAllObjects];
    [_lastSteps removeAllObjects];
    [_equalizerOff removeAllObjects];

    os_unfair_lock_lock(&_lock);
    _statusJSON = nil;
    _tracksJSON = nil;
    _lastRequestTime = 0;
    os_unfair_lock_unlock(&_lock);
}


- (void) _log:(NSString *)format, ... NS_FORMAT_FUNCTION(1,2)
{
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);

    id<RemoteControlHost> host = _host;

    if ([host respondsToSelector:@selector(remoteControl:didLogMessage:)]) {
        [host remoteControl:self didLogMessage:message];
    }
}


- (void) _notifyHost
{
    id<RemoteControlHost> host = _host;

    if ([host respondsToSelector:@selector(remoteControlDidUpdate:)]) {
        [host remoteControlDidUpdate:self];
    }
}


#pragma mark - Values

- (double) _valueOfKind:(RemoteControlKind)kind
{
    id<RemoteControlHost> host = _host;
    return (kind == RemoteControlKindVolume) ? [host remoteControlVolume] : [host remoteControlPlaybackRate];
}


- (void) _setValue:(double)value ofKind:(RemoteControlKind)kind
{
    id<RemoteControlHost> host = _host;

    if (kind == RemoteControlKindVolume) {
        [host remoteControlSetVolume:value];
    } else {
        [host remoteControlSetPlaybackRate:value];
    }
}


- (NSString *) _stringForValue:(double)value ofKind:(RemoteControlKind)kind
{
    if (kind == RemoteControlKindVolume) {
        return [NSString stringWithFormat:@"%.1f%%", value * 100.0];
    } else {
        return [NSString stringWithFormat:@"%+.1f%%", (value - 1.0) * 100.0];
    }
}


- (void) _getRangeOfKind:(RemoteControlKind)kind low:(double *)outLow high:(double *)outHigh
{
    double base = _base[kind];
    double low, high;

    if (kind == RemoteControlKindVolume) {
        // One that was found under the floor can be lowered to where it was found, until it has
        // been above it (-_stepKind:direction:expecting:).
        low  = fmin(base, _limits.volumeFloor);
        high = 1.0;

    } else {
        low  = fmax(base - _limits.rateSpan, _limits.rateMinimum);
        high = fmin(base + _limits.rateSpan, _limits.rateMaximum);
    }

    *outLow  = low;
    *outHigh = high;
}


// Notices that something other than a phone has moved a value. From then on that value is
// the one to measure from.
//
- (void) _reconcileKind:(RemoteControlKind)kind value:(double)value context:(NSString *)context
{
    BOOL moved = fabs(value - _last[kind]) > sEpsilon;

    if (kind == RemoteControlKindRate) {
        BOOL sameContext = (context == _rateContext) || [context isEqualToString:_rateContext];
        if (!sameContext) moved = YES;

        _rateContext = context;
    }

    if (moved) {
        _base[kind] = value;
        _last[kind] = value;

        // Nor is there a step to take back any more.
        [_lastSteps removeObjectForKey:sGetNameForKind(kind)];
    }
}


- (void) _reconcileValues
{
    id<RemoteControlHost> host = _host;

    // A fade passes through many values and ends where it began. Nobody has put the volume at any
    // of them, so none is one to measure from.
    if (![host remoteControlIsVolumeBusy]) {
        [self _reconcileKind:RemoteControlKindVolume value:[host remoteControlVolume] context:nil];
    }

    [self _reconcileKind: RemoteControlKindRate
                   value: [host remoteControlPlaybackRate]
                 context: [host remoteControlPlaybackRateContext]];
}


// Where a step from `value` ends, or nil if it has no room. `whole` is where a whole one would.
// The last step before the end of the range may be a short one, so that the end itself can be
// reached. What takes a step back is a step the other way, so that one goes to where the step
// before it started, which from the end of a range may be less than a whole step away.
//
- (NSNumber *) _endOfStepOf: (NSString *) name
                       from: (double) value
                      whole: (double) whole
                        low: (double) low
                       high: (double) high
                    epsilon: (double) epsilon
{
    BOOL   isUp = (whole > value);
    double end  = whole;

    NSArray<NSNumber *> *lastStep = [_lastSteps objectForKey:name];

    if (lastStep && fabs(value - [[lastStep lastObject] doubleValue]) <= epsilon) {
        double start = [[lastStep firstObject] doubleValue];
        if ((start > value) == isUp) end = start;
    }

    if (isUp  && end > high) end = high;
    if (!isUp && end < low)  end = low;

    BOOL hasRoom = isUp ? (end > value + epsilon) : (end < value - epsilon);

    return hasRoom ? @(end) : nil;
}


- (NSArray<NSString *> *) _orderOfTracks:(NSArray *)tracks
{
    NSMutableArray *order = [NSMutableArray arrayWithCapacity:[tracks count]];

    for (id track in tracks) {
        id identifier = [track isKindOfClass:[NSDictionary class]] ? [track objectForKey:@"id"] : nil;
        if ([identifier isKindOfClass:[NSString class]]) [order addObject:identifier];
    }

    return order;
}


// How each track is marked, by identifier.
- (NSDictionary<NSString *, NSNumber *> *) _statusesOfTracks:(NSArray *)tracks
{
    NSMutableDictionary *statuses = [NSMutableDictionary dictionaryWithCapacity:[tracks count]];

    for (id track in tracks) {
        if (![track isKindOfClass:[NSDictionary class]]) continue;

        id identifier = [track objectForKey:@"id"];
        id status     = [track objectForKey:@"status"];

        if ([identifier isKindOfClass:[NSString class]] && [status isKindOfClass:[NSNumber class]]) {
            [statuses setObject:status forKey:identifier];
        }
    }

    return statuses;
}


// A change to the list can be taken back only while the list is as that change left it, and
// only once every later one has been taken back. So they are followed back from the newest: a
// move has to have left the order the move after it found, a mark the marks the mark after it
// found, and the tracks each depends on have to be marked as it left them. One that does not
// fit goes. That is how tracks added, removed, rearranged or marked on the Mac, and tracks that
// have started to play, end what a phone can undo. A move under a mark outlives that mark: it is
// judged by the order, which a mark leaves alone.
//
- (void) _reconcileListWithTracks:(NSArray *)tracks
{
    if (![_history count]) return;

    id<RemoteControlHost> host = _host;

    // As things are, and then as they would be with the changes taken back that have been looked
    // at so far.
    NSMutableDictionary<NSString *, NSNumber *> *statuses = [[self _statusesOfTracks:tracks] mutableCopy];
    NSString *orderKey = sGetOrderKey([self _orderOfTracks:tracks]);
    NSString *marksKey = sGetMarksKey(statuses);

    // The app marks tracks only at a standstill, so a mark stands once anything plays.
    BOOL isPlaying = ([host remoteControlTrackToStop] != nil);

    NSMutableIndexSet *indexes = [NSMutableIndexSet indexSet];

    for (NSInteger i = (NSInteger)[_history count] - 1; i >= 0; i--) {
        RemoteControlChange *change = [_history objectAtIndex:i];
        NSArray<NSString *> *watched = [change watched];

        BOOL isMove = ([change kind] == RemoteControlKindOrder);
        BOOL fits;

        if (isMove) {
            fits = [[change keyAfter] isEqualToString:orderKey];
        } else {
            fits = !isPlaying && [[change orderKey] isEqualToString:orderKey] && [[change keyAfter] isEqualToString:marksKey];
        }

        for (NSUInteger j = 0; fits && j < [watched count]; j++) {
            fits = [[statuses objectForKey:[watched objectAtIndex:j]] isEqual:[[change toStatuses] objectAtIndex:j]];
        }

        if (!fits) {
            [indexes addIndex:(NSUInteger)i];
            continue;
        }

        if (isMove) {
            orderKey = [change keyBefore];
        } else {
            marksKey = [change keyBefore];
        }

        for (NSUInteger j = 0; j < [watched count]; j++) {
            [statuses setObject:[[change fromStatuses] objectAtIndex:j] forKey:[watched objectAtIndex:j]];
        }
    }

    [_history removeObjectsAtIndexes:indexes];
}


- (void) _recordChange:(RemoteControlChange *)change
{
    // It is taken back with the list as it now is, or not at all. If the app would not do that,
    // there is no way back past this one, and no use in remembering it or any before it.
    if (![self _appAllowsTakingBack:change]) {
        [_history removeAllObjects];
        return;
    }

    [change setNumber:++_lastNumber];
    [_history addObject:change];

    while ([_history count] > _limits.changesKept) [_history removeObjectAtIndex:0];
}


#pragma mark - Equalizer

// The settings of the equalizer a phone may change, all alike: each as a number on the scale
// it is stepped on. That is decibels for a gain and octaves for a frequency, so that a step is
// an addition for both. A switch is 1 for a band that is off and 0 for one that is on.
- (NSDictionary<NSString *, NSNumber *> *) _valuesOfEqualizer:(NSDictionary *)equalizer
{
    NSMutableDictionary<NSString *, NSNumber *> *values = [NSMutableDictionary dictionary];

    void (^add)(NSString *, double (^)(NSNumber *)) = ^(NSString *lot, double (^count)(NSNumber *)) {
        NSDictionary *settings = sGetEqualizerSettings(equalizer, lot);

        for (id name in settings) {
            id number = [settings objectForKey:name];
            if (![name isKindOfClass:[NSString class]] || ![number isKindOfClass:[NSNumber class]]) continue;

            double value = count(number);
            if (isfinite(value)) [values setObject:@(value) forKey:name];
        }
    };

    add(sEqualizerGains,       ^(NSNumber *decibels) { return [decibels doubleValue]; });
    add(sEqualizerFrequencies, ^(NSNumber *hertz)    { return log2([hertz doubleValue]); });
    add(sEqualizerSwitches,    ^(NSNumber *isOff)    { return [isOff boolValue] ? 1.0 : 0.0; });

    return values;
}


// The same number as the host and the page know it, which for a frequency is hertz.
- (double) _plainValue:(double)value ofEqualizerSetting:(NSString *)name
{
    return [_equalizerFrequencies containsObject:name] ? exp2(value) : value;
}


- (NSDictionary<NSString *, NSNumber *> *) _plainEqualizerValues:(NSDictionary<NSString *, NSNumber *> *)values
{
    NSMutableDictionary<NSString *, NSNumber *> *result = [NSMutableDictionary dictionaryWithCapacity:[values count]];

    for (NSString *name in values) {
        double value = [[values objectForKey:name] doubleValue];
        [result setObject:sGetNumber([self _plainValue:value ofEqualizerSetting:name]) forKey:name];
    }

    return result;
}


// How far the steps of this unlock can take a gain or a frequency: a span around where the
// unlock found it, inside the limits.
- (void) _getRangeOfEqualizerSetting:(NSString *)name value:(double)value low:(double *)outLow high:(double *)outHigh
{
    BOOL isFrequency = [_equalizerFrequencies containsObject:name];

    double lowest  = isFrequency ? log2(_limits.equalizerLowestFrequency)  : -_limits.equalizerLimitDecibels;
    double highest = isFrequency ? log2(_limits.equalizerHighestFrequency) :  _limits.equalizerLimitDecibels;
    double span    = isFrequency ? _limits.equalizerSpanOctaves            :  _limits.equalizerSpanDecibels;

    NSNumber *number = [_equalizerBase objectForKey:name];
    double base = number ? [number doubleValue] : value;

    double low  = fmax(base - span, lowest);
    double high = fmin(base + span, highest);

    // One the Mac has put beyond a limit can be brought back towards it, never further.
    if (low  > base) low  = base;
    if (high < base) high = base;

    *outLow  = low;
    *outHigh = high;
}


// Notices what something other than a phone has done to the equalizer. A setting that is not
// where a phone left it is measured from where it now is, as the speed would be.
//
- (void) _reconcileEqualizer:(NSDictionary *)equalizer
{
    NSDictionary<NSString *, NSNumber *> *values = [self _valuesOfEqualizer:equalizer];

    _equalizerFrequencies = [NSSet setWithArray:[sGetEqualizerSettings(equalizer, sEqualizerFrequencies) allKeys] ?: @[ ]];

    for (NSString *name in values) {
        NSNumber *value = [values objectForKey:name];
        NSNumber *last  = [_equalizerLast objectForKey:name];

        if (!last || fabs([value doubleValue] - [last doubleValue]) > sEqualizerEpsilon) {
            [_equalizerBase setObject:value forKey:name];
            [_lastSteps removeObjectForKey:name];
        }
    }

    // Settings that have gone are forgotten: a band switched to no filter, or the plug-in
    // taken out of the chain.
    for (NSString *name in [_equalizerBase allKeys]) {
        if (![values objectForKey:name]) [_equalizerBase removeObjectForKey:name];
    }

    [_equalizerLast setDictionary:values];

    // A band a phone switched off is the phone's to switch back on only while it stays off.
    for (NSString *name in [_equalizerOff allObjects]) {
        if ([[values objectForKey:name] doubleValue] != 1.0) [_equalizerOff removeObject:name];
    }
}


// Writes these settings of the equalizer and returns the names of those that are now somewhere
// else: none of them if the host would not write them, or if nothing came of it. Only after
// -_reconcileEqualizer:, which notes where each setting is and which are frequencies.
- (NSArray<NSString *> *) _writeEqualizerValues:(NSDictionary<NSString *, NSNumber *> *)values
{
    id<RemoteControlHost> host = _host;

    if (![host remoteControlSetEqualizerValues:[self _plainEqualizerValues:values]]) return @[ ];

    NSDictionary<NSString *, NSNumber *> *after = [self _valuesOfEqualizer:[host remoteControlEqualizer]];
    NSMutableArray<NSString *> *changed = [NSMutableArray array];

    for (NSString *name in [[values allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        NSNumber *from = [_equalizerLast objectForKey:name];
        NSNumber *to   = [after objectForKey:name];

        if (!from || !to || fabs([to doubleValue] - [from doubleValue]) <= sEqualizerEpsilon) continue;

        [_equalizerLast setObject:to forKey:name];
        [changed addObject:name];
    }

    return changed;
}


#pragma mark - Session

- (void) _endSessionWithReason:(NSString *)reason
{
    if (!_sessionID) return;

    _sessionID = nil;

    [self _log:@"locked: %@", reason];
    [self _notifyHost];
}


- (void) _expireSessionIfNeeded
{
    if (_sessionID && sGetUptime() >= _sessionExpires) {
        [self _endSessionWithReason:@"the unlock ran out"];
    }
}


- (BOOL) _isLiveSession:(NSString *)sessionID
{
    [self _expireSessionIfNeeded];

    return _sessionID && sessionID && [_sessionID isEqualToString:sessionID];
}


- (void) _unlock
{
    id<RemoteControlHost> host = _host;

    [self _reconcileValues];

    for (NSInteger kind = 0; kind < RemoteControlKindCount; kind++) {
        // A volume that is on the move is where nobody has put it. A fade ends where it was last
        // seen, so that is what counts as found; if it ends anywhere else, that is the Mac's
        // doing, and is noticed once it is at rest.
        BOOL isMoving = (kind == RemoteControlKindVolume) && [host remoteControlIsVolumeBusy];
        if (!isMoving) _last[kind] = [self _valueOfKind:kind];

        _base[kind] = _last[kind];
    }

    [self _reconcileEqualizer:[host remoteControlEqualizer]];
    [_equalizerBase setDictionary:_equalizerLast];

    BOOL wasUnlocked = (_sessionID != nil);

    _sessionID      = sMakeIdentifier();
    _sessionExpires = sGetUptime() + _limits.unlockDuration;

    [self _log:@"unlocked, volume %@, speed %@",
        [self _stringForValue:_base[RemoteControlKindVolume] ofKind:RemoteControlKindVolume],
        [self _stringForValue:_base[RemoteControlKindRate]   ofKind:RemoteControlKindRate]];

    if (!wasUnlocked) [self _notifyHost];
}


#pragma mark - Changes

// Each of these returns nil when it made a change and otherwise the reason it did not, as
// the short word the page knows it by.

- (NSString *) _refusalForChangingKind:(RemoteControlKind)kind
{
    id<RemoteControlHost> host = _host;
    if (!host) return @"unavailable";

    switch (kind) {
    case RemoteControlKindVolume:
        if ([host remoteControlIsVolumeBusy]) return @"busy";
        break;

    case RemoteControlKindRate:
        if (![host remoteControlPlaybackRateContext]) return @"unavailable";
        break;

    case RemoteControlKindOrder:
        if ([host remoteControlIsOrderBusy]) return @"busy";
        break;

    case RemoteControlKindMarks:
        // The app marks tracks only while nothing is playing.
        if ([host remoteControlTrackToStop]) return @"playing";
        break;
    }

    return nil;
}


- (NSString *) _stepKind:(RemoteControlKind)kind direction:(NSInteger)direction expecting:(double)expected
{
    NSString *refusal = [self _refusalForChangingKind:kind];
    if (refusal) return refusal;

    double value = [self _valueOfKind:kind];
    if (!isfinite(value)) return @"unavailable";

    // The page acted on a value that is no longer the current one: a tap sent twice, or a
    // change made on the Mac since the page last heard from it.
    if (fabs(value - expected) > sEpsilon) return @"stale";

    [self _reconcileValues];

    double whole = value + (direction * ((kind == RemoteControlKindVolume) ? _limits.volumeStep : _limits.rateStep));

    double low, high;
    [self _getRangeOfKind:kind low:&low high:&high];

    NSString *name = sGetNameForKind(kind);

    NSNumber *target = [self _endOfStepOf:name from:value whole:whole low:low high:high epsilon:sEpsilon];
    if (!target) return @"limit";

    [self _setValue:[target doubleValue] ofKind:kind];

    // The app has limits of its own, so what was asked for is not always what was set.
    double actual = [self _valueOfKind:kind];
    if (fabs(actual - value) <= sEpsilon) return @"limit";

    _last[kind] = actual;

    // From here on the floor holds for this volume too, wherever it was found.
    if ((kind == RemoteControlKindVolume) && (actual > _limits.volumeFloor + sEpsilon)) _base[kind] = actual;

    [_lastSteps setObject:@[ @(value), @(actual) ] forKey:name];

    [self _log:@"%@ %@ -> %@", name, [self _stringForValue:value ofKind:kind], [self _stringForValue:actual ofKind:kind]];

    return nil;
}


// One step of one gain or one frequency of the equalizer, as a step of the speed is: only
// from the value the page was showing, and only inside the span of this unlock.
//
- (NSString *) _stepEqualizerSetting:(NSString *)name direction:(NSInteger)direction expecting:(double)plainExpected
{
    id<RemoteControlHost> host = _host;

    NSDictionary *equalizer = [host remoteControlEqualizer];
    if (!equalizer) return @"unavailable";

    // A switch is not stepped. A setting the equalizer does not have is one the page was
    // showing from before the equalizer changed.
    BOOL isFrequency = sIsInEqualizerLot(equalizer, sEqualizerFrequencies, name);
    if (!isFrequency && !sIsInEqualizerLot(equalizer, sEqualizerGains, name)) return @"stale";

    NSNumber *number = [[self _valuesOfEqualizer:equalizer] objectForKey:name];
    if (!number) return @"unavailable";

    double value    = [number doubleValue];
    double expected = isFrequency ? log2(plainExpected) : plainExpected;

    // The other way round it would let through a frequency below zero, which is no number here.
    if (!(fabs(value - expected) <= sEqualizerEpsilon)) return @"stale";

    [self _reconcileEqualizer:equalizer];

    double whole = value + (direction * (isFrequency ? _limits.equalizerStepOctaves : _limits.equalizerStepDecibels));
    double low, high;

    [self _getRangeOfEqualizerSetting:name value:value low:&low high:&high];

    NSNumber *target = [self _endOfStepOf:name from:value whole:whole low:low high:high epsilon:sEqualizerEpsilon];
    if (!target) return @"limit";

    if (![[self _writeEqualizerValues:@{ name: target }] count]) return @"refused";

    double actual = [[_equalizerLast objectForKey:name] doubleValue];

    [_lastSteps setObject:@[ @(value), @(actual) ] forKey:name];

    if (isFrequency) {
        [self _log:@"equalizer %@ %.1f Hz -> %.1f Hz", name, exp2(value), exp2(actual)];
    } else {
        // Adding nought makes a zero that has come out as minus nothing a plain one.
        [self _log:@"equalizer %@ %+.1f dB -> %+.1f dB", name, (round(value * 10) / 10) + 0.0, (round(actual * 10) / 10) + 0.0];
    }

    return nil;
}


// Bands of the equalizer switched off or on together, each with its own switch. That is how
// the equalizer is bypassed from a phone: the switch for the whole unit is the engine's, and
// is not one to flip while a track plays.
//
- (NSString *) _switchEqualizerBands:(NSArray<NSString *> *)names off:(BOOL)off expecting:(NSArray<NSNumber *> *)expected
{
    id<RemoteControlHost> host = _host;

    NSDictionary *equalizer = [host remoteControlEqualizer];
    if (!equalizer) return @"unavailable";

    NSDictionary<NSString *, NSNumber *> *before = [self _valuesOfEqualizer:equalizer];

    // The page was showing these bands some other way, or they are no longer there.
    for (NSUInteger i = 0; i < [names count]; i++) {
        NSString *name = [names objectAtIndex:i];

        if (!sIsInEqualizerLot(equalizer, sEqualizerSwitches, name)) return @"stale";
        if (([[before objectForKey:name] doubleValue] != 0) != [[expected objectAtIndex:i] boolValue]) return @"stale";
    }

    [self _reconcileEqualizer:equalizer];

    NSMutableDictionary<NSString *, NSNumber *> *wanted = [NSMutableDictionary dictionary];

    for (NSString *name in names) {
        if (([[before objectForKey:name] doubleValue] != 0) == off) continue;
        [wanted setObject:(off ? @1.0 : @0.0) forKey:name];
    }

    if (![wanted count]) return @"same";

    NSArray<NSString *> *switched = [self _writeEqualizerValues:wanted];
    if (![switched count]) return @"refused";

    // These are the phone's to switch on again. One that is on drops out at the next look.
    if (off) [_equalizerOff addObjectsFromArray:switched];

    [self _log:@"equalizer: switched %@ %s", [switched componentsJoinedByString:@", "], off ? "off" : "on"];

    return nil;
}


// A move can be taken back while the tracks that moved, and the one they are to go back in
// front of, are still marked as they are now. For the app that means none of them has
// started. This notes how they are marked.
- (void) _watchTracksOfMove:(RemoteControlChange *)change withTracks:(NSArray *)tracks
{
    NSDictionary *statuses = [self _statusesOfTracks:tracks];

    NSMutableArray<NSString *> *watched = [[change tracks] mutableCopy];
    if ([change fromBefore]) [watched addObject:[change fromBefore]];

    NSMutableArray<NSNumber *> *values = [NSMutableArray arrayWithCapacity:[watched count]];

    for (NSString *identifier in watched) {
        NSNumber *status = [statuses objectForKey:identifier];
        [values addObject:(status ? status : @(-1))];
    }

    [change setWatched:watched];
    [change setFromStatuses:values];
    [change setToStatuses:values];
}


- (NSString *) _moveTracks:(NSArray<NSString *> *)tracks before:(NSString *)before expecting:(NSString *)expectedKey
{
    NSString *refusal = [self _refusalForChangingKind:RemoteControlKindOrder];
    if (refusal) return refusal;

    id<RemoteControlHost> host = _host;

    NSArray *list = [host remoteControlTracks];
    NSArray<NSString *> *order = [self _orderOfTracks:list];
    NSString *key = sGetOrderKey(order);

    // The page was showing a list that is no longer the list.
    if (![expectedKey isEqualToString:key]) return @"stale";

    [self _reconcileListWithTracks:list];

    // A run: next to each other in the list, and given in the order they are in. That is
    // what lets one move put them back exactly.
    NSUInteger count = [tracks count];
    NSUInteger index = [order indexOfObject:[tracks firstObject]];

    if (index == NSNotFound || (index + count) > [order count]) return @"bad";

    for (NSUInteger i = 0; i < count; i++) {
        if (![[order objectAtIndex:(index + i)] isEqualToString:[tracks objectAtIndex:i]]) return @"bad";
    }

    if (before && ![order containsObject:before]) return @"bad";

    NSString *fromBefore = ((index + count) < [order count]) ? [order objectAtIndex:(index + count)] : nil;

    BOOL isSamePlace = (before == fromBefore) || [before isEqualToString:fromBefore];
    if (isSamePlace || (before && [tracks containsObject:before])) return @"same";

    // The app decides: which tracks may move, and where to, are its rules and not ours.
    if (![host remoteControlMoveTracks:tracks beforeTrack:before]) return @"refused";

    NSArray *newList = [host remoteControlTracks];
    NSArray<NSString *> *newOrder = [self _orderOfTracks:newList];
    NSString *newKey = sGetOrderKey(newOrder);

    if ([newKey isEqualToString:key]) return @"refused";

    RemoteControlChange *change = [[RemoteControlChange alloc] init];

    [change setKind:RemoteControlKindOrder];
    [change setTracks:tracks];
    [change setFromBefore:fromBefore];
    [change setKeyBefore:key];
    [change setKeyAfter:newKey];

    [self _watchTracksOfMove:change withTracks:newList];
    [self _recordChange:change];

    [self _log:@"moved %lu track%s from %lu of %lu to %lu",
        (unsigned long)count, (count == 1) ? "" : "s",
        (unsigned long)(index + 1), (unsigned long)[order count],
        (unsigned long)([newOrder indexOfObject:[tracks firstObject]] + 1)];

    return nil;
}


- (NSString *) _markTracks:(NSArray<NSString *> *)tracks asPlayed:(BOOL)played expecting:(NSArray<NSNumber *> *)expected
{
    NSString *refusal = [self _refusalForChangingKind:RemoteControlKindMarks];
    if (refusal) return refusal;

    id<RemoteControlHost> host = _host;

    NSArray *list = [host remoteControlTracks];
    NSDictionary *statuses = [self _statusesOfTracks:list];

    // The page was showing these tracks marked some other way, or they have gone.
    for (NSUInteger i = 0; i < [tracks count]; i++) {
        NSNumber *status = [statuses objectForKey:[tracks objectAtIndex:i]];
        if (!status || ![status isEqualToNumber:[expected objectAtIndex:i]]) return @"stale";
    }

    [self _reconcileListWithTracks:list];

    // The app decides here too: which tracks may be marked, and when.
    if (![host remoteControlMarkTracks:tracks asPlayed:played]) return @"refused";

    NSDictionary *newStatuses = [self _statusesOfTracks:[host remoteControlTracks]];

    NSMutableArray<NSNumber *> *toStatuses = [NSMutableArray array];
    BOOL didChange = NO;

    for (NSUInteger i = 0; i < [tracks count]; i++) {
        NSNumber *status = [newStatuses objectForKey:[tracks objectAtIndex:i]];
        if (!status) return @"refused";

        if (![status isEqualToNumber:[expected objectAtIndex:i]]) didChange = YES;
        [toStatuses addObject:status];
    }

    if (!didChange) return @"refused";

    RemoteControlChange *change = [[RemoteControlChange alloc] init];

    [change setKind:RemoteControlKindMarks];
    [change setTracks:tracks];
    [change setPlayed:played];
    [change setKeyBefore:sGetMarksKey(statuses)];
    [change setKeyAfter:sGetMarksKey(newStatuses)];
    [change setOrderKey:sGetOrderKey([self _orderOfTracks:list])];
    [change setWatched:tracks];
    [change setFromStatuses:expected];
    [change setToStatuses:toStatuses];

    [self _recordChange:change];

    [self _log:@"marked %lu track%s as %s", (unsigned long)[tracks count], ([tracks count] == 1) ? "" : "s", played ? "played" : "not played"];

    return nil;
}


// Play, for the track the page said it would start. If another track is first in line by
// now, or something is already playing, the page was out of date.
//
- (NSString *) _startExpecting:(NSString *)expected
{
    id<RemoteControlHost> host = _host;
    if (!host) return @"unavailable";

    NSString *toStart = [host remoteControlTrackToStart];

    if (!toStart) return [host remoteControlTrackToStop] ? @"stale" : @"unavailable";
    if (![toStart isEqualToString:expected]) return @"stale";

    if (![host remoteControlStart]) return @"refused";

    [self _log:@"started playback"];

    return nil;
}


// Stop, for the track the page said was playing. The app fades it out.
//
- (NSString *) _stopExpecting:(NSString *)expected
{
    id<RemoteControlHost> host = _host;
    if (!host) return @"unavailable";

    NSString *toStop = [host remoteControlTrackToStop];
    if (!toStop || ![toStop isEqualToString:expected]) return @"stale";

    if (![host remoteControlStop]) return @"refused";

    [self _log:@"stopped playback"];

    return nil;
}


// A name for the change Undo would take back, so that a request can say which undo it is that
// the page was offering. Empty when there is nothing to take back.
- (NSString *) _undoKey
{
    RemoteControlChange *change = [_history lastObject];
    return change ? [NSString stringWithFormat:@"%lu", (unsigned long)[change number]] : @"";
}


// The tracks a change of marks actually changed. A track that was already marked as asked
// was left as it was, and is left again when the change is taken back.
- (NSArray<NSString *> *) _tracksChangedByMarks:(RemoteControlChange *)change
{
    NSMutableArray *result = [NSMutableArray array];

    for (NSUInteger i = 0; i < [[change tracks] count]; i++) {
        NSNumber *from = [[change fromStatuses] objectAtIndex:i];
        NSNumber *to   = [[change toStatuses]   objectAtIndex:i];

        if (![from isEqualToNumber:to]) [result addObject:[[change tracks] objectAtIndex:i]];
    }

    return result;
}


// Whether the app would take this change back as things stand.
- (BOOL) _appAllowsTakingBack:(RemoteControlChange *)change
{
    id<RemoteControlHost> host = _host;

    if ([change kind] == RemoteControlKindOrder) {
        return [host remoteControlCanMoveTracks:[change tracks] beforeTrack:[change fromBefore]];
    } else {
        return [host remoteControlCanMarkTracks:[self _tracksChangedByMarks:change] asPlayed:![change played]];
    }
}


- (BOOL) _takeBack:(RemoteControlChange *)change
{
    id<RemoteControlHost> host = _host;

    if ([change kind] == RemoteControlKindOrder) {
        NSArray<NSString *> *tracks = [change tracks];

        if (![host remoteControlMoveTracks:tracks beforeTrack:[change fromBefore]]) return NO;

        [self _log:@"undo: moved %lu track%s back to %lu", (unsigned long)[tracks count], ([tracks count] == 1) ? "" : "s",
            (unsigned long)([[self _orderOfTracks:[host remoteControlTracks]] indexOfObject:[tracks firstObject]] + 1)];

    } else {
        NSArray<NSString *> *tracks = [self _tracksChangedByMarks:change];
        BOOL played = ![change played];

        if (![host remoteControlMarkTracks:tracks asPlayed:played]) return NO;

        [self _log:@"undo: marked %lu track%s as %s again", (unsigned long)[tracks count], ([tracks count] == 1) ? "" : "s", played ? "played" : "not played"];
    }

    return YES;
}


// Takes back the last change to the list that can still be taken back.
//
- (NSString *) _undoExpecting:(NSString *)expectedKey
{
    id<RemoteControlHost> host = _host;
    if (!host) return @"unavailable";

    [self _reconcileListWithTracks:[host remoteControlTracks]];

    // What the page offered to undo is no longer what Undo would take back: the list has been
    // changed on the Mac, or this is the same request a second time. The change that is now the
    // last one is not what was asked for, and is left alone.
    if (![[self _undoKey] isEqualToString:expectedKey]) return @"changed";

    RemoteControlChange *change = [_history lastObject];
    if (!change) return @"nothing";

    NSString *refusal = [self _refusalForChangingKind:[change kind]];
    if (refusal) return refusal;

    // Neither is expected of the app, which was asked as the change was made. If it will not have
    // it after all, there is no way back past this one.
    if (![self _appAllowsTakingBack:change] || ![self _takeBack:change]) {
        [_history removeAllObjects];
        return @"changed";
    }

    [_history removeLastObject];

    return nil;
}


- (NSString *) _performCommand:(NSString *)command body:(NSDictionary *)body
{
    id sessionValue = [body objectForKey:@"session"];
    NSString *sessionID = [sessionValue isKindOfClass:[NSString class]] ? sessionValue : nil;

    if ([command isEqualToString:@"unlock"]) {
        [self _unlock];
        return nil;
    }

    if ([command isEqualToString:@"lock"]) {
        if ([self _isLiveSession:sessionID]) {
            [self _endSessionWithReason:@"locked from the phone"];
        }

        return nil;
    }

    if (![self _isLiveSession:sessionID]) return @"locked";

    _sessionExpires = sGetUptime() + _limits.unlockDuration;

    id expectedValue = [body objectForKey:@"expect"];

    if ([command isEqualToString:@"step"]) {
        id kindValue      = [body objectForKey:@"control"];
        id directionValue = [body objectForKey:@"direction"];

        if (![directionValue isKindOfClass:[NSNumber class]]) return @"bad";
        if (![expectedValue  isKindOfClass:[NSNumber class]]) return @"bad";

        double direction = [directionValue doubleValue];
        double expected  = [expectedValue  doubleValue];

        if (direction != 1.0 && direction != -1.0) return @"bad";
        if (!isfinite(expected)) return @"bad";

        if ([kindValue isEqual:@"volume"]) {
            return [self _stepKind:RemoteControlKindVolume direction:(NSInteger)direction expecting:expected];

        } else if ([kindValue isEqual:@"rate"]) {
            // The speed is that of the playing track. A tap that was meant for the one before it
            // is not for this one, whatever its speed.
            id track = [body objectForKey:@"track"];
            if (![track isKindOfClass:[NSString class]]) return @"bad";

            NSString *context = [_host remoteControlPlaybackRateContext];
            if (context && ![track isEqualToString:context]) return @"stale";

            return [self _stepKind:RemoteControlKindRate direction:(NSInteger)direction expecting:expected];

        } else if ([kindValue isEqual:@"eq"]) {
            // Which of the equalizer's gains or frequencies, by the name the state gave it.
            id setting = [body objectForKey:@"setting"];

            if (![setting isKindOfClass:[NSString class]] || ![setting length] || [setting length] > 64) return @"bad";

            return [self _stepEqualizerSetting:setting direction:(NSInteger)direction expecting:expected];
        }

        return @"bad";

    } else if ([command isEqualToString:@"move"]) {
        NSArray<NSString *> *tracks = sGetIdentifiers([body objectForKey:@"tracks"]);
        id beforeValue = [body objectForKey:@"before"];

        if (!tracks) return @"bad";
        if (![expectedValue isKindOfClass:[NSString class]]) return @"bad";

        // Absent or null means the end of the list.
        NSString *before = nil;

        if ([beforeValue isKindOfClass:[NSString class]]) {
            before = beforeValue;
        } else if (beforeValue && beforeValue != [NSNull null]) {
            return @"bad";
        }

        return [self _moveTracks:tracks before:before expecting:expectedValue];

    } else if ([command isEqualToString:@"mark"]) {
        NSArray<NSString *> *tracks = sGetIdentifiers([body objectForKey:@"tracks"]);
        id playedValue = [body objectForKey:@"played"];

        if (!tracks) return @"bad";

        if (!sIsBoolean(playedValue)) return @"bad";

        if (![expectedValue isKindOfClass:[NSArray class]] || [expectedValue count] != [tracks count]) return @"bad";

        for (id status in expectedValue) {
            if (![status isKindOfClass:[NSNumber class]]) return @"bad";
        }

        return [self _markTracks:tracks asPlayed:[playedValue boolValue] expecting:expectedValue];

    } else if ([command isEqualToString:@"bypass"]) {
        // Bands of the equalizer, by the names of their switches, and how the page was
        // showing each: off or not.
        NSArray<NSString *> *bands = sGetIdentifiers([body objectForKey:@"bands"]);
        id offValue = [body objectForKey:@"off"];

        if (!bands || !sIsBoolean(offValue)) return @"bad";

        if (![expectedValue isKindOfClass:[NSArray class]] || [expectedValue count] != [bands count]) return @"bad";

        for (id flag in expectedValue) {
            if (!sIsBoolean(flag)) return @"bad";
        }

        return [self _switchEqualizerBands:bands off:[offValue boolValue] expecting:expectedValue];

    } else if ([command isEqualToString:@"play"]) {
        if (![expectedValue isKindOfClass:[NSString class]]) return @"bad";
        return [self _startExpecting:expectedValue];

    } else if ([command isEqualToString:@"stop"]) {
        if (![expectedValue isKindOfClass:[NSString class]]) return @"bad";
        return [self _stopExpecting:expectedValue];

    } else if ([command isEqualToString:@"undo"]) {
        if (![expectedValue isKindOfClass:[NSString class]]) return @"bad";
        return [self _undoExpecting:expectedValue];
    }

    return @"bad";
}


#pragma mark - Snapshot

- (void) noteStatusChanged
{
    if (_timer) [self _sample];
}


- (void) _tick
{
    os_unfair_lock_lock(&_lock);
    CFTimeInterval lastRequestTime = _lastRequestTime;
    os_unfair_lock_unlock(&_lock);

    if (lastRequestTime && (sGetUptime() - lastRequestTime) < sClientQuietTime) {
        [self _sample];
    } else {
        [self _expireSessionIfNeeded];
    }
}


- (void) _sample
{
    id<RemoteControlHost> host = _host;
    if (!host) return;

    [self _expireSessionIfNeeded];

    // Asked for once and used twice: for the order of the list, and to send to the page.
    NSArray *tracks = [host remoteControlTracks];
    NSString *orderKey = sGetOrderKey([self _orderOfTracks:tracks]);

    NSDictionary *equalizer = [host remoteControlEqualizer];
    NSDictionary<NSString *, NSNumber *> *equalizerValues = [self _valuesOfEqualizer:equalizer];

    [self _reconcileValues];
    [self _reconcileListWithTracks:tracks];
    [self _reconcileEqualizer:equalizer];

    NSMutableDictionary *status = [NSMutableDictionary dictionary];

    NSDictionary *hostStatus = [host remoteControlStatus];
    if (hostStatus) [status addEntriesFromDictionary:hostStatus];

    double volume = [host remoteControlVolume];
    double rate   = [host remoteControlPlaybackRate];

    [status setObject:sGetNumber(volume) forKey:@"volume"];
    [status setObject:sGetNumber(rate)   forKey:@"rate"];

    // Whose speed it is, which is what a step of it has to name. Nobody's while nothing plays.
    NSString *rateContext = [host remoteControlPlaybackRateContext];

    [status setObject:sGetBoolean([host remoteControlIsVolumeBusy])        forKey:@"volumeBusy"];
    [status setObject:sGetBoolean(rateContext != nil)                      forKey:@"rateAvailable"];
    [status setObject:(rateContext ? rateContext : (id)[NSNull null])      forKey:@"rateTrack"];

    if (_sessionID) {
        double low, high;

        [status setObject:_sessionID forKey:@"session"];
        [status setObject:sGetNumber(fmax(0, _sessionExpires - sGetUptime())) forKey:@"sessionLeft"];

        [self _getRangeOfKind:RemoteControlKindVolume low:&low high:&high];
        [status setObject:@[ sGetNumber(low), sGetNumber(high) ] forKey:@"volumeRange"];

        [self _getRangeOfKind:RemoteControlKindRate low:&low high:&high];
        [status setObject:@[ sGetNumber(low), sGetNumber(high) ] forKey:@"rateRange"];

    } else {
        [status setObject:[NSNull null] forKey:@"session"];
    }

    RemoteControlChange *lastChange = [_history lastObject];

    [status setObject:@([_history count]) forKey:@"undoCount"];

    if (lastChange) {
        BOOL isMove = ([lastChange kind] == RemoteControlKindOrder);

        NSMutableDictionary *undo = [NSMutableDictionary dictionary];

        // What an undo has to name: this one, and no other.
        [undo setObject:[self _undoKey]                    forKey:@"key"];
        [undo setObject:sGetNameForKind([lastChange kind]) forKey:@"control"];
        [undo setObject:(isMove ? [lastChange tracks] : [self _tracksChangedByMarks:lastChange]) forKey:@"tracks"];

        if (!isMove) [undo setObject:sGetBoolean([lastChange played]) forKey:@"played"];

        [status setObject:undo forKey:@"undo"];
    }

    // The equalizer, with how far this unlock can step each gain and frequency and which of its
    // bands a phone has switched off.
    if (equalizer) {
        NSMutableDictionary *shown = [equalizer mutableCopy];

        if (_sessionID) {
            NSMutableDictionary *ranges = [NSMutableDictionary dictionary];

            for (NSString *name in equalizerValues) {
                if (sIsInEqualizerLot(equalizer, sEqualizerSwitches, name)) continue;

                double low, high;
                [self _getRangeOfEqualizerSetting:name value:[[equalizerValues objectForKey:name] doubleValue] low:&low high:&high];

                [ranges setObject:@[
                    sGetNumber([self _plainValue:low  ofEqualizerSetting:name]),
                    sGetNumber([self _plainValue:high ofEqualizerSetting:name])
                ] forKey:name];
            }

            [shown setObject:ranges forKey:@"ranges"];
        }

        [shown setObject:[[_equalizerOff allObjects] sortedArrayUsingSelector:@selector(compare:)] forKey:@"restore"];

        [status setObject:shown forKey:@"eq"];
    }

    // What Play would start and what Stop would stop. Each is also what a request to do
    // either has to name.
    NSString *toStart = [host remoteControlTrackToStart];
    NSString *toStop  = [host remoteControlTrackToStop];

    [status setObject:(toStart ? toStart : (id)[NSNull null]) forKey:@"toStart"];
    [status setObject:(toStop  ? toStop  : (id)[NSNull null]) forKey:@"toStop"];

    // What a move has to name: the order the page was showing when it was made.
    [status setObject:orderKey forKey:@"orderKey"];

    [status setObject:@{
        @"volumeStep":         sGetNumber(_limits.volumeStep),
        @"volumeFloor":        sGetNumber(_limits.volumeFloor),
        @"rateStep":           sGetNumber(_limits.rateStep),
        @"rateSpan":           sGetNumber(_limits.rateSpan),
        @"eqStepDecibels":     sGetNumber(_limits.equalizerStepDecibels),
        @"eqSpanDecibels":     sGetNumber(_limits.equalizerSpanDecibels),
        @"eqLimitDecibels":    sGetNumber(_limits.equalizerLimitDecibels),
        @"eqStepOctaves":      sGetNumber(_limits.equalizerStepOctaves),
        @"eqSpanOctaves":      sGetNumber(_limits.equalizerSpanOctaves),
        @"eqLowestFrequency":  sGetNumber(_limits.equalizerLowestFrequency),
        @"eqHighestFrequency": sGetNumber(_limits.equalizerHighestFrequency),
        @"unlockDuration":     sGetNumber(_limits.unlockDuration)
    } forKey:@"limits"];

    NSData *tracksJSON = sGetJSONData(tracks);

    if (tracksJSON && ![tracksJSON isEqualToData:_sampledTracksJSON]) {
        _sampledTracksJSON = tracksJSON;
        _sampledTracksRevision++;
    }

    [status setObject:@(_sampledTracksRevision) forKey:@"tracksRevision"];

    // Answers can reach the page out of order: a poll sent before a change may arrive after
    // the answer to that change. The page keeps only the newest.
    [status setObject:@(++_sampleSerial) forKey:@"serial"];

    NSData *statusJSON = sGetJSONData(status);

    if (!statusJSON || !tracksJSON) {
        // Keeps serving the last good snapshot; the page shows it as going stale.
        if (!_didLogUnusableState) {
            _didLogUnusableState = YES;
            [self _log:@"the host's state could not be turned into JSON"];
        }

        return;
    }

    os_unfair_lock_lock(&_lock);
    _statusJSON     = statusJSON;
    _tracksJSON     = _sampledTracksJSON;
    _tracksRevision = _sampledTracksRevision;
    _statusTime     = sGetUptime();
    os_unfair_lock_unlock(&_lock);
}


#pragma mark - Requests

- (void) _respondWithStateForRequest:(RemoteHTTPRequest *)request responder:(RemoteHTTPResponder)responder
{
    CFTimeInterval now = sGetUptime();

    os_unfair_lock_lock(&_lock);

    NSData        *statusJSON = _statusJSON;
    NSData        *tracksJSON = _tracksJSON;
    NSUInteger     revision   = _tracksRevision;
    CFTimeInterval statusTime = _statusTime;

    os_unfair_lock_unlock(&_lock);

    // Kept at 3600 at most, which is plenty to say "old" and keeps the number readable.
    double age = statusJSON ? fmin(fmax(now - statusTime, 0), 3600) : 3600;

    NSMutableData *body = [NSMutableData data];

    void (^append)(NSString *) = ^(NSString *string) {
        [body appendData:[string dataUsingEncoding:NSUTF8StringEncoding]];
    };

    append([NSString stringWithFormat:@"{\"age\":%.3f", age]);

    if (statusJSON) {
        append(@",\"status\":");
        [body appendData:statusJSON];

        NSString *knownRevision = [[request query] objectForKey:@"revision"];

        if (tracksJSON && ![knownRevision isEqualToString:[NSString stringWithFormat:@"%lu", (unsigned long)revision]]) {
            append(@",\"tracks\":");
            [body appendData:tracksJSON];
        }
    }

    append(@"}");

    responder(200, sGetJSONHeaders(), body);
}


- (void) _performCommand:(NSString *)command body:(NSDictionary *)body responder:(RemoteHTTPResponder)responder
{
    RemoteControlTicket *ticket = [[RemoteControlTicket alloc] init];

    dispatch_async(dispatch_get_main_queue(), ^{
        if (![ticket claim]) return;

        // Turned off while this was on its way here.
        if (!self->_timer) {
            responder(503, sGetJSONHeaders(), [@"{\"ok\":false,\"reason\":\"off\"}" dataUsingEncoding:NSUTF8StringEncoding]);
            return;
        }

        NSString *refusal = [self _performCommand:command body:body];
        [self _sample];

        os_unfair_lock_lock(&self->_lock);
        NSData *statusJSON = self->_statusJSON;
        os_unfair_lock_unlock(&self->_lock);

        NSMutableData *response = [NSMutableData data];

        // A refusal is one of a fixed set of plain words, so it needs no escaping.
        NSString *head = refusal ?
            [NSString stringWithFormat:@"{\"ok\":false,\"reason\":\"%@\"", refusal] :
            @"{\"ok\":true";

        [response appendData:[head dataUsingEncoding:NSUTF8StringEncoding]];

        if (statusJSON) {
            [response appendData:[@",\"age\":0,\"status\":" dataUsingEncoding:NSUTF8StringEncoding]];
            [response appendData:statusJSON];
        }

        [response appendData:[@"}" dataUsingEncoding:NSUTF8StringEncoding]];

        responder(200, sGetJSONHeaders(), response);
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sMainThreadPatience * NSEC_PER_SEC)), _queue, ^{
        if (![ticket claim]) return;

        NSData *response = [@"{\"ok\":false,\"reason\":\"mac-busy\"}" dataUsingEncoding:NSUTF8StringEncoding];
        responder(503, sGetJSONHeaders(), response);

        dispatch_async(dispatch_get_main_queue(), ^{
            [self _log:@"dropped '%@': the main thread did not get to it within %.1f s", command, sMainThreadPatience];
        });
    });
}


- (void) remoteHTTPServer: (RemoteHTTPServer *) server
            handleRequest: (RemoteHTTPRequest *) request
                responder: (RemoteHTTPResponder) responder
{
    NSString *path   = [request path];
    NSString *method = [request method];

    BOOL isGet = [method isEqualToString:@"GET"];

    if ([path isEqualToString:@"/"]) {
        if (!isGet) {
            responder(405, nil, nil);
            return;
        }

        NSData *(^pageProvider)(void) = [self pageProvider];
        NSData *page = pageProvider ? pageProvider() : nil;

        if (!page) {
            responder(500, nil, nil);
            return;
        }

        // The page is one file with its script and style inline, and talks to nothing but
        // this server.
        responder(200, @{
            @"Content-Type":  @"text/html; charset=utf-8",
            @"Cache-Control": @"no-cache",
            @"Content-Security-Policy":
                @"default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
                @"img-src data:; connect-src 'self'; base-uri 'none'; form-action 'none'"
        }, page);

        return;
    }

    if (![path hasPrefix:@"/api/"]) {
        responder(404, nil, nil);
        return;
    }

    NSString *token = [self token];
    NSString *key   = [[request headers] objectForKey:sKeyHeader];

    CFTimeInterval now = sGetUptime();

    if (![token length] || !sIsEqualKey(token, key)) {
        os_unfair_lock_lock(&_lock);
        BOOL shouldLog = (now - _lastRefusalLogTime) > 60;
        if (shouldLog) _lastRefusalLogTime = now;
        os_unfair_lock_unlock(&_lock);

        if (shouldLog) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self _log:@"refused a request without the right key"];
            });
        }

        responder(401, sGetJSONHeaders(), [@"{\"ok\":false,\"reason\":\"key\"}" dataUsingEncoding:NSUTF8StringEncoding]);
        return;
    }

    os_unfair_lock_lock(&_lock);
    BOOL wasQuiet = !_statusJSON || !_lastRequestTime || (now - _lastRequestTime) > (sSampleInterval * 2);
    _lastRequestTime = now;
    _lastContactDate = [NSDate date];
    os_unfair_lock_unlock(&_lock);

    // The first request after a pause finds a snapshot from before the pause. It is answered
    // with that, marked with its age, while a fresh one is made for the next request.
    if (wasQuiet) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_timer) [self _sample];
        });
    }

    NSString *command = [path substringFromIndex:[@"/api/" length]];

    if ([command isEqualToString:@"state"]) {
        if (isGet) {
            [self _respondWithStateForRequest:request responder:responder];
        } else {
            responder(405, nil, nil);
        }

        return;
    }

    static NSSet *sCommands = nil;
    static dispatch_once_t sOnceToken;

    dispatch_once(&sOnceToken, ^{
        sCommands = [NSSet setWithObjects:@"unlock", @"lock", @"step", @"move", @"mark", @"bypass", @"play", @"stop", @"undo", nil];
    });

    if (![sCommands containsObject:command]) {
        responder(404, nil, nil);
        return;
    }

    if (isGet) {
        responder(405, nil, nil);
        return;
    }

    NSDictionary *body = [NSDictionary dictionary];

    if ([[request body] length]) {
        id object = [NSJSONSerialization JSONObjectWithData:[request body] options:0 error:NULL];

        if (![object isKindOfClass:[NSDictionary class]]) {
            responder(400, sGetJSONHeaders(), [@"{\"ok\":false,\"reason\":\"bad\"}" dataUsingEncoding:NSUTF8StringEncoding]);
            return;
        }

        body = object;
    }

    [self _performCommand:command body:body responder:responder];
}


- (void) remoteHTTPServer: (RemoteHTTPServer *) server
           didChangeState: (RemoteHTTPServerState) state
              errorString: (NSString *) errorString
{
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_listening   = (state == RemoteHTTPServerStateListening);
        self->_errorString = errorString;

        if (state == RemoteHTTPServerStateListening) {
            [self _log:@"listening"];
        } else if (errorString) {
            [self _log:@"not listening: %@", errorString];
        }

        [self _notifyHost];
    });
}


#pragma mark - Accessors

- (BOOL) isListening
{
    return _listening;
}


- (NSString *) errorString
{
    return _errorString;
}


- (BOOL) isUnlocked
{
    return _sessionID != nil;
}


- (NSDate *) lastContactDate
{
    os_unfair_lock_lock(&_lock);
    NSDate *result = _lastContactDate;
    os_unfair_lock_unlock(&_lock);

    return result;
}


@end
