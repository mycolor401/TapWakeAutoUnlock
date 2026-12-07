#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <unistd.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>

static NSString *const kDiagDomain = @"com.jdev.taptounlock.probe.diag";
static long long gLastWakeSource = -1;

@protocol TWSharedSingleton <NSObject>
+ (id)sharedInstance;
@end

@protocol TWAlarmSingleton <NSObject>
+ (id)sharedAlarmManager;
@end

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
        if (all.length > 26000) {
            [all deleteCharactersInRange:NSMakeRange(0, all.length - 24000)];
        }
        CFPreferencesSetAppValue(CFSTR("log"), (__bridge CFStringRef)all, dom);
        CFPreferencesAppSynchronize(dom);
    } @catch (...) {}
}

#pragma mark - 保留已验证的 wake / bio 记录（抓失败序列用）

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

#pragma mark - 发现工具

// 实例方法列表（按名字子串过滤），limit 控制长度
static void DumpInstanceMethods(Class cls, const char *tag, const char *const *needles, int limit) {
    if (!cls) { PDiag(@"%s: CLASS MISSING", tag); return; }
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    NSMutableString *s = [NSMutableString string];
    int shown = 0;
    for (unsigned int i = 0; i < n; i++) {
        const char *nm = sel_getName(method_getName(ms[i]));
        BOOL hit = NO;
        if (!needles) {
            hit = YES;
        } else {
            for (int k = 0; needles[k]; k++) {
                if (strstr(nm, needles[k])) { hit = YES; break; }
            }
        }
        if (!hit) continue;
        [s appendFormat:@" %s[%s]", nm, method_getTypeEncoding(ms[i]) ?: "?"];
        if (++shown >= limit || s.length > 1500) break;
    }
    free(ms);
    PDiag(@"%s n=%u hit=%u:%@", tag, n, shown, s.length ? s : @" (none)");
}

static void FindClasses(const char *needle, const char *tag, int limit) {
    unsigned int total = 0;
    Class *list = objc_copyClassList(&total);
    NSMutableString *s = [NSMutableString string];
    int shown = 0;
    if (list) {
        for (unsigned int i = 0; i < total && shown < limit; i++) {
            const char *nm = class_getName(list[i]);
            if (nm && strstr(nm, needle)) {
                [s appendFormat:@" %s", nm];
                shown++;
                if (s.length > 1200) break;
            }
        }
        free(list);
    }
    PDiag(@"find[%s] %s:%@", tag, needle, s.length ? s : @" (none)");
}

#pragma mark - 手电筒

static void DiscoverFlashlight(void) {
    Class fc = objc_getClass("SBUIFlashlightController");
    PDiag(@"flashlight SBUIFlashlightController=%@", fc ? @"EXISTS" : @"MISSING");
    if (fc) {
        int hasShared = class_respondsToSelector(fc, sel_registerName("sharedInstance"));
        PDiag(@"flashlight +sharedInstance=%d", hasShared);
        if (hasShared) {
            id inst = [(id<TWSharedSingleton>)fc sharedInstance];
            PDiag(@"flashlight instance=%@", inst ? @"OK" : @"nil");
            if (inst) {
                const char *needles[] = { "orch", "sOn", "ailable", "sOff", "Mode", NULL };
                DumpInstanceMethods(object_getClass(inst), "flashlight inst", needles, 30);
            }
        }
        DumpInstanceMethods(fc, "flashlight class", NULL, 40);
    }
    FindClasses("Flashlight", "flashlight", 15);
}

#pragma mark - 通知

static void DiscoverNotification(void) {
    FindClasses("NotificationCenter", "notif", 20);
    FindClasses("NotificationList", "notif", 20);
    FindClasses("NCNotificationStore", "notif", 10);
    FindClasses("CoverSheet", "coversheet", 25);
}

#pragma mark - 闹钟（框架未加载时先 dlopen）

static void DiscoverAlarm(void) {
    PDiag(@"alarm pre-dlopen AlarmManager=%@",
          objc_getClass("AlarmManager") ? @"EXISTS" : @"MISSING");
    void *h = dlopen("/System/Library/PrivateFrameworks/MobileTimer.framework/MobileTimer", RTLD_LAZY);
    PDiag(@"alarm dlopen MobileTimer=%@", h ? @"OK" : @"FAIL");
    Class ac = objc_getClass("AlarmManager");
    PDiag(@"alarm post-dlopen AlarmManager=%@", ac ? @"EXISTS" : @"MISSING");
    if (ac) {
        int has = class_respondsToSelector(ac, sel_registerName("sharedAlarmManager"));
        PDiag(@"alarm +sharedAlarmManager=%d", has);
        if (has) {
            id inst = [(id<TWAlarmSingleton>)ac sharedAlarmManager];
            PDiag(@"alarm instance=%@", inst ? @"OK" : @"nil");
            if (inst) {
                const char *needles[] = { "inging", "ctive", "larm", "nooz", "leep", NULL };
                DumpInstanceMethods(object_getClass(inst), "alarm inst", needles, 30);
            }
        }
    }
    FindClasses("Alarm", "alarm", 20);
}

%ctor {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            PDiag(@"stage5 v1.4.0 alive pid=%d", (int)getpid());

            Class wc = objc_getClass("SBBacklightController");
            if (wc) %init(WakeOnly, SBBacklightController = wc);
            Class bc = objc_getClass("SBLockScreenBiometricAuthenticationCoordinator");
            if (bc) %init(BioU64, SBLockScreenBiometricAuthenticationCoordinator = bc);
            PDiag(@"stage5 hooks installed");

            DiscoverFlashlight();
            DiscoverNotification();
            DiscoverAlarm();
            PDiag(@"stage5 discovery done");
        }
    });
}
