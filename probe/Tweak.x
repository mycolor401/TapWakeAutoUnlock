#import <Foundation/Foundation.h>
#include <unistd.h>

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
        NSMutableString *all = [NSMutableString stringWithString:prev ?: @""];
        [all appendFormat:@"%@ %@\n", [NSDate date].description, msg];
        if (all.length > 2000) {
            [all deleteCharactersInRange:NSMakeRange(0, all.length - 1500)];
        }
        CFPreferencesSetAppValue(CFSTR("log"), (__bridge CFStringRef)all, dom);
        CFPreferencesAppSynchronize(dom);
    } @catch (...) {}
}

// 只有 %ctor，没有任何 %hook，不查任何私有类
%ctor {
    @autoreleasepool {
        PDiag(@"probe loaded pid=%d uid=%d", (int)getpid(), (int)getuid());

        // 3 秒后主队列还能跑 => SpringBoard 没有被卡死
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            PDiag(@"probe alive after 3s (main queue ok)");
        });
    }
}
