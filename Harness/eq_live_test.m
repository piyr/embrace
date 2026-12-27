// Renders a tone through an effect audio unit the way HugAudioEngine does, changes the unit's
// settings from the main thread while it renders, and measures what each change did to the
// sound. Written for Acon Digital Equalize 2, to answer whether its settings can be changed
// from outside its own window during playback without a click.
//
//   clang -fobjc-arc -O2 -framework Foundation -framework AppKit -framework AudioToolbox \
//     -framework AVFoundation -framework Accelerate -o /tmp/eq_live_test Harness/eq_live_test.m
//
//   eq_live_test --state saved.plist --list
//   eq_live_test --state saved.plist --rate 96000 --frames 4096 --tone 250 \
//       --plan nop,gain:2:+1,gain:2:-1,bbypass:2:1,bbypass:2:0
//   eq_live_test --selftest
//
// --state is the "info" data of an entry of the app's "effects" default, as a file. Without
// it the unit starts as it comes.
//
// The plan is a list of changes, made --gap seconds apart (1.6 by default):
//
//   nop                    nothing: what the measurement reads when nothing happens
//   gain:B:D               the gain of band B by D decibels
//   master:D               the master gain by D decibels
//   set:NAME:V             the parameter with this display name to V (as the unit counts it)
//   nudge:NAME:D           the same parameter by D
//   taps:NAME:D:N:MS       N nudges of D, MS milliseconds apart
//   bbypass:B:0|1          the band's own bypass
//   bypass:0|1             the unit's bypass, as the app's per-track bypass sets it
//   burst:B:D:N:MS         N changes of D decibels to band B, MS milliseconds apart
//   zig:B:D:N:MS           the same, but up and down by turns
//   multi:NAME=V;NAME=V    several parameters in one go
//   restore                every parameter back to its value at the start, one by one
//   state                  the state the unit had at the start, set whole
//
// --trace N prints how the tone's level moved in the 0.3 s after the Nth change of the plan
// (from 0), every half millisecond, and --spectrum N what else there is in the sound around it:
// the strongest components outside the tone's band. --level is the tone's level in dBFS, -12 if
// it is not given, and --dump FILE writes the left channel as it was rendered, as 32-bit floats.
//
// Rendering runs at the pace of real playback unless --fast is given, and the main thread
// runs its run loop throughout: this plug-in does part of its work there, on its own timers.
//
// For each change the sound from 0.3 s before it to about a second after is split into the
// tone itself and everything else. The tone's level and phase say what the change did and
// how long it took. "Everything else" is what a click would be: its peak is given, next to
// what it reads with nothing happening, and next to what the same change of level and phase
// would leave if it were a plain crossfade of a given length (0 ms being a hard cut).

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <mach/mach_time.h>
#import <pthread.h>
#import <stdatomic.h>


static AUAudioUnit *sUnit;

static double  sSampleRate = 96000;
static UInt32  sFrames     = 4096;
static double  sTone       = 250;
static double  sAmplitude  = 0.25;     // -12 dBFS
static BOOL    sFast       = NO;

static float            *sOutput;
static uint32_t         *sRenderMicroseconds;
static int64_t           sCapacity;
static _Atomic(int64_t)  sRendered;
static _Atomic(BOOL)     sStop;
static _Atomic(int)      sRenderError;
static double            sChannelDifference;

static mach_timebase_info_data_t sTimebase;


static double sSecondsSince(uint64_t start)
{
    return (double)(mach_absolute_time() - start) * sTimebase.numer / sTimebase.denom / 1e9;
}


static uint64_t sTicksForSeconds(double seconds)
{
    return (uint64_t)(seconds * 1e9 * sTimebase.denom / sTimebase.numer);
}


#pragma mark - Rendering

