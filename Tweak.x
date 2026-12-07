#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#include <objc/runtime.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static NSString *const kPrefDomain = @"com.jdev.taptounlock";
static NSString *const kDiagDomain = @"com.jdev.taptounlock.diag";

#pragma mark - 偏好读取

static id TWVal(NSString *key) {
    return CFBridgingRelease(CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key, (__bridge CFStringRef)kPrefDomain));
}
static BOOL TWFlag(NSString *k, BOOL def) {
    id v = TWVal(k);
    return v ? [v boolValue] : def;
}
static double TWNum(NSString *k, double def) {
    id v = TWVal(k);
    return v ? [v doubleValue] : def;
}

#pragma mark - 诊断

static void TWDiag(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[TapWake] %@", msg);
    @try {
        CFStringRef dom = (__bridge CFStringRef)kDiagDomain;
        NSString *prev = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("log"), dom));
        NSMutableString *all = [NSMutableString stringWithString:
            [prev isKindOfClass:[NSString class]] ? prev : @""];
        [all appendFormat:@"%@ %@\n", [NSDate date].description, msg];
        if (all.length > 20000) {
            [all deleteCharactersInRange:NSMakeRange(0, all.length - 18000)];
        }
        CFPreferencesSetAppValue(CFSTR("log"), (__bridge CFStringRef)all, dom);
        CFPreferencesAppSynchronize(dom);
    } @catch (...) {}
}

#pragma mark - 协议声明

@protocol TWSingleton <NSObject>
+ (id)sharedInstance;
@end

@protocol TWLockScreenManager <TWSingleton, NSObject>
- (BOOL)isUILocked;
- (BOOL)unlockUIFromSource:(int)s withOptions:(id)o;
- (void)_beginBiometricAuthentication;
- (void)_showPasscodeView;
@end

@protocol TWMediaController <TWSingleton, NSObject>
- (BOOL)isPlaying;
@end

#pragma mark - 状态

static BOOL twTapWake   = NO;
static BOOL twPending   = NO;
static long long twLastSrc = -1;
static int twFails      = 0;
static BOOL twProbed    = NO;

// 手电筒状态由我们自己的 hook 维护（该类没有 sharedInstance）
static volatile BOOL twTorchOn = NO;

static BOOL twCapMedia       = NO;
static BOOL twCanUnlockUI    = NO;
static BOOL twTorchHooked    = NO;

static id TWManager(void) {
    Class c = objc_getClass("SBLockScreenManager");
    if (!c) return nil;
    return [(id<TWSingleton>)c sharedInstance];
}

#pragma mark - 视图树扫描（不需要私有类的实例归属）

static char twLastAlarmView[128] = {0};
static char twLastNotifView[128] = {0};

static BOOL TWScanView(UIView *v, const char *needle, int depth, char *out, int outsz) {
    if (!v || depth > 28) return NO;
    if (v.hidden) return NO;
    const char *cn = object_getClassName(v);
    if (cn && strstr(cn, needle)) {
        if (out && outsz > 0 && out[0] == '\0') {
            strncpy(out, cn, (size_t)outsz - 1);
            out[outsz - 1] = '\0';
        }
        return YES;
    }
    for (UIView *sub in v.subviews) {
        if (TWScanView(sub, needle, depth + 1, out, outsz)) return YES;
    }
    return NO;
}

static BOOL TWAnyWindowHas(const char *needle, char *out, int outsz) {
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        NSArray *wins = app.windows;
        for (UIWindow *w in wins) {
            if (TWScanView(w, needle, 0, out, outsz)) return YES;
        }
    } @catch (...) {}
    return NO;
}

#pragma mark - 禁用条件

static BOOL TWFlashlightOn(void) { return twTorchOn ? YES : NO; }

static BOOL TWMediaPlaying(void) {
    if (!twCapMedia) return NO;
    @try {
        Class mc = objc_getClass("SBMediaController");
        if (!mc) return NO;
        id<TWMediaController> m = [(id<TWMediaController>)mc sharedInstance];
        if ([m respondsToSelector:@selector(isPlaying)]) return [m isPlaying];
    } @catch (...) {}
    return NO;
}

static BOOL TWAlarmPresent(void) {
    @try {
        if (TWAnyWindowHas("AlarmItem", twLastAlarmView, (int)sizeof(twLastAlarmView))) return YES;
        if (TWAnyWindowHas("AlarmIcon", twLastAlarmView, (int)sizeof(twLastAlarmView))) return YES;
        if (TWAnyWindowHas("StatusBarAlarm", twLastAlarmView, (int)sizeof(twLastAlarmView))) return YES;
    } @catch (...) {}
    return NO;
}

