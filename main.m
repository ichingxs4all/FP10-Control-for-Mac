// FP10 Control for Mac: unofficial macOS control panel for the PreSonus FP10 / FirePod.
// Sample rate and clock go through Core Audio when macOS has a driver for the unit,
// otherwise straight to the unit as AV/C commands. S/PDIF clocking always uses AV/C.
#import <Cocoa/Cocoa.h>
#import <CoreAudio/CoreAudio.h>
#import <AVFoundation/AVFoundation.h>
#import <stdatomic.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/avc/IOFireWireAVCLib.h>

#pragma mark AV/C transport

typedef IOReturn (^Transport)(const UInt8 *cmd, UInt32 len, UInt8 *rsp, UInt32 *rspLen);
enum { CONTROL = 0x00, STATUS = 0x01, INQUIRY = 0x02 };
enum { ACCEPTED = 0x09, STABLE = 0x0c };
enum { UNIT = 0xff, MSU = 0x60 };   // the unit itself, music subunit 0
enum { PLUG_SYNC = 3, PLUG_DIGITAL = 5 };

static NSString *hex(const UInt8 *b, UInt32 n) {
    NSMutableString *s = [NSMutableString string];
    for (UInt32 i = 0; i < n; i++) [s appendFormat:@"%02x ", b[i]];
    return s;
}

@interface ClockSource : NSObject
@property NSString *name; @property UInt32 value;   // Core Audio ID, or subunit << 8 | plug
@property BOOL viaDriver;                           // YES when value is a Core Audio ID
@end
@implementation ClockSource @end

@interface Unit : NSObject
@property (copy) Transport transport;
@property NSString *name; @property UInt64 guid; @property UInt32 model;
@property NSMutableString *log; @property IOReturn lastError; @property int knownSync;   // sync plug + 1, 0 = not looked up
@property IOCFPlugInInterface **plugin; @property IOFireWireAVCLibUnitInterface **avc;
@end

