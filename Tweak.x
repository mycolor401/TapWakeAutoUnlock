#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <MediaPlayer/MediaPlayer.h>
#include <objc/runtime.h>
#include <stdarg.h>

static NSString *const kPrefDomain = @"com.jdev.taptounlock";
static NSString *const kDiagPath   = @"/var/mobile/Library/Preferences/com.jdev.taptounlock.diag.plist";

#pragma mark - 偏好读取（CFPreferences + 文件兜底，兼容 roothide）

static id TWVal(NSString *key) {
    id v = CFBridgingRelease(CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key, (__bridge CFStringRef)kPrefDomain));
    if (v) return v;
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:
        @"/var/mobile/Library/Preferences/com.jdev.taptounlock.plist"];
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

#pragma mark - 诊断日志（syslog + 偏好域，装一次就能抓真实值）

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

#pragma mark - 私有类声明

@interface SBLockScreenManager : NSObject
+ (id)sharedInstance;
- (BOOL)isUILocked;
- (void)startUIUnlockFromSource:(long long)s withOptions:(id)o;
- (void)unlockUIFromSource:(long long)s withOptions:(id)o;
- (void)lockUIFromSource:(long long)s;
@end

@interface SBBacklightController : NSObject
+ (id)sharedInstance;
@end

@interface SBLockScreenBiometricAuthenticationCoordinator : NSObject
@end

#pragma mark - 状态

static BOOL twTapWake   = NO;   // 本次唤醒是否为轻点唤醒（TapToWake）
static BOOL twPending   = NO;   // FaceID 成功、等待延时解锁
static long long twLastSrc = -1;
static int twFails      = 0;

#pragma mark - 禁用条件检测（全部运行时保护，取不到当作“不禁用”，避免功能全废）

static BOOL TWFlashlightOn(void) {
    BOOL on = NO;
    @try {
        Class c = objc_getClass("SBUIFlashlightController");
        if (!c) c = objc_getClass("SBLockScreenFlashlightController");
        id m = [c respondsToSelector:@selector(sharedInstance)] ? [c sharedInstance] : nil;
        if (m) {
            if ([m respondsToSelector:@selector(isTorchOn)])
                on = ((BOOL(*)(id,SEL))objc_msgSend)(m, @selector(isTorchOn));
            else if ([m respondsToSelector:@selector(torchOn)])
                on = ((BOOL(*)(id,SEL))objc_msgSend)(m, @selector(torchOn));
        }
    } @catch (...) {}
    return on;
}

static BOOL TWMediaPlaying(void) {
    BOOL p = NO;
    @try {
        MPNowPlayingInfoCenter *c = [MPNowPlayingInfoCenter defaultCenter];
        p = (c.playbackState == MPNowPlaybackStatePlaying);
    } @catch (...) {}
    return p;
}

static BOOL TWAlarmRinging(void) {
    BOOL r = NO;
    @try {
        Class c = objc_getClass("AlarmManager");
        id m = [c respondsToSelector:@selector(sharedAlarmManager)] ? [c sharedAlarmManager] : nil;
        if (m && [m respondsToSelector:@selector(hasRingingAlarm)])
            r = ((BOOL(*)(id,SEL))objc_msgSend)(m, @selector(hasRingingAlarm));
    } @catch (...) {}
    return r;
}

static BOOL TWNotificationsPresent(void) {
    BOOL n = NO;
    @try {
        Class c = objc_getClass("SBNotificationCenterController");
        id m = [c respondsToSelector:@selector(sharedInstance)] ? [c sharedInstance] : nil;
        if (m && [m respondsToSelector:@selector(isNotificationCenterVisible)])
            n = ((BOOL(*)(id,SEL))objc_msgSend)(m, @selector(isNotificationCenterVisible));
    } @catch (...) {}
    return n;
}

static BOOL TWConditionsOK(void) {
    if (TWFlag(@"DisableOnNotification", NO) && TWNotificationsPresent()) { TWLog(@"blocked: notification"); return NO; }
    if (TWFlag(@"DisableOnFlashlight", NO) && TWFlashlightOn())           { TWLog(@"blocked: flashlight"); return NO; }
    if (TWFlag(@"DisableOnMedia", NO) && TWMediaPlaying())                 { TWLog(@"blocked: media"); return NO; }
    if (TWFlag(@"DisableOnAlarm", NO) && TWAlarmRinging())                 { TWLog(@"blocked: alarm"); return NO; }
    return YES;
}

#pragma mark - 执行动作

static void TWDoUnlock(void) {
    @try {
        SBLockScreenManager *m = [%c(SBLockScreenManager) sharedInstance];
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
        SBLockScreenManager *m = [%c(SBLockScreenManager) sharedInstance];
        NSArray *sels = @[@"_beginBiometricAuthentication", @"beginBiometricAuthentication", @"_startBiometricAuthentication"];
        for (NSString *s in sels) {
            SEL sel = NSSelectorFromString(s);
            if ([m respondsToSelector:sel]) {
                ((void(*)(id,SEL))objc_msgSend)(m, sel);
                TWLog(@"retry bio via %@", s);
                break;
            }
        }
    } @catch (...) {}
}

static void TWGoPasscode(void) {
    @try {
        SBLockScreenManager *m = [%c(SBLockScreenManager) sharedInstance];
        NSArray *sels = @[@"_showPasscodeView", @"showPasscodeView"];
        for (NSString *s in sels) {
            SEL sel = NSSelectorFromString(s);
            if ([m respondsToSelector:sel]) {
                ((void(*)(id,SEL))objc_msgSend)(m, sel);
                TWLog(@"passcode via %@", s);
                break;
            }
        }
    } @catch (...) {}
}

#pragma mark - Hook 1: 唤醒源判断（最高优先级）

%hook SBBacklightController
- (void)turnOnScreenFullyWithBacklightSource:(long long)source {
    %orig;
    twLastSrc = source;
    long long tapVal = (long long)TWNum(@"TapWakeSource", 7);
    twTapWake = (source == tapVal);
    TWLog(@"wake source=%lld tap=%d (expect tap=%lld)", source, twTapWake, tapVal);
}
%end

#pragma mark - Hook 2: FaceID 事件（只在此处、识别成功后执行解锁）

%hook SBLockScreenBiometricAuthenticationCoordinator
- (void)biometricResource:(id)res observeEvent:(long long)event {
    %orig;
    long long matchEvt = (long long)TWNum(@"MatchEvent", 1);
    long long failEvt  = (long long)TWNum(@"FailEvent", 2);
    TWLog(@"bio event=%lld (match=%lld fail=%lld) tap=%d src=%lld", event, matchEvt, failEvt, twTapWake, twLastSrc);

    if (event == matchEvt) {
        twFails = 0;
        if (twTapWake && TWFlag(@"Enabled", YES) && TWConditionsOK()) {
            if (TWFlag(@"Haptic", NO)) AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
            twPending = YES;
            double delay = TWFlag(@"DelayEnabled", YES) ? TWNum(@"Delay", 0.3) : 0.0;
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

#pragma mark - Hook 3: 锁屏时清理状态，防止跨次唤醒残留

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
    TWLog(@"ctor loaded (roothide build)");
}
