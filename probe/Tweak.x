#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <unistd.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

static NSString *const kDiagDomain = @"com.jdev.taptounlock.probe.diag";
static long long gLastWakeSource = -1;

// Main-queue only, same helper that stage 1/2 proved safe.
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

#pragma mark - Wake hook (stage 2, already proven)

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

#pragma mark - FaceID observer hooks: two ABI variants, only one is installed

%group BioQ
%hook SBLockScreenBiometricAuthenticationCoordinator
- (void)biometricResource:(id)res observeEvent:(long long)event {
    %orig;
    long long ev = event;
    long long ws = gLastWakeSource;
    dispatch_async(dispatch_get_main_queue(), ^{
        PDiag(@"bio(q) event=%lld wakeSource=%lld", ev, ws);
    });
}
%end
%end

%group BioI
%hook SBLockScreenBiometricAuthenticationCoordinator
- (void)biometricResource:(id)res observeEvent:(int)event {
    %orig;
    int ev = event;
    long long ws = gLastWakeSource;
    dispatch_async(dispatch_get_main_queue(), ^{
        PDiag(@"bio(i) event=%d wakeSource=%lld", ev, ws);
    });
}
%end
%end

#pragma mark - Report other candidate classes (discovery only, never hooked)

static void ReportCandidates(void) {
    const char *names[] = {
        "SBUIPasscodeLockViewBase",
        "SBUIPhoneUnlockWithRemoteDeviceCoordinator",
        "SBBiometricEventLogger",
        "SBBiometricMonitorPearlDataSource",
    };
    SEL sel = sel_registerName("biometricResource:observeEvent:");
    for (int i = 0; i < 4; i++) {
        Class cls = objc_getClass(names[i]);
        if (!cls) { PDiag(@"cand %s: MISSING", names[i]); continue; }
        BOOL has = (class_getInstanceMethod(cls, sel) != NULL);
        PDiag(@"cand %s: exists, selector=%@", names[i], has ? @"YES" : @"NO");
    }
}

#pragma mark - Verify then install

static void InspectAndInstallBio(void) {
    Class cls = objc_getClass("SBLockScreenBiometricAuthenticationCoordinator");
    SEL sel = sel_registerName("biometricResource:observeEvent:");

    if (!cls) {
        PDiag(@"bio: coordinator class MISSING on this iOS");
        ReportCandidates();
        return;
    }

    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        PDiag(@"bio: coordinator exists but lacks selector");
        ReportCandidates();
        return;
    }

    unsigned int argc = method_getNumberOfArguments(m);
    char *r  = method_copyReturnType(m);
    char *a0 = argc > 0 ? method_copyArgumentType(m, 0) : NULL;
    char *a1 = argc > 1 ? method_copyArgumentType(m, 1) : NULL;
    char *a2 = argc > 2 ? method_copyArgumentType(m, 2) : NULL;
    char *a3 = argc > 3 ? method_copyArgumentType(m, 3) : NULL;

    PDiag(@"bio: coordinator enc=%s argc=%u ret=%s self=%s cmd=%s res=%s event=%s",
          method_getTypeEncoding(m) ?: "", argc, r ?: "?", a0 ?: "?",
          a1 ?: "?", a2 ?: "?", a3 ?: "?");

    BOOL shapeOK = r && a0 && a1 && a2 && a3 && argc == 4
        && strcmp(r, "v") == 0 && strcmp(a0, "@") == 0
        && strcmp(a1, ":") == 0 && strcmp(a2, "@") == 0;

    if (shapeOK && a3 && strcmp(a3, "q") == 0) {
        %init(BioQ, SBLockScreenBiometricAuthenticationCoordinator = cls);
        PDiag(@"bio INSTALLED (event=q) log-only, no unlock");
    } else if (shapeOK && a3 && strcmp(a3, "i") == 0) {
        %init(BioI, SBLockScreenBiometricAuthenticationCoordinator = cls);
        PDiag(@"bio INSTALLED (event=i) log-only, no unlock");
    } else {
        PDiag(@"bio SKIP: unexpected shape, event type=%s", a3 ?: "?");
    }

    free(r); free(a0); free(a1); free(a2); free(a3);
    ReportCandidates();
}

#pragma mark - Wake hook install (signature already verified on device)

static void InstallWakeHook(void) {
    Class cls = objc_getClass("SBBacklightController");
    SEL sel = sel_registerName("turnOnScreenFullyWithBacklightSource:");
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) { PDiag(@"wake SKIP: method missing"); return; }

    unsigned int argc = method_getNumberOfArguments(m);
    char *r  = method_copyReturnType(m);
    char *a3 = argc > 2 ? method_copyArgumentType(m, 2) : NULL;
    BOOL ok = r && a3 && argc == 3 && strcmp(r, "v") == 0 && strcmp(a3, "q") == 0;
    free(r); free(a3);

    if (!ok) { PDiag(@"wake SKIP: signature changed"); return; }
    %init(WakeOnly, SBBacklightController = cls);
    PDiag(@"wake INSTALLED (tap=20 power=3, log-only)");
}

%ctor {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            PDiag(@"stage3 v1.2.0 alive pid=%d uid=%d", (int)getpid(), (int)getuid());
            InstallWakeHook();
            InspectAndInstallBio();
        }
    });
}