// What HugSimpleGraph does for one unit: the unit's render block, pulling its input from the
// block before it. Here that block is the tone, the same in both channels, as a mono file is.
static void *sRenderThread(void *unused)
{
    pthread_setname_np("render");

    AURenderBlock renderBlock = [sUnit renderBlock];

    float *left    = calloc(sFrames, sizeof(float));
    float *right   = calloc(sFrames, sizeof(float));
    float *scratch = calloc(sFrames * 2, sizeof(float));

    AudioBufferList *list = calloc(1, sizeof(AudioBufferList) + sizeof(AudioBuffer));

    double omega     = 2.0 * M_PI * sTone / sSampleRate;
    double amplitude = sAmplitude;
    UInt32 frames    = sFrames;

    AURenderPullInputBlock pull = ^AUAudioUnitStatus(
        AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timestamp,
        AUAudioFrameCount frameCount, NSInteger bus, AudioBufferList *data
    ) {
        int64_t start = (int64_t)timestamp->mSampleTime;

        for (UInt32 b = 0; b < data->mNumberBuffers; b++) {
            if (!data->mBuffers[b].mData) {
                data->mBuffers[b].mData = scratch + (b ? frames : 0);
                data->mBuffers[b].mDataByteSize = frameCount * sizeof(float);
            }
        }

        float *l = data->mBuffers[0].mData;
        float *r = data->mNumberBuffers > 1 ? data->mBuffers[1].mData : NULL;

        for (AUAudioFrameCount i = 0; i < frameCount; i++) {
            float value = (float)(amplitude * sin(omega * (double)(start + i)));

            l[i] = value;
            if (r) r[i] = value;
        }

        return noErr;
    };

    uint64_t began    = mach_absolute_time();
    int64_t  position = 0;
    int64_t  count    = 0;

    while (!atomic_load(&sStop) && (position + frames) <= sCapacity) {
        // A unit may leave its own sizes and pointers in the list, so it is set up each time.
        list->mNumberBuffers = 2;
        list->mBuffers[0].mNumberChannels = 1;
        list->mBuffers[0].mDataByteSize   = frames * sizeof(float);
        list->mBuffers[0].mData           = left;
        list->mBuffers[1].mNumberChannels = 1;
        list->mBuffers[1].mDataByteSize   = frames * sizeof(float);
        list->mBuffers[1].mData           = right;

        // The sample time has to keep rising: a unit takes a repeated one for a repeated
        // request and may answer it with what it gave before.
        AudioTimeStamp timestamp = {0};
        timestamp.mSampleTime = (Float64)position;
        timestamp.mHostTime   = mach_absolute_time();
        timestamp.mFlags      = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;

        AudioUnitRenderActionFlags flags = 0;

        uint64_t before = mach_absolute_time();
        OSStatus err = renderBlock(&flags, &timestamp, frames, 0, list, pull);
        double took = sSecondsSince(before);

        if (err != noErr) {
            atomic_store(&sRenderError, (int)err);
            break;
        }

        const float *outLeft  = list->mBuffers[0].mData;
        const float *outRight = list->mNumberBuffers > 1 ? list->mBuffers[1].mData : outLeft;

        memcpy(sOutput + position, outLeft, frames * sizeof(float));

        for (UInt32 i = 0; i < frames; i++) {
            double difference = fabs((double)outLeft[i] - (double)outRight[i]);
            if (difference > sChannelDifference) sChannelDifference = difference;
        }

        sRenderMicroseconds[count++] = (uint32_t)(took * 1e6);

        position += frames;
        atomic_store(&sRendered, position);

        if (!sFast) mach_wait_until(began + sTicksForSeconds((double)position / sSampleRate));
    }

    return NULL;
}


#pragma mark - Measuring

static double sDecibels(double value)
{
    return value > 0 ? 20.0 * log10(value) : -999.0;
}


typedef struct {
    double sampleRate;
    double tone;
    double halfWidth;
    size_t count;

    vDSP_DFT_SetupD forward;
    vDSP_DFT_SetupD inverse;

    double *taper;
    double *mask;       // per bin: 1 for the tone and its surroundings, 0 for everything else
    double *inReal,  *inImag;
    double *binReal, *binImag;
    double *outReal, *outImag;
    double *workReal, *workImag;
} Analyzer;


static Analyzer *sMakeAnalyzer(double sampleRate, double tone, size_t count)
{
    Analyzer *a = calloc(1, sizeof(Analyzer));

    a->sampleRate = sampleRate;
    a->tone       = tone;
    a->count      = count;

    // Wide enough that a smooth change of level stays inside it, narrow enough that what a
    // click adds across the spectrum is mostly outside.
    a->halfWidth = fmax(tone * 0.5, 150.0);

    a->forward = vDSP_DFT_zop_CreateSetupD(NULL, count, vDSP_DFT_FORWARD);
    a->inverse = vDSP_DFT_zop_CreateSetupD(NULL, count, vDSP_DFT_INVERSE);

    a->taper    = calloc(count, sizeof(double));
    a->mask     = calloc(count, sizeof(double));
    a->inReal   = calloc(count, sizeof(double));
    a->inImag   = calloc(count, sizeof(double));
    a->binReal  = calloc(count, sizeof(double));
    a->binImag  = calloc(count, sizeof(double));
    a->outReal  = calloc(count, sizeof(double));
    a->outImag  = calloc(count, sizeof(double));
    a->workReal = calloc(count, sizeof(double));
    a->workImag = calloc(count, sizeof(double));

    // The ends of the stretch are faded so that the tone does not start and stop in it.
    size_t fade = count / 12;

    for (size_t i = 0; i < count; i++) {
        double w = 1.0;

        if (i < fade) {
            w = 0.5 - 0.5 * cos(M_PI * (double)i / (double)fade);
        } else if (i >= count - fade) {
            w = 0.5 - 0.5 * cos(M_PI * (double)(count - 1 - i) / (double)fade);
        }

        a->taper[i] = w;
    }

    // The edge of the band is a slope and not a wall, which would ring.
    double binWidth = sampleRate / (double)count;

    for (size_t k = 0; k <= count / 2; k++) {
        double distance = fabs((double)k * binWidth - tone);
        double m;

        if (distance <= a->halfWidth) {
            m = 1.0;
        } else if (distance >= a->halfWidth * 1.5) {
            m = 0.0;
        } else {
            m = 0.5 + 0.5 * cos(M_PI * (distance - a->halfWidth) / (a->halfWidth * 0.5));
        }

        a->mask[k] = m;
        if (k > 0 && k < count / 2) a->mask[count - k] = m;
    }

    return a;
}


