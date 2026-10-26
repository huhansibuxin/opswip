#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <unistd.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// 截图 provider hook 装配（定义在文件末尾）：长截图红点主逻辑
static void tgk_armCaptureHooks(void);

// v1.0.67：缩小按钮改道原版旧动画（定义在 %hook 块之后，此处前向声明）
static void tgk_probeLog(NSString *fmt, ...);
static void tgk_probeReset(void);
static void tgk_installShrinkBridge(void);

/*
 * TrollGestureKiller — 只禁 TrollOpenJB 浮窗的「移动/拖动」与「背景点按」，放行区域截图。
 *
 * 识别依据（iOS16 实测，d892a38 为稳定底座）：
 *  - 浮窗移动/拖动手柄：target = TOJBClass014（UIPan + UITap）
 *  - 区域截图捕获视图：target = TOJBClass046（UIPan + UITap + UIPinch 缩放）
 *  - 浮窗功能按钮：UIButton（target = TOJBClass013）
 *  这三者都挂在浮窗主视图（plain UIView）上、target 都是 TOJB/Troll 类，且手势类型相同
 *  （同是 UIPan），用 view 类（只有 UIView/UIButton）或 action 名（iOS16 上 SEL 读取彻底
 *   失效，全为非法指针）都分不出来。唯一稳定可读的识别特征是 **target 类名**
 *  （class_getName，不受 SEL 失效影响）。
 *  故：按 target 类名白名单放行 TOJBClass046（截图）与 UIButton（按钮），其余 TOJB 的
 *  UIPan/UITap 才禁（浮窗不能移动、背景不误触）。
 *
 * 不崩的根因把握（来自多版实测）：
 *  - 只 disable 匹配的 UIPan/UITap，且只对匹配手势在 addGestureRecognizer: 里 return，
 *    其余照常 %orig —— 不破坏 TrollOpen 手势对象内部状态。
 *  - 绝不反引用不可信 SEL（iOS16 SEL=const char*，野指针 SEL→strstr 反引用→EXC_BAD_ACCESS
 *    → 安全模式）。本版根本不读 action 名，只按 target 类名判定。
 *  - 不碰「系统手势层」(UISystemGestureView / _UISystemGestureWindow) 上的手势
 *    （TrollOpen 边缘唤出手势 TOJBClass041 挂在那里），唤出照常。
 *  - 开关默认 ON：装上即禁用拖动+点按，无需手动拨（区域截图已放行）。
 */

// 两个独立开关（与 PreferenceLoader 的 Root.plist 保持一致）
static NSString *const kDragKey  = @"disableFloatingSwipe"; // 禁用窗口拖动
static NSString *const kTapKey   = @"disableFloatingTap";   // 禁用窗口点按
// v1.0.52：Snap Vision 长截图指示器开关（默认开；与 Preferences.plist 一致）
static NSString *const kSnapVisionKey = @"snapVisionIndicator";
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static BOOL g_disableDrag = NO;
static BOOL g_disableTap  = NO;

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

