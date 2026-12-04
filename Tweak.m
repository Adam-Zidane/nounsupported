// NoUnsupported v0.3.5 - SpringBoard only. Author: Zidane Adam.
//
// 1) Patches SBUIController so SpringBoard never reports an unsupported / charge-incapable
//    charging accessory (same idea as the old SupportTheUnsupported).
// 2) Hides the accessory prompts: alerts AND lock screen labels such as
//    "Unlock iPhone to use accessories" / "This accessory may not be supported".
// 3) Writes a power diagnostics log to /var/mobile/nounsupported.log (read from the
//    AppleSmartBattery registry entry) so we can see WHY a cable is not charging.
//
// 4) Charge confirmation: one short vibration when the phone is REALLY charging (checked ~2.5 s
//    after the cable goes in, so a false start that drops again does not count). No vibration =
//    unplug and plug again; no need to look at the status bar. Create the file
//    /var/mobile/nounsupported_nobuzz to turn the vibration off.
//
// 5) v0.3.4: the charge check now waits 6 s and needs a stable link (v0.3.3 buzzed at 2.5 s and the
//    link then dropped 2 s later). ONE buzz = stable charging. TWO quick buzzes = the cable dropped
//    within 8 s of plugging in (a "bounce") -> plug again. Every bounce is written to the log.
//
// 6) v0.3.5: the v0.3.4 log showed silent failures: the cable touched the port and the adapter
//    became "usb host" (100 mA, ExternalConnected=0), but the battery state never changed, so no
//    buzz and no log line. Now that case is logged as WEAK LINK and gives the two-buzz warning.
//
// Honest limit: this tweak changes what SpringBoard thinks and shows. It cannot fix a dirty or worn
// Lightning port, a cable whose plug does not seat well, or a charge-limiter that pauses charging.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <mach/mach.h>
#import <AudioToolbox/AudioToolbox.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/stat.h>

#pragma mark - Logging

static NSString *const kLogPath = @"/var/mobile/nounsupported.log";

static void Log(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[NoUnsupported] %@", s);

    struct stat st;
    if (stat(kLogPath.UTF8String, &st) == 0 && st.st_size > 256 * 1024) unlink(kLogPath.UTF8String);
    static NSDateFormatter *df;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"yyyy-MM-dd HH:mm:ss"; });
    FILE *f = fopen(kLogPath.UTF8String, "a");
    if (f) {
        fprintf(f, "%s  %s\n", [df stringFromDate:[NSDate date]].UTF8String, s.UTF8String);
        fclose(f);
    }
}

#pragma mark - 1) SBUIController patch

static BOOL gPatched = NO;

static void PatchSBUIController(void) {
    if (gPatched) return;
    Class c = objc_getClass("SBUIController");
    if (!c) { Log(@"SBUIController not found"); return; }
    unsigned int n = 0;
    Method *list = class_copyMethodList(c, &n);
    int hooked = 0;
    for (unsigned int i = 0; i < n; i++) {
        Method m = list[i];
        SEL sel = method_getName(m);
        NSString *name = NSStringFromSelector(sel);
        if ([name rangeOfString:@"UnsupportedChargingAccessory"].location == NSNotFound &&
            [name rangeOfString:@"ChargeIncapable"].location == NSNotFound) continue;
        IMP orig = method_getImplementation(m);
        if ([name hasPrefix:@"set"]) {
            method_setImplementation(m, imp_implementationWithBlock(^(id s, BOOL v) {
                ((void (*)(id, SEL, BOOL))orig)(s, sel, NO);
            }));
        } else {
            char *rt = method_copyReturnType(m);
            BOOL isBool = (rt && (rt[0] == 'B' || rt[0] == 'c'));
            free(rt);
            if (!isBool) continue;
            method_setImplementation(m, imp_implementationWithBlock(^BOOL(id s) { return NO; }));
        }
        hooked++;
        Log(@"patched -[SBUIController %@]", name);
    }
    free(list);
    gPatched = YES;
    if (!hooked) Log(@"no matching SBUIController selectors on this iOS");
}

#pragma mark - 2) Hide accessory prompts

static BOOL TextLooksInteresting(NSString *text) {
    if (text.length == 0 || text.length > 200) return NO;
    NSString *t = text.lowercaseString;
    return [t containsString:@"accessor"] || [t containsString:@"usb"] || [t containsString:@"cable"] ||
           [t containsString:@"charg"] || [t containsString:@"unlock iphone"] || [t containsString:@"lightning"];
}

