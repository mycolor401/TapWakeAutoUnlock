#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#include <objc/runtime.h>
#include <stdarg.h>

static NSString *const kPrefDomain = @"com.jdev.taptounlock";
static NSString *const kDiagPath   = @"/var/mobile/Library/Preferences/com.jdev.taptounlock.diag.plist";
static NSString *const kPrefPath   = @"/var/mobile/Library/Preferences/com.jdev.taptounlock.plist";

#pragma mark - 偏好读取

static id TWVal(NSString *key) {
    id v = CFBridgingRelease(CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key, (__bridge CFStringRef)kPrefDomain));
    if (v) return v;
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:kPrefPath];
    return p[key];
}
static BOOL TWFlag(NSString *k, BOOL def) {
    id v = TWVal(k);
    return v ? [v boolValue] : def;
}
static double TWNum(NSString *k, double def) {
    id v = TWVal(k);
    return v ? [v doubleValue] : def;
}

#pragma mark - 诊断日志

static void TWLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[TapWake] %@", msg);
    @try {
        NSMutableDictionary *d = [[NSDictionary dictionaryWithContentsOfFile:kDiagPath] mutableCopy];
        if (!d) d = [NSMutableDictionary dictionary];
        d[@"last"] = msg;
        d[@"time"] = [NSDate date].description;
        [d writeToFile:kDiagPath atomically:YES];
    } @catch (...) {}
}

#pragma mark - 私有类协议声明（避免 objc_msgSend 强转在 arm64e SDK 下的歧义）

@protocol TWSingleton <NSObject>
+ (id)sharedInstance;
@end

@protocol TWLockScreenManager <TWSingleton, NSObject>
- (BOOL)isUILocked;
- (void)startUIUnlockFromSource:(long long)s withOptions:(id)o;
- (void)unlockUIFromSource:(long long)s withOptions:(id)o;
- (void)lockUIFromSource:(long long)s;
- (void)_beginBiometricAuthentication;
- (void)beginBiometricAuthentication;
- (void)_startBiometricAuthentication;
- (void)_showPasscodeView;
- (void)showPasscodeView;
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
- (BOOL)isNotificationCenterVisible;
- (BOOL)hasNotifications;
- (BOOL)hasVisibleNotifications;
@end

#pragma mark - 状态

static BOOL twTapWake   = NO;   // 本次唤醒是否为轻点唤醒
static BOOL twPending   = NO;   // FaceID 成功、等待延时解锁
static long long twLastSrc = -1;
static int twFails      = 0;

// 能力探测结果（%ctor 时算一次，写进诊断）
static BOOL twCapFlashlight = NO;
static BOOL twCapMedia      = NO;
static BOOL twCapAlarm      = NO;
static BOOL twCapNotif      = NO;
static BOOL twCapUnlock     = NO;

static id TWManager(void) {
    Class c = objc_getClass("SBLockScreenManager");
    if (!c) return nil;
    return [(id<TWSingleton>)c sharedInstance];
}

#pragma mark - 能力探测

static void TWProbeCapabilities(void) {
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

    id mgr = TWManager();
    twCapUnlock = (mgr != nil &&
        ([mgr respondsToSelector:@selector(unlockUIFromSource:withOptions:)] ||
         [mgr respondsToSelector:@selector(startUIUnlockFromSource:withOptions:)]));

    TWLog(@"cap: flash=%@ media=%@ alarm=%@ notif=%@ unlock=%@",
          twCapFlashlight ? @"YES" : @"NO",
          twCapMedia      ? @"YES" : @"NO",
          twCapAlarm      ? @"YES" : @"NO",
          twCapNotif      ? @"YES" : @"NO",
          twCapUnlock     ? @"YES" : @"NO");
}

#pragma mark - 禁用条件检测（取不到就当“不禁用”，避免功能整体失效）