// 手势 target 是否含指定类名（精准放行特定功能视图，如截图捕获视图 TOJBClass046）
static BOOL gestureTargetsClass(UIGestureRecognizer *gr, const char *name) {
    @try {
        NSArray *targets = [gr valueForKey:@"_targets"];
        for (id t in targets) {
            id target = [t valueForKey:@"_target"];
            if (target) {
                const char *cn = class_getName(object_getClass(target));
                if (cn && strstr(cn, name)) return YES;
            }
        }
    } @catch (NSException *e) {}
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

// 要被禁的“拖动”：UIPan + target 是 TOJB 类 + 不在系统手势层
//   + 截图捕获视图(TOJBClass046)放行 + 功能按钮(UIButton)放行
static BOOL isTrollMovePanToBlock(UIGestureRecognizer *gr, UIView *view) {
    if (![gr isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
    if (view && [view isKindOfClass:[UIButton class]]) return NO;  // 放行功能按钮上的拖动
    if (gestureTargetsClass(gr, "TOJBClass046")) return NO;       // 放行：区域截图捕获视图
    if (!gestureTargetsTroll(gr)) return NO;
    if (isSystemGestureView(view)) return NO;
    return YES;
}

// 要被禁的“点按”：UITap + target 是 TOJB 类 + 不在系统手势层
//   + 截图捕获视图(TOJBClass046)放行 + 功能按钮(UIButton)放行
static BOOL isTrollTapToBlock(UIGestureRecognizer *gr, UIView *view) {
    if (![gr isKindOfClass:[UITapGestureRecognizer class]]) return NO;
    if (view && [view isKindOfClass:[UIButton class]]) return NO;  // 放行功能按钮点击
    if (gestureTargetsClass(gr, "TOJBClass046")) return NO;       // 放行：区域截图捕获视图的点击
    if (!gestureTargetsTroll(gr)) return NO;
    if (isSystemGestureView(view)) return NO;
    return YES;
}

static void disableMatchingInView(UIView *view) {
    if (!view) return;
    if (!g_managedGestures) g_managedGestures = [NSHashTable weakObjectsHashTable];
    for (UIGestureRecognizer *gr in view.gestureRecognizers) {
        if (!gr.enabled) continue;
        if ((g_disableDrag && isTrollMovePanToBlock(gr, view)) ||
            (g_disableTap  && isTrollTapToBlock(gr, view))) {
            gr.enabled = NO;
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
static void applyDisable(void) {
    reenableManagedGestures();
    if (g_disableDrag || g_disableTap) {
        enumerateAllWindows(^(UIWindow *w) { disableMatchingInView(w); });
    }
}

// 读开关：必须用 CFPreferencesGetAppBooleanValue 直接向 cfprepsd 取新鲜值。
static BOOL tgk_bool(NSString *key, BOOL def) {
    Boolean valid = false;
    Boolean v = CFPreferencesGetAppBooleanValue((CFStringRef)key,
                                                 (CFStringRef)kDefaultsDomain, &valid);
    return valid ? (BOOL)v : def;
}

// 默认 ON：装上即禁用浮动窗口的拖动+点按（区域截图已放行）
static void reloadSettings(void) {
    g_disableDrag = tgk_bool(kDragKey, YES);
    g_disableTap  = tgk_bool(kTapKey,  YES);
    applyDisable();
}

%ctor {
    g_managedGestures = [NSHashTable weakObjectsHashTable];

    // 探针：每次加载清空旧日志，写版本头（老板拉日志时不会混旧数据）
    tgk_probeReset();

    reloadSettings();
    // 保险：浮窗可能在 tweak 加载后才出现，延迟再回扫一次
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        reloadSettings();
    });
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        (CFNotificationCallback)reloadSettings,
        (__bridge CFStringRef)kSettingsChanged, NULL,
        CFNotificationSuspensionBehaviorCoalesce);

    // 长截图红点：hook 系统 ObjC 类 _SBDefaultScreenshotProvider /
    // _SBMainScreenScreenshotProvider 的 captureScreenshot（系统类安全）。
    // 长截图期间每张截图都调 → 红点亮 + 2s timer 自动重置 → 持续显示；
    // 停止后最后一次截图 + 2s → 红点灭。SnapVision dylib 可能晚于 TGK 加载，
    // 延迟 1s/4s 重试保证装上。
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_armCaptureHooks(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_armCaptureHooks(); });

        // v1.0.67 缩小按钮 → 旧版灵动岛动画：等 TrollOpenJB.dylib 类注册完再挂
        // （1s/2.5s/6s/10s 多次重试，覆盖 TrollOpen 晚于 TGK 加载的场景）
        for (double d = 1.0; d <= 10.0; d += 1.5) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ tgk_installShrinkBridge(); });
        }
    });
}

%hook UIView
- (void)addGestureRecognizer:(UIGestureRecognizer *)gr {
    BOOL blocked = NO;
    if ((g_disableDrag && isTrollMovePanToBlock(gr, self)) ||
        (g_disableTap  && isTrollTapToBlock(gr, self))) {
        blocked = YES;
    }
    if (blocked) return; // 直接拦掉这个手势（覆盖浮窗重建场景）
    %orig;
}
%end

// ====================================================================
// v1.0.67 缩小按钮 → 原版「上移缩进灵动岛」旧动画
// ====================================================================
// 运行时取证（v1.0.66 探针，2026-10-26，老板实机点测）：
//   点【缩小按钮】  → -[TOJBClass012 closeWindowWithoutTerminatingProcessWithoutAnimation]
//                   + -[TOJBClass012 closeWindowWithoutTerminatingProcessSkippingAnimationAndBackgroundUpdate:]
//                     （两个成对出现 = 无动画瞬消）
//   点【浮窗四周】  → UITapGestureRecognizer(target=TOJBClass012) → -[TOJBClass012 TOJBMETHOD254]
//                     ↑ 这条就是 1.5.x 那套「上移 + 挤压缩进灵动岛」动画的入口
// 静态逆向佐证：TOJBMETHOD254 实现 @0xb70d4，其 bl @0xb73e0 进入 C 函数 0xa1f7c，
//   该函数 @0xa2038 读 floatingUseLegacyCloseAnimation=1 → bl 0xa24ec 走 legacy 动画。
// 做法（非自造动画）：把缩小按钮的两个「无动画关闭」改道到 TOJBMETHOD254。

