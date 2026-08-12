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
//   g_trollViews      —— 承载过 TrollOpen 手势的视图（诊断/回扫用）
//   g_managedGestures —— 我们已置 enabled=NO 的手势（拨回开关时恢复）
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

// 对象自身类（含父类链）是否含 TOJB / Troll
static BOOL isTrollClass(id obj) {
    Class c = object_getClass(obj);
    while (c) {
        const char *name = class_getName(c);
        if (name && (strstr(name, "TOJB") || strstr(name, "Troll"))) return YES;
        c = class_getSuperclass(c);
    }
    return NO;
}

static BOOL isPanSwipe(UIGestureRecognizer *gr) {
    return [gr isKindOfClass:[UIPanGestureRecognizer class]] ||
           [gr isKindOfClass:[UISwipeGestureRecognizer class]];
}

// 手势的 target 回调对象是否是 TrollOpen（TOJB/Troll）类？
// 关键：真拖浮窗的手势是普通 UIPanGestureRecognizer（类名不含 TOJB），
// 它加到系统视图（UISystemGestureView 等）上，但回调 target 是 TrollOpen 的
// TOJB 控制器 —— 所以必须看“target 类”，光看手势类/视图类永远漏判。
static BOOL gestureTargetsTroll(UIGestureRecognizer *gr) {
    @try {
        NSArray *targets = [gr valueForKey:@"_targets"];
        for (id t in targets) {
            id target = [t valueForKey:@"_target"];
            if (target && isTrollClass(target)) return YES;
        }
    } @catch (NSException *e) {}
    return NO;
}

// 是否“属于 TrollOpen 的拖/滑动手势”：
//   手势自身是 TOJB 类，或宿主视图是 TOJB 类，或手势的 target 回调是 TrollOpen 类。
// （浮窗拖动手势 V_headerPanGesture / V_activePanGesture 是普通 UIPan，
//  加在系统视图上，只能靠 target 类识别。）
static BOOL isTrollPanSwipe(UIGestureRecognizer *gr, UIView *view) {
    if (!isPanSwipe(gr)) return NO;
    if (isTrollClass(gr)) return YES;
    if (isTrollClass(view)) return YES;
    if (gestureTargetsTroll(gr)) return YES;
    return NO;
}

// 递归遍历视图树，禁用属于 TrollOpen 的 pan/swipe 手势
static void disableTrollGesturesInView(UIView *view) {
    if (!view) return;
    if (!g_managedGestures) g_managedGestures = [NSHashTable weakObjectsHashTable];
    for (UIGestureRecognizer *gr in view.gestureRecognizers) {
        if (isTrollPanSwipe(gr, view) && gr.enabled) {
            gr.enabled = NO;
            [g_managedGestures addObject:gr];
            id tgt = nil;
            @try { NSArray *ts = [gr valueForKey:@"_targets"];
                   if (ts.count) tgt = [ts.firstObject valueForKey:@"_target"]; } @catch (NSException *e) {}
            tgk_log([NSString stringWithFormat:
                     @"[TrollGestureKiller] DISABLED %s on <%s:%p> target=<%s>\n",
                     object_getClassName(gr), object_getClassName(view), view,
                     tgt ? object_getClassName(tgt) : "?"]);
        }
    }
    for (UIView *sub in view.subviews) disableTrollGesturesInView(sub);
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
    NSMutableSet *seen = [NSMutableSet set];
    void (^emit)(UIWindow *) = ^(UIWindow *w) {
        if (w && ![seen containsObject:w]) { [seen addObject:w]; block(w); }
    };
    if ([app respondsToSelector:@selector(connectedScenes)]) {
        for (UIScene *s in app.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in [(UIWindowScene *)s windows]) emit(w);
            }
        }
    }
    // 兜底：部分浮窗 window 可能不挂在 scene.windows 上
    for (UIWindow *w in app.windows) emit(w);
}

// 拨开关时主动回扫：禁用已存在的 pan/swipe（解决“先开浮窗后拨开关”的时序问题）
static void applyDisable(BOOL on) {
    if (on) {
        // 遍历所有 window 的整棵视图树，禁用 TrollOpen 的 pan/swipe 手势
        // （覆盖已存在的浮窗，含挂在系统 UISystemGestureView 上的 TOJBClass041）
        enumerateAllWindows(^(UIWindow *w) { disableTrollGesturesInView(w); });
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
 * 主方案（已修正识别条件）：
 * 1) 记录所有承载 TrollOpen 手势（手势类或视图类含 TOJB/Troll）的 pan/swipe 手势，存入 g_trollViews。
 * 2) 开关 ON 时：
 *    - 已存在的手势（浮窗创建时加好的，含加到系统 UISystemGestureView 的 TOJBClass041）
 *      → 拨开关瞬间主动遍历全窗口树置 enabled=NO。
 *    - 新创建的手势（浮窗重建）→ 在 addGestureRecognizer: 里直接拦截（return，不调用 %orig）。
 * 3) 开关 OFF 时：恢复我们置过的手势。
 * 只动 UIPan / UISwipe（拖动/滑动），不动 UITap / UILongPress（关闭按钮等照常）；
 * 识别同时看“手势类”和“视图类”是否含 TOJB / Troll。
 */
%hook UIView
- (void)addGestureRecognizer:(UIGestureRecognizer *)gr {
    if (isPanSwipe(gr) && isTrollPanSwipe(gr, self)) {
        [g_trollViews addObject:self];
        id tgt = nil;
        @try { NSArray *ts = [gr valueForKey:@"_targets"];
               if (ts.count) tgt = [ts.firstObject valueForKey:@"_target"]; } @catch (NSException *e) {}
        tgk_log([NSString stringWithFormat:
                 @"[TrollGestureKiller] RECORD %s on <%s:%p> target=<%s> (disabled=%d)\n",
                 object_getClassName(gr), object_getClassName(self), self,
                 tgt ? object_getClassName(tgt) : "?", g_disabled]);
        if (g_disabled) {
            // 开关已开：直接拦掉这个新加的拖动手势（覆盖浮窗重建场景）
            tgk_log([NSString stringWithFormat:
                     @"[TrollGestureKiller] BLOCK-NEW %s on <%s:%p>\n",
                     object_getClassName(gr), object_getClassName(self), self]);
            return;
        }
    }
    %orig;
}
%end