@implementation Unit
// The plug-in must stay alive as long as avc: destroying it closes the kernel connection,
// and every later command then fails with kIOReturnNotOpen (0xe00002cd).
- (void)dealloc {
    if (_avc) (*_avc)->Release(_avc);
    if (_plugin) IODestroyPlugInInterface(_plugin);
}
// Apple's driver uses this same number in the audio device's name.
- (int)number { return (int)(self.guid & 0xfff); }
- (BOOL)send:(const UInt8 *)cmd len:(UInt32)n reply:(UInt8 *)r expect:(UInt8)want {
    UInt8 buf[512] = {0}; UInt32 len = sizeof buf;
    IOReturn e = self.transport(cmd, n, buf, &len);
    [self.log appendFormat:@"> %@\n< %@\n", hex(cmd, n),
        e ? [NSString stringWithFormat:@"error 0x%08x", e] : hex(buf, MIN(len, 32u))];
    self.lastError = e;
    UInt8 got = buf[0] & 0x0f;
    // Like Apple's driver, take either success code for changes and inquiries.
    BOOL ok = cmd[0] == STATUS ? got == want : got == ACCEPTED || got == STABLE;
    // The FP10 answers plug type queries with 11 bytes, one fewer than the padded command.
    UInt32 need = cmd[2] == 0x02 && cmd[3] == 0xc0 ? 11 : n;
    if (e || len < need || !ok || buf[1] != cmd[1] || buf[2] != cmd[2]) return NO;
    memcpy(r, buf, 32);
    return YES;
}
// Input (0x19) and output (0x18) plug signal format: AM824 with the rate code in byte 5.
static const double kRates[] = {32000, 44100, 48000, 88200, 96000, 176400, 192000};
- (double)rateForOpcode:(UInt8)op {
    UInt8 c[] = {STATUS, UNIT, op, 0, 0xff, 0xff, 0xff, 0xff}, r[32];
    if (![self send:c len:8 reply:r expect:STABLE] || (r[5] & 7) > 6) return 0;
    return kRates[r[5] & 7];
}
- (double)rate {
    double a = [self rateForOpcode:0x18], b = [self rateForOpcode:0x19];
    return a == b ? a : 0;
}
- (BOOL)setRate:(double)hz {
    UInt8 code = 0xff;
    for (UInt8 i = 0; i < 7; i++) if (kRates[i] == hz) code = i;
    if (code == 0xff) return NO;
    for (UInt8 op = 0x18; op <= 0x19; op++) {
        UInt8 c[] = {CONTROL, UNIT, op, 0, 0x90, code, 0xff, 0xff}, r[32];
        if (![self send:c len:8 reply:r expect:ACCEPTED]) return NO;
    }
    usleep(300000);   // BridgeCo firmware needs time to relock before it answers correctly
    return [self rate] == hz;
}
// Plug counts: unit gives isoIn, isoOut, extIn, extOut; subunit gives in, out.
- (BOOL)plugs:(UInt8)subunit into:(UInt8 *)out {
    UInt8 c[] = {STATUS, subunit, 0x02, 0x00, 0xff, 0xff, 0xff, 0xff}, r[32];
    if (![self send:c len:8 reply:r expect:STABLE]) return NO;
    memcpy(out, r + 4, 4);
    return YES;
}
// BridgeCo extended plug info, info type 0 = plug type.
- (int)typeOfPlug:(UInt8)plug subunit:(UInt8)su output:(BOOL)output {
    BOOL u = su == UNIT;
    UInt8 c[] = {STATUS, su, 0x02, 0xc0, output, u ? 0 : 1, u ? 1 : plug, u ? plug : 0xff, 0xff, 0x00, 0xff, 0xff};
    UInt8 r[32];
    return [self send:c len:12 reply:r expect:STABLE] ? r[10] : -1;
}
- (int)syncPlug {
    if (self.knownSync) return self.knownSync - 1;
    UInt8 n[4];
    if (![self plugs:MSU into:n]) return -1;
    for (UInt8 i = 0; i < MIN(n[0], 32); i++)
        if ([self typeOfPlug:i subunit:MSU output:NO] == PLUG_SYNC) { self.knownSync = i + 1; return i; }
    return -1;
}
- (NSArray<ClockSource *> *)clockSources {
    int dst = [self syncPlug];
    UInt8 m[4], u[4];
    NSMutableArray *found = [NSMutableArray array]; int digital = 0;
    if (dst < 0 || ![self plugs:MSU into:m] || ![self plugs:UNIT into:u]) return found;
    void (^add)(UInt8, UInt8, NSString *) = ^(UInt8 su, UInt8 plug, NSString *name) {
        // An inquiry asks whether the change would be possible without making it.
        UInt8 c[] = {INQUIRY, UNIT, 0x1a, 0x0f, su, plug, MSU, (UInt8)dst}, r[32];
        // The answer is only logged: some firmware may answer inquiries wrongly, and setClock:
        // reads the setting back, so an option the unit refuses does no harm.
        [self send:c len:8 reply:r expect:STABLE];
        ClockSource *s = [ClockSource new]; s.name = name; s.value = su << 8 | plug;
        [found addObject:s];
    };
    for (UInt8 i = 0; i < MIN(m[1], 32); i++)
        if ([self typeOfPlug:i subunit:MSU output:YES] == PLUG_SYNC) add(MSU, i, @"Internal");
    for (UInt8 i = 0; i < MIN(u[2], 32); i++)
        if ([self typeOfPlug:i subunit:UNIT output:NO] == PLUG_DIGITAL)
            add(UNIT, 0x80 + i, ++digital > 1 ? [NSString stringWithFormat:@"S/PDIF %d", digital] : @"S/PDIF");
    return found;
}
- (UInt32)clock {
    int dst = [self syncPlug];
    UInt8 c[] = {STATUS, UNIT, 0x1a, 0xff, 0xff, 0xff, MSU, (UInt8)dst}, r[32];
    return dst >= 0 && [self send:c len:8 reply:r expect:STABLE] ? r[4] << 8 | r[5] : UINT32_MAX;
}
// Output status, the top 3 bits of the signal source reply; -1 = no answer. By the AV/C standard
// 1 means "not in effect", but a real FP10 answers 1 while locked to S/PDIF, so this is not a
// lock indicator. Kept for the report only.
- (int)clockStatus {
    int dst = [self syncPlug];
    UInt8 c[] = {STATUS, UNIT, 0x1a, 0xff, 0xff, 0xff, MSU, (UInt8)dst}, r[32];
    return dst >= 0 && [self send:c len:8 reply:r expect:STABLE] ? r[3] >> 5 : -1;
}
- (BOOL)setClock:(UInt32)v {
    int dst = [self syncPlug];
    UInt8 c[] = {CONTROL, UNIT, 0x1a, 0x0f, v >> 8, v & 0xff, MSU, (UInt8)dst}, r[32];
    if (dst < 0 || ![self send:c len:8 reply:r expect:ACCEPTED]) return NO;
    usleep(300000);
    return [self clock] == v;
}
@end

#pragma mark Finding the unit

static id prop(io_service_t s, CFStringRef k) {
    return CFBridgingRelease(IORegistryEntrySearchCFProperty(s, kIOServicePlane, k, NULL,
        kIORegistryIterateRecursively | kIORegistryIterateParents));
}
static BOOL isFP10Name(NSString *n) {
    n = n.uppercaseString;
    return [n containsString:@"FP10"] || [n containsString:@"FIREPOD"];
}
static NSArray<Unit *> *findUnits(NSMutableString *log) {
    io_iterator_t it = 0; NSMutableArray *found = [NSMutableArray array];
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, IOServiceMatching("IOFireWireAVCUnit"), &it)) return found;
    for (io_service_t s; (s = IOIteratorNext(it)); IOObjectRelease(s)) {
        NSString *name = prop(s, CFSTR("FireWire Product Name"));
        UInt64 guid = [prop(s, CFSTR("GUID")) unsignedLongLongValue];
        UInt32 model = [prop(s, CFSTR("Model_ID")) unsignedIntValue];
        [log appendFormat:@"AV/C unit: %@ (%04d), vendor %06llx, model %06x\n", name, (int)(guid & 0xfff), guid >> 40, model];
        if (!(isFP10Name(name) || (guid >> 40 == 0x000a92 && model == 0x010066))) continue;
        IOCFPlugInInterface **pl = NULL; SInt32 score; IOFireWireAVCLibUnitInterface **avc = NULL;
        IOReturn e = IOCreatePlugInInterfaceForService(s, kIOFireWireAVCLibUnitTypeID, kIOCFPlugInInterfaceID, &pl, &score);
        if (!e && pl) (*pl)->QueryInterface(pl, CFUUIDGetUUIDBytes(kIOFireWireAVCLibUnitInterfaceID), (void **)&avc);
        if (!avc) {
            [log appendFormat:@"Could not open a command channel (0x%08x)\n", e];
            if (pl) IODestroyPlugInInterface(pl);
            continue;
        }
        // Commands work without open(), which is exclusive and would fight Apple's audio driver.
        Unit *u = [Unit new]; u.name = name ?: @"FP10"; u.guid = guid; u.model = model; u.log = [NSMutableString string];
        u.plugin = pl; u.avc = avc;
        u.transport = ^IOReturn(const UInt8 *c, UInt32 n, UInt8 *r, UInt32 *rn) {
            return (*avc)->AVCCommand(avc, c, n, r, rn);
        };
        [found addObject:u];
    }
    IOObjectRelease(it);
    return found;
}

