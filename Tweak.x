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

#pragma mark - 诊断（cfprefsd，实测可靠）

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
        if (all.length > 16000) {
            [all deleteCharactersInRange:NSMakeRange(0, all.length - 14000)];
        }
        CFPreferencesSetAppValue(CFSTR("log"), (__bridge CFStringRef)all, dom);
        CFPreferencesAppSynchronize(dom);
    } @catch (...) {}
}

#pragma mark - 协议声明（不用 objc_msgSend 强转）

@protocol TWSingleton <NSObject>
+ (id)sharedInstance;
@end

@protocol TWLockScreenManager <TWSingleton, NSObject>
- (BOOL)isUILocked;
- (BOOL)unlockUIFromSource:(int)s withOptions:(id)o;
- (BOOL)startUIUnlockFromSource:(int)s withOptions:(id)o;
- (void)_beginBiometricAuthentication;
- (void)beginBiometricAuthentication;
- (void)_showPasscodeView;
@end

@protocol TWFlashlight <TWSingleton, NSObject>
- (BOOL)isTorchOn;
- (BOOL)torchOn;
@end

@protocol TWMediaController <TWSingleton, NSObject>
- (BOOL)isPlaying;
@end

@protocol TWAlarmManager <NSObject>
+ (id)sharedAlarmManager;
- (BOOL)hasRingingAlarm;
- (BOOL)isAlarmRinging;
@end

@protocol TWNotificationController <TWSingleton, NSObject>
- (BOOL)hasNotifications;
- (BOOL)hasVisibleNotifications;
- (BOOL)isNotificationCenterVisible;
@end

#pragma mark - 状态

static BOOL twTapWake   = NO;
static BOOL twPending   = NO;
static long long twLastSrc = -1;
static int twFails      = 0;
static BOOL twProbed    = NO;

static BOOL twCapFlashlight = NO;
static BOOL twCapMedia      = NO;
static BOOL twCapAlarm      = NO;
static BOOL twCapNotif      = NO;

// 运行时确认过的解锁入口，只有签名匹配才置位
static BOOL twCanUnlockUI    = NO;
static BOOL twCanStartUnlock = NO;

static id TWManager(void) {
    Class c = objc_getClass("SBLockScreenManager");
    if (!c) return nil;
    return [(id<TWSingleton>)c sharedInstance];
}

#pragma mark - 能力探测（首次识别成功后才跑，绝不在加载期）

static void TWProbeCapabilities(void) {
    @try {
        Class fc = objc_getClass("SBUIFlashlightController");
        if (!fc) fc = objc_getClass("SBLockScreenFlashlightController");
        if (fc) {
            id<TWFlashlight> m = [(id<TWFlashlight>)fc sharedInstance];
            twCapFlashlight = (m != nil &&
                ([m respondsToSelector:@selector(isTorchOn)] || [m respondsToSelector:@selector(torchOn)]));
        }
        Class mc = objc_getClass("SBMediaController");
        if (mc) {
            id<TWMediaController> m = [(id<TWMediaController>)mc sharedInstance];
            twCapMedia = (m != nil && [m respondsToSelector:@selector(isPlaying)]);
        }
        Class ac = objc_getClass("AlarmManager");
        if (ac) {
            id m = [(id<TWAlarmManager>)ac sharedAlarmManager];
            twCapAlarm = (m != nil &&
                ([m respondsToSelector:@selector(hasRingingAlarm)] || [m respondsToSelector:@selector(isAlarmRinging)]));
        }
        Class nc = objc_getClass("SBNotificationCenterController");
        if (!nc) nc = objc_getClass("SBLockScreenNotificationListController");
        if (nc) {
            id<TWNotificationController> m = [(id<TWNotificationController>)nc sharedInstance];
            twCapNotif = (m != nil &&
                ([m respondsToSelector:@selector(hasNotifications)] ||
                 [m respondsToSelector:@selector(hasVisibleNotifications)] ||
                 [m respondsToSelector:@selector(isNotificationCenterVisible)]));
        }
    } @catch (NSException *e) {
        TWDiag(@"probe exception: %@", e.reason);
    }
    // 细分失败原因：类不存在 / 单例取不到 / 方法不存在
    TWDiag(@"cap flash=%@ (%s=%@ %s=%@)",
           twCapFlashlight ? @"YES" : @"NO",
           "SBUIFlashlightController", objc_getClass("SBUIFlashlightController") ? @"cls" : @"MISSING",
           "SBLockScreenFlashlightController", objc_getClass("SBLockScreenFlashlightController") ? @"cls" : @"MISSING");
    TWDiag(@"cap media=%@ (SBMediaController=%@)",
           twCapMedia ? @"YES" : @"NO",
           objc_getClass("SBMediaController") ? @"cls" : @"MISSING");
    TWDiag(@"cap alarm=%@ (AlarmManager=%@)",
           twCapAlarm ? @"YES" : @"NO",
           objc_getClass("AlarmManager") ? @"cls" : @"MISSING");
    TWDiag(@"cap notif=%@ (SBNotificationCenterController=%@ SBLockScreenNotificationListController=%@)",
           twCapNotif ? @"YES" : @"NO",
           objc_getClass("SBNotificationCenterController") ? @"cls" : @"MISSING",
           objc_getClass("SBLockScreenNotificationListController") ? @"cls" : @"MISSING");
}