static BOOL TWNotificationsPresent(void) {
    @try {
        if (TWAnyWindowHas("NCNotificationListCell", twLastNotifView, (int)sizeof(twLastNotifView))) return YES;
        if (TWAnyWindowHas("NotificationListCell", twLastNotifView, (int)sizeof(twLastNotifView))) return YES;
    } @catch (...) {}
    return NO;
}

static BOOL TWConditionsOK(void) {
    if (TWFlag(@"DisableOnNotification", NO) && TWNotificationsPresent()) {
        TWDiag(@"blocked: notification (%s)", twLastNotifView); return NO;
    }
    if (TWFlag(@"DisableOnFlashlight", NO) && TWFlashlightOn()) {
        TWDiag(@"blocked: flashlight"); return NO;
    }
    if (TWFlag(@"DisableOnMedia", NO) && TWMediaPlaying()) {
        TWDiag(@"blocked: media"); return NO;
    }
    if (TWFlag(@"DisableOnAlarm", NO) && TWAlarmPresent()) {
        TWDiag(@"blocked: alarm (%s)", twLastAlarmView); return NO;
    }
    return YES;
}

#pragma mark - 能力探测（首次唤醒后主队列）

static void TWProbeCapabilities(void) {
    @try {
        Class mc = objc_getClass("SBMediaController");
        if (mc) {
            id<TWMediaController> m = [(id<TWMediaController>)mc sharedInstance];
            twCapMedia = (m != nil && [m respondsToSelector:@selector(isPlaying)]);
        }
    } @catch (NSException *e) {
        TWDiag(@"probe exception: %@", e.reason);
    }
    TWDiag(@"cap media=%@ torch=%@ unlock=%@",
           twCapMedia ? @"YES" : @"NO",
           twTorchHooked ? @"hook-tracked" : @"NO",
           twCanUnlockUI ? @"YES" : @"NO");
}

#pragma mark - 解锁动作

static void TWDoUnlock(void) {
    @try {
        id<TWLockScreenManager> m = (id<TWLockScreenManager>)TWManager();
        if (!m) { TWDiag(@"unlock: no manager"); return; }
        if ([m respondsToSelector:@selector(isUILocked)] && ![m isUILocked]) {
            TWDiag(@"unlock: already unlocked");
            return;
        }
        int src = (int)TWNum(@"UnlockSource", 8);
        if (twCanUnlockUI) {
            BOOL r = [m unlockUIFromSource:src withOptions:nil];
            TWDiag(@"unlock via unlockUIFromSource src=%d returned=%d", src, (int)r);
        } else {
            TWDiag(@"unlock SKIP: no verified selector");
        }
    } @catch (NSException *e) {
        TWDiag(@"unlock exception: %@", e.reason);
    }
}

static void TWTriggerBio(void) {
    @try {
        id<TWLockScreenManager> m = (id<TWLockScreenManager>)TWManager();
        if (!m) return;
        if ([m respondsToSelector:@selector(_beginBiometricAuthentication)]) {
            [m _beginBiometricAuthentication];
            TWDiag(@"retry bio");
        }
    } @catch (...) {}
}

static void TWGoPasscode(void) {
    @try {
        id<TWLockScreenManager> m = (id<TWLockScreenManager>)TWManager();
        if (!m) return;
        if ([m respondsToSelector:@selector(_showPasscodeView)]) {
            [m _showPasscodeView];
            TWDiag(@"passcode shown");
        }
    } @catch (...) {}
}

#pragma mark - Hook 1: 唤醒源

%group TWWakeGroup
%hook SBBacklightController
- (void)turnOnScreenFullyWithBacklightSource:(long long)source {
    %orig;
    twLastSrc = source;
    if (!twProbed) {
        twProbed = YES;
        dispatch_async(dispatch_get_main_queue(), ^{ TWProbeCapabilities(); });
    }
    long long tapVal = (long long)TWNum(@"TapWakeSource", 20);
    twTapWake = (tapVal <= 0) ? (source != 3) : (source == tapVal);
    TWDiag(@"wake source=%lld tap=%d", source, (int)twTapWake);
}
%end
%end

#pragma mark - Hook 2: FaceID 事件