#pragma mark Core Audio

static AudioObjectPropertyAddress addr(AudioObjectPropertySelector s) {
    return (AudioObjectPropertyAddress){s, kAudioObjectPropertyScopeGlobal, 0};
}
static NSData *caGet(AudioObjectID o, AudioObjectPropertySelector sel) {
    AudioObjectPropertyAddress a = addr(sel); UInt32 n = 0;
    if (AudioObjectGetPropertyDataSize(o, &a, 0, NULL, &n)) return nil;
    NSMutableData *d = [NSMutableData dataWithLength:n];
    if (AudioObjectGetPropertyData(o, &a, 0, NULL, &n, d.mutableBytes)) return nil;
    d.length = n;
    return d;
}
static NSString *caName(AudioObjectID o) {
    CFStringRef s = NULL; UInt32 n = sizeof s; AudioObjectPropertyAddress a = addr(kAudioObjectPropertyName);
    return AudioObjectGetPropertyData(o, &a, 0, NULL, &n, &s) ? nil : CFBridgingRelease(s);
}
static NSArray<NSNumber *> *findAudioDevices(NSMutableString *log) {
    NSData *d = caGet(kAudioObjectSystemObject, kAudioHardwarePropertyDevices);
    const AudioObjectID *ids = d.bytes; NSMutableArray *found = [NSMutableArray array];
    for (NSUInteger i = 0; i < d.length / sizeof *ids; i++) {
        NSData *t = caGet(ids[i], kAudioDevicePropertyTransportType);
        UInt32 tr = t.length == 4 ? *(const UInt32 *)t.bytes : 0;
        if (tr != kAudioDeviceTransportTypeFireWire) continue;   // also skips aggregates
        NSString *n = caName(ids[i]);
        [log appendFormat:@"FireWire audio device: %@\n", n];
        if (isFP10Name(n)) [found addObject:@(ids[i])];
    }
    return found;
}
// Apple's driver names units "%s (%04ld)" with the low 12 bits of the hardware ID.
static int numberInName(NSString *n) {
    NSRange r = [n rangeOfString:@"\\([0-9]{4}\\)$" options:NSRegularExpressionSearch];
    return r.length ? [n substringWithRange:NSMakeRange(r.location + 1, 4)].intValue : -1;
}
static double caRate(AudioObjectID o) {
    NSData *d = caGet(o, kAudioDevicePropertyNominalSampleRate);
    return d.length == 8 ? *(const Float64 *)d.bytes : 0;
}
static NSArray<NSNumber *> *caRates(AudioObjectID o) {
    NSData *d = caGet(o, kAudioDevicePropertyAvailableNominalSampleRates);
    const AudioValueRange *r = d.bytes; NSMutableOrderedSet *s = [NSMutableOrderedSet orderedSet];
    for (NSUInteger i = 0; i < d.length / sizeof *r; i++) [s addObject:@(r[i].mMinimum)];
    return s.array;
}
static NSArray<ClockSource *> *caClocks(AudioObjectID o) {
    NSData *d = caGet(o, kAudioDevicePropertyClockSources);
    const UInt32 *v = d.bytes; NSMutableArray *out = [NSMutableArray array];
    for (NSUInteger i = 0; i < d.length / 4; i++) {
        UInt32 id_ = v[i], n = sizeof(AudioValueTranslation); CFStringRef s = NULL;
        AudioValueTranslation t = {&id_, 4, &s, sizeof s};
        AudioObjectPropertyAddress a = addr(kAudioDevicePropertyClockSourceNameForIDCFString);
        AudioObjectGetPropertyData(o, &a, 0, NULL, &n, &t);
        ClockSource *c = [ClockSource new]; c.value = id_; c.viaDriver = YES;
        c.name = s ? CFBridgingRelease(s) : [NSString stringWithFormat:@"Source %u", id_];
        [out addObject:c];
    }
    return out;
}
static BOOL caSet(AudioObjectID o, AudioObjectPropertySelector sel, const void *v, UInt32 n) {
    AudioObjectPropertyAddress a = addr(sel);
    return AudioObjectSetPropertyData(o, &a, 0, NULL, n, v) == noErr;
}

// One FP10: its control connection, its audio device, or both.
@interface Box : NSObject
@property Unit *unit; @property AudioObjectID dev; @property NSString *name;
@end
@implementation Box @end

