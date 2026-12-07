#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <unistd.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

static NSString *const kDiagDomain = @"com.jdev.taptounlock.probe.diag";
static long long gLastWakeSource = -1;

// Main-queue only. Same helper stage 1-3 proved safe on this device.
static void PDiag(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[TapWakeProbe] %@", msg);
    @try {
        CFStringRef dom = (__bridge CFStringRef)kDiagDomain;
        NSString *prev = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("log"), dom));
        NSMutableString *all = [NSMutableString stringWithString:
            [prev isKindOfClass:[NSString class]] ? prev : @""];
        [all appendFormat:@"%@ %@\n", [NSDate date].description, msg];
        if (all.length > 14000) {
            [all deleteCharactersInRange:NSMakeRange(0, all.length - 12000)];
        }
        CFPreferencesSetAppValue(CFSTR("log"), (__bridge CFStringRef)all, dom);
        CFPreferencesAppSynchronize(dom);
    } @catch (...) {}
}

#pragma mark - Wake hook (signature verified on device: v24@0:8q16)

%group WakeOnly
%hook SBBacklightController
- (void)turnOnScreenFullyWithBacklightSource:(long long)source {
    %orig;
    gLastWakeSource = source;
    dispatch_async(dispatch_get_main_queue(), ^{
        PDiag(@"wake source=%lld", source);
    });
}
%end
%end

#pragma mark - FaceID observer, event = unsigned long long (device type "Q")

%group BioU64
%hook SBLockScreenBiometricAuthenticationCoordinator
- (void)biometricResource:(id)res observeEvent:(unsigned long long)event {
    %orig;
    unsigned long long ev = event;
    long long ws = gLastWakeSource;
    dispatch_async(dispatch_get_main_queue(), ^{
        PDiag(@"bio event=%llu wakeSource=%lld", ev, ws);
    });
}
%end
%end

#pragma mark - Fallback variants (only installed if the device reports those types)

%group BioS64
%hook SBLockScreenBiometricAuthenticationCoordinator
- (void)biometricResource:(id)res observeEvent:(long long)event {
    %orig;
    long long ev = event;
    long long ws = gLastWakeSource;
    dispatch_async(dispatch_get_main_queue(), ^{
        PDiag(@"bio event=%lld wakeSource=%lld", (long long)ev, ws);
    });
}
%end
%end

%group BioI32
%hook SBLockScreenBiometricAuthenticationCoordinator
- (void)biometricResource:(id)res observeEvent:(int)event {
    %orig;
    int ev = event;
    long long ws = gLastWakeSource;
    dispatch_async(dispatch_get_main_queue(), ^{
        PDiag(@"bio event=%d wakeSource=%lld", ev, ws);
    });
}
%end
%end

#pragma mark - Verify then install

static void InstallWakeHook(void) {
    Class cls = objc_getClass("SBBacklightController");
    SEL sel = sel_registerName("turnOnScreenFullyWithBacklightSource:");
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) { PDiag(@"wake SKIP: method missing"); return; }

    unsigned int argc = method_getNumberOfArguments(m);
    char *r  = method_copyReturnType(m);
    char *a2 = argc > 2 ? method_copyArgumentType(m, 2) : NULL;
    BOOL ok = r && a2 && argc == 3 && strcmp(r, "v") == 0 && strcmp(a2, "q") == 0;
    free(r); free(a2);

    if (!ok) { PDiag(@"wake SKIP: signature changed"); return; }
    %init(WakeOnly, SBBacklightController = cls);
    PDiag(@"wake INSTALLED (tap=20 power=3)");
}

static void InstallBioHook(void) {
    Class cls = objc_getClass("SBLockScreenBiometricAuthenticationCoordinator");
    SEL sel = sel_registerName("biometricResource:observeEvent:");
    if (!cls) { PDiag(@"bio SKIP: class missing"); return; }

    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { PDiag(@"bio SKIP: selector missing"); return; }

    unsigned int argc = method_getNumberOfArguments(m);
    char *r  = method_copyReturnType(m);
    char *a0 = argc > 0 ? method_copyArgumentType(m, 0) : NULL;
    char *a1 = argc > 1 ? method_copyArgumentType(m, 1) : NULL;
    char *a2 = argc > 2 ? method_copyArgumentType(m, 2) : NULL;
    char *a3 = argc > 3 ? method_copyArgumentType(m, 3) : NULL;

    PDiag(@"bio enc=%s argc=%u ret=%s self=%s cmd=%s res=%s event=%s",
          method_getTypeEncoding(m) ?: "", argc, r ?: "?", a0 ?: "?",
          a1 ?: "?", a2 ?: "?", a3 ?: "?");

    BOOL shapeOK = r && a0 && a1 && a2 && a3 && argc == 4
        && strcmp(r, "v") == 0 && strcmp(a0, "@") == 0
        && strcmp(a1, ":") == 0 && strcmp(a2, "@") == 0;

    if (!shapeOK) {
        PDiag(@"bio SKIP: unexpected shape");
    } else if (strcmp(a3, "Q") == 0) {
        %init(BioU64, SBLockScreenBiometricAuthenticationCoordinator = cls);
        PDiag(@"bio INSTALLED (event=Q) log-only, no unlock");
    } else if (strcmp(a3, "q") == 0) {
        %init(BioS64, SBLockScreenBiometricAuthenticationCoordinator = cls);
        PDiag(@"bio INSTALLED (event=q) log-only, no unlock");
    } else if (strcmp(a3, "i") == 0) {
        %init(BioI32, SBLockScreenBiometricAuthenticationCoordinator = cls);
        PDiag(@"bio INSTALLED (event=i) log-only, no unlock");
    } else {
        PDiag(@"bio SKIP: event type=%s", a3);
    }

    free(r); free(a0); free(a1); free(a2); free(a3);
}

%ctor {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            PDiag(@"stage4 v1.3.0 alive pid=%d uid=%d", (int)getpid(), (int)getuid());
            InstallWakeHook();
            InstallBioHook();
        }
    });
}
