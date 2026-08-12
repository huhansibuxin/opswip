#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>

// 设置开关 key（在 TrollOpen 设置页里新增的"禁用窗口滑动"开关）
static NSString *const kDisableKey = @"disableFloatingSwipe";
// 用独立 defaults domain, 与 TrollOpen 自身设置隔离, 避免互相干扰
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static BOOL g_disabled = NO;

static void reloadSettings() {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:kDefaultsDomain];
    g_disabled = [d boolForKey:kDisableKey];
    // 调试日志（写入文件，方便 SSH 上看）
    NSString *log = [NSString stringWithFormat:@"[TrollGestureKiller] disabled=%d\n", g_disabled];
    NSString *path = @"/var/jb/var/mobile/Documents/trollgesturekiller.log";
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (fh) { [fh seekToEndOfFile]; [fh writeData:[log dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    else { [log writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil]; }
}

%ctor {
    reloadSettings();
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        (CFNotificationCallback)reloadSettings,
        (__bridge CFStringRef)kSettingsChanged, NULL,
        CFNotificationSuspensionBehaviorCoalesce);
}

/*
 * 主方案：让"所有边缘触摸区域"返回空数组。
 * 边缘区域 (allEdgeTouchRegions) 定义了手势可触发的位置，
 * 返回空 -> 没有可滑动/可点击的区域 -> 窗口滑动与点击全部失效。
 * 如果该 selector 在混淆版里被改名，Logos 会自动跳过（不影响其它 hook）。
 */
%hook TOJBFloating
- (NSArray *)allEdgeTouchRegions {
    if (g_disabled) return @[];
    return %orig;
}

/*
 * 兜底方案 A：即便 getter 名被混淆，也禁止把 pan/tap/swipe 类手势
 * 加到浮窗上（不依赖任何混淆方法名，只认类名 TOJBFloating + 标准 UIView 方法）。
 */
- (void)addGestureRecognizer:(UIGestureRecognizer *)gr {
    if (g_disabled &&
        ([gr isKindOfClass:[UIPanGestureRecognizer class]] ||
         [gr isKindOfClass:[UITapGestureRecognizer class]] ||
         [gr isKindOfClass:[UISwipeGestureRecognizer class]])) {
        return;
    }
    %orig;
}
%end

/*
 * 兜底方案 B：TOJBBarGestureBridge 是"手势桥接类"，很可能是真正把
 * pan/tap/swipe 手势挂到浮窗上的对象。同样禁止其添加上述手势。
 * 若该类在运行时不存在，Logos 会自动跳过，无任何副作用。
 */
%hook TOJBBarGestureBridge
- (void)addGestureRecognizer:(UIGestureRecognizer *)gr {
    if (g_disabled &&
        ([gr isKindOfClass:[UIPanGestureRecognizer class]] ||
         [gr isKindOfClass:[UITapGestureRecognizer class]] ||
         [gr isKindOfClass:[UISwipeGestureRecognizer class]])) {
        return;
    }
    %orig;
}
%end