// Pairs only on an unambiguous number, so a change never goes to the wrong FP10.
static NSArray<Box *> *pair(NSArray<Unit *> *units, NSArray<NSNumber *> *devs, NSArray<NSString *> *names) {
    NSMutableArray<Box *> *out = [NSMutableArray array]; NSCountedSet *seen = [NSCountedSet set];
    NSMutableIndexSet *used = [NSMutableIndexSet indexSet];
    for (Unit *u in units) [seen addObject:@(u.number)];
    for (Unit *u in units) {
        Box *b = [Box new]; b.unit = u; b.name = [NSString stringWithFormat:@"%@ (%04d)", u.name, u.number];
        NSIndexSet *hit = [names indexesOfObjectsPassingTest:^BOOL(NSString *n, NSUInteger i, BOOL *stop) {
            return numberInName(n) == u.number; }];
        if (hit.count == 1 && [seen countForObject:@(u.number)] == 1) {
            b.dev = devs[hit.firstIndex].unsignedIntValue; b.name = names[hit.firstIndex]; [used addIndexes:hit];
        }
        [out addObject:b];
    }
    for (NSUInteger i = 0; i < devs.count; i++) if (![used containsIndex:i]) {
        Box *b = [Box new]; b.dev = devs[i].unsignedIntValue; b.name = names[i]; [out addObject:b];
    }
    [out sortUsingComparator:^(Box *a, Box *b) { return [a.name compare:b.name]; }];
    return out;
}
static NSArray<Box *> *findBoxes(NSMutableString *log) {
    NSArray *devs = findAudioDevices(log); NSMutableArray *names = [NSMutableArray array];
    for (NSNumber *d in devs) [names addObject:caName(d.unsignedIntValue) ?: @"FP10"];
    return pair(findUnits(log), devs, names);
}

// Apple's driver offers "Device" (the FP10 is the clock) and "Mac" (the FP10 follows the Mac).
// Which clock the FP10 itself uses, internal or S/PDIF, is set in the unit. So when the unit
// answers, its own sources stand in for "Device".
enum { DRIVER_DEVICE = 'int0' };
static NSArray<ClockSource *> *mergeClocks(NSArray<ClockSource *> *own, NSArray<ClockSource *> *driver) {
    if (!own.count) return driver;
    NSMutableArray *all = [own mutableCopy];
    for (ClockSource *c in driver) if (c.value != DRIVER_DEVICE) [all addObject:c];
    return all;
}
static NSInteger currentClock(NSArray<ClockSource *> *all, UInt32 ownNow, UInt32 driverNow) {
    for (NSUInteger i = 0; i < all.count; i++) if (all[i].viaDriver && all[i].value == driverNow) return i;
    for (NSUInteger i = 0; i < all.count; i++) if (!all[i].viaDriver && all[i].value == ownNow) return i;
    return -1;
}
static UInt32 caClock(AudioObjectID o) {
    NSData *d = o ? caGet(o, kAudioDevicePropertyClockSource) : nil;
    return d.length == 4 ? *(const UInt32 *)d.bytes : UINT32_MAX;
}

#pragma mark Input meters

enum { INPUTS = 10 };
static _Atomic float peaks[INPUTS];   // highest level since the window last looked

// Real-time thread: keeps only peak values, never the audio itself.
static void collectPeaks(const AudioBufferList *in) {
    UInt32 base = 0;
    for (UInt32 b = 0; in && b < in->mNumberBuffers; b++) {
        const AudioBuffer *buf = &in->mBuffers[b]; UInt32 n = buf->mNumberChannels;
        const Float32 *x = buf->mData;
        UInt32 frames = n && x ? buf->mDataByteSize / (n * sizeof *x) : 0;
        for (UInt32 c = 0; c < n && base + c < INPUTS; c++) {
            float top = atomic_load_explicit(&peaks[base + c], memory_order_relaxed);
            for (UInt32 f = 0; f < frames; f++) top = fmaxf(top, fabsf(x[f * n + c]));
            atomic_store_explicit(&peaks[base + c], top, memory_order_relaxed);
        }
        base += n;
    }
}
static OSStatus meterProc(AudioObjectID d, const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *inT,
                          AudioBufferList *out, const AudioTimeStamp *outT, void *ctx) {
    collectPeaks(in);
    for (UInt32 b = 0; out && b < out->mNumberBuffers; b++)   // adds silence to the outputs
        if (out->mBuffers[b].mData) memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);
    return noErr;
}
static double toDB(double x) { return x > 0 ? 20 * log10(x) : -INFINITY; }

@interface Meter : NSView
@property double left, right;   // linear peaks
@end
@implementation Meter
- (NSSize)intrinsicContentSize { return NSMakeSize(190, 13); }
- (void)drawRect:(NSRect)r {
    double v[2] = {self.left, self.right};
    for (int i = 0; i < 2; i++) {   // left on top, -60 to 0 dB
        NSRect bar = NSMakeRect(0, i ? 0 : 7, self.bounds.size.width, 6);
        [NSColor.quaternaryLabelColor setFill]; NSRectFill(bar);
        double db = toDB(v[i]); bar.size.width *= fmin(fmax((db + 60) / 60, 0), 1);
        [(db > -1 ? NSColor.systemRedColor : db > -12 ? NSColor.systemYellowColor : NSColor.systemGreenColor) setFill];
        NSRectFill(bar);
    }
}
@end

#pragma mark Simulated unit, for --selftest and --demo

