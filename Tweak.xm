#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>
#import <os/log.h>

// 开关 key 与 domain（与注入到 TrollOpen 设置页里的 PSSwitchCell 保持一致）
static NSString *const kDisableKey = @"disableFloatingSwipe";
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static BOOL g_disabled = NO;

// 弱引用表：
//   g_trollViews      —— 收到过 pan/swipe 手势的 TOJB 自身类视图（用来在拨开关时回扫）
//   g_managedGestures —— 我们已置 enabled=NO 的手势（用来拨回开关时恢复）
static NSHashTable *g_trollViews = nil;
static NSHashTable *g_managedGestures = nil;

static NSString *const kLogPaths[] = {
    @"/var/mobile/Library/Caches/trollgesturekiller.log", // SpringBoard 沙箱内最可能可写
    @"/var/mobile/Documents/trollgesturekiller.log",
    @"/tmp/trollgesturekiller.log",
};

static void tgk_log(NSString *msg) {
    // 额外走 unified log，oslog 可读（即使文件沙箱被禁也能看到）
    os_log(OS_LOG_DEFAULT, "%{public}s", [msg UTF8String]);
    // 依次尝试多个路径，命中一个即返回
    for (int i = 0; i < 3; i++) {
        NSString *path = kLogPaths[i];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[msg dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
            return;
        } else {
            if ([msg writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil]) return;
        }
    }
}

// 视图“自身类”（含其父类链）是否含 TOJB / Troll
static BOOL isTrollOwnClass(UIView *v) {
    Class c = object_getClass(v);
    while (c) {
        const char *name = class_getName(c);
        if (name && (strstr(name, "TOJB") || strstr(name, "Troll"))) return YES;
        c = class_getSuperclass(c);
    }
    return NO;
}

// 递归：仅对 TOJB 自身类视图禁用其 pan/swipe 手势；只下钻 TOJB 子视图，
// 不碰宿主 App 的 UIScrollView 等普通内容（避免把浮窗里 App 的滚动也禁掉）。
static void disablePanSwipeInView(UIView *view) {
    if (!g_managedGestures) g_managedGestures = [NSHashTable weakObjectsHashTable];
    if (isTrollOwnClass(view)) {
        for (UIGestureRecognizer *gr in view.gestureRecognizers) {
            if (([gr isKindOfClass:[UIPanGestureRecognizer class]] ||
                 [gr isKindOfClass:[UISwipeGestureRecognizer class]]) && gr.enabled) {
                gr.enabled = NO;
                [g_managedGestures addObject:gr];
                tgk_log([NSString stringWithFormat:
                         @"[TrollGestureKiller] DISABLED %s on <%s:%p>\n",
                         object_getClassName(gr), object_getClassName(view), view]);
            }
        }
        for (UIView *sub in view.subviews) {
            if (isTrollOwnClass(sub)) disablePanSwipeInView(sub);
        }
    }
}

static void reenableManagedGestures(void) {
    if (!g_managedGestures) return;
    for (UIGestureRecognizer *gr in g_managedGestures) {
        if (gr && !gr.enabled) {
            gr.enabled = YES;
            tgk_log([NSString stringWithFormat:
                     @"[TrollGestureKiller] REENABLED %s\n", object_getClassName(gr)]);
        }
    }
    [g_managedGestures removeAllObjects];
}

static void enumerateAllWindows(void (^block)(UIWindow *w)) {
    UIApplication *app = UIApplication.sharedApplication;
    if ([app respondsToSelector:@selector(connectedScenes)]) {
        for (UIScene *s in app.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in [(UIWindowScene *)s windows]) block(w);
            }
        }
    } else {
        for (UIWindow *w in app.windows) block(w);
    }
}

// 诊断：dump 当前所有 window 视图树里带 pan/swipe 手势的视图类名（确认浮窗真实类名）
static void dumpViewPan(UIView *v, int depth) {
    if (!v || depth > 24) return;
    for (UIGestureRecognizer *gr in v.gestureRecognizers) {
        if ([gr isKindOfClass:[UIPanGestureRecognizer class]] ||
            [gr isKindOfClass:[UISwipeGestureRecognizer class]]) {
            tgk_log([NSString stringWithFormat:
                     @"[TrollGestureKiller] DUMP pan gr=%s on view=%s TOJB=%d\n",
                     object_getClassName(gr), object_getClassName(v), isTrollOwnClass(v)]);
        }
    }
    for (UIView *s in v.subviews) dumpViewPan(s, depth + 1);
}
static void dumpAllPanGestures(void) {
    enumerateAllWindows(^(UIWindow *w) {
        tgk_log([NSString stringWithFormat:@"[TrollGestureKiller] DUMP window=%s\n", object_getClassName(w)]);
        dumpViewPan(w, 0);
    });
}