// Splits a stretch of sound into the tone, as a rotating pair, and the rest.
static void sSplit(Analyzer *a, const double *sound, double *toneReal, double *toneImag, double *rest)
{
    size_t count = a->count;

    for (size_t i = 0; i < count; i++) {
        a->inReal[i] = sound[i] * a->taper[i];
        a->inImag[i] = 0;
    }

    vDSP_DFT_ExecuteD(a->forward, a->inReal, a->inImag, a->binReal, a->binImag);

    double scale = 1.0 / (double)count;

    // The tone: its band, on the positive side only, doubled.
    for (size_t k = 0; k < count; k++) {
        double m = (k > 0 && k < count / 2) ? (2.0 * a->mask[k]) : 0.0;

        a->workReal[k] = a->binReal[k] * m;
        a->workImag[k] = a->binImag[k] * m;
    }

    vDSP_DFT_ExecuteD(a->inverse, a->workReal, a->workImag, a->outReal, a->outImag);

    for (size_t i = 0; i < count; i++) {
        toneReal[i] = a->outReal[i] * scale;
        toneImag[i] = a->outImag[i] * scale;
    }

    // The rest: everything outside the band.
    for (size_t k = 0; k < count; k++) {
        double m = 1.0 - a->mask[k];

        a->workReal[k] = a->binReal[k] * m;
        a->workImag[k] = a->binImag[k] * m;
    }

    vDSP_DFT_ExecuteD(a->inverse, a->workReal, a->workImag, a->outReal, a->outImag);

    for (size_t i = 0; i < count; i++) {
        rest[i] = a->outReal[i] * scale;
    }
}


#define REFERENCE_COUNT 7
static const double sReferenceMilliseconds[REFERENCE_COUNT] = { 0, 1, 2, 5, 10, 20, 50 };

static BOOL sWantsTrace;
static BOOL sWantsSpectrum;

typedef struct {
    double levelBefore, levelAfter;       // of the tone, linear
    double turn;                          // how far its phase moved, in degrees
    double startMs, endMs;                // when it began and finished moving, after the change
    double restPeak, restBase;            // the peak of everything else, after and before
    double restPeakMs;
    double reference[REFERENCE_COUNT];    // the same peak for plain crossfades
    BOOL   moved;
} Measurement;


