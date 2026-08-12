#import <UIKit/UIKit.h>

// Preferences.framework 在 CI 用的 theos SDK 里缺失, 但运行时 Settings 已加载它。
// 这里只前向声明用到的接口, 不 import <Preferences/Preferences.h>, 避免链接依赖。
@interface PSListController : UIViewController
- (id)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
@end

@interface TrollGestureKillerPrefsRootListController : PSListController
@end

@implementation TrollGestureKillerPrefsRootListController

- (NSArray *)specifiers {
    // 不缓存(避免依赖 _specifiers 私有 ivar), 小页面每次重载开销可忽略
    return [self loadSpecifiersFromPlistName:@"Root" target:self];
}

@end
