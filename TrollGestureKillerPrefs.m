#import <Preferences/Preferences.h>

@interface TrollGestureKillerPrefsRootListController : PSListController
@end

@implementation TrollGestureKillerPrefsRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

@end