// `sound` holds a->count samples of which the one at `event` is when the change was made;
// `origin` is where the stretch starts in the whole, so that the tone's phase is counted
// from the same place throughout.
static Measurement sMeasure(Analyzer *a, const double *sound, size_t event, int64_t origin)
{
    Measurement result = {0};

    size_t count  = a->count;
    double rate   = a->sampleRate;
    size_t margin = count / 8;

    double *toneReal = calloc(count, sizeof(double));
    double *toneImag = calloc(count, sizeof(double));
    double *rest     = calloc(count, sizeof(double));
    double *steady   = calloc(count * 2, sizeof(double));

    sSplit(a, sound, toneReal, toneImag, rest);

    if (sWantsSpectrum) {
        // The split left the spectrum of the stretch in the analyzer. The faded ends cost
        // about a sixth of the level, which is put back.
        double binWidth = rate / (double)count;
        double scale    = 2.0 / ((double)count * (1.0 - 1.0 / 12.0));

        printf("    the strongest components outside the tone's band:\n");

        double floor = INFINITY;

        for (int n = 0; n < 10; n++) {
            size_t best = 0;
            double bestLevel = 0;

            for (size_t k = 2; k < count / 2 - 2; k++) {
                if (a->mask[k] > 0) continue;

                double level = hypot(a->binReal[k], a->binImag[k]) * scale;
                if (level <= bestLevel || level >= floor) continue;

                // A peak, and not the shoulder of one already listed.
                double left  = hypot(a->binReal[k - 1], a->binImag[k - 1]) * scale;
                double right = hypot(a->binReal[k + 1], a->binImag[k + 1]) * scale;

                if (level >= left && level >= right) {
                    best = k;
                    bestLevel = level;
                }
            }

            if (!best) break;

            printf("      %9.1f Hz  %7.1f dBFS\n", (double)best * binWidth, sDecibels(bestLevel));
            floor = bestLevel;
        }
    }

    // Turned back by the tone's own rotation, a steady tone is one fixed point.
    double omega = 2.0 * M_PI * a->tone / rate;

    for (size_t i = 0; i < count; i++) {
        double angle = -omega * (double)(origin + (int64_t)i);
        double c = cos(angle), s = sin(angle);

        steady[2 * i]     = toneReal[i] * c - toneImag[i] * s;
        steady[2 * i + 1] = toneReal[i] * s + toneImag[i] * c;
    }

    size_t baseStart = margin;
    size_t baseEnd   = event - (size_t)(0.020 * rate);
    size_t lastStart = count - margin - count / 8;
    size_t lastEnd   = count - margin;

    double beforeReal = 0, beforeImag = 0, afterReal = 0, afterImag = 0;

    for (size_t i = baseStart; i < baseEnd; i++) { beforeReal += steady[2 * i]; beforeImag += steady[2 * i + 1]; }
    for (size_t i = lastStart; i < lastEnd; i++) { afterReal  += steady[2 * i]; afterImag  += steady[2 * i + 1]; }

    beforeReal /= (double)(baseEnd - baseStart);  beforeImag /= (double)(baseEnd - baseStart);
    afterReal  /= (double)(lastEnd - lastStart);  afterImag  /= (double)(lastEnd - lastStart);

    result.levelBefore = hypot(beforeReal, beforeImag);
    result.levelAfter  = hypot(afterReal,  afterImag);

    double turn = (atan2(afterImag, afterReal) - atan2(beforeImag, beforeReal)) * 180.0 / M_PI;
    while (turn >  180) turn -= 360;
    while (turn < -180) turn += 360;
    result.turn = turn;

    for (size_t i = baseStart; i < baseEnd; i++) {
        if (fabs(rest[i]) > result.restBase) result.restBase = fabs(rest[i]);
    }

    size_t eventStart = event - (size_t)(0.005 * rate);

    for (size_t i = eventStart; i < lastEnd; i++) {
        if (fabs(rest[i]) > result.restPeak) {
            result.restPeak   = fabs(rest[i]);
            result.restPeakMs = ((double)i - (double)event) * 1000.0 / rate;
        }
    }

    // When the tone began to move and when it had arrived, by how far it is from where it
    // was and from where it ends up.
    double distance = hypot(afterReal - beforeReal, afterImag - beforeImag);
    size_t middle   = event;

    result.startMs = NAN;
    result.endMs   = NAN;
    result.moved   = distance > result.levelBefore * 0.002;

    if (sWantsTrace) {
        size_t step = (size_t)(0.0005 * rate);

        printf("    ms after the change, and the tone's level against where it was, in dB:\n   ");

        for (size_t i = event, n = 0; i < event + (size_t)(0.300 * rate); i += step, n++) {
            double level = sDecibels(hypot(steady[2 * i], steady[2 * i + 1])) - sDecibels(result.levelBefore);

            printf(" %5.1f:%+6.3f", ((double)i - (double)event) * 1000.0 / rate, level);
            if (n % 10 == 9) printf("\n   ");
        }

        printf("\n");
    }

    if (result.moved) {
        size_t first = lastEnd, last = eventStart;

        for (size_t i = eventStart; i < lastEnd; i++) {
            if (hypot(steady[2 * i] - beforeReal, steady[2 * i + 1] - beforeImag) > 0.05 * distance) { first = i; break; }
        }

        for (size_t i = lastEnd; i-- > eventStart; ) {
            if (hypot(steady[2 * i] - afterReal, steady[2 * i + 1] - afterImag) > 0.05 * distance) { last = i; break; }
        }

        if (last < first) last = first;

        result.startMs = ((double)first - (double)event) * 1000.0 / rate;
        result.endMs   = ((double)last  - (double)event) * 1000.0 / rate;

        middle = (first + last) / 2;

        // The same move as a plain crossfade of each length, measured the same way. How much
        // a short crossfade leaves depends on where in the wave it falls, so each is tried at
        // four places a quarter of a wave apart and the worst is kept.
        double *reference = calloc(count, sizeof(double));
        double  period    = rate / a->tone;

        for (int r = 0; r < REFERENCE_COUNT; r++) {
            double length = sReferenceMilliseconds[r] * rate / 1000.0;
            double worst  = 0;

            for (int quarter = 0; quarter < 4; quarter++) {
                double centre = (double)middle + (double)quarter * period / 4.0;

                for (size_t i = 0; i < count; i++) {
                    double w;

                    if (length < 1) {
                        w = ((double)i >= centre) ? 1.0 : 0.0;
                    } else {
                        w = ((double)i - (centre - length / 2)) / length;
                        if (w < 0) w = 0;
                        if (w > 1) w = 1;
                    }

                    double real  = (1 - w) * beforeReal + w * afterReal;
                    double imag  = (1 - w) * beforeImag + w * afterImag;
                    double angle = omega * (double)(origin + (int64_t)i);

                    reference[i] = real * cos(angle) - imag * sin(angle);
                }

                sSplit(a, reference, toneReal, toneImag, rest);

                for (size_t i = eventStart; i < lastEnd; i++) {
                    if (fabs(rest[i]) > worst) worst = fabs(rest[i]);
                }
            }

            result.reference[r] = worst;
        }

        free(reference);
    }

    free(toneReal);
    free(toneImag);
    free(rest);
    free(steady);

    return result;
}


static size_t sStretchLength(double sampleRate)
{
    // About 1.4 seconds, as a power of two.
    size_t count = 1;
    while ((double)count < sampleRate * 1.3) count <<= 1;

    return count;
}


#pragma mark - The unit

static NSMutableDictionary<NSString *, AUParameter *> *sParameters;


static AUParameter *sParameterNamed(NSString *name)
{
    if (!sParameters) {
        sParameters = [NSMutableDictionary dictionary];

        for (AUParameter *parameter in [[sUnit parameterTree] allParameters]) {
            [sParameters setObject:parameter forKey:[parameter displayName]];
        }
    }

    AUParameter *parameter = [sParameters objectForKey:name];

    if (!parameter) {
        fprintf(stderr, "no parameter named \"%s\"\n", [name UTF8String]);
        fflush(stderr);
        _exit(2);
    }

    return parameter;
}


// Equalize 2 crashes when asked for the text of a value without being given the value.
static NSString *sTextOf(AUParameter *parameter, AUValue value)
{
    NSString *text = [parameter stringFromValue:&value];
    return text ? text : @"";
}


static NSString *sCurrentTextOf(AUParameter *parameter)
{
    return sTextOf(parameter, [parameter value]);
}


// Its gains run from -36 to +36 dB over 0 to 1.
static const double sGainRange = 72.0;