static NSString *tgk_probePath(void) {
    return @"/var/mobile/Library/tgk_debug.log";
}

static void tgk_probeLog(NSString *fmt, ...) {
    @try {
        va_list ap; va_start(ap, fmt);
        NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        NSString *line = [NSString stringWithFormat:@"%@ [TGK] %@\n", [NSDate date], body];
        NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSString *path = tgk_probePath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) {
            [fm createFileAtPath:path contents:nil attributes:nil];
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:d]; [fh closeFile]; }
    } @catch (NSException *e) {}
}

// 每次加载清空旧日志并写版本头（更新版本时清掉老日志，避免干扰）
static void tgk_probeReset(void) {
    @try {
        [[NSFileManager defaultManager] removeItemAtPath:tgk_probePath() error:nil];
        tgk_probeLog(@"[boot] === v1.0.67 shrink->legacy bridge, pid=%d ===", (int)getpid());
    } @catch (NSException *e) {}
}

// ---- 改道状态 ----
static Class  g_floatCls     = Nil;    // TOJBClass012（浮窗控制器，混淆名可能随版本变）
static IMP    g_impNoAnim    = NULL;   // closeWindowWithoutTerminatingProcessWithoutAnimation
static IMP    g_impSkipAnim  = NULL;   // closeWindowWithoutTerminatingProcessSkippingAnimationAndBackgroundUpdate:
static IMP    g_impLegacy254 = NULL;   // TOJBMETHOD254 = 原版旧动画入口
static SEL    g_selLegacy254 = NULL;
static BOOL   g_inLegacy     = NO;     // 正在执行 legacy 路径（防重入）
static CFAbsoluteTime g_swallowUntil = 0;  // 改道后的余波窗口（第二个调用要吞掉）

// 余波窗口 0.6s：缩小按钮会连续提交两个关闭调用，第一个已改道成动画，
// 第二个若照常执行会把刚起的动画直接掐掉 → 必须吞。
#define kSwallowWindow   0.6

static BOOL tgk_bridgeReady(void) {
    if (!g_floatCls || !g_impLegacy254 || !g_selLegacy254) return NO;
    return tgk_bool(@"floatingLegacyShrinkAnimation", YES);
}

static BOOL tgk_inSwallowWindow(void) {
    return CFAbsoluteTimeGetCurrent() < g_swallowUntil;
}

// 诊断：打印当前可见的 TOJB 浮窗窗口状态（不改变任何行为，只写日志）
static void tgk_logFloatingWindows(const char *tag) {
    @try {
        int n = 0;
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                const char *cn = class_getName([w class]);
                if (!cn || strncmp(cn, "TOJB", 4) != 0) continue;
                if (w.hidden || w.alpha <= 0.01) continue;
                n++;
                tgk_probeLog(@"[bridge] %s win=%s frame=%.0fx%.0f alpha=%.2f lvl=%.0f",
                             tag, cn, w.frame.size.width, w.frame.size.height,
                             w.alpha, (double)w.windowLevel);
            }
        }
        if (n == 0) tgk_probeLog(@"[bridge] %s no visible TOJB window", tag);
    } @catch (NSException *e) {}
}

// 执行改道：走原版 TOJBMETHOD254（旧版上移缩进灵动岛）
static void tgk_callLegacy(id self) {
    g_inLegacy     = YES;
    g_swallowUntil = CFAbsoluteTimeGetCurrent() + kSwallowWindow;
    tgk_logFloatingWindows("before");
    @try {
        ((void (*)(id, SEL))g_impLegacy254)(self, g_selLegacy254);
    } @catch (NSException *e) {
        tgk_probeLog(@"[bridge] legacy threw: %@", e);
    }
    g_inLegacy = NO;
    // 0.9s 后回看：窗口若还大拉拉地在那儿 = legacy 路径没真缩小（下一版再修）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        tgk_logFloatingWindows("after0.9s");
    });
}