static Unit *simulatedUnit(int number) {
    __block UInt8 rate = 2, src[2] = {MSU, 7};
    Unit *u = [Unit new]; u.name = @"Simulated FP10"; u.guid = 0x000a920000000000 | number; u.model = 0x010066;
    u.log = [NSMutableString string];
    UInt8 *srcp = malloc(2); srcp[0] = src[0]; srcp[1] = src[1];
    u.transport = ^IOReturn(const UInt8 *c, UInt32 n, UInt8 *r, UInt32 *rn) {
        memcpy(r, c, n); *rn = n;
        UInt8 ok = c[0] == CONTROL ? ACCEPTED : STABLE; r[0] = 0x08;   // default: not implemented
        if ((c[2] == 0x18 || c[2] == 0x19) && c[1] == UNIT) {
            if (c[0] == CONTROL) { if (c[5] < 1 || c[5] > 4) return 0; rate = c[5]; }
            r[4] = 0x90; r[5] = rate; r[0] = ok;
        } else if (c[2] == 0x02 && c[3] == 0x00) {
            UInt8 un[] = {2, 2, 2, 2}, mu[] = {8, 8, 0xff, 0xff};
            memcpy(r + 4, c[1] == UNIT ? un : mu, 4); r[0] = ok;
        } else if (c[2] == 0x02 && c[3] == 0xc0) {
            UInt8 p = c[1] == UNIT ? c[7] : c[6];
            // As the real FP10 answers: plugs 0-5 audio, 6 MIDI, 7 sync, and one byte shorter than asked.
            r[10] = c[1] == UNIT ? (p == 1 ? PLUG_DIGITAL : 4) : p == 7 ? PLUG_SYNC : p == 6 ? 2 : 0;
            r[0] = ok; *rn = 11;
        } else if (c[2] == 0x1a && c[7] == 7) {
            if (c[0] != STATUS && !((c[4] == MSU && c[5] == 7) || (c[4] == UNIT && c[5] == 0x81))) return 0;
            if (c[0] == CONTROL) { srcp[0] = c[4]; srcp[1] = c[5]; }
            if (c[0] == STATUS) { r[3] = srcp[0] == UNIT ? 0x30 : 0x10; r[4] = srcp[0]; r[5] = srcp[1]; }
            r[0] = ok;
        }
        return 0;
    };
    return u;
}

#pragma mark Read-only report and self-test