// 拨开关时主动回扫：禁用已存在的 pan/swipe（解决"先开浮窗后拨开关"的时序问题）
static void applyDisable(BOOL on) {
    if (on) {
        dumpAllPanGestures(); // 诊断：先把当前所有 pan/swipe 宿主类名打出来
        if (g_trollViews) {
            for (UIView *v in g_trollViews) {
                if (v) disablePanSwipeInView(v);
            }
        }
        // 兜底：直接扫一遍当前存活的 TOJB 窗口（覆盖尚未被记录的情况）
        enumerateAllWindows(^(UIWindow *w) {
            if (isTrollOwnClass(w)) disablePanSwipeInView(w);
        });
    } else {
        reenableManagedGestures();
    }
}

static void reloadSettings(void) {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:kDefaultsDomain];
    BOOL newDisabled = [d boolForKey:kDisableKey];
    if (newDisabled != g_disabled) {
        g_disabled = newDisabled;
        applyDisable(g_disabled);
    } else {
        g_disabled = newDisabled;
    }
    tgk_log([NSString stringWithFormat:
             @"[TrollGestureKiller] settings -> disabled=%d\n", g_disabled]);
}

%ctor {
    g_trollViews = [NSHashTable weakObjectsHashTable];
    g_managedGestures = [NSHashTable weakObjectsHashTable];
    reloadSettings();
    tgk_log([NSString stringWithFormat:
             @"[TrollGestureKiller] LOADED (initial disabled=%d)\n", g_disabled]);
    if (g_disabled) applyDisable(YES); // 若启动前开关已开，处理已存在的浮窗
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        (CFNotificationCallback)reloadSettings,
        (__bridge CFStringRef)kSettingsChanged, NULL,
        CFNotificationSuspensionBehaviorCoalesce);
}

/*
 * 主方案：
 * 1) 记录所有加到 TOJB 自身类视图上的 pan/swipe 手势（无论开关状态），存入 g_trollViews。
 * 2) 开关 ON 时：
 *    - 已存在的手势（浮窗创建时加好的）→ 拨开关瞬间主动遍历 g_trollViews 置 enabled=NO。
 *    - 新创建的手势（浮窗重建）→ 在 addGestureRecognizer: 里直接拦截（return，不调用 %orig）。
 * 3) 开关 OFF 时：恢复我们置过的手势。
 * 只动 UIPan / UISwipe（拖动/滑动），不动 UITap / UILongPress（关闭按钮等照常）；
 * 只动 TOJB 自身类视图，不碰宿主 App 内部滚动。
 */
%hook UIView
- (void)addGestureRecognizer:(UIGestureRecognizer *)gr {
    BOOL isPanSwipe = [gr isKindOfClass:[UIPanGestureRecognizer class]] ||
                      [gr isKindOfClass:[UISwipeGestureRecognizer class]];
    if (isPanSwipe) {
        // 诊断：无条件打印宿主视图完整类名链，确认浮窗真实类名（稳定版会去掉）
        Class c = object_getClass(self);
        NSMutableString *chain = [NSMutableString string];
        while (c) { [chain appendFormat:@"%s ", class_getName(c)]; c = class_getSuperclass(c); }
        tgk_log([NSString stringWithFormat:
                 @"[TrollGestureKiller] PAN? view=%s gr=%s chain=<%@>\n",
                 object_getClassName(self), object_getClassName(gr), chain]);
        if (isTrollOwnClass(self)) {
            [g_trollViews addObject:self];
            tgk_log([NSString stringWithFormat:
                     @"[TrollGestureKiller] RECORD %s on <%s:%p> (disabled=%d)\n",
                     object_getClassName(gr), object_getClassName(self), self, g_disabled]);
            if (g_disabled) {
                // 开关已开：直接拦掉这个新加的拖动手势（覆盖浮窗重建场景）
                tgk_log([NSString stringWithFormat:
                         @"[TrollGestureKiller] BLOCK-NEW %s on <%s:%p>\n",
                         object_getClassName(gr), object_getClassName(self), self]);
                return;
            }
        }
    }
    %orig;
}
%end