static void tgk_hkNoAnim(id self, SEL _cmd) {
    if (tgk_bridgeReady() && !g_inLegacy) {
        if (tgk_inSwallowWindow()) {
            tgk_probeLog(@"[bridge] swallow WithoutAnimation (tail of shrink)");
            return;
        }
        tgk_probeLog(@"[bridge] SHRINK TAP -> TOJBMETHOD254 (legacy animation)");
        tgk_callLegacy(self);
        return;
    }
    if (g_impNoAnim) ((void (*)(id, SEL))g_impNoAnim)(self, _cmd);
}

static void tgk_hkSkipAnim(id self, SEL _cmd, BOOL skip) {
    if (tgk_bridgeReady() && !g_inLegacy) {
        if (tgk_inSwallowWindow()) {
            tgk_probeLog(@"[bridge] swallow SkippingAnimation (tail of shrink)");
            return;
        }
        tgk_probeLog(@"[bridge] SHRINK TAP -> TOJBMETHOD254 (legacy animation)");
        tgk_callLegacy(self);
        return;
    }
    if (g_impSkipAnim) ((void (*)(id, SEL, BOOL))g_impSkipAnim)(self, _cmd, skip);
}

// 定位浮窗类：优先 TOJBClass012，找不到再扫所有 TOJB* 类（混淆编号可能变）
static Class tgk_locateFloatingClass(void) {
    SEL sNo  = sel_registerName("closeWindowWithoutTerminatingProcessWithoutAnimation");
    SEL sLeg = sel_registerName("TOJBMETHOD254");

    Class direct = objc_getClass("TOJBClass012");
    if (direct && class_getInstanceMethod(direct, sNo) &&
        class_getInstanceMethod(direct, sLeg)) {
        return direct;
    }

    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return Nil;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)n);
    if (!list) return Nil;
    n = objc_getClassList(list, n);
    Class hit = Nil;
    for (int i = 0; i < n; i++) {
        Class c = list[i];
        if (!c) continue;
        const char *cn = class_getName(c);
        if (!cn || strncmp(cn, "TOJB", 4) != 0) continue;
        if (class_getInstanceMethod(c, sNo) && class_getInstanceMethod(c, sLeg)) {
            hit = c;
            break;
        }
    }
    free(list);
    return hit;
}

static void tgk_installShrinkBridge(void) {
    if (g_impNoAnim && g_impSkipAnim && g_impLegacy254) return;   // 已装好

    if (!g_floatCls) g_floatCls = tgk_locateFloatingClass();
    if (!g_floatCls) return;   // TrollOpen 还没加载完，等下一次重试

    SEL sNo   = sel_registerName("closeWindowWithoutTerminatingProcessWithoutAnimation");
    SEL sSkip = sel_registerName("closeWindowWithoutTerminatingProcessSkippingAnimationAndBackgroundUpdate:");
    SEL sLeg  = sel_registerName("TOJBMETHOD254");
    g_selLegacy254 = sLeg;

    // 取原版动画入口（未装 hook，直接调）
    if (!g_impLegacy254) {
        Method m = class_getInstanceMethod(g_floatCls, sLeg);
        if (m) g_impLegacy254 = method_getImplementation(m);
    }

    // 缩小按钮 1/2：无参 → 签名必须 (self,_cmd) 两个参数，否则不装（防参数错传崩溃）
    if (!g_impNoAnim) {
        Method m = class_getInstanceMethod(g_floatCls, sNo);
        if (m && method_getNumberOfArguments(m) == 2) {
            MSHookMessageEx(g_floatCls, sNo, (IMP)tgk_hkNoAnim, (IMP *)&g_impNoAnim);
            tgk_probeLog(@"[bridge] hooked -[%s %s]",
                         class_getName(g_floatCls), "closeWindowWithoutTerminatingProcessWithoutAnimation");
        }
    }

    // 缩小按钮 2/2：一个 BOOL 参数 → (self,_cmd,BOOL) 三个参数
    if (!g_impSkipAnim) {
        Method m = class_getInstanceMethod(g_floatCls, sSkip);
        if (m && method_getNumberOfArguments(m) == 3) {
            MSHookMessageEx(g_floatCls, sSkip, (IMP)tgk_hkSkipAnim, (IMP *)&g_impSkipAnim);
            tgk_probeLog(@"[bridge] hooked -[%s %s]",
                         class_getName(g_floatCls), "closeWindowWithoutTerminatingProcessSkippingAnimationAndBackgroundUpdate:");
        }
    }

    tgk_probeLog(@"[bridge] cls=%s legacy254=%p noAnim=%p skipAnim=%p",
                 g_floatCls ? class_getName(g_floatCls) : "nil",
                 (void *)g_impLegacy254, (void *)g_impNoAnim, (void *)g_impSkipAnim);
}
// ====================================================================
// 长截图红点提示（Snap Vision 长截图插件配套）
// ====================================================================
// hook 系统 ObjC 类 _SBDefaultScreenshotProvider / _SBMainScreenScreenshotProvider
// 的 captureScreenshot：长截图期间每张截图都调 → 红点亮 + 2s timer 自动重置。
// 长截图运行期间 capture 几百 ms 一次，timer 永远被重置，红点持续显示；
// 停止后 2s 内无新 capture → 自动灭。系统普通截屏（双击侧键）也会亮一次 2s。
// 设置 snapVisionIndicator=NO 可关闭（默认开）。

