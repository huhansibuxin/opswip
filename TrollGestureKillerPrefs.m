#import <UIKit/UIKit.h>

// Preferences.framework 在 CI 的 theos SDK 里只有 .tbd 桩(无头文件), 这里前向声明用到的接口。
// 运行时 Settings 已加载真实的 Preferences.framework, 提供 PSListController 实现。
@interface PSListController : UIViewController
- (id)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
@end

@interface TrollGestureKillerPrefsRootListController : PSListController
@end

@implementation TrollGestureKillerPrefsRootListController {
    NSArray *_specifiers;
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        // 标准写法: 从本 bundle 的 Root.plist 加载开关。
        // 第一次调用时 self 已完全初始化, bundleForClass 能正确解析到本 .bundle。
        _specifiers = [[self loadSpecifiersFromPlistName:@"Root" target:self] retain];
    }
    return _specifiers;
}

@end