static void sListSettings(void)
{
    printf("latency %.1f ms, %lu parameters\n", [sUnit latency] * 1000.0, (unsigned long)[[[sUnit parameterTree] allParameters] count]);

    AUParameter *gain = sParameterNamed(@"Gain 1");
    printf("gain scale: 0 = %s, 0.25 = %s, 0.5 = %s, 0.6 = %s, 1 = %s\n",
        [sTextOf(gain, 0) UTF8String], [sTextOf(gain, 0.25) UTF8String], [sTextOf(gain, 0.5) UTF8String],
        [sTextOf(gain, 0.6) UTF8String], [sTextOf(gain, 1) UTF8String]);

    for (NSString *name in @[ @"Master gain", @"Phase mode", @"Latency", @"Gain-bandwidth link", @"Auto gain" ]) {
        AUParameter *parameter = sParameterNamed(name);
        printf("%-20s %-10s (%g)\n", [name UTF8String], [sCurrentTextOf(parameter) UTF8String], [parameter value]);
    }

    for (int band = 1; band <= 12; band++) {
        AUParameter *type = sParameterNamed([NSString stringWithFormat:@"Filter type %d", band]);
        NSArray *types = [type valueStrings];
        NSInteger index = (NSInteger)lround([type value]);
        NSString *typeName = (index >= 0 && index < (NSInteger)[types count]) ? [types objectAtIndex:index] : sCurrentTextOf(type);

        if ([typeName isEqualToString:@"Disabled"]) continue;

        printf("band %-2d %-10s", band, [typeName UTF8String]);

        for (NSString *kind in @[ @"Frequency", @"Gain", @"Band width", @"Slope", @"Resonance", @"Channel mode", @"Solo", @"Bypass" ]) {
            AUParameter *parameter = sParameterNamed([NSString stringWithFormat:@"%@ %d", kind, band]);
            NSArray *strings = [parameter valueStrings];
            NSInteger at = (NSInteger)lround([parameter value]);

            NSString *text = ([strings count] && at >= 0 && at < (NSInteger)[strings count]) ? [strings objectAtIndex:at] : sCurrentTextOf(parameter);
            printf("  %s %s", [kind UTF8String], [text UTF8String]);
        }

        printf("\n");
    }
}


#pragma mark - The plan

typedef struct {
    char    name[96];
    int64_t position;        // how much had been rendered when the change was made
    double  writeMs;         // how long the main thread spent making it
    char    note[96];
} Event;

static Event sEvents[256];
static int   sEventCount;

static NSDictionary *sStateAtStart;
static NSMutableArray<NSArray *> *sValuesAtStart;


static void sIdle(double seconds)
{
    uint64_t deadline = mach_absolute_time() + sTicksForSeconds(seconds);

    while (mach_absolute_time() < deadline) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, true);
    }
}


static void sWriteGain(AUParameter *parameter, double decibels, char *note)
{
    AUValue value = (AUValue)([parameter value] + decibels / sGainRange);

    if (value < 0) value = 0;
    if (value > 1) value = 1;

    [parameter setValue:value originator:NULL];

    if (note) snprintf(note, 96, "now %s", [sTextOf(parameter, value) UTF8String]);
}