static BOOL TextLooksAccessoryRelated(NSString *text) {
    if (text.length == 0 || text.length > 160) return NO;
    NSString *t = text.lowercaseString;
    BOOL acc = [t containsString:@"accessor"];
    if (acc && ([t containsString:@"support"] || [t containsString:@"certif"] ||
                [t containsString:@"unlock"] || [t containsString:@"passcode"] ||
                [t containsString:@"to use"])) return YES;
    if ([t containsString:@"lightning"] && ([t containsString:@"support"] || [t containsString:@"certif"])) return YES;
    return NO;
}

static NSMutableSet<NSString *> *sSeen;
static void LogOnce(NSString *kind, NSString *text) {
    if (!sSeen) sSeen = [NSMutableSet set];
    NSString *key = [kind stringByAppendingString:text];
    if ([sSeen containsObject:key]) return;
    [sSeen addObject:key];
    Log(@"hid %@: %@", kind, text);
}

static void HideBannerForLabel(UILabel *label, NSString *text) {
    LogOnce(@"label", text);
    dispatch_async(dispatch_get_main_queue(), ^{
        label.hidden = YES;
        UIView *v = label.superview;
        for (int depth = 0; v && depth < 3; depth++, v = v.superview) {
            if ([v isKindOfClass:[UIVisualEffectView class]] || v.layer.cornerRadius > 6.0) {
                v.hidden = YES;
                break;
            }
        }
    });
}

static void HookLabels(void) {
    Method m1 = class_getInstanceMethod([UILabel class], @selector(setText:));
    if (m1) {
        IMP orig = method_getImplementation(m1);
        method_setImplementation(m1, imp_implementationWithBlock(^(UILabel *s, NSString *t) {
            ((void (*)(id, SEL, NSString *))orig)(s, @selector(setText:), t);
            if (TextLooksInteresting(t)) LogOnce(@"saw-label", t);
            if (TextLooksAccessoryRelated(t)) HideBannerForLabel(s, t);
        }));
    }
    Method m2 = class_getInstanceMethod([UILabel class], @selector(setAttributedText:));
    if (m2) {
        IMP orig = method_getImplementation(m2);
        method_setImplementation(m2, imp_implementationWithBlock(^(UILabel *s, NSAttributedString *t) {
            ((void (*)(id, SEL, NSAttributedString *))orig)(s, @selector(setAttributedText:), t);
            if (TextLooksInteresting(t.string)) LogOnce(@"saw-label", t.string);
            if (TextLooksAccessoryRelated(t.string)) HideBannerForLabel(s, t.string);
        }));
    }
}

static void HookAlerts(void) {
    Method m = class_getInstanceMethod([UIAlertController class], @selector(viewWillAppear:));
    if (!m) return;
    IMP orig = method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(UIAlertController *s, BOOL animated) {
        ((void (*)(id, SEL, BOOL))orig)(s, @selector(viewWillAppear:), animated);
        NSString *joined = [NSString stringWithFormat:@"%@ | %@", s.title ?: @"", s.message ?: @""];
        if (TextLooksInteresting(joined)) LogOnce(@"saw-alert", joined);
        if (!TextLooksAccessoryRelated(joined)) return;
        LogOnce(@"alert", joined);
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                UIAlertAction *act = s.actions.firstObject;
                void (^handler)(UIAlertAction *) = [act valueForKey:@"handler"];
                if (handler) handler(act);
            } @catch (__unused NSException *e) {}
            [s dismissViewControllerAnimated:NO completion:nil];
        });
    }));
}

#pragma mark - 3) Power diagnostics (AppleSmartBattery via IOKit, loaded at runtime)

typedef CFMutableDictionaryRef (*IOServiceMatchingFn)(const char *);
typedef mach_port_t (*IOGetMatchingServiceFn)(mach_port_t, CFDictionaryRef);
typedef kern_return_t (*IOCreatePropsFn)(mach_port_t, CFMutableDictionaryRef *, CFAllocatorRef, uint32_t);
typedef kern_return_t (*IOReleaseFn)(mach_port_t);

static IOServiceMatchingFn pIOServiceMatching;
static IOGetMatchingServiceFn pIOGetMatchingService;
static IOCreatePropsFn pIOCreateProps;
static IOReleaseFn pIORelease;

static NSString *sBatterySource;

