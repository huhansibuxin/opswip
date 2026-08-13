#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>
#import <CoreFoundation/CoreFoundation.h>

// 两个独立开关（与 PreferenceBundle 的 Root.plist 保持一致）
static NSString *const kDragKey  = @"disableFloatingSwipe"; // 禁用窗口拖动
static NSString *const kTapKey   = @"disableFloatingTap";   // 禁用窗口点按
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static BOOL g_disableDrag = NO;
static BOOL g_disableTap  = NO;

// 我们已置 enabled=NO 的手势（拨回开关时恢复）
static NSHashTable *g_managedGestures = nil;

// 读取手势真正绑定的 action selector 名。KVC 读 _action 在 iOS16 上会返回 nil,
// 故直接用 runtime 读 ivar 偏移, 比“target 是否实现该方法”更精确
// (拖动 pan 与 touch-blocker pan 可能同属一个 target 对象)。
static NSString *tgk_actionName(UIGestureRecognizer *gr) {
    @try {
        NSArray *targets = [gr valueForKey:@"_targets"];
        for (id t in targets) {
            Class tc = object_getClass(t);
            Ivar iv = class_getInstanceVariable(tc, "_action");
            if (!iv) continue;
            SEL sel = *(SEL *)((char *)(__bridge void *)t + ivar_getOffset(iv));
            if (sel) return NSStringFromSelector(sel);
        }
    } @catch (NSException *e) {}
    return @"?";
}
// 取手势的第一个 target 对象
static id tgk_firstTarget(UIGestureRecognizer *gr) {
    @try {
        NSArray *targets = [gr valueForKey:@"_targets"];
        for (id t in targets) {
            id target = [t valueForKey:@"_target"];
            if (target) return target;
        }
    } @catch (NSException *e) {}
    return nil;
}
// 截图控制器(Open 的 TOJBClass046 等)的稳定识别: 用其独有方法名, 不依赖随机化的 TOJBClass0xx 编号。
// 整个截图控制器的手势都需放行(区域截图/裁剪/确认都用它), 否则截图流程卡死。
static BOOL isScreenshotController(id target) {
    if (!target) return NO;
    return [target respondsToSelector:NSSelectorFromString(@"initWithScreenshot:transform:")] ||
           [target respondsToSelector:NSSelectorFromString(@"takeScreenshotAndEdit:")] ||
           [target respondsToSelector:NSSelectorFromString(@"delayedScreenshotCapture")];
}
// 手势是否属于“区域截图”流程, 需要放行(不被开关禁用):
//   (a) action 精确等于 handleTouchBlockerPan:/Swipe: —— 区域截图“滑到哪截哪”的灰蒙层 pan;
//   (b) target 是截图控制器(TOJBClass046 等) —— 截图裁剪/确认/编辑等其它手势也一并放行。
// 注意: 必须“精确匹配 action”而非 containsString, 否则若浮窗拖动 pan 的 action 名恰好含
// TouchBlocker 子串会被误放行, 导致“禁用拖动/点按”开关失效。浮窗拖动 pan(_activePanGesture/
// _headerPanGesture, target=TOJBClass013/014) 既不是这两个 action, 其 target 也不是截图控制器,
// 故一定会被正常禁用, 不影响开关。
static BOOL isTouchBlockerGR(UIGestureRecognizer *gr) {
    NSString *act = tgk_actionName(gr);
    if ([act isEqualToString:@"handleTouchBlockerPan:"] ||
        [act isEqualToString:@"handleTouchBlockerSwipe:"]) {
        return YES;
    }
    if (isScreenshotController(tgk_firstTarget(gr))) return YES;
    return NO;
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

// 视图(及其父链/window)是否属于 Open 的“截图 UI”。
// Open 的区域截图跑在独立的 ScreenshotWindow 上(类名含 Screenshot), 框选 pan / 裁剪 tap 都挂在这里。
// 我们的开关若拦了它们, 截图一唤出就卡死在灰蒙层。故截图 UI 整体放行。
// 注意: 浮窗拖拽热区(activePanRegion / bottomTouchRegion 等)类名不含 Screenshot, 仍会被正常拦截。
static BOOL isScreenshotUI(UIView *v) {
    UIView *cur = v;
    while (cur) {
        const char *n = class_getName(object_getClass(cur));
        if (n && strstr(n, "Screenshot")) return YES;
        UIWindow *w = cur.window;
        if (w) {
            const char *wn = class_getName(object_getClass(w));
            if (wn && strstr(wn, "Screenshot")) return YES;
        }
        cur = cur.superview;
    }
    return NO;
}

// 视图是否处在“系统手势层”（UISystemGestureView / _UISystemGestureWindow）。
// TrollOpen 的“边缘唤出”手势 TOJBClass041 就挂在这里，必须放过后。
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

// 要被禁的“拖动”：UIPan + target 是 TOJB 类 + 不在系统手势层（放过后唤出）
// + 不是截图 UI + 不是 touch-blocker(区域截图滑动) 手势
static BOOL isTrollMovePanToBlock(UIGestureRecognizer *gr, UIView *view) {
    if (![gr isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
    if (!gestureTargetsTroll(gr)) return NO;
    BOOL sys  = isSystemGestureView(view);
    BOOL shot = isScreenshotUI(view);
    BOOL tb   = isTouchBlockerGR(gr);
    return !(sys || shot || tb);
}

// 要被禁的“点按”：UITap + target 是 TOJB 类 + 不在系统手势层 + 不是截图 UI + 不是 touch-blocker
static BOOL isTrollTapToBlock(UIGestureRecognizer *gr, UIView *view) {
    if (![gr isKindOfClass:[UITapGestureRecognizer class]]) return NO;
    if (!gestureTargetsTroll(gr)) return NO;
    BOOL sys  = isSystemGestureView(view);
    BOOL shot = isScreenshotUI(view);
    BOOL tb   = isTouchBlockerGR(gr);
    return !(sys || shot || tb);
}

static void disableMatchingInView(UIView *view) {
    if (!view) return;
    if (!g_managedGestures) g_managedGestures = [NSHashTable weakObjectsHashTable];
    for (UIGestureRecognizer *gr in view.gestureRecognizers) {
        if (!gr.enabled) continue;
        if ((g_disableDrag && isTrollMovePanToBlock(gr, view)) ||
            (g_disableTap  && isTrollTapToBlock(gr, view))) {
            gr.enabled = NO;        // ★ 非破坏性: 手势仍加入视图树, 仅停用, 保 TrollOpenJB 结构完整
            [g_managedGestures addObject:gr];
        }
    }
    for (UIView *sub in view.subviews) disableMatchingInView(sub);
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

// 拨开关/启动时：先恢复我们之前置过的所有手势，再按当前开关重新禁用。
// 这样“关拖动留点按”等部分切换也能正确恢复。
static void applyDisable(void) {
    reenableManagedGestures();
    if (g_disableDrag || g_disableTap) {
        enumerateAllWindows(^(UIWindow *w) { disableMatchingInView(w); });
    }
}

// 读开关：必须用 CFPreferencesGetAppBooleanValue 直接向 cfprepsd 取新鲜值。
// SpringBoard 是常驻守护进程，NSUserDefaults 有进程内缓存，Settings 写完后读到的是旧值
// -> 拨开关不实时生效、非要注销(tweak 重载)才生效。CFPreferences 绕过该缓存，实时生效。
static BOOL tgk_bool(NSString *key, BOOL def) {
    Boolean valid = false;
    Boolean v = CFPreferencesGetAppBooleanValue((CFStringRef)key,
                                                 (CFStringRef)kDefaultsDomain, &valid);
    return valid ? (BOOL)v : def;
}

static void reloadSettings(void) {
    // 默认 ON：tweak 一加载就直接禁用浮窗手势, 老板无需去设置里拨开关也能生效。
    // 若老板想临时恢复浮窗交互, 在 iOS 设置 → TrollGestureKiller 里把开关关掉即可。
    g_disableDrag = tgk_bool(kDragKey, YES);  // 默认 ON
    g_disableTap  = tgk_bool(kTapKey,  YES);  // 默认 ON
    applyDisable();
}

// CFNotificationCenter 回调必须使用正确的 5 参数签名。
// 之前把 reloadSettings(void) 强制转成 CFNotificationCallback，通知触发时参数被污染，
// 导致 NSStringFromSelector 读到带 PAC 的坏指针，SpringBoard 直接 EXC_BAD_ACCESS 进安全模式。
static void tgk_settingsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    reloadSettings();
}

/*
 * TrollGestureKiller —— 禁用 TrollOpenJB 浮窗交互（两个独立开关，默认都开）
 *
 * 关键设计（v1.0.1, 修复“装 TweakInject 导致 TrollOpenJB 崩溃”）:
 *  - addGestureRecognizer: 这个 hook 必须 ★非破坏性★：永远先 %orig 让手势正常加入视图树,
 *    再按开关把 enabled 置 NO。绝不能再写 return 跳过 %orig —— 那会让 TrollOpenJB 构建期
 *    的某个手势永远加不进视图, 它内部后续 valueForKey: 访问到不完整结构 → SIGBUS 崩溃。
 *  - 该 hook 延迟 3 秒安装(%init 放在 dispatch_after 里)。TrollOpenJB 在开机早期构建浮窗,
 *    那时 TGK 的 hook 还没生效, 所有手势正常加入; 延迟生效让 TweakInject 早加载也等同于 DYN
 *    的晚注入行为, 从根上避开“构建期被跳过手势”的崩溃窗口。
 *  - 初始窗口由 %ctor 里的 reloadSettings() + 3 秒后的再扫一遍覆盖; 浮窗重建(晚于 3 秒的手势
 *    添加)由延迟安装的 hook 实时 %orig+禁用覆盖; 拨开关由 kSettingsChanged 通知触发再扫。
 *
 * 只动 UIPan（拖动）/ UITap（点按），不动 UILongPress；
 * 不拦“系统手势层”上的手势（TrollOpen 的边缘唤出手势 TOJBClass041 挂在那里），唤出照常。
 * 识别“属于 TrollOpen”：手势的 target 回调类是 TOJB/Troll。
 */
%group TGKAddGR
%hook UIView
- (void)addGestureRecognizer:(UIGestureRecognizer *)gr {
    %orig;   // ★ 永远先让手势正常加入视图树(保 TrollOpenJB 内部结构完整)
    if ((g_disableDrag && isTrollMovePanToBlock(gr, self)) ||
        (g_disableTap  && isTrollTapToBlock(gr, self))) {
        gr.enabled = NO;   // 非破坏性禁用: 手势存在但不再触发
    }
}
%end
%end

%ctor {
    g_managedGestures = [NSHashTable weakObjectsHashTable];
    // 先读开关默认值(供后续 hook 判断), 但 ★绝不★ 在加载瞬间扫窗口禁用手势。
    g_disableDrag = tgk_bool(kDragKey, YES);
    g_disableTap  = tgk_bool(kTapKey,  YES);
    // 延迟安装 addGestureRecognizer: hook, 避开 TrollOpenJB 构建浮窗阶段。
    // 让 TweakInject 早期加载也等同于 DYN 的晚注入 —— 不会在构建期跳过任何手势,
    // 从而避免 TrollOpenJB 后续 valueForKey: 访问到不完整结构而 SIGBUS 崩溃。
    // 关键修复(v1.0.2): 把“安装 hook + 禁用已建好的浮窗手势”整体延迟到 6s,
    // 确保越过 TrollOpenJB 的关键初始化窗口(首次键盘焦点更新, 约开机 1-2s)。
    // 这样 TweakInject 早加载的 TGK 行为等同 DYN 的晚注入 -> 不再崩。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        %init(TGKAddGR);
        reloadSettings();   // 此时再禁用已建好的浮窗手势(晚于 TrollOpenJB 关键初始化窗口)
    });
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        tgk_settingsChanged,
        (__bridge CFStringRef)kSettingsChanged, NULL,
        CFNotificationSuspensionBehaviorCoalesce);
}