static BOOL g_longshot_active = NO;
static UIWindow *g_longshotDotWin = nil;
static UIView  *g_longshotDotView = nil;
static NSTimer *g_dotTimer = nil;
static BOOL g_capHooked = NO;
static id (*g_capOrigDefault)(id, SEL) = NULL;
static id (*g_capOrigMain)(id, SEL) = NULL;

// arm64 extended type encoding: @<n>@<m>:<k> 等效标准 @@:（无参返回 id）
// v1.0.47 教训：写死 strcmp "@@:" 把 @16@0:8 误判 skip → hook 从未装上。
static BOOL tgk_isNoArgIdEncoding(const char *enc) {
    if (!enc) return NO;
    if (strcmp(enc, "@@:") == 0) return YES;
    if (enc[0] != '@') return NO;
    const char *p = enc + 1;
    while (*p >= '0' && *p <= '9') p++;           // 跳过 stack size
    if (*p != '@') return NO;                     // self
    p++; while (*p >= '0' && *p <= '9') p++;      // self offset
    if (*p != ':') return NO;                     // _cmd
    p++; while (*p >= '0' && *p <= '9') p++;      // _cmd offset
    return (*p == '\0');                          // 无额外参数
}

// v1.0.56 位置：硬编码系统相机/麦克风指示点位置（灵动岛内右侧像素桥区域）。
// v1.0.55 的 tgk_findDynamicIslandView 递归遍历 SB 整个视图树（几万视图、层级极深）
// 导致安全模式（栈溢出/野指针风险）+ 每次开关 CPU 开销 —— 老板否掉，已删除。
// 改回**固定坐标**：iPhone 15 Pro Max（430pt 屏）灵动岛居中(155~275)、指示点显示在
// 内部右侧 → x=220, y=18。windowLevel 提到 Alert+1(2001)：v1.0.51 的 StatusBar+5
// (1005) 可能仍被 SBDynamicIslandWindow 盖住（attached=1 但看不到），抬层级解决。
// v1.0.64 可配置红点坐标：设置里 snapVisionDotX / snapVisionDotY 可调（默认 294 / 29.4）
// 用户清空输入框时存储为空字符串 → floatValue=0 → 必须回退默认，否则红点飞出屏幕。
static CGFloat tgk_dotCoord(NSString *key, CGFloat def) {
    @try {
        NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:kDefaultsDomain];
        id v = [d objectForKey:key];
        if (v) {
            CGFloat val = [v floatValue];
            if (val > 0.0) return val;   // 无效/0/空 → 回退默认
        }
    } @catch (NSException *e) {}
    return def;
}