static void sPerform(NSString *action, Event *event)
{
    NSArray<NSString *> *parts = [action componentsSeparatedByString:@":"];
    NSString *verb = [parts objectAtIndex:0];

    NSString *(^part)(NSUInteger) = ^NSString *(NSUInteger index) {
        if (index >= [parts count]) {
            fprintf(stderr, "\"%s\" needs more parts\n", [action UTF8String]);
            fflush(stderr);
            _exit(2);
        }

        return [parts objectAtIndex:index];
    };

    if ([verb isEqualToString:@"nop"]) {
        return;

    } else if ([verb isEqualToString:@"gain"]) {
        sWriteGain(sParameterNamed([NSString stringWithFormat:@"Gain %@", part(1)]), [part(2) doubleValue], event->note);

    } else if ([verb isEqualToString:@"master"]) {
        sWriteGain(sParameterNamed(@"Master gain"), [part(1) doubleValue], event->note);

    } else if ([verb isEqualToString:@"set"] || [verb isEqualToString:@"nudge"]) {
        AUParameter *parameter = sParameterNamed(part(1));
        AUValue value = (AUValue)[part(2) doubleValue];

        if ([verb isEqualToString:@"nudge"]) value += [parameter value];

        [parameter setValue:value originator:NULL];
        snprintf(event->note, 96, "now %s", [sTextOf(parameter, value) UTF8String]);

    } else if ([verb isEqualToString:@"taps"]) {
        AUParameter *parameter = sParameterNamed(part(1));
        int times = [part(3) intValue];

        for (int i = 0; i < times; i++) {
            if (i) sIdle([part(4) doubleValue] / 1000.0);

            AUValue value = [parameter value] + (AUValue)[part(2) doubleValue];
            [parameter setValue:value originator:NULL];
            snprintf(event->note, 96, "now %s", [sTextOf(parameter, value) UTF8String]);
        }

    } else if ([verb isEqualToString:@"bbypass"]) {
        AUParameter *parameter = sParameterNamed([NSString stringWithFormat:@"Bypass %@", part(1)]);
        [parameter setValue:(AUValue)[part(2) doubleValue] originator:NULL];

    } else if ([verb isEqualToString:@"bypass"]) {
        [sUnit setShouldBypassEffect:([part(1) intValue] != 0)];

    } else if ([verb isEqualToString:@"burst"]) {
        AUParameter *parameter = sParameterNamed([NSString stringWithFormat:@"Gain %@", part(1)]);
        int times = [part(3) intValue];

        for (int i = 0; i < times; i++) {
            if (i) sIdle([part(4) doubleValue] / 1000.0);
            sWriteGain(parameter, [part(2) doubleValue], event->note);
        }

    } else if ([verb isEqualToString:@"zig"]) {
        AUParameter *parameter = sParameterNamed([NSString stringWithFormat:@"Gain %@", part(1)]);
        int times = [part(3) intValue];

        for (int i = 0; i < times; i++) {
            if (i) sIdle([part(4) doubleValue] / 1000.0);
            sWriteGain(parameter, (i % 2) ? -[part(2) doubleValue] : [part(2) doubleValue], event->note);
        }

    } else if ([verb isEqualToString:@"multi"]) {
        int written = 0;

        for (NSString *pair in [part(1) componentsSeparatedByString:@";"]) {
            NSArray<NSString *> *sides = [pair componentsSeparatedByString:@"="];
            if ([sides count] != 2) continue;

            [sParameterNamed([sides objectAtIndex:0]) setValue:(AUValue)[[sides objectAtIndex:1] doubleValue] originator:NULL];
            written++;
        }

        snprintf(event->note, 96, "%d written", written);

    } else if ([verb isEqualToString:@"restore"]) {
        int written = 0;

        for (NSArray *pair in sValuesAtStart) {
            AUParameter *parameter = [pair objectAtIndex:0];
            AUValue value = [[pair objectAtIndex:1] floatValue];

            if ([parameter value] != value) {
                [parameter setValue:value originator:NULL];
                written++;
            }
        }

        snprintf(event->note, 96, "%d written", written);

    } else if ([verb isEqualToString:@"state"]) {
        [sUnit setFullState:sStateAtStart];

    } else {
        fprintf(stderr, "unknown change \"%s\"\n", [action UTF8String]);
        fflush(stderr);
        _exit(2);
    }
}


#pragma mark - Self test

// What the measurement reads for sounds whose answer is known.
static void sSelfTest(void)
{
    double rate  = 96000;
    size_t count = sStretchLength(rate);
    size_t event = (size_t)(0.3 * rate);

    double *sound = calloc(count, sizeof(double));

    for (int t = 0; t < 3; t++) {
        double tone  = (t == 0) ? 100 : (t == 1 ? 1000 : 8000);
        double omega = 2.0 * M_PI * tone / rate;

        Analyzer *a = sMakeAnalyzer(rate, tone, count);

        printf("tone %.0f Hz at -12 dBFS, 96 kHz; the tone's band is +/- %.0f Hz\n", tone, a->halfWidth);

        // Nothing happens.
        for (size_t i = 0; i < count; i++) sound[i] = 0.25 * sin(omega * (double)i);
        Measurement m = sMeasure(a, sound, event, 0);
        printf("  steady tone:                      rest %7.1f dBFS (before the change %7.1f)\n", sDecibels(m.restPeak), sDecibels(m.restBase));

        // The same, as 32-bit floats, which is what a unit hands back.
        for (size_t i = 0; i < count; i++) sound[i] = (double)(float)(0.25 * sin(omega * (double)i));
        m = sMeasure(a, sound, event, 0);
        printf("  steady tone, as floats:           rest %7.1f dBFS\n", sDecibels(m.restPeak));

        // One sample out of place by a thousandth of full scale.
        for (size_t i = 0; i < count; i++) sound[i] = 0.25 * sin(omega * (double)i);
        sound[event + 4800] += 0.001;
        m = sMeasure(a, sound, event, 0);
        printf("  one sample off by -60 dBFS:       rest %7.1f dBFS at %.1f ms\n", sDecibels(m.restPeak), m.restPeakMs);

        // 1 dB up: as a hard cut, and as a glide of 5 and of 20 ms.
        for (int kind = 0; kind < 3; kind++) {
            double length = (kind == 0) ? 0 : (kind == 1 ? 0.005 : 0.020) * rate;
            double gain   = pow(10.0, 1.0 / 20.0);

            for (size_t i = 0; i < count; i++) {
                double w;

                if (length < 1) {
                    w = (i >= event + 4800) ? 1 : 0;
                } else {
                    w = ((double)i - (double)(event + 4800)) / length;
                    if (w < 0) w = 0;
                    if (w > 1) w = 1;
                }

                sound[i] = 0.25 * (1 + w * (gain - 1)) * sin(omega * (double)i);
            }

            m = sMeasure(a, sound, event, 0);

            printf("  +1 dB %s  level %+.2f dB, moved %5.1f to %5.1f ms, rest %7.1f dBFS;  as a crossfade:",
                kind == 0 ? "as a hard cut:    " : (kind == 1 ? "gliding for 5 ms: " : "gliding for 20 ms:"),
                sDecibels(m.levelAfter) - sDecibels(m.levelBefore), m.startMs, m.endMs, sDecibels(m.restPeak));

            for (int r = 0; r < REFERENCE_COUNT; r++) printf(" %g ms %.0f", sReferenceMilliseconds[r], sDecibels(m.reference[r]));
            printf("\n");
        }
    }
}


