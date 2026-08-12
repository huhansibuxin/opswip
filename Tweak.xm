#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>

// 开关 key 与 domain（与 PreferenceBundle 里的 Root.plist 保持一致）
static NSString *const kDisableKey = @"disableFloatingSwipe";
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static BOOL g_disabled = NO;

// 我们已置 enabled=NO 的手势（拨回开关时恢复）
static NSHashTable *g_managedGestures = nil;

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

// 手势的 target 回调对象是否是 TrollOpen（TOJB/Troll）类？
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

// 视图是否处在“系统手势层”（UISystemGestureView / _UISystemGestureWindow）。
// 关键：TrollOpen 的“边缘唤出”手势 TOJBClass041 就挂在这里，必须放过后，
// 否则会把“滑动唤出小窗”也一起禁掉。
static BOOL isSystemGestureView(UIView *v) {
    if (!v) return NO;
    const char *n = class_getName(object_getClass(v));
    if (n && strstr(n, "UISystemGestureView")) return YES;
    UIWindow *w = v.window;
    if (w) {
        const char *wn = class_getName(object_getClass(w));
        if (wn && strstr(wn, "UISystemGestureWindow")) return YES;
    }
    return NO;
}

// 是否“要被禁掉的 TrollOpen 浮窗拖动手势”：
//   是 UIPan（含子类，不含 tap/longpress/swipe）
//   + target 回调是 TOJB 类
//   + 视图不在系统手势层（放过后唤出）
// 这样只禁“拖动浮窗”，保留“边缘唤出”“关闭按钮点按”“窗口内滚动”。
static BOOL isTrollMovePanToBlock(UIGestureRecognizer *gr, UIView *view) {
    if (![gr isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
    if (!gestureTargetsTroll(gr)) return NO;
    if (isSystemGestureView(view)) return NO;
    return YES;
}

static void disableMatchingPansInView(UIView *view) {
    if (!view) return;
    if (!g_managedGestures) g_managedGestures = [NSHashTable weakObjectsHashTable];
    for (UIGestureRecognizer *gr in view.gestureRecognizers) {
        if (isTrollMovePanToBlock(gr, view) && gr.enabled) {
            gr.enabled = NO;
            [g_managedGestures addObject:gr];
        }
    }
    for (UIView *sub in view.subviews) disableMatchingPansInView(sub);
}

static void reenableManagedGestures(void) {
    if (!g_managedGestures) return;
    for (UIGestureRecognizer *gr in g_managedGestures) {
        if (gr && !gr.enabled) gr.enabled = YES;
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
    for (UIWindow *w in app.windows) emit(w);
}

// 拨开关时主动回扫：禁用已存在的拖动 pan（覆盖“先开浮窗后拨开关”与常驻手势）
static void applyDisable(BOOL on) {
    if (on) {
        enumerateAllWindows(^(UIWindow *w) { disableMatchingPansInView(w); });
    } else {
        reenableManagedGestures();
    }
}

static void reloadSettings(void) {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:kDefaultsDomain];
    BOOL newDisabled = [d boolForKey:kDisableKey]; // 默认 NO（关闭）
    if (newDisabled != g_disabled) {
        g_disabled = newDisabled;
        applyDisable(g_disabled);
    } else {
        g_disabled = newDisabled;
    }
}

%ctor {
    g_managedGestures = [NSHashTable weakObjectsHashTable];
    reloadSettings();
    if (g_disabled) applyDisable(YES);
    // 保险：浮窗可能在 tweak 加载后才出现，延迟再回扫一次
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (g_disabled) applyDisable(YES);
    });
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        (CFNotificationCallback)reloadSettings,
        (__bridge CFStringRef)kSettingsChanged, NULL,
        CFNotificationSuspensionBehaviorCoalesce);
}

/*
 * TrollGestureKiller —— 禁用 TrollOpenJB 浮窗“拖动”（独立开关，默认关）
 *
 * 行为：
 * 1) 开关 ON 时：
 *    - 已存在的拖动 pan（含常驻、tweak 加载前加好的）→ 拨开关/启动时主动遍历全窗口树置 enabled=NO。
 *    - 新创建的拖动 pan（浮窗重建）→ 在 addGestureRecognizer: 里直接拦截（return，不调用 %orig）。
 * 2) 开关 OFF 时：恢复我们置过的手势。
 * 只动 UIPan（拖动），不动 UITap / UILongPress（关闭按钮等照常）；
 * 不拦“系统手势层”上的手势（TrollOpen 的边缘唤出手势 TOJBClass041 挂在那里），唤出照常。
 * 识别“属于 TrollOpen”：手势的 target 回调类是 TOJB/Troll。
 */
%hook UIView
- (void)addGestureRecognizer:(UIGestureRecognizer *)gr {
    if (g_disabled && isTrollMovePanToBlock(gr, self)) {
        return; // 直接拦掉这个拖动手势（覆盖浮窗重建场景）
    }
    %orig;
}
%end