static BOOL TWFlashlightOn(void) {
    if (!twCapFlashlight) return NO;
    @try {
        Class fc = objc_getClass("SBUIFlashlightController");
        if (!fc) fc = objc_getClass("SBLockScreenFlashlightController");
        if (!fc) return NO;
        id<TWFlashlight> m = [(id<TWFlashlight>)fc sharedInstance];
        if ([m respondsToSelector:@selector(isTorchOn)])  return [m isTorchOn];
        if ([m respondsToSelector:@selector(torchOn)])    return [m torchOn];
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
    if (TWFlag(@"DisableOnNotification", NO) && TWNotificationsPresent()) { TWLog(@"blocked: notification"); return NO; }
    if (TWFlag(@"DisableOnFlashlight", NO)   && TWFlashlightOn())         { TWLog(@"blocked: flashlight");   return NO; }
    if (TWFlag(@"DisableOnMedia", NO)        && TWMediaPlaying())         { TWLog(@"blocked: media");        return NO; }
    if (TWFlag(@"DisableOnAlarm", NO)        && TWAlarmRinging())         { TWLog(@"blocked: alarm");        return NO; }
    return YES;
}

#pragma mark - 执行动作

static void TWDoUnlock(void) {
    @try {
        id<TWLockScreenManager> m = (id<TWLockScreenManager>)TWManager();
        if (!m) { TWLog(@"unlock: no manager"); return; }

        if ([m respondsToSelector:@selector(isUILocked)] && ![m isUILocked]) {
            TWLog(@"unlock: already unlocked");
            return;
        }
        long long src = (long long)TWNum(@"UnlockSource", 8);
        if ([m respondsToSelector:@selector(unlockUIFromSource:withOptions:)]) {
            [m unlockUIFromSource:src withOptions:nil];
            TWLog(@"unlock via unlockUIFromSource src=%lld", src);
        } else if ([m respondsToSelector:@selector(startUIUnlockFromSource:withOptions:)]) {
            [m startUIUnlockFromSource:src withOptions:nil];
            TWLog(@"unlock via startUIUnlockFromSource src=%lld", src);
        } else {
            TWLog(@"unlock: no selector found");
        }
    } @catch (NSException *e) {
        TWLog(@"unlock exception: %@", e.reason);
    }
}

static void TWTriggerBio(void) {
    @try {
        id<TWLockScreenManager> m = (id<TWLockScreenManager>)TWManager();
        if (!m) return;
        if ([m respondsToSelector:@selector(_beginBiometricAuthentication)]) {
            [m _beginBiometricAuthentication];
            TWLog(@"retry bio via _beginBiometricAuthentication");
        } else if ([m respondsToSelector:@selector(beginBiometricAuthentication)]) {
            [m beginBiometricAuthentication];
            TWLog(@"retry bio via beginBiometricAuthentication");
        } else if ([m respondsToSelector:@selector(_startBiometricAuthentication)]) {
            [m _startBiometricAuthentication];
            TWLog(@"retry bio via _startBiometricAuthentication");
        } else {
            TWLog(@"retry bio: no selector");
        }
    } @catch (...) {}
}

static void TWGoPasscode(void) {
    @try {
        id<TWLockScreenManager> m = (id<TWLockScreenManager>)TWManager();
        if (!m) return;
        if ([m respondsToSelector:@selector(_showPasscodeView)]) {
            [m _showPasscodeView];
            TWLog(@"passcode via _showPasscodeView");
        } else if ([m respondsToSelector:@selector(showPasscodeView)]) {
            [m showPasscodeView];
            TWLog(@"passcode via showPasscodeView");
        } else {
            TWLog(@"passcode: no selector");
        }
    } @catch (...) {}
}

#pragma mark - Hook 1: 唤醒源判断（最高优先级）

%hook SBBacklightController
- (void)turnOnScreenFullyWithBacklightSource:(long long)source {
    %orig;
    twLastSrc = source;
    long long tapVal = (long long)TWNum(@"TapWakeSource", 7);
    if (tapVal <= 0) {
        // 宽松模式：除电源键(3)外都算轻点唤醒
        twTapWake = (source != 3);
    } else {
        twTapWake = (source == tapVal);
    }
    TWLog(@"wake source=%lld tap=%d (tapVal=%lld)", source, twTapWake, tapVal);
}
%end

#pragma mark - Hook 2: FaceID 事件（只在识别成功后解锁）

%hook SBLockScreenBiometricAuthenticationCoordinator
- (void)biometricResource:(id)res observeEvent:(long long)event {
    %orig;
    long long matchEvt = (long long)TWNum(@"MatchEvent", 1);
    long long failEvt  = (long long)TWNum(@"FailEvent", 2);
    TWLog(@"bio event=%lld (match=%lld fail=%lld) tap=%d src=%lld",
          event, matchEvt, failEvt, twTapWake, twLastSrc);

    if (event == matchEvt) {
        twFails = 0;
        if (twTapWake && TWFlag(@"Enabled", YES) && TWConditionsOK()) {
            if (TWFlag(@"Haptic", NO)) AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
            twPending = YES;
            double delay = TWFlag(@"DelayEnabled", YES) ? TWNum(@"Delay", 0.3) : 0.0;
            if (delay < 0) delay = 0;
            if (delay > 7) delay = 7;
            TWLog(@"scheduled unlock delay=%.2f", delay);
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
    } else if (event == failEvt) {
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

#pragma mark - Hook 3: 锁屏时清理状态

%hook SBLockScreenManager
- (void)lockUIFromSource:(long long)source {
    %orig;
    twTapWake = NO;
    twPending = NO;
    twFails = 0;
    TWLog(@"locked, state cleared");
}
%end

%ctor {
    %init;
    TWLog(@"ctor loaded");
    TWProbeCapabilities();
}