static void tgk_setLongshotIndicator(BOOL on) {
    if (on) {
        // 窗口已存在但被 hidden → 复用并显示（长截图运行期间稳定复用同一窗口）
        if (g_longshotDotWin) {
            if (g_longshotDotWin.hidden) g_longshotDotWin.hidden = NO;
            return;
        }
        @try {
            UIWindowScene *scene = nil;
            UIWindow *kw = UIApplication.sharedApplication.keyWindow;
            if (kw && [kw.windowScene isKindOfClass:[UIWindowScene class]]) {
                scene = (UIWindowScene *)kw.windowScene;
            }
            if (!scene) {
                for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                    if ([s isKindOfClass:[UIWindowScene class]]) {
                        UIWindowScene *ws = (UIWindowScene *)s;
                        if (ws.activationState == UISceneActivationStateForegroundActive) { scene = ws; break; }
                        if (!scene) scene = ws;
                    }
                }
            }
            if (!scene) return;
            // v1.0.63 坐标可配置：设置里 snapVisionDotX/snapVisionDotY 可调，
            // 默认 294 / 29.4（灵动岛右侧外、与绿点同水平线、距信号格 ~11pt）。
            // 用户在设置改坐标后，下次长截图自动按新坐标显示（无需重启）。
            CGFloat centerX = tgk_dotCoord(@"snapVisionDotX", 294.0);
            CGFloat centerY = tgk_dotCoord(@"snapVisionDotY", 29.4);
            g_longshotDotWin = [[UIWindow alloc] initWithWindowScene:scene];
            // v1.0.57 windowLevel=2001（Alert+1）：盖过灵动岛窗口，v1.0.51 的
            // StatusBar+5 被 SBDynamicIslandWindow 盖住（attached=1 但看不到）。
            g_longshotDotWin.windowLevel = UIWindowLevelAlert + 1.0;
            g_longshotDotWin.backgroundColor = UIColor.clearColor;
            g_longshotDotWin.userInteractionEnabled = NO;
            g_longshotDotWin.frame = UIScreen.mainScreen.bounds;
            g_longshotDotView = [[UIView alloc] initWithFrame:CGRectMake(centerX - 4,
                                                                        centerY - 4,
                                                                        8, 8)];
            g_longshotDotView.backgroundColor = [UIColor colorWithRed:1.0 green:0.0
                                                                blue:0.0 alpha:1.0];
            g_longshotDotView.layer.cornerRadius = 4.0;
            g_longshotDotView.layer.masksToBounds = YES;
            [g_longshotDotWin addSubview:g_longshotDotView];
            g_longshotDotWin.hidden = NO;
        } @catch (NSException *e) {}
    } else {
        if (!g_longshotDotWin) return;
        @try {
            g_longshotDotWin.hidden = YES;
            [g_longshotDotView removeFromSuperview];
            g_longshotDotView = nil;
            g_longshotDotWin = nil;
        } @catch (NSException *e) {}
    }
}

static void tgk_dotOff(void) {
    g_longshot_active = NO;
    tgk_setLongshotIndicator(NO);
}

static void tgk_resetDotTimer(void) {
    [g_dotTimer invalidate];
    // 长截图进行中 capture 每几百 ms 一次，2s timer 永远被重置 → 红点持续；
    // 停止后最后一次 capture + 2s 内必灭。
    g_dotTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:NO block:^(NSTimer *t) {
        tgk_dotOff();
    }];
    [[NSRunLoop mainRunLoop] addTimer:g_dotTimer forMode:NSRunLoopCommonModes];
}

static id tgk_hookedCaptureDefault(id self, SEL _cmd) {
    @try {
        if (tgk_bool(kSnapVisionKey, YES)) {
            g_longshot_active = YES;
            tgk_setLongshotIndicator(YES);
            tgk_resetDotTimer();
        }
    } @catch (NSException *e) {}
    if (g_capOrigDefault) return g_capOrigDefault(self, _cmd);
    return nil;
}

static id tgk_hookedCaptureMain(id self, SEL _cmd) {
    @try {
        if (tgk_bool(kSnapVisionKey, YES)) {
            g_longshot_active = YES;
            tgk_setLongshotIndicator(YES);
            tgk_resetDotTimer();
        }
    } @catch (NSException *e) {}
    if (g_capOrigMain) return g_capOrigMain(self, _cmd);
    return nil;
}

static void tgk_armCaptureHooks(void) {
    if (g_capHooked) return;
    BOOL ready = YES;
    @try {
        Class cls = objc_getClass("_SBDefaultScreenshotProvider");
        if (cls) {
            Method m = class_getInstanceMethod(cls, NSSelectorFromString(@"captureScreenshot"));
            if (m && tgk_isNoArgIdEncoding(method_getTypeEncoding(m))) {
                MSHookMessageEx(cls, NSSelectorFromString(@"captureScreenshot"),
                                (IMP)tgk_hookedCaptureDefault, (IMP *)&g_capOrigDefault);
            }
        } else { ready = NO; }

        Class cls2 = objc_getClass("_SBMainScreenScreenshotProvider");
        if (cls2) {
            Method m2 = class_getInstanceMethod(cls2, NSSelectorFromString(@"captureScreenshot"));
            if (m2 && tgk_isNoArgIdEncoding(method_getTypeEncoding(m2))) {
                MSHookMessageEx(cls2, NSSelectorFromString(@"captureScreenshot"),
                                (IMP)tgk_hookedCaptureMain, (IMP *)&g_capOrigMain);
            }
        } else { ready = NO; }

        if (ready) g_capHooked = YES;
    } @catch (NSException *e) {}
}
