#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>

// 开关 key 与 domain（和我注入到 TrollOpen 设置页里的 PSSwitchCell 保持一致）
static NSString *const kDisableKey = @"disableFloatingSwipe";
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static BOOL g_disabled = NO;

// 判断某个 view 是否属于 TrollOpen（自身类名链含 TOJB/Troll，
// 或向上遍历 superview 链，任意一层祖先是 TrollOpen 视图也算）。
static BOOL viewBelongsToTroll(UIView *view) {
    UIView *v = view;
    int depth = 0;
    while (v && depth < 12) {
        Class c = object_getClass(v);
        while (c) {
            const char *name = class_getName(c);
            if (name && (strstr(name, "TOJB") || strstr(name, "Troll"))) return YES;
            c = class_getSuperclass(c);
        }
        v = v.superview;
        depth++;
    }
    return NO;
}

static void reloadSettings() {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:kDefaultsDomain];
    g_disabled = [d boolForKey:kDisableKey];
    // 调试日志（写入文件，方便 SSH 上看是否真的读到了开关状态）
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
 * 返回空 -> 没有可滑动/可点击的边缘区域。
 * 若 TOJBFloating 这个类或在混淆版里被改名，Logos 会自动跳过，无副作用。
 */
%hook TOJBFloating
- (NSArray *)allEdgeTouchRegions {
    if (g_disabled) return @[];
    return %orig;
}
%end

/*
 * 兜底方案（关键修复）：浮窗的"拖动/滑动"手势是加在那些"交互条"
 * （蓝/绿/黄条，设置 footer 里写了"拖动缩放/拖动调整位置"）上的，
 * 而那些条是 TrollOpen 自己的视图类（类名含 TOJB/Troll）。
 * 直接 hook UIView 的 addGestureRecognizer:，仅当接收者是 TrollOpen 视图、
 * 且手势是 UIPan / UISwipe（即"拖动/滑动"）时才拦截。
 * 不碰 SpringBoard 自身手势，也不拦点击/长按（关闭按钮等仍能点）。
 * 命中不到具体类也能生效——只要类名链里带 TOJB/Troll 就拦。
 */
%hook UIView
- (void)addGestureRecognizer:(UIGestureRecognizer *)gr {
    if (g_disabled && viewBelongsToTroll(self) &&
        ([gr isKindOfClass:[UIPanGestureRecognizer class]] ||
         [gr isKindOfClass:[UISwipeGestureRecognizer class]])) {
        return;
    }
    %orig;
}
%end