static NSDictionary *BatteryProps(void) {
    if (!pIOServiceMatching || !pIOGetMatchingService || !pIOCreateProps || !pIORelease) return nil;
    for (NSString *name in @[@"IOPMPowerSource", @"AppleSmartBattery", @"AppleARMPMUCharger"]) {
        mach_port_t svc = pIOGetMatchingService(MACH_PORT_NULL, pIOServiceMatching(name.UTF8String));
        if (!svc) continue;
        CFMutableDictionaryRef props = NULL;
        NSDictionary *out = nil;
        if (pIOCreateProps(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) out = CFBridgingRelease(props);
        pIORelease(svc);
        if (out) { sBatterySource = name; return out; }
    }
    return nil;
}

static void LogPower(NSString *tag) {
    UIDevice *d = UIDevice.currentDevice;
    NSString *ui = [NSString stringWithFormat:@"ui=%ld lvl=%.0f%%", (long)d.batteryState, d.batteryLevel * 100.0];
    NSDictionary *p = BatteryProps();
    if (!p) {
        Log(@"%@: %@ | IOKit battery not readable (fns=%d%d%d%d)", tag, ui,
            pIOServiceMatching != NULL, pIOGetMatchingService != NULL, pIOCreateProps != NULL, pIORelease != NULL);
        return;
    }
    NSArray *keys = @[@"ExternalConnected", @"IsCharging", @"FullyCharged", @"NotChargingReason",
                      @"ExternalChargeCapable", @"CurrentCapacity", @"InstantAmperage", @"Amperage",
                      @"Voltage", @"Temperature", @"AdapterDetails", @"ChargerData", @"ChargerConfiguration"];
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@: %@ src=%@", tag, ui, sBatterySource];
    for (NSString *k in keys) {
        id v = p[k];
        if (!v) continue;
        NSString *t = [[[v description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "] stringByReplacingOccurrencesOfString:@"  " withString:@" "];
        if (t.length > 220) t = [t substringToIndex:220];
        [s appendFormat:@" %@=%@", k, t];
    }
    Log(@"%@", s);
}

static dispatch_source_t sPoll;
static NSString *sLastSig;
static void FailBuzz(void);

static void StartPowerPoll(void) {
    if (sPoll) return;
    sPoll = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(sPoll, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), 1 * NSEC_PER_SEC, 500 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(sPoll, ^{
        NSDictionary *p = BatteryProps();
        UIDevice *d = UIDevice.currentDevice;
        id ad = p[@"AdapterDetails"];
        NSString *desc = [ad isKindOfClass:[NSDictionary class]] ? [((NSDictionary *)ad)[@"Description"] description] : nil;
        if (!desc) desc = @"-";
        BOOL ext = [p[@"ExternalConnected"] boolValue];
        NSString *sig = [NSString stringWithFormat:@"ui=%ld ext=%@ chg=%@ why=%@ adapter=%@",
                         (long)d.batteryState, p[@"ExternalConnected"], p[@"IsCharging"], p[@"NotChargingReason"], desc];
        if (![sig isEqualToString:sLastSig]) {
            sLastSig = sig;
            LogPower(@"CHANGE");
            // Cable touches the port but no power comes in (seen right before every failed plug-in).
            if ([desc isEqualToString:@"usb host"] && !ext) {
                Log(@"WEAK LINK: usb host without power (cable touches but does not charge)");
                FailBuzz();
            }
        }
    });
    dispatch_resume(sPoll);
}

static BOOL sWasPlugged;

static void WatchPower(NSString *reason) {
    LogPower([NSString stringWithFormat:@"%@ [t+0s]", reason]);
    for (NSNumber *delay in @[@2, @5, @10, @20]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay.doubleValue * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            LogPower([NSString stringWithFormat:@"%@ [t+%@s]", reason, delay]);
        });
    }
}

#pragma mark - 4) Charge confirmation (one buzz = stable, two buzzes = dropped)

static NSTimeInterval sPlugTime;
static NSUInteger sPlugGen;

static BOOL BuzzEnabled(void) {
    return access("/var/mobile/nounsupported_nobuzz", F_OK) != 0;
}

static void BuzzOnce(void) {
    AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
}

static void BuzzTwice(void) {
    BuzzOnce();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ BuzzOnce(); });
}

static NSTimeInterval sLastFailBuzz;

// Two quick buzzes = this plug-in failed, plug again. Debounced so a bounce plus a weak link
// that arrive together give one warning, not two.
static void FailBuzz(void) {
    if (!BuzzEnabled()) return;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - sLastFailBuzz < 3.0) return;
    sLastFailBuzz = now;
    BuzzTwice();
}