#pragma mark - Main

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    mach_timebase_info(&sTimebase);

    @autoreleasepool {
        NSString *statePath = nil;
        NSString *plan = nil;
        NSString *dumpPath = nil;
        BOOL list = NO;
        int trace = -1;
        int spectrum = -1;
        double gap = 1.6;
        double level = -12;

        for (int i = 1; i < argc; i++) {
            NSString *argument = [NSString stringWithUTF8String:argv[i]];
            NSString *value = (i + 1 < argc) ? [NSString stringWithUTF8String:argv[i + 1]] : nil;

            if ([argument isEqualToString:@"--selftest"]) { sSelfTest(); fflush(stdout); _exit(0); }
            else if ([argument isEqualToString:@"--list"]) { list = YES; }
            else if ([argument isEqualToString:@"--fast"]) { sFast = YES; }
            else if ([argument isEqualToString:@"--state"]  && value) { statePath = value; i++; }
            else if ([argument isEqualToString:@"--plan"]   && value) { plan = value; i++; }
            else if ([argument isEqualToString:@"--dump"]   && value) { dumpPath = value; i++; }
            else if ([argument isEqualToString:@"--rate"]   && value) { sSampleRate = [value doubleValue]; i++; }
            else if ([argument isEqualToString:@"--frames"] && value) { sFrames = (UInt32)[value intValue]; i++; }
            else if ([argument isEqualToString:@"--tone"]   && value) { sTone = [value doubleValue]; i++; }
            else if ([argument isEqualToString:@"--level"]  && value) { level = [value doubleValue]; i++; }
            else if ([argument isEqualToString:@"--gap"]    && value) { gap = [value doubleValue]; i++; }
            else if ([argument isEqualToString:@"--trace"]  && value) { trace = [value intValue]; i++; }
            else if ([argument isEqualToString:@"--spectrum"] && value) { spectrum = [value intValue]; i++; }
            else { fprintf(stderr, "unknown argument %s\n", argv[i]); _exit(2); }
        }

        sAmplitude = pow(10.0, level / 20.0);

        // The plug-in expects to live in an application, as it does in the app.
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];

        // As Effect does: the unit, then the saved state, before anything else touches it.
        AudioComponentDescription description = { 'aufx', 'EQU2', 'ACON', 0, 0 };

        NSError *error = nil;
        sUnit = [[AUAudioUnit alloc] initWithComponentDescription:description error:&error];

        if (!sUnit) {
            fprintf(stderr, "could not load the unit: %s\n", [[error description] UTF8String]);
            fflush(stderr);
            _exit(1);
        }

        (void)[sUnit fullState];

        if (statePath) {
            NSData *data = [NSData dataWithContentsOfFile:statePath];
            NSDictionary *state = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:&error] : nil;

            if (![state isKindOfClass:[NSDictionary class]]) {
                fprintf(stderr, "could not read the state at %s\n", [statePath UTF8String]);
                fflush(stderr);
                _exit(1);
            }

            [sUnit setFullState:state];
        }

        // As HugAudioEngine does for each effect.
        AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:sSampleRate channels:2];

        [sUnit setMaximumFramesToRender:sFrames];

        AUAudioUnitBus *inputBus  = [[sUnit inputBusses]  objectAtIndexedSubscript:0];
        AUAudioUnitBus *outputBus = [[sUnit outputBusses] objectAtIndexedSubscript:0];

        if (!error) [inputBus  setFormat:format error:&error];
        if (!error) [outputBus setFormat:format error:&error];
        if (!error) [sUnit allocateRenderResourcesAndReturnError:&error];

        [inputBus  setEnabled:YES];
        [outputBus setEnabled:YES];

        if (error) {
            fprintf(stderr, "could not set the unit up: %s\n", [[error description] UTF8String]);
            fflush(stderr);
            _exit(1);
        }

        if (list) {
            sListSettings();
            fflush(stdout);
            _exit(0);
        }

        if (!plan) {
            fprintf(stderr, "nothing to do: give --list, --selftest or --plan\n");
            _exit(2);
        }

        NSArray<NSString *> *actions = [plan componentsSeparatedByString:@","];

        sStateAtStart  = [sUnit fullState];
        sValuesAtStart = [NSMutableArray array];

        for (AUParameter *parameter in [[sUnit parameterTree] allParameters]) {
            [sValuesAtStart addObject:@[ parameter, @([parameter value]) ]];
        }

        double lead    = 2.0;
        double seconds = lead + gap * (double)[actions count] + 0.5;

        sCapacity = (int64_t)(seconds * sSampleRate) + sFrames;
        sOutput   = calloc((size_t)sCapacity, sizeof(float));
        sRenderMicroseconds = calloc((size_t)(sCapacity / sFrames) + 1, sizeof(uint32_t));

        // Keeps the run loop from returning at once when nothing else is scheduled on it.
        [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *timer) { }];

        pthread_t thread;
        pthread_attr_t attributes;
        pthread_attr_init(&attributes);
        pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_USER_INTERACTIVE, 0);
        pthread_create(&thread, &attributes, sRenderThread, NULL);

        uint64_t began = mach_absolute_time();

        for (NSUInteger i = 0; i < [actions count]; i++) {
            double due = lead + gap * (double)i;

            if (sFast) {
                // Without the pace of playback there is no clock to go by but the sound.
                int64_t target = (int64_t)(due * sSampleRate);
                while (atomic_load(&sRendered) < target && !atomic_load(&sRenderError)) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0005, true);
            } else {
                double wait = due - sSecondsSince(began);
                if (wait > 0) sIdle(wait);
            }

            Event *event = &sEvents[sEventCount++];
            snprintf(event->name, sizeof(event->name), "%s", [[actions objectAtIndex:i] UTF8String]);

            event->position = atomic_load(&sRendered);

            uint64_t before = mach_absolute_time();
            sPerform([actions objectAtIndex:i], event);
            event->writeMs = sSecondsSince(before) * 1000.0;
        }

        if (sFast) {
            while (atomic_load(&sRendered) + sFrames <= sCapacity - sFrames && !atomic_load(&sRenderError)) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.001, true);
        } else {
            double wait = seconds - sSecondsSince(began);
            if (wait > 0) sIdle(wait);
        }

        atomic_store(&sStop, YES);
        pthread_join(thread, NULL);

        int64_t rendered = atomic_load(&sRendered);

        if (atomic_load(&sRenderError)) {
            printf("RENDER ERROR %d after %lld frames\n", atomic_load(&sRenderError), (long long)rendered);
        }

        // Anything that is not a number, and how long each render took.
        int64_t notNumbers = 0;
        for (int64_t i = 0; i < rendered; i++) {
            if (!isfinite(sOutput[i])) notNumbers++;
        }

        double bufferMs = (double)sFrames * 1000.0 / sSampleRate;

        printf("%.0f Hz, %u frames (%.1f ms a buffer), tone %.0f Hz at %.0f dBFS, %s, latency %.1f ms\n",
            sSampleRate, (unsigned)sFrames, bufferMs, sTone, level, sFast ? "as fast as it will go" : "at the pace of playback", [sUnit latency] * 1000.0);

        if (notNumbers) printf("NOT A NUMBER in %lld samples\n", (long long)notNumbers);
        if (sChannelDifference > 1e-6) printf("the two channels differ by up to %.1f dBFS\n", sDecibels(sChannelDifference));

        size_t count = sStretchLength(sSampleRate);
        size_t lead_ = (size_t)(0.3 * sSampleRate);

        Analyzer *a = sMakeAnalyzer(sSampleRate, sTone, count);
        double *sound = calloc(count, sizeof(double));

        printf("%-22s %8s %8s %7s %7s %7s %7s | %7s %7s %6s |", "change", "before", "after", "by dB", "turn", "from ms", "to ms", "rest", "(idle)", "at ms");
        for (int r = 0; r < REFERENCE_COUNT; r++) printf(" %4gms", sReferenceMilliseconds[r]);
        printf(" | %6s %6s %s\n", "render", "write", "");

        for (int e = 0; e < sEventCount; e++) {
            Event *event = &sEvents[e];
            int64_t origin = event->position - (int64_t)lead_;

            if (origin < 0 || origin + (int64_t)count > rendered) {
                printf("%-22s (not enough sound around it)\n", event->name);
                continue;
            }

            for (size_t i = 0; i < count; i++) sound[i] = (double)sOutput[origin + (int64_t)i];

            sWantsTrace    = (e == trace);
            sWantsSpectrum = (e == spectrum);
            if (sWantsTrace || sWantsSpectrum) printf("  %s:\n", event->name);

            Measurement m = sMeasure(a, sound, lead_, origin);
            sWantsTrace = sWantsSpectrum = NO;

            // The slowest render in the second after the change.
            uint32_t slowest = 0;
            int64_t firstCall = event->position / sFrames;
            int64_t lastCall  = (event->position + (int64_t)sSampleRate) / sFrames;

            for (int64_t c = firstCall; c <= lastCall && c < rendered / sFrames; c++) {
                if (sRenderMicroseconds[c] > slowest) slowest = sRenderMicroseconds[c];
            }

            printf("%-22s %8.2f %8.2f %+7.2f %+7.1f ", event->name,
                sDecibels(m.levelBefore), sDecibels(m.levelAfter),
                sDecibels(m.levelAfter) - sDecibels(m.levelBefore), m.turn);

            if (m.moved) {
                printf("%7.1f %7.1f", m.startMs, m.endMs);
            } else {
                printf("%7s %7s", "-", "-");
            }

            printf(" | %7.1f %7.1f %6.0f |", sDecibels(m.restPeak), sDecibels(m.restBase), m.restPeakMs);

            for (int r = 0; r < REFERENCE_COUNT; r++) {
                if (m.moved) { printf(" %6.0f", sDecibels(m.reference[r])); } else { printf(" %6s", "-"); }
            }

            printf(" | %4.1fms %4.1fms %s\n", (double)slowest / 1000.0, event->writeMs, event->note);
        }

        if (dumpPath) {
            NSData *data = [NSData dataWithBytesNoCopy:sOutput length:(NSUInteger)rendered * sizeof(float) freeWhenDone:NO];
            [data writeToFile:dumpPath atomically:NO];
        }
    }

    // The plug-in races its own threads in exit-time finalizers; skip them.
    fflush(stdout);
    _exit(0);
}
