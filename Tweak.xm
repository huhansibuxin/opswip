#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>

// 截图 provider hook 装配（定义在文件末尾）：长截图红点主逻辑
static void tgk_armCaptureHooks(void);

// v1.0.70：缩小按钮改道原版旧动画（定义在 %hook 块之后，此处前向声明）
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
// v1.0.68：缩小按钮走旧版动画开关（默认开）
static NSString *const kLegacyShrinkKey = @"floatingLegacyShrinkAnimation";
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static BOOL g_disableDrag = NO;
static BOOL g_disableTap  = NO;
// 缓存开关值：只在 reloadSettings（启动 + 设置变更通知）时刷新，
// 点击路径上零 CFPreferences 查询 → 零 XPC/零主线程开销。
static BOOL g_legacyShrink = YES;
// 长截图红点开关缓存：长截图期间每张图都会走到，查 CFPreferences 就是每张一次 XPC
static BOOL g_snapVision = YES;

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
    g_legacyShrink = tgk_bool(kLegacyShrinkKey, YES);   // 缩小旧动画开关（缓存）
    g_snapVision   = tgk_bool(kSnapVisionKey,  YES);    // 长截图红点开关（缓存）
    applyDisable();
}

%ctor {
    g_managedGestures = [NSHashTable weakObjectsHashTable];

    // 诊断：每次加载清空旧日志，避免老板拉日志时混入上一轮数据
    [[NSFileManager defaultManager] removeItemAtPath:@"/var/mobile/Library/tgk_ra.log" error:nil];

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

        // 缩小按钮 → 旧版灵动岛动画：等 TrollOpenJB.dylib 类注册完再挂。
        // 装好即 return（后续几次只是空转判断），覆盖 TrollOpen 晚于 TGK 加载的场景。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_installShrinkBridge(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_installShrinkBridge(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_installShrinkBridge(); });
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
// v1.0.68 缩小按钮 → 原版「上移缩进灵动岛」旧动画（生产版，点击路径零开销）
// ====================================================================
// 实机坐实（v1.0.66 探针 + v1.0.67 生产版实测，2026-10-26）：
//   缩小按钮唯一入口 = -[TOJBClass012 closeWindowWithoutTerminatingProcessWithoutAnimation]
//     v1.0.67 实测 13 次点击 = 13 次命中、0 次 swallow
//     → 紧跟着的 SkippingAnimationAndBackgroundUpdate: 是它执行链内部的收尾，
//       改道后原实现不跑，收尾自然不再发生（不是独立入口）。
//   点四周 = UITapGestureRecognizer(target=TOJBClass012) → -[TOJBClass012 TOJBMETHOD254]
//     = 旧版「上移 + 挤压缩进灵动岛」动画（读 floatingUseLegacyCloseAnimation=1 → 0xa24ec）。
// 做法：缩小按钮改道到 TOJBMETHOD254（原版动画，不自造曲线）。
// 性能：点击路径只有「2 个指针判空 + 1 个开关缓存判断 + 1 次 getter 消息」，无 IO / 无 KVC / 无遍历 / 无 XPC。
//
// v1.0.69 修复（老板实测）：微信输入法（wxkb）调用回调关闭浮窗时，改道会让它变成
// 「清理微信输入法后台 → 输入法再次跳转」。根因在 254 的第一句：
//     0xb7100  bl  0xe38e0            ; objc_msgSend(self, isClosingWithKeepAliveAnimation)
//     0xb7104  tbnz w0,#0, 0xb73f4    ; 为 YES 时直接 return，什么都不做
// 保活关闭（keep-alive）本来只需关窗口、保留进程；被我们改道后 254 空转返回，
// 原生关闭从未执行，上层只能走保活超时清理 → 进程被回收 → 再次唤起 = "又跳一次"。
// 所以加保活守卫：isClosingWithKeepAliveAnimation == YES 一律走原实现（无动画但不清理后台）。

// ====================================================================
// v1.0.71 临时诊断：调用点返回地址探针
// 目的：把「缩小按钮」与「回调/自动关闭」在二进制里的调用点彻底分开。
// 静态已确认 closeWindowWithoutTerminatingProcessWithoutAnimation 有 6 个调用点
// （0x4170 / 0x88a6c / 0x8914c / 0x894f8 / 0x8aca0 / 0x8f2d0），
// 但都属于"遍历窗口批量关闭"的同构代码，分不出触发源。运行时拿返回地址最准。
// 开销：仅在关闭发生时写一行日志（低频），平时零成本。
// ====================================================================
static uintptr_t g_dylibBase = 0;
static int g_raLogCount = 0;

static void tgk_raLog(NSString *fmt, ...) {
    @try {
        va_list ap; va_start(ap, fmt);
        NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        NSString *path = @"/var/mobile/Library/tgk_ra.log";
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
            fh = [NSFileHandle fileHandleForWritingAtPath:path];
        }
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[[body stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) {}
}

static Class  g_floatCls     = Nil;    // TOJBClass012（浮窗控制器）
static IMP    g_impNoAnim    = NULL;   // closeWindowWithoutTerminatingProcessWithoutAnimation
static IMP    g_impSkipAnim  = NULL;   // closeWindowWithoutTerminatingProcessSkippingAnimationAndBackgroundUpdate:
static IMP    g_impLegacy254 = NULL;   // TOJBMETHOD254 = 原版旧动画入口
static SEL    g_selLegacy254 = NULL;
static BOOL   g_inLegacy     = NO;     // 正在跑 legacy 路径：内部回调直接吞，别重复关
// v1.0.69 保活守卫：TOJBMETHOD254 第一句就是 [self isClosingWithKeepAliveAnimation]，
// 为 YES 时它直接 return（不做任何关闭）。我们若强行改道过去，原生关闭就永远不执行，
// 上层（微信输入法 wxkb、分屏宿主）只能走保活超时清理 → 变成"清理后台"，进程被回收
// 后再次被唤起 = 用户看到的"输入法又跳一次"。所以这条为 YES 时必须走原实现。
static IMP    g_impKeepAlive = NULL;   // isClosingWithKeepAliveAnimation
static SEL    g_selKeepAlive = NULL;

// 三个条件全满足才改道；否则一律转发原实现（行为与官方完全一致）
static inline BOOL tgk_bridgeReady(void) {
    return (g_impLegacy254 && g_selLegacy254 && g_legacyShrink);
}

// 保活关闭判定（微信输入法 / keep-alive 宿主就是走这条路）。
// 取不到 IMP 时保守返回 YES：宁可不给动画，也不能把"只关窗口"变成"清理后台"。
static inline BOOL tgk_isKeepAliveClose(id self) {
    if (!g_impKeepAlive || !g_selKeepAlive) return YES;
    return ((BOOL (*)(id, SEL))g_impKeepAlive)(self, g_selKeepAlive);
}

// 改道：走原版 TOJBMETHOD254
static void tgk_callLegacy(id self) {
    g_inLegacy = YES;
    @try {
        ((void (*)(id, SEL))g_impLegacy254)(self, g_selLegacy254);
    } @catch (NSException *e) {}   // TrollOpen 内部异常不外泄，避免影响 SpringBoard
    g_inLegacy = NO;
}

// 缩小按钮入口
static void __attribute__((noinline)) tgk_hkNoAnim(id self, SEL _cmd) {
    void *ra0 = __builtin_return_address(0);
    if (g_raLogCount < 400) {
        g_raLogCount++;
        BOOL ka = tgk_isKeepAliveClose(self);
        tgk_raLog(@"[ra] ra0=+0x%lx ka=%d inLegacy=%d ready=%d sw=%d",
                  (unsigned long)((uintptr_t)ra0 - g_dylibBase),
                  (int)ka, (int)g_inLegacy, (int)tgk_bridgeReady(), (int)g_legacyShrink);
    }
    if (g_inLegacy) return;              // legacy 路径内部回调：吞掉，避免重复关闭打断动画
    // 保活关闭（微信输入法等）必须走原实现：只关窗口、保留进程
    if (tgk_bridgeReady() && !tgk_isKeepAliveClose(self)) {
        tgk_callLegacy(self);
        return;
    }
    if (g_impNoAnim) ((void (*)(id, SEL))g_impNoAnim)(self, _cmd);
}

// 同族收尾。实测缩小按钮不直接调它（是 NoAnim 执行链内部收尾），
// 这里留一道保险：若别的路径直接调它，同样改道，避免「有的有动画有的没有」。
static void tgk_hkSkipAnim(id self, SEL _cmd, BOOL skip) {
    if (g_inLegacy) return;
    if (tgk_bridgeReady() && !tgk_isKeepAliveClose(self)) {
        tgk_callLegacy(self);
        return;
    }
    if (g_impSkipAnim) ((void (*)(id, SEL, BOOL))g_impSkipAnim)(self, _cmd, skip);
}

// 定位浮窗类：命中硬编码 TOJBClass012 直接返回，找不到才扫 TOJB* 前缀兜底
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
    if (g_impNoAnim && g_impSkipAnim && g_impLegacy254 && g_impKeepAlive) return;   // 已装好

    if (!g_floatCls) g_floatCls = tgk_locateFloatingClass();
    if (!g_floatCls) return;   // TrollOpen 还没加载完，等下一次重试

    SEL sNo   = sel_registerName("closeWindowWithoutTerminatingProcessWithoutAnimation");
    SEL sSkip = sel_registerName("closeWindowWithoutTerminatingProcessSkippingAnimationAndBackgroundUpdate:");
    SEL sLeg  = sel_registerName("TOJBMETHOD254");
    SEL sKeep = sel_registerName("isClosingWithKeepAliveAnimation");
    g_selLegacy254 = sLeg;

    // 保活判定（必须拿到，拿不到就不改道，见 tgk_isKeepAliveClose）
    if (!g_impKeepAlive) {
        Method m = class_getInstanceMethod(g_floatCls, sKeep);
        if (m && method_getNumberOfArguments(m) == 2) {
            g_impKeepAlive = method_getImplementation(m);
            g_selKeepAlive = sKeep;
        }
    }

    if (!g_impLegacy254) {
        Method m = class_getInstanceMethod(g_floatCls, sLeg);
        if (m) g_impLegacy254 = method_getImplementation(m);
    }
    if (!g_impLegacy254) return;   // 没有动画入口就绝不 hook（否则缩小会变成没反应）

    // 诊断：记录 TrollOpenJB 的加载基址，好把返回地址换算成静态偏移
    if (!g_dylibBase) {
        Dl_info di;
        if (dladdr((void *)g_impLegacy254, &di) && di.dli_fbase)
            g_dylibBase = (uintptr_t)di.dli_fbase;
    }

    // 签名用 method_getNumberOfArguments 校验，参数错传会崩
    if (!g_impNoAnim) {
        Method m = class_getInstanceMethod(g_floatCls, sNo);
        if (m && method_getNumberOfArguments(m) == 2) {
            MSHookMessageEx(g_floatCls, sNo, (IMP)tgk_hkNoAnim, (IMP *)&g_impNoAnim);
        }
    }
    if (!g_impSkipAnim) {
        Method m = class_getInstanceMethod(g_floatCls, sSkip);
        if (m && method_getNumberOfArguments(m) == 3) {
            MSHookMessageEx(g_floatCls, sSkip, (IMP)tgk_hkSkipAnim, (IMP *)&g_impSkipAnim);
        }
    }
}

// ====================================================================
// 长截图红点提示（Snap Vision 长截图插件配套）
// ====================================================================
// hook 系统 ObjC 类 _SBDefaultScreenshotProvider / _SBMainScreenScreenshotProvider
// 的 captureScreenshot：长截图期间每张截图都调 → 红点亮 + 2s timer 自动重置。
// 长截图运行期间 capture 几百 ms 一次，timer 永远被重置，红点持续显示；
// 停止后 2s 内无新 capture → 自动灭。系统普通截屏（双击侧键）也会亮一次 2s。
// 设置 snapVisionIndicator=NO 可关闭（默认开）。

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
    tgk_setLongshotIndicator(NO);
}