static BOOL IsReallyCharging(void) {
    NSDictionary *p = BatteryProps();
    if (![p[@"ExternalConnected"] boolValue] || ![p[@"IsCharging"] boolValue]) return NO;
    id cd = p[@"ChargerData"];
    if ([cd isKindOfClass:[NSDictionary class]]) {
        id why = ((NSDictionary *)cd)[@"NotChargingReason"];
        if (why && [why integerValue] != 0) return NO;
    }
    return YES;
}

// Plugging in often gives a false start: "usb charger" for 2-4 s, then the port falls back to
// "usb host" and the link is gone. So wait 6 s and only buzz if THIS plug-in is still connected.
static void ConfirmCharging(NSUInteger gen) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gen != sPlugGen) { Log(@"confirm: plug #%lu superseded", (unsigned long)gen); return; }
        BOOL ok = IsReallyCharging();
        Log(@"confirm: plug #%lu stable charging = %d", (unsigned long)gen, ok);
        if (ok && BuzzEnabled()) BuzzOnce();
    });
}

static void NoteUnplug(void) {
    NSTimeInterval dur = [NSDate date].timeIntervalSince1970 - sPlugTime;
    if (dur < 8.0) {
        Log(@"BOUNCE: link dropped %.1f s after plugging in (plug #%lu)", dur, (unsigned long)sPlugGen);
        FailBuzz();
    } else {
        Log(@"unplugged after %.0f s", dur);
    }
}

#pragma mark - Discovery (so the next version can target the exact classes)

static void DiscoverClasses(void) {
    unsigned int n = 0;
    Class *list = objc_copyClassList(&n);
    int shown = 0;
    for (unsigned int i = 0; i < n && shown < 25; i++) {
        NSString *name = @(class_getName(list[i]));
        if (!([name hasPrefix:@"SB"] || [name hasPrefix:@"CS"] || [name hasPrefix:@"SpringBoard"])) continue;
        NSString *lower = name.lowercaseString;
        if (![lower containsString:@"accessor"] && ![lower containsString:@"usbrestrict"] && ![lower containsString:@"restrictedmode"]) continue;
        shown++;
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(list[i], &mc);
        NSMutableArray *names = [NSMutableArray array];
        for (unsigned int j = 0; j < mc && names.count < 10; j++) {
            NSString *sel = NSStringFromSelector(method_getName(ms[j]));
            NSString *sl = sel.lowercaseString;
            if ([sl containsString:@"unsupported"] || [sl containsString:@"restrict"] || [sl containsString:@"accessor"] || [sl containsString:@"unlock"]) [names addObject:sel];
        }
        free(ms);
        Log(@"class %@ methods: %@", name, [names componentsJoinedByString:@", "]);
    }
    free(list);
}

#pragma mark - Entry

__attribute__((constructor)) static void nounsupported_init(void) {
    if (access("/var/mobile/nounsupported_off", F_OK) == 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        Log(@"v0.3.5 started");
        PatchSBUIController();
        HookAlerts();
        HookLabels();

        void *io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (io) {
            pIOServiceMatching = (IOServiceMatchingFn)dlsym(io, "IOServiceMatching");
            pIOGetMatchingService = (IOGetMatchingServiceFn)dlsym(io, "IOServiceGetMatchingService");
            pIOCreateProps = (IOCreatePropsFn)dlsym(io, "IORegistryEntryCreateCFProperties");
            pIORelease = (IOReleaseFn)dlsym(io, "IOObjectRelease");
        } else {
            Log(@"dlopen IOKit failed");
        }

        UIDevice.currentDevice.batteryMonitoringEnabled = YES;
        UIDeviceBatteryState st = UIDevice.currentDevice.batteryState;
        sWasPlugged = (st == UIDeviceBatteryStateCharging || st == UIDeviceBatteryStateFull);
        LogPower(@"startup");
        StartPowerPoll();
        [NSNotificationCenter.defaultCenter addObserverForName:UIDeviceBatteryStateDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            UIDeviceBatteryState s = UIDevice.currentDevice.batteryState;
            BOOL plugged = (s == UIDeviceBatteryStateCharging || s == UIDeviceBatteryStateFull);
            Log(@"battery state -> %ld", (long)s);
            if (plugged != sWasPlugged) WatchPower(plugged ? @"PLUGGED" : @"UNPLUGGED");
            if (plugged && !sWasPlugged) {
                sPlugTime = [NSDate date].timeIntervalSince1970;
                ConfirmCharging(++sPlugGen);
            } else if (!plugged && sWasPlugged) {
                NoteUnplug();
            }
            sWasPlugged = plugged;
        }];
        if (access("/var/mobile/nounsupported_discover", F_OK) == 0) DiscoverClasses();
    });
}