#pragma mark - 禁用条件

static BOOL TWFlashlightOn(void) {
    if (!twCapFlashlight) return NO;
    @try {
        Class fc = objc_getClass("SBUIFlashlightController");
        if (!fc) fc = objc_getClass("SBLockScreenFlashlightController");
        if (!fc) return NO;
        id<TWFlashlight> m = [(id<TWFlashlight>)fc sharedInstance];
        if ([m respondsToSelector:@selector(isTorchOn)]) return [m isTorchOn];
        if ([m respondsToSelector:@selector(torchOn)])   return [m torchOn];
    } @catch (...) {}
    return NO;
}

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

static BOOL TWAlarmRinging(void) {
    if (!twCapAlarm) return NO;
    @try {
        Class ac = objc_getClass("AlarmManager");
        if (!ac) return NO;
        id m = [(id<TWAlarmManager>)ac sharedAlarmManager];
        if ([m respondsToSelector:@selector(hasRingingAlarm)]) return [(id<TWAlarmManager>)m hasRingingAlarm];
        if ([m respondsToSelector:@selector(isAlarmRinging)])  return [(id<TWAlarmManager>)m isAlarmRinging];
    } @catch (...) {}
    return NO;
}

static BOOL TWNotificationsPresent(void) {
    if (!twCapNotif) return NO;
    @try {
        Class nc = objc_getClass("SBNotificationCenterController");
        if (!nc) nc = objc_getClass("SBLockScreenNotificationListController");
        if (!nc) return NO;
        id<TWNotificationController> m = [(id<TWNotificationController>)nc sharedInstance];
        if ([m respondsToSelector:@selector(hasNotifications)])        return [m hasNotifications];
        if ([m respondsToSelector:@selector(hasVisibleNotifications)]) return [m hasVisibleNotifications];
        if ([m respondsToSelector:@selector(isNotificationCenterVisible)]) return [m isNotificationCenterVisible];
    } @catch (...) {}
    return NO;
}

static BOOL TWConditionsOK(void) {
    if (TWFlag(@"DisableOnNotification", NO) && TWNotificationsPresent()) { TWDiag(@"blocked: notification"); return NO; }
    if (TWFlag(@"DisableOnFlashlight", NO)   && TWFlashlightOn())         { TWDiag(@"blocked: flashlight");   return NO; }
    if (TWFlag(@"DisableOnMedia", NO)        && TWMediaPlaying())         { TWDiag(@"blocked: media");        return NO; }
    if (TWFlag(@"DisableOnAlarm", NO)        && TWAlarmRinging())         { TWDiag(@"blocked: alarm");        return NO; }
    return YES;
}

#pragma mark - 解锁动作（只用签名确认过的入口）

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
        } else if (twCanStartUnlock) {
            BOOL r = [m startUIUnlockFromSource:src withOptions:nil];
            TWDiag(@"unlock via startUIUnlockFromSource src=%d returned=%d", src, (int)r);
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
            TWDiag(@"retry bio _beginBiometricAuthentication");
        } else if ([m respondsToSelector:@selector(beginBiometricAuthentication)]) {
            [m beginBiometricAuthentication];
            TWDiag(@"retry bio beginBiometricAuthentication");
        } else {
            TWDiag(@"retry bio: no selector");
        }
    } @catch (...) {}
}

