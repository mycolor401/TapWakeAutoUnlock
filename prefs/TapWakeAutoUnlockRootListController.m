#import <Preferences/PSListController.h>

@interface TapWakeAutoUnlockRootListController : PSListController
@end

@implementation TapWakeAutoUnlockRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

@end