%group TWBioGroup
%hook SBLockScreenBiometricAuthenticationCoordinator
- (void)biometricResource:(id)res observeEvent:(unsigned long long)event {
    %orig;
    unsigned long long matchEvt = (unsigned long long)TWNum(@"MatchEvent", 4);
    unsigned long long failEvt  = (unsigned long long)TWNum(@"FailEvent", 21);
    TWDiag(@"bio event=%llu tap=%d src=%lld", event, (int)twTapWake, twLastSrc);

    if (event == matchEvt) {
        twFails = 0;
        if (twTapWake && TWFlag(@"Enabled", YES) && TWConditionsOK()) {
            if (TWFlag(@"Haptic", NO)) AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
            twPending = YES;
            double delay = TWFlag(@"DelayEnabled", YES) ? TWNum(@"Delay", 0.3) : 0.0;
            if (delay < 0) delay = 0;
            if (delay > 7) delay = 7;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (twPending) {
                    TWDoUnlock();
                    twPending = NO;
                    twTapWake = NO;
                }
            });
        } else {
            twTapWake = NO;
        }
    } else if (failEvt > 0 && event == failEvt) {
        twFails++;
        twPending = NO;
        if (twTapWake && TWFlag(@"FailToPasscode", NO)) TWGoPasscode();
        if (twTapWake && TWFlag(@"Retry", NO) && twFails < 3) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (twTapWake) TWTriggerBio();
            });
        }
    }
}
%end
%end

#pragma mark - Hook 3: 手电筒状态跟踪（该类无 sharedInstance，只能自己记）

%group TWTorchGroup
%hook SBUIFlashlightController
- (void)turnFlashlightOnForReason:(id)reason {
    %orig;
    twTorchOn = YES;
}
- (void)turnFlashlightOffForReason:(id)reason {
    %orig;
    twTorchOn = NO;
}
- (void)setLevel:(unsigned long long)level {
    %orig;
    twTorchOn = (level > 0);
}
- (void)setFlashlightlevel:(unsigned long long)level {
    %orig;
    twTorchOn = (level > 0);
}
%end
%end

#pragma mark - 签名核验：匹配才安装

static BOOL MethodShapeMatches(Class cls, SEL sel, unsigned int argc,
                               const char *ret, const char *const *argTypes) {
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) return NO;
    if (method_getNumberOfArguments(m) != argc) return NO;
    char *r = method_copyReturnType(m);
    BOOL ok = r && strcmp(r, ret) == 0;
    free(r);
    if (!ok) return NO;
    for (unsigned int i = 2; i < argc; i++) {
        char *t = method_copyArgumentType(m, i);
        const char *want = argTypes[i - 2];
        if (!t || strcmp(t, want) != 0) { free(t); return NO; }
        free(t);
    }
    return YES;
}

static void InstallWakeHook(void) {
    Class cls = objc_getClass("SBBacklightController");
    const char *args[] = { "q" };
    if (!MethodShapeMatches(cls, sel_registerName("turnOnScreenFullyWithBacklightSource:"), 3, "v", args)) {
        TWDiag(@"wake SKIP: signature mismatch");
        return;
    }
    %init(TWWakeGroup, SBBacklightController = cls);
    TWDiag(@"wake HOOK OK");
}

static void InstallBioHook(void) {
    Class cls = objc_getClass("SBLockScreenBiometricAuthenticationCoordinator");
    const char *args[] = { "@", "Q" };
    if (!MethodShapeMatches(cls, sel_registerName("biometricResource:observeEvent:"), 4, "v", args)) {
        TWDiag(@"bio SKIP: signature mismatch");
        return;
    }
    %init(TWBioGroup, SBLockScreenBiometricAuthenticationCoordinator = cls);
    TWDiag(@"bio HOOK OK");
}

static void InstallTorchHook(void) {
    Class cls = objc_getClass("SBUIFlashlightController");
    const char *aId[] = { "@" };
    const char *aQ[]  = { "Q" };
    BOOL hasOn  = MethodShapeMatches(cls, sel_registerName("turnFlashlightOnForReason:"), 3, "v", aId);
    BOOL hasOff = MethodShapeMatches(cls, sel_registerName("turnFlashlightOffForReason:"), 3, "v", aId);
    BOOL hasLvl = MethodShapeMatches(cls, sel_registerName("setLevel:"), 3, "v", aQ);
    if (!hasOn && !hasOff && !hasLvl) {
        TWDiag(@"torch SKIP: no method matched");
        return;
    }
    %init(TWTorchGroup, SBUIFlashlightController = cls);
    twTorchHooked = YES;
    TWDiag(@"torch HOOK OK on=%d off=%d level=%d", (int)hasOn, (int)hasOff, (int)hasLvl);
}

static void VerifyUnlockSelector(void) {
    Class cls = objc_getClass("SBLockScreenManager");
    if (!cls) { TWDiag(@"unlock: manager class MISSING"); return; }
    const char *args[] = { "i", "@" };
    twCanUnlockUI = MethodShapeMatches(cls, sel_registerName("unlockUIFromSource:withOptions:"), 4, "B", args);
    TWDiag(@"unlock sel unlockUI=%@", twCanUnlockUI ? @"OK" : @"no");
}

%ctor {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            TWDiag(@"init v1.3.0 pid=%d", (int)getpid());
            InstallWakeHook();
            InstallBioHook();
            InstallTorchHook();
            VerifyUnlockSelector();
        }
    });
}
