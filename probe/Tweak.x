#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <unistd.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>

static NSString *const kDiagDomain = @"com.jdev.taptounlock.probe.diag";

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
        if (all.length > 30000) {
            [all deleteCharactersInRange:NSMakeRange(0, all.length - 28000)];
        }
        CFPreferencesSetAppValue(CFSTR("log"), (__bridge CFStringRef)all, dom);
        CFPreferencesAppSynchronize(dom);
    } @catch (...) {}
}

// 打印某个类的方法（按子串过滤，needles=NULL 表示全部）
static void DumpMethods(Class cls, const char *tag, const char *const *needles, int limit) {
    if (!cls) { PDiag(@"%s: CLASS MISSING", tag); return; }
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    NSMutableString *s = [NSMutableString string];
    int shown = 0;
    for (unsigned int i = 0; i < n && shown < limit; i++) {
        const char *nm = sel_getName(method_getName(ms[i]));
        BOOL hit = (needles == NULL);
        if (!hit) {
            for (int k = 0; needles[k] && !hit; k++) {
                if (strstr(nm, needles[k])) hit = YES;
            }
        }
        if (!hit) continue;
        [s appendFormat:@" %s[%s]", nm, method_getTypeEncoding(ms[i]) ?: "?"];
        shown++;
        if (s.length > 1500) break;
    }
    free(ms);
    PDiag(@"%s n=%u:%@", tag, n, s.length ? s : @" (none)");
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

// 在 SB* 类里找某个 selector 关键字（用于找手电筒控制器 getter 等）
static void SearchSelectors(const char *prefix1, const char *needle, const char *tag, int limit) {
    unsigned int total = 0;
    Class *list = objc_copyClassList(&total);
    NSMutableString *s = [NSMutableString string];
    unsigned int shown = 0, scanned = 0;
    if (!list) { PDiag(@"sel[%s]: no class list", tag); return; }
    // 上限 6000 个类，避免主线程长时间卡顿
    unsigned int cap = total < 6000 ? total : 6000;
    for (unsigned int i = 0; i < cap && shown < limit; i++) {
        const char *cn = class_getName(list[i]);
        if (!cn) continue;
        if (prefix1[0] && strncmp(cn, prefix1, strlen(prefix1)) != 0) continue;
        scanned++;
        unsigned int n = 0;
        Method *ms = class_copyMethodList(list[i], &n);
        for (unsigned int j = 0; j < n && shown < limit; j++) {
            const char *nm = sel_getName(method_getName(ms[j]));
            if (nm && strstr(nm, needle)) {
                [s appendFormat:@" %s:%s[%s]", cn, nm, method_getTypeEncoding(ms[j]) ?: "?"];
                shown++;
                if (s.length > 1500) break;
            }
        }
        free(ms);
        if (s.length > 1500) break;
    }
    free(list);
    PDiag(@"sel[%s] scanned=%u hit=%u:%@", tag, scanned, shown, s.length ? s : @" (none)");
}

#pragma mark - 手电筒：找实例来源

static void DiscoverFlashlightOwner(void) {
    SearchSelectors("SB", "lashlight", "flashlight-getter", 25);
    Class c = objc_getClass("SBUIController");
    PDiag(@"SBUIController=%@", c ? @"EXISTS" : @"MISSING");
    if (c) {
        const char *needles[] = { "lashlight", "orch", NULL };
        DumpMethods(c, "SBUIController flash", needles, 20);
    }
}

#pragma mark - 通知：找计数/列表入口

static void DiscoverNotification(void) {
    Class cache = objc_getClass("NCNotificationListCache");
    PDiag(@"NCNotificationListCache=%@", cache ? @"EXISTS" : @"MISSING");
    if (cache) {
        const char *needles[] = { "hared", "ount", "ist", "llNotif", "equest", NULL };
        DumpMethods(cache, "NCNotificationListCache", needles, 25);
    }
    Class snc = objc_getClass("SBUserNotificationCenter");
    PDiag(@"SBUserNotificationCenter=%@", snc ? @"EXISTS" : @"MISSING");
    if (snc) {
        const char *needles[] = { "hared", "isplay", "ctive", "equest", "ount", NULL };
        DumpMethods(snc, "SBUserNotificationCenter", needles, 25);
    }
    SearchSelectors("SB", "pendingNotificationRequests", "notif-pending", 10);
}

#pragma mark - 闹钟：换框架找类

static void DiscoverAlarm(void) {
    const char *paths[] = {
        "/System/Library/PrivateFrameworks/AlarmKit.framework/AlarmKit",
        "/System/Library/PrivateFrameworks/MobileTimer.framework/MobileTimer",
        "/System/Library/PrivateFrameworks/MobileTimerKit.framework/MobileTimerKit",
        NULL,
    };
    for (int i = 0; paths[i]; i++) {
        void *h = dlopen(paths[i], RTLD_LAZY);
        PDiag(@"dlopen %s = %@", paths[i], h ? @"OK" : @"FAIL");
    }
    FindClasses("AlarmManager", "alarm", 15);
    FindClasses("AlarmKit", "alarm", 15);
    Class co = objc_getClass("COAlarmManager");
    if (co) {
        const char *needles[] = { "iring", "ctive", "larm", NULL };
        DumpMethods(co, "COAlarmManager", needles, 20);
    }
    SearchSelectors("SB", "larm", "alarm-getter", 20);
}

#pragma mark - 锁屏呈现状态（判断是否还在锁屏，可作二次确认）

static void DiscoverCoverSheet(void) {
    Class pm = objc_getClass("SBCoverSheetPresentationManager");
    PDiag(@"SBCoverSheetPresentationManager=%@", pm ? @"EXISTS" : @"MISSING");
    if (pm) {
        const char *needles[] = { "evealed", "ocked", "isible", "hared", "witch", NULL };
        DumpMethods(pm, "CoverSheetPresentationManager", needles, 25);
    }
}

%ctor {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            PDiag(@"stage6 v1.5.0 alive pid=%d", (int)getpid());
            DiscoverFlashlightOwner();
            DiscoverNotification();
            DiscoverAlarm();
            DiscoverCoverSheet();
            PDiag(@"stage6 discovery done");
        }
    });
}
