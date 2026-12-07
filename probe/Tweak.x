#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <unistd.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

static NSString *const kDiagDomain = @"com.jdev.taptounlock.probe.diag";

// Called only on the main queue. Keep stage-one logging unchanged.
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
        if (all.length > 12000) {
            [all deleteCharactersInRange:NSMakeRange(0, all.length - 10000)];
        }
        CFPreferencesSetAppValue(CFSTR("log"), (__bridge CFStringRef)all, dom);
        CFPreferencesAppSynchronize(dom);
    } @catch (...) {}
}

%group WakeOnly
%hook SBBacklightController
- (void)turnOnScreenFullyWithBacklightSource:(long long)source {
    // Do not modify arguments or call any private singleton.
    %orig;
    // No preferences I/O inside the original wake call stack.
    dispatch_async(dispatch_get_main_queue(), ^{
        PDiag(@"stage2 wake source=%lld", source);
    });
}
%end
%end

// Inspect the actual runtime method before installing any hook.
// Expected ABI: void, self, _cmd, signed long long (v @ : q).
static void VerifyAndInstallWakeHook(void) {
    Class cls = objc_getClass("SBBacklightController");
    SEL sel = sel_registerName("turnOnScreenFullyWithBacklightSource:");
    Method method = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!method) {
        PDiag(@"stage2 SKIP: class or method missing");
        return;
    }

    const char *encoding = method_getTypeEncoding(method);
    unsigned int count = method_getNumberOfArguments(method);
    char *ret = method_copyReturnType(method);
    char *selfType = count > 0 ? method_copyArgumentType(method, 0) : NULL;
    char *cmdType = count > 1 ? method_copyArgumentType(method, 1) : NULL;
    char *sourceType = count > 2 ? method_copyArgumentType(method, 2) : NULL;
    BOOL valid = ret && selfType && cmdType && sourceType && count == 3
        && strcmp(ret, "v") == 0 && strcmp(selfType, "@") == 0
        && strcmp(cmdType, ":") == 0 && strcmp(sourceType, "q") == 0;

    PDiag(@"stage2 signature encoding=%s argc=%u return=%s self=%s cmd=%s source=%s match=%@",
          encoding ?: "(null)", count, ret ?: "(null)", selfType ?: "(null)",
          cmdType ?: "(null)", sourceType ?: "(null)", valid ? @"YES" : @"NO");
    free(ret);
    free(selfType);
    free(cmdType);
    free(sourceType);

    if (!valid) {
        PDiag(@"stage2 SKIP: signature mismatch, no hook installed");
        return;
    }

    %init(WakeOnly, SBBacklightController = cls);
    PDiag(@"stage2 INSTALLED: wake-only hook, no unlock actions");
}

%ctor {
    // Stage one succeeded with the same diagnostic code. Defer all runtime
    // inspection and hook installation until the main queue runs after 3s.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            PDiag(@"stage2 v1.1.0 alive pid=%d uid=%d", (int)getpid(), (int)getuid());
            VerifyAndInstallWakeHook();
        }
    });
}