// 长截图期间 capture 每几百 ms 一次：只把已有 timer 的 fireDate 往后推，
// 不再每次 invalidate + alloc + addTimer（v1.0.70 优化）。
static void tgk_resetDotTimer(void) {
    if (g_dotTimer && g_dotTimer.isValid) {
        g_dotTimer.fireDate = [NSDate dateWithTimeIntervalSinceNow:2.0];
        return;
    }
    g_dotTimer = [NSTimer timerWithTimeInterval:2.0 repeats:NO block:^(NSTimer *t) {
        g_dotTimer = nil;
        tgk_dotOff();
    }];
    [[NSRunLoop mainRunLoop] addTimer:g_dotTimer forMode:NSRunLoopCommonModes];
}

// 两个 provider 的 captureScreenshot 共用（内容完全一样，只是原实现指针不同）
static void tgk_onCapture(void) {
    if (!g_snapVision) return;      // 缓存值：零 XPC
    tgk_setLongshotIndicator(YES);
    tgk_resetDotTimer();
}

static id tgk_hookedCaptureDefault(id self, SEL _cmd) {
    @try { tgk_onCapture(); } @catch (NSException *e) {}
    if (g_capOrigDefault) return g_capOrigDefault(self, _cmd);
    return nil;
}

static id tgk_hookedCaptureMain(id self, SEL _cmd) {
    @try { tgk_onCapture(); } @catch (NSException *e) {}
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