static NSString *report(NSArray<Box *> *sim) {
    NSMutableString *s = [NSMutableString stringWithFormat:@"FP10 Control for Mac 1.0 report (read-only)\nmacOS %@\n",
        NSProcessInfo.processInfo.operatingSystemVersionString];
    NSArray<Box *> *boxes = sim ?: findBoxes(s);
    if (!boxes.count) [s appendString:@"No FP10 found\n"];
    for (Box *b in boxes) {
        [s appendFormat:@"\n=== %@\nAudio device: %@\n", b.name, b.dev ? @"yes" : @"none"];
        if (b.dev) {
            [s appendFormat:@"  rate %.0f, rates %@\n", caRate(b.dev), [caRates(b.dev) componentsJoinedByString:@" "]];
            for (ClockSource *c in caClocks(b.dev)) [s appendFormat:@"  driver clock %u: %@%@\n", c.value, c.name,
                c.value == caClock(b.dev) ? @" (current)" : @""];
        }
        for (UInt32 e = 1; b.dev && e <= 10; e++) {
            AudioObjectPropertyAddress a = {kAudioObjectPropertyElementName, kAudioObjectPropertyScopeOutput, e};
            CFStringRef cn = NULL; UInt32 n = sizeof cn;
            if (!AudioObjectGetPropertyData(b.dev, &a, 0, NULL, &n, &cn) && cn) [s appendFormat:@"  output channel %u: %@\n", e, CFBridgingRelease(cn)];
        }
        Unit *u = b.unit;
        [s appendFormat:@"Control connection: %@\n", u ? @"yes" : @"none"];
        if (!u) continue;
        u.log = [NSMutableString string];
        [s appendFormat:@"  rate %.0f\n", u.rate];
        for (ClockSource *c in u.clockSources) [s appendFormat:@"  unit clock %04x: %@\n", c.value, c.name];
        [s appendFormat:@"  current unit clock %04x, status %d (not a lock indicator)\n", u.clock, u.clockStatus];
        [s appendFormat:@"Commands sent:\n%@", u.log];
    }
    return s;
}
static int selftest(void) {
    __block int bad = 0;
    void (^check)(BOOL, const char *) = ^(BOOL ok, const char *what) { printf("%s  %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    Unit *u = simulatedUnit(101);
    check(u.rate == 48000, "read rate");
    check([u setRate:96000] && u.rate == 96000, "set rate 96k");
    check(![u setRate:192000] && u.rate == 96000, "unit refuses 192k, rate unchanged");
    NSArray<ClockSource *> *c = u.clockSources;
    check(c.count == 2 && [c[0].name isEqual:@"Internal"] && [c[1].name isEqual:@"S/PDIF"], "list clock sources");
    check(u.clock == c[0].value, "read clock");
    check([u setClock:c[1].value] && u.clock == c[1].value, "set clock to S/PDIF");
    // Two streams, as a driver may split them: 8 interleaved channels, then 2 for S/PDIF.
    Float32 a8[16] = {0}, a2[4] = {0}; a8[0] = 0.5f; a8[8 + 7] = -0.25f; a2[2 + 1] = -1.0f;
    struct { UInt32 n; AudioBuffer b[2]; } bl = {2, {{8, sizeof a8, a8}, {2, sizeof a2, a2}}};
    collectPeaks((const AudioBufferList *)&bl);
    check(peaks[0] == 0.5f && peaks[7] == 0.25f && peaks[8] == 0 && peaks[9] == 1.0f && peaks[3] == 0, "meters read the right channels");
    a8[0] = 0.1f; collectPeaks((const AudioBufferList *)&bl);
    check(peaks[0] == 0.5f && fabs(toDB(0.5) + 6.02) < 0.01, "meters hold the peak until shown");
    // As seen on a real Monterey setup: three units, driver clocks "Device" and "Mac".
    NSArray *names = @[@"PreSonus FIREPOD (0101)", @"PreSonus FIREPOD (3033)", @"PreSonus FIREPOD (0202)"];
    NSArray<Box *> *b = pair(@[simulatedUnit(202), simulatedUnit(101), simulatedUnit(3033)], @[@11, @12, @13], names);
    check(b.count == 3 && b[0].dev == 11 && b[0].unit.number == 101 && b[1].dev == 13 && b[1].unit.number == 202
        && b[2].dev == 12 && b[2].unit.number == 3033, "three units matched to their audio devices");
    b = pair(@[simulatedUnit(101), simulatedUnit(101)], @[@11], @[names[0]]);
    BOOL guessed = NO; for (Box *x in b) guessed |= x.dev && x.unit;
    check(b.count == 3 && !guessed, "ambiguous units are not guessed");
    ClockSource *dv = [ClockSource new], *mac = [ClockSource new];
    dv.name = @"Device"; dv.value = 1768846384; dv.viaDriver = YES; mac.name = @"Mac"; mac.value = 1702392881; mac.viaDriver = YES;
    NSArray<ClockSource *> *all = mergeClocks(c, @[dv, mac]);
    check([[all valueForKey:@"name"] isEqual:@[@"Internal", @"S/PDIF", @"Mac"]], "S/PDIF listed next to Apple's driver clocks");
    check(currentClock(all, c[1].value, dv.value) == 1 && currentClock(all, c[0].value, mac.value) == 2, "current clock shown correctly");
    check([mergeClocks(@[], @[dv, mac]) count] == 2, "driver clocks kept if the unit does not answer");
    Transport full = u.transport;
    u.transport = ^IOReturn(const UInt8 *a, UInt32 n, UInt8 *b, UInt32 *m) {
        IOReturn e = full(a, n, b, m); if (a[0] == INQUIRY) b[0] = 0x08; return e; };
    check(u.clockSources.count == 2, "S/PDIF listed even if inquiry is unsupported");
    u.transport = full;
    check(![u setClock:0xff80] && u.clock == c[1].value, "refused clock source leaves setting alone");
    BOOL onlyReads = YES;
    Box *rb = [Box new]; rb.name = @"sim"; rb.unit = simulatedUnit(101);
    NSString *r = report(@[rb]);
    for (NSString *l in [r componentsSeparatedByString:@"\n"]) if ([l hasPrefix:@"> 00"]) onlyReads = NO;
    check(onlyReads && [r containsString:@"> 01"], "report sends no control commands");
    u.transport = ^IOReturn(const UInt8 *a, UInt32 n, UInt8 *b, UInt32 *m) { return kIOReturnNotOpen; };
    check(u.rate == 0 && ![u setRate:48000] && u.clockSources.count == 0 && u.clockStatus == -1 && u.lastError == kIOReturnNotOpen, "unreachable unit handled");
    return bad != 0;
}

#pragma mark Window

@interface Panel : NSObject <NSApplicationDelegate>
@property BOOL demo; @property NSArray<Box *> *boxes; @property Unit *unit; @property AudioObjectID dev;
@property NSWindow *window; @property NSTextField *status, *note, *lock;
@property NSPopUpButton *picker, *rate, *clock; @property NSArray<ClockSource *> *clocks;
@property NSMutableArray<NSTextField *> *meterText; @property NSMutableArray<Meter *> *meters;
@property NSButton *showMeters; @property NSTimer *meterTimer; @property AudioObjectID meterDev; @property AudioDeviceIOProcID meterID;
@end

@implementation Panel
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    NSMenu *bar = [NSMenu new], *app = [NSMenu new]; NSMenuItem *i = [NSMenuItem new];
    [app addItemWithTitle:@"Quit FP10 Control for Mac" action:@selector(terminate:) keyEquivalent:@"q"];
    i.submenu = app; [bar addItem:i]; NSApp.mainMenu = bar;

    self.status = [NSTextField labelWithString:@""]; self.status.font = [NSFont boldSystemFontOfSize:14];
    self.note = [NSTextField wrappingLabelWithString:@""]; self.note.textColor = NSColor.secondaryLabelColor;
    [self.note.widthAnchor constraintEqualToConstant:420].active = YES;
    self.rate = [NSPopUpButton new]; self.rate.target = self; self.rate.action = @selector(changeRate:);
    self.clock = [NSPopUpButton new]; self.clock.target = self; self.clock.action = @selector(changeClock:);
    self.lock = [NSTextField labelWithString:@""]; self.lock.textColor = NSColor.secondaryLabelColor;
    self.picker = [NSPopUpButton new]; self.picker.target = self; self.picker.action = @selector(pick:);
    NSMutableArray *rows = [@[@[[NSTextField labelWithString:@"Unit"], self.picker], @[[NSTextField labelWithString:@"Sample rate"], self.rate],
                              @[[NSTextField labelWithString:@"Clock source"], [NSStackView stackViewWithViews:@[self.clock, self.lock]]]] mutableCopy];
    self.showMeters = [NSButton checkboxWithTitle:@"Show" target:self action:@selector(toggleMeters:)];
    [rows addObject:@[[NSTextField labelWithString:@"Input levels"], self.showMeters]];
    self.meters = [NSMutableArray array]; self.meterText = [NSMutableArray array];
    for (int k = 1; k <= INPUTS / 2; k++) {
        Meter *m = [Meter new]; NSTextField *l = [NSTextField labelWithString:@"–"];
        m.accessibilityLabel = [NSString stringWithFormat:@"Inputs %d and %d level", k * 2 - 1, k * 2];
        [self.meters addObject:m]; [self.meterText addObject:l];
        [rows addObject:@[[NSTextField labelWithString:[NSString stringWithFormat:k == 5 ? @"Inputs %d/%d (S/PDIF)" : @"Inputs %d/%d", k * 2 - 1, k * 2]],
                          [NSStackView stackViewWithViews:@[m, l]]]];
    }
    NSGridView *grid = [NSGridView gridViewWithViews:rows]; grid.rowSpacing = 10; grid.columnSpacing = 14;
    grid.rowAlignment = NSGridRowAlignmentFirstBaseline;
    [grid setContentHuggingPriority:NSLayoutPriorityRequired - 1 forOrientation:NSLayoutConstraintOrientationVertical];
    NSStackView *buttons = [NSStackView stackViewWithViews:@[
        [NSButton buttonWithTitle:@"Refresh" target:self action:@selector(refresh:)],
        [NSButton buttonWithTitle:@"Save Report…" target:self action:@selector(save:)]]];
    NSStackView *all = [NSStackView stackViewWithViews:@[self.status, self.note, grid, buttons]];
    all.orientation = NSUserInterfaceLayoutOrientationVertical; all.alignment = NSLayoutAttributeLeading;
    all.spacing = 14; all.edgeInsets = NSEdgeInsetsMake(20, 20, 20, 20);
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 460, 380)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"FP10 Control for Mac"; self.window.contentView = all;
    if (self.demo) {
        NSMutableArray *a = [NSMutableArray array];
        for (NSNumber *n in @[@101, @202, @3033]) [a addObject:simulatedUnit(n.intValue)];
        self.boxes = pair(a, @[], @[]);
    }
    [self refresh:nil];
    [self.window setContentSize:all.fittingSize];
    [self.window center]; [self.window makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return YES; }

- (void)refresh:(id)sender {
    if (!self.demo) self.boxes = findBoxes(nil);
    NSString *was = self.picker.titleOfSelectedItem;
    [self.picker removeAllItems];
    for (Box *b in self.boxes) [self.picker.menu addItemWithTitle:b.name action:nil keyEquivalent:@""];
    self.picker.enabled = self.boxes.count > 0;
    if (was && [self.picker indexOfItemWithTitle:was] >= 0) [self.picker selectItemWithTitle:was];
    [self pick:nil];
}
- (void)pick:(id)sender {
    NSInteger bi = self.picker.indexOfSelectedItem;
    Box *b = bi >= 0 && bi < (NSInteger)self.boxes.count ? self.boxes[bi] : nil;
    self.unit = b.unit; self.dev = b.dev;
    self.showMeters.enabled = self.dev || self.demo;
    if (self.showMeters.state && self.meterDev != self.dev) [self toggleMeters:nil];   // follow the chosen unit
    Unit *u = self.unit; u.log = [NSMutableString string];
    double own = u.rate;   // also tells us whether the unit answers
    BOOL silent = b && (!u || u.lastError);
    self.status.stringValue = !b ? @"No FP10 found" : self.boxes.count == 1 ? @"1 FP10 connected"
        : [NSString stringWithFormat:@"%lu FP10s connected", self.boxes.count];
    self.note.stringValue = self.demo ? @"Demo mode: these are simulated units."
        : !b ? @"Connect the FP10 by FireWire, turn it on, then choose Refresh."
        : silent ? [NSString stringWithFormat:@"This FP10 isn't answering control commands (0x%08x), so S/PDIF isn't available.", u.lastError]
        : self.dev ? @"macOS audio driver active."
        : @"This macOS has no FireWire audio driver, so the unit can be controlled but can't play or record.";

    double now = self.dev ? caRate(self.dev) : own;
    NSArray *rates = self.dev ? caRates(self.dev) : u ? @[@44100, @48000, @88200, @96000] : @[];
    [self.rate removeAllItems];
    for (NSNumber *r in rates) {
        [self.rate addItemWithTitle:[NSString stringWithFormat:@"%g kHz", r.doubleValue / 1000]];
        self.rate.lastItem.representedObject = r;
    }
    NSUInteger ri = [rates indexOfObject:@(now)];
    [self.rate selectItemAtIndex:ri == NSNotFound ? -1 : (NSInteger)ri];
    self.rate.enabled = ri != NSNotFound;

    self.clocks = mergeClocks(u.clockSources ?: @[], self.dev ? caClocks(self.dev) : @[]);
    [self.clock removeAllItems];
    for (ClockSource *c in self.clocks) [self.clock.menu addItemWithTitle:c.name action:nil keyEquivalent:@""];
    NSInteger ci = currentClock(self.clocks, u ? u.clock : UINT32_MAX, caClock(self.dev));
    [self.clock selectItemAtIndex:ci]; self.clock.enabled = self.clocks.count > 1 || (self.clocks.count && ci < 0);

    BOOL spdif = ci >= 0 && !self.clocks[ci].viaDriver && self.clocks[ci].value >> 8 == UNIT;
    self.lock.stringValue = spdif ? @"Front light is blue when locked" : @"";

}
// Meters run only while "Show" is ticked: reading inputs needs microphone permission and starts the audio device.
- (void)stopMeters {
    [self.meterTimer invalidate]; self.meterTimer = nil;
    if (self.meterID) { AudioDeviceStop(self.meterDev, self.meterID); AudioDeviceDestroyIOProcID(self.meterDev, self.meterID); }
    self.meterID = NULL; self.meterDev = 0;
    for (int i = 0; i < INPUTS; i++) atomic_store(&peaks[i], 0);
    for (NSUInteger k = 0; k < self.meters.count; k++) {
        self.meters[k].left = self.meters[k].right = 0; self.meters[k].needsDisplay = YES; self.meterText[k].stringValue = @"–";
    }
}
- (void)toggleMeters:(id)x {
    [self stopMeters];
    if (!self.showMeters.state) return;
    if (!self.dev && !self.demo) { self.showMeters.state = NSControlStateValueOff; return; }
    if (self.demo) { [self startTimer]; return; }
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self startMeters:ok]; });
    }];
}
- (void)startMeters:(BOOL)allowed {
    if (!self.showMeters.state || self.meterID || !self.dev) return;   // changed while the question was open
    AudioDeviceIOProcID p = NULL; OSStatus e = noErr;
    if (allowed) {
        self.meterDev = self.dev;
        e = AudioDeviceCreateIOProcID(self.dev, meterProc, NULL, &p); self.meterID = p;
        if (!e) e = AudioDeviceStart(self.dev, p);
    }
    if (!allowed || e) {
        [self stopMeters]; self.showMeters.state = NSControlStateValueOff;
        self.note.stringValue = allowed ? [NSString stringWithFormat:@"Could not start the input meters (error %d).", (int)e]
            : @"To see input levels, allow FP10 Control for Mac under Microphone in the Privacy settings, then reopen it.";
        return;
    }
    [self startTimer];
}
- (void)startTimer {
    self.meterTimer = [NSTimer timerWithTimeInterval:0.05 target:self selector:@selector(drawMeters:) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.meterTimer forMode:NSRunLoopCommonModes];
}
- (void)drawMeters:(id)t {
    for (NSUInteger k = 0; k < self.meters.count; k++) {
        Meter *m = self.meters[k];
        double l = atomic_exchange(&peaks[k * 2], 0), r = atomic_exchange(&peaks[k * 2 + 1], 0);
        m.left = fmax(l, m.left * 0.84); m.right = fmax(r, m.right * 0.84);   // falls about 30 dB a second
        m.needsDisplay = YES;
        double db = toDB(fmax(m.left, m.right));
        self.meterText[k].stringValue = db > -90 ? [NSString stringWithFormat:@"%ld dB", lrint(db)] : @"silent";
    }
}
- (void)result:(BOOL)ok what:(NSString *)what {
    [self refresh:nil];
    if (!ok) self.note.stringValue = [NSString stringWithFormat:@"The FP10 did not accept the new %@.", what];
}
- (void)changeRate:(id)x {
    Float64 hz = [self.rate.selectedItem.representedObject doubleValue];
    BOOL ok = self.dev ? caSet(self.dev, kAudioDevicePropertyNominalSampleRate, &hz, sizeof hz) : [self.unit setRate:hz];
    if (self.dev) usleep(400000);   // Core Audio applies this asynchronously
    [self result:ok what:@"sample rate"];
}
- (void)changeClock:(id)x {
    ClockSource *c = self.clocks[self.clock.indexOfSelectedItem]; UInt32 v = c.value; BOOL ok;
    if (c.viaDriver) ok = caSet(self.dev, kAudioDevicePropertyClockSource, &v, 4);
    else {
        // Leave "Mac" mode first, so the FP10's own clock is the one in charge.
        UInt32 device = DRIVER_DEVICE;
        if (self.dev && caClock(self.dev) != device) { caSet(self.dev, kAudioDevicePropertyClockSource, &device, 4); usleep(400000); }
        ok = [self.unit setClock:v];
    }
    [self result:ok what:@"clock source"];
}
- (void)save:(id)x { [self saveText:report(self.demo ? self.boxes : nil) as:@"FP10 report.txt"]; }
- (void)saveText:(NSString *)text as:(NSString *)name {
    NSSavePanel *p = [NSSavePanel savePanel]; p.nameFieldStringValue = name;
    if ([p runModal] != NSModalResponseOK) return;
    NSError *e = nil;
    if (![text writeToURL:p.URL atomically:YES encoding:NSUTF8StringEncoding error:&e]) [[NSAlert alertWithError:e] runModal];
}
@end

int main(int argc, const char **argv) { @autoreleasepool {
    NSString *arg = argc > 1 ? @(argv[1]) : @"";
    if ([arg isEqual:@"--selftest"]) return selftest();
    if ([arg isEqual:@"--report"]) { printf("%s", report(nil).UTF8String); return 0; }
    [NSApplication sharedApplication]; NSApp.activationPolicy = NSApplicationActivationPolicyRegular;
    static Panel *p; p = [Panel new]; p.demo = [arg isEqual:@"--demo"];
    NSApp.delegate = p; [NSApp run];
} return 0; }