static void TWGoPasscode(void) {
    @try {
        id<TWLockScreenManager> m = (id<TWLockScreenManager>)TWManager();
        if (!m) return;
        if ([m respondsToSelector:@selector(_showPasscodeView)]) {
            [m _showPasscodeView];
            TWDiag(@"passcode _showPasscodeView");
        } else {
            TWDiag(@"passcode: no selector");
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
    long long tapVal = (long long)TWNum(@"TapWakeSource", 20);   // 实测 20
    twTapWake = (tapVal <= 0) ? (source != 3) : (source == tapVal);
    TWDiag(@"wake source=%lld tap=%d", source, (int)twTapWake);
}
%end
%end

#pragma mark - Hook 2: FaceID 事件（event 为 unsigned long long）

%group TWBioGroup
%hook SBLockScreenBiometricAuthenticationCoordinator
- (void)biometricResource:(id)res observeEvent:(unsigned long long)event {
    %orig;
    unsigned long long matchEvt = (unsigned long long)TWNum(@"MatchEvent", 4);   // 实测 4
    unsigned long long failEvt  = (unsigned long long)TWNum(@"FailEvent", 0);
    TWDiag(@"bio event=%llu tap=%d src=%lld", event, (int)twTapWake, twLastSrc);

    if (event == matchEvt) {
        twFails = 0;
        if (twTapWake && TWFlag(@"Enabled", YES) && TWConditionsOK()) {
            if (TWFlag(@"Haptic", NO)) AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
            twPending = YES;
            double delay = TWFlag(@"DelayEnabled", YES) ? TWNum(@"Delay", 0.3) : 0.0;
            if (delay < 0) delay = 0;
            if (delay > 7) delay = 7;
            TWDiag(@"scheduled delay=%.2f", delay);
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
        // FailEvent 未实测到（默认 0 = 不参与判定），设成实测值后才启用
        twFails++;
        twPending = NO;
        if (TWFlag(@"FailToPasscode", NO)) TWGoPasscode();
        if (TWFlag(@"Retry", NO) && twFails < 3) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (twTapWake) TWTriggerBio();
            });
        }
    }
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
    SEL sel = sel_registerName("turnOnScreenFullyWithBacklightSource:");
    const char *args[] = { "q" };
    if (!MethodShapeMatches(cls, sel, 3, "v", args)) {
        TWDiag(@"wake SKIP: signature mismatch");
        return;
    }
    %init(TWWakeGroup, SBBacklightController = cls);
    TWDiag(@"wake HOOK OK");
}

static void InstallBioHook(void) {
    Class cls = objc_getClass("SBLockScreenBiometricAuthenticationCoordinator");
    SEL sel = sel_registerName("biometricResource:observeEvent:");
    const char *args[] = { "@", "Q" };
    if (!MethodShapeMatches(cls, sel, 4, "v", args)) {
        TWDiag(@"bio SKIP: signature mismatch");
        return;
    }
    %init(TWBioGroup, SBLockScreenBiometricAuthenticationCoordinator = cls);
    TWDiag(@"bio HOOK OK");
}

// 只读枚举：找出这台设备上真正可用的解锁入口，并核验签名
static void VerifyUnlockSelectors(void) {
    Class cls = objc_getClass("SBLockScreenManager");
    if (!cls) { TWDiag(@"unlock: SBLockScreenManager MISSING"); return; }

    // 实测：unlockUIFromSource:withOptions: = B28@0:8i16@20
    const char *args[] = { "i", "@" };
    twCanUnlockUI    = MethodShapeMatches(cls, sel_registerName("unlockUIFromSource:withOptions:"), 4, "B", args);
    twCanStartUnlock = MethodShapeMatches(cls, sel_registerName("startUIUnlockFromSource:withOptions:"), 4, "B", args);
    TWDiag(@"unlock sel: unlockUI=%@ startUIUnlock=%@",
           twCanUnlockUI ? @"OK" : @"no", twCanStartUnlock ? @"OK" : @"no");

    unsigned int mcount = 0;
    Method *methods = class_copyMethodList(cls, &mcount);
    NSMutableString *found = [NSMutableString string];
    for (unsigned int i = 0; i < mcount; i++) {
        SEL s = method_getName(methods[i]);
        const char *n = sel_getName(s);
        if (strstr(n, "nlock") != NULL) {
            const char *enc = method_getTypeEncoding(methods[i]);
            [found appendFormat:@" %s[%s]", n, enc ? enc : "?"];
            if (found.length > 900) break;
        }
    }
    free(methods);
    TWDiag(@"unlock methods: %@", found.length ? found : @"(none)");
}

%ctor {
    // 加载期什么都不做，和探针一样延后到主队列
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            TWDiag(@"init v1.2.0 pid=%d", (int)getpid());
            InstallWakeHook();
            InstallBioHook();
            VerifyUnlockSelectors();
        }
    });
}
