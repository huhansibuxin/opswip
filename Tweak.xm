#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

static void tgk_dbg(NSString *fmt, ...);   // v1.0.40 长截图调试日志（定义在文件末尾）
// v1.0.44 hook SnapVision.SpringBoardHook 的前向声明（定义在文件末尾）
static void (*g_openURL_orig)(id, SEL, NSURL *, id, BOOL, id, id, BOOL, id);
static void tgk_hookedOpenURL(id self, SEL _cmd, NSURL *url, id application,
                              BOOL animating, id settings, id origin,
                              BOOL notify, id result);
// v1.0.45 只读探针（定义在文件末尾）：查 SBMainWorkspace.delegate 真相
static void tgk_probeWorkspace(void);
// v1.0.47 截图 provider hook（定义在文件末尾）：captureScreenshot → 红点 on + 5s 自动 off
static void tgk_armCaptureHooks(void);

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
    tgk_dbg(@"[TGK][long] ctor v1.0.53 loaded (capture-hook armed)");

    // v1.0.44：hook SnapVision.SpringBoardHook（v1.0.43 探针坐实的真实目标类：
    // openURL=1，是 SnapVision 注册的 SBMainWorkspace delegate；SBMainWorkspace
    // 本身不响应 applicationOpenURL，v1.0.42 钩它必然死钩）。
    // 防崩：只读 runtime API + @try；绝不用 sel_getName dump 方法名（v1.0.43 探针
    // 因对 Swift 类方法表 SEL 反引用野指针而安全模式，已禁用）。
    // 延迟重试：SnapVision dylib 可能晚于 TGK 加载，1s/3s/6s 各试一次。
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void (^tryHook)(void) = ^{
            @try {
                Class cls = objc_getClass("SnapVision.SpringBoardHook");
                if (!cls) { tgk_dbg(@"[TGK][long] SpringBoardHook not loaded yet"); return; }
                SEL sel = NSSelectorFromString(@"applicationOpenURL:withApplication:animating:activationSettings:origin:notifyLSOnFailure:withResult:");
                if (!sel || !class_getInstanceMethod(cls, sel)) {
                    tgk_dbg(@"[TGK][long] SpringBoardHook has no applicationOpenURL");
                    return;
                }
                if (g_openURL_orig) { tgk_dbg(@"[TGK][long] already hooked"); return; }
                MSHookMessageEx(cls, sel, (IMP)tgk_hookedOpenURL, (IMP *)&g_openURL_orig);
                tgk_dbg(@"[TGK][long] HOOKED SnapVision.SpringBoardHook applicationOpenURL");
            } @catch (NSException *e) {
                tgk_dbg(@"[TGK][long] hook exception: %@", e.name);
            }
        };
        tryHook();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tryHook(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tryHook(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tryHook(); });

        // v1.0.45 探针：v1.0.44 实测 hook 成功但 URL 从未送达该 delegate 方法 →
        // SBMainWorkspace.delegate 可能不是 SpringBoardHook，URL 走的别的路径。
        // 延迟 3s（SnapVision 必已加载）后只读探查：
        //   ① SBMainWorkspace.sharedInstance.delegate / _delegate 是什么类
        //   ② SBMainWorkspace（纯 ObjC 类）响应哪些 openURL/openApplication selector
        //   ③ 全类扫描 SnapVision 前缀类清单（只打印类名，不反引用任何 SEL）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_probeWorkspace(); });

        // v1.0.46 结论（v1.0.47 据此改向）：hook `SnapVisionLongScreenshotSession`
        // 的 init/dealloc —— init 从不触发（Swift 类走带参初始化，无参 init 是死钩，
        // 红点从不亮），dealloc 虽触发但在 Swift 对象析构链里干预 UI/写文件导致
        // 第二次点停止时 SnapVision 释放流程崩溃（无 SpringBoard .ips，异常退出）。
        // → v1.0.47 弃用 session hook，改 hook 系统 ObjC 类 _SBDefaultScreenshotProvider
        //   /_SBMainScreenScreenshotProvider 的 captureScreenshot（探针坐实 capture=1，
        //   长截图期间每张都调；系统类 hook 安全，绝无 Swift 析构风险）：
        //   capture 命中 → 红点 on + 5s 定时器自动 off（停止长截图后无新截图自动灭）。
        //   ⚠️ 只 hook 签名 "@@:"（无参返回 id）的 captureScreenshot，防签名不匹配。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_armCaptureHooks(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_armCaptureHooks(); });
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
// v1.0.44 长截图红点提示（SnapVision 长截图插件配套）
// ====================================================================
// 需求：点 `prefs:root=long-screenshot` 开始长截图时，灵动岛内偏右挂一个
// 小红点（仿相机绿点位置，老板指定样式），再点一次（停止长截图）红点消失。
//
// 实现要点（v1.0.43 运行时探针坐实，Ghidra 对 Swift 二进制的交叉引用不可信）：
//  - SnapVision（Swift）注册 `SnapVision.SpringBoardHook` 实例为 SBMainWorkspace
//    delegate；prefs URL 由 SB 调 delegate 的
//    `applicationOpenURL:withApplication:animating:activationSettings:origin:notifyLSOnFailure:withResult:`
//    送达。探针实测：SnapVision.SpringBoardHook openURL=1（响应此 selector），
//    SBMainWorkspace openURL=0（不响应）→ 钩 SBMainWorkspace 是死钩。
//  - TGK 运行时 MSHookMessageEx hook SnapVision.SpringBoardHook 的该方法
//    （延迟 1s/3s/6s 重试保证 SnapVision 已加载），过滤 long-screenshot → toggle 红点。
//  - 红点：自定义 UIWindow（8pt 系统红圆角，windowLevel=UIWindowLevelStatusBar+1，
//    位置 screenW/2+18, statusBarH/2-4，仿相机绿点）。老板明确"截图截进去也没问题"。
//  - ⚠️ 防崩教训：绝不用 sel_getName 反引用 Swift 类方法表的 SEL（v1.0.43 探针
//    因此安全模式）——只读 runtime API + @try，不发消息、不反引用 SEL。

static BOOL g_longshot_active = NO;   // 当前"长截图进行中"（红点亮）

// 极简调试日志：仅当 /var/mobile/Library/tgk_debug_on 存在时写
static void tgk_dbg(NSString *fmt, ...) {
    if (![[NSFileManager defaultManager] fileExistsAtPath:@"/var/mobile/Library/tgk_debug_on"]) return;
    va_list args; va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:@"/var/mobile/Library/tgk_debug.log"];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    } else {
        [line writeToFile:@"/var/mobile/Library/tgk_debug.log" atomically:YES
                 encoding:NSUTF8StringEncoding error:nil];
    }
}

// 自定义小红点 UIWindow（灵动岛内偏右位置，仿系统相机绿点；老板说截图截进去也接受）
static UIWindow *g_longshotDotWin = nil;
static UIView  *g_longshotDotView = nil;

static void tgk_setLongshotIndicator(BOOL on) {
    if (on) {
        if (g_longshotDotWin) { tgk_dbg(@"[TGK][long] dot: already shown"); return; }
        // v1.0.49：scene 获取强化 —— 优先 keyWindow.windowScene，再取活跃前台 scene，
        // 最后才 fallback 任意 UIWindowScene（v1.0.48 可能取到非活跃 scene 导致窗口未挂屏）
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
                    if (!scene) scene = ws;   // 记第一个兜底
                }
            }
        }
        if (!scene) { tgk_dbg(@"[TGK][long] dot: no UIWindowScene"); return; }
        CGFloat screenW = UIScreen.mainScreen.bounds.size.width;
        CGFloat safeTop = UIApplication.sharedApplication.statusBarFrame.size.height;
        if (safeTop <= 1.0) safeTop = 49.0;                                 // 灵动岛机型 fallback
        // v1.0.53 位置：x=285 不变（老板画圈位置：灵动岛右侧信号栏前空隙），
        // y 从 15 下移到 27（safeTop/2，电池图标中线对齐；v1.0.52 y=15 太靠上）。
        CGFloat x = 285.0;
        CGFloat y = safeTop/2.0;                                           // ≈27 与电池图标中线对齐
        g_longshotDotWin = [[UIWindow alloc] initWithWindowScene:scene];
        // v1.0.51 windowLevel 抬到 StatusBar+5（保险：灵动岛容器在 SB 里层级很高，
        // +3 仍可能被盖；系统橙色指示点本身在灵动岛窗口上，我们的点要覆盖上去）
        g_longshotDotWin.windowLevel = UIWindowLevelStatusBar + 5.0;
        g_longshotDotWin.backgroundColor = UIColor.clearColor;
        g_longshotDotWin.userInteractionEnabled = NO;
        g_longshotDotWin.frame = UIScreen.mainScreen.bounds;   // v1.0.49 显式全屏 frame
        g_longshotDotView = [[UIView alloc] initWithFrame:CGRectMake(x, y, 8, 8)];
        // v1.0.51 改用**纯红 #FF0000**（老板要求"最红"），UIColor.systemRedColor 是
        // #FF3B30 偏暖偏暗，画在灵动岛旁边发暗不醒目；纯红最醒目。
        g_longshotDotView.backgroundColor = [UIColor colorWithRed:1.0 green:0.0
                                                            blue:0.0 alpha:1.0];
        g_longshotDotView.layer.cornerRadius = 4.0;
        g_longshotDotView.layer.masksToBounds = YES;
        [g_longshotDotWin addSubview:g_longshotDotView];
        g_longshotDotWin.hidden = NO;
        // v1.0.49 attach 探针：window 是否真挂屏、层级多少
        tgk_dbg(@"[TGK][long] dot: shown x=%.1f y=%.1f (screenW=%.1f safeTop=%.1f) "
                "win.frame=%@ level=%.1f attached=%d super=%@",
                x, y, screenW, safeTop,
                NSStringFromCGRect(g_longshotDotWin.frame),
                (double)g_longshotDotWin.windowLevel,
                (g_longshotDotView.window != nil),
                g_longshotDotView.superview ? NSStringFromClass([g_longshotDotView.superview class]) : @"(nil)");
    } else {
        if (!g_longshotDotWin) { tgk_dbg(@"[TGK][long] dot: already hidden"); return; }
        g_longshotDotWin.hidden = YES;
        [g_longshotDotView removeFromSuperview];
        g_longshotDotView = nil;
        g_longshotDotWin = nil;
        tgk_dbg(@"[TGK][long] dot: hidden");
    }
}

static BOOL tgk_isLongshotURL(NSURL *url) {
    if (!url) return NO;
    NSString *s = url.absoluteString;
    if (!s) return NO;
    return [s rangeOfString:@"long-screenshot"].location != NSNotFound;
}

static void tgk_onLongshotURL(NSURL *url) {
    g_longshot_active = !g_longshot_active;
    tgk_dbg(@"[TGK][long] URL=%s -> active=%d",
            url.absoluteString.UTF8String, g_longshot_active);
    tgk_setLongshotIndicator(g_longshot_active);
}

// v1.0.44 真实触发点（v1.0.43 探针运行时坐实，不再依赖 Ghidra 的垃圾引用）：
// SnapVision 注册 `SnapVision.SpringBoardHook` 实例为 SBMainWorkspace delegate，
// URL 由 SB 调 delegate 的 applicationOpenURL:...withResult: 送达。
// TGK 运行时 MSHookMessageEx hook 这个类的方法（SnapVision 处理前后都会经过我们），
// 过滤 long-screenshot → toggle 红点。SBMainWorkspace 本身不响应此 selector（死钩，已删）。
// 注意：g_openURL_orig 的唯一定义在文件顶部（第 9 行前向声明，tentative definition，
// 编译器自动零初始化）；此处不再重复定义，避免 C 的"重定义"错误。
static void tgk_hookedOpenURL(id self, SEL _cmd, NSURL *url, id application,
                              BOOL animating, id settings, id origin,
                              BOOL notify, id result) {
    @try {
        if (tgk_isLongshotURL(url)) {
            tgk_dbg(@"[TGK][long] hook=SpringBoardHook-openURL");
            tgk_onLongshotURL(url);
        }
    } @catch (NSException *e) {}
    if (g_openURL_orig)
        g_openURL_orig(self, _cmd, url, application, animating, settings, origin, notify, result);
}

// ====================================================================
// v1.0.45 只读探针（纯诊断，绝不崩）：
//  - v1.0.44 日志铁证：`HOOKED SnapVision.SpringBoardHook applicationOpenURL`
//    成功，但老板点 long-screenshot URL 后 `hook=SpringBoardHook-openURL`
//    零次出现 → 该 delegate 方法在运行时从未被 SpringBoard 调用。
//  - 说明"SpringBoardHook 是 SBMainWorkspace delegate"只是 v1.0.43 探针的
//    推断（类响应 selector=1 ≠ 方法被调用），实际 URL 送达路径另有其门。
//  - 本探针只读查询：KVC 读 delegate（不发消息）、instancesRespondToSelector
//    （纯 ObjC 类安全）、class_getName 打印 SnapVision 类清单（安全）。
//  - ⚠️ 绝不 sel_getName / 绝不 respondsToSelector Swift 类（v1.0.43 教训）。
// ====================================================================
static void tgk_probeWorkspace(void) {
    @try {
        Class wsCls = objc_getClass("SBMainWorkspace");
        if (!wsCls) { tgk_dbg(@"[TGK][probe] no SBMainWorkspace class"); return; }
        SEL sharedSel = NSSelectorFromString(@"sharedInstance");
        if (!sharedSel || ![wsCls respondsToSelector:sharedSel]) {
            tgk_dbg(@"[TGK][probe] SBMainWorkspace no sharedInstance selector");
        } else {
            id ws = ((id (*)(id, SEL))objc_msgSend)((id)wsCls, sharedSel);
            tgk_dbg(@"[TGK][probe] SBMainWorkspace shared=%p", ws);
            if (ws) {
                NSArray *keys = @[@"delegate", @"_delegate", @"delegateRef"];
                for (NSString *k in keys) {
                    @try {
                        id del = [ws valueForKey:k];
                        tgk_dbg(@"[TGK][probe] ws.%@ = %p class=%s", k, del,
                                del ? class_getName(object_getClass(del)) : "(nil)");
                    } @catch (NSException *e) {
                        tgk_dbg(@"[TGK][probe] ws.%@ KVC-exc %@", k, e.name);
                    }
                }
            }
        }
        // SBMainWorkspace 是纯 ObjC 类 → instancesRespondToSelector 安全
        NSArray *cand = @[
            @"applicationOpenURL:withApplication:animating:activationSettings:origin:notifyLSOnFailure:withResult:",
            @"openURL:withApplication:withOptions:withResult:",
            @"openURL:withApplication:options:",
            @"openURL:withOptions:",
            @"openURL:",
            @"openApplication:withOptions:withResult:",
            @"openApplication:withOptions:",
            @"openApplication:",
            @"_openURL:",
            @"handleOpenURL:",
            @"application:openURL:options:",
            @"openURL:withApplication:withResult:",
        ];
        for (NSString *s in cand) {
            SEL sel = NSSelectorFromString(s);
            if (!sel) continue;
            if ([wsCls instancesRespondToSelector:sel])
                tgk_dbg(@"[TGK][probe] SBMainWorkspace RESP %@", s);
        }
        // SnapVision 前缀类清单（只 class_getName，安全）
        int n = objc_getClassList(NULL, 0);
        Class *buf = (Class *)malloc(sizeof(Class) * n);
        if (buf) {
            objc_getClassList(buf, n);
            int cnt = 0;
            for (int i = 0; i < n && cnt < 30; i++) {
                const char *cn = class_getName(buf[i]);
                if (cn && strstr(cn, "SnapVision")) {
                    tgk_dbg(@"[TGK][probe] Snap class: %s", cn);
                    cnt++;
                }
            }
            free(buf);
        }
        tgk_dbg(@"[TGK][probe] done");
    } @catch (NSException *e) {
        tgk_dbg(@"[TGK][probe] outer-exc %@", e.name);
    }
}

// ====================================================================
// v1.0.47 截图 provider hook：_SBDefaultScreenshotProvider / _SBMainScreenScreenshotProvider
//  - 依据：v1.0.46 实测 —— SnapVisionLongScreenshotSession 的 init 从不触发（Swift
//    带参初始化，无参 init 死钩），dealloc 在 Swift 析构链里干预导致关闭长截图时崩。
//    → 改 hook **系统 ObjC 类** 的 captureScreenshot（探针坐实 capture=1，长截图期间
//    每张截图都调；系统类方法表 SEL 可信，hook 安全，无 Swift 析构风险）。
//  - 红点逻辑：capture 命中 → 红点 on + 重置 5s 定时器；定时器触发（5s 无新截图，
//    即长截图已停止）→ 红点 off。不依赖 URL 机制。
//  - ⚠️ 签名防崩：hook 前用 method_getTypeEncoding 读签名，只 hook "@@:"（无参返回
//    id）的 captureScreenshot；其他签名（有参）打日志跳过，绝不猜参转发（会崩）。
//  - 注意：系统普通截屏（双击侧键）也走 captureScreenshot → 单张截图也会亮红点，
//    5s 后自动灭。可接受；若老板嫌烦后续加"1s 内连续 2 次 capture 才亮"判定。
// ====================================================================
static BOOL g_capHooked = NO;
static id (*g_capOrigDefault)(id, SEL) = NULL;
static id (*g_capOrigMain)(id, SEL) = NULL;
static NSTimer *g_dotTimer = nil;

// 判断是否"无参返回 id"签名。arm64 extended type encoding 是 @16@0:8
// （ret=@ 对象, stack=16, self=@0, _cmd=:8），等效于标准 @@:。
// v1.0.47 教训：写死 strcmp "@@:" 把 @16@0:8 误判 skip → hook 从未装上。
static BOOL tgk_isNoArgIdEncoding(const char *enc) {
    if (!enc) return NO;
    if (strcmp(enc, "@@:") == 0) return YES;
    if (enc[0] != '@') return NO;                 // 返回类型必须是对象
    const char *p = enc + 1;
    while (*p >= '0' && *p <= '9') p++;           // 跳过 stack size
    if (*p != '@') return NO;                     // self
    p++; while (*p >= '0' && *p <= '9') p++;      // self offset
    if (*p != ':') return NO;                     // _cmd
    p++; while (*p >= '0' && *p <= '9') p++;      // _cmd offset
    return (*p == '\0');                          // 无额外参数
}

static void tgk_dotOffAfterDelay(void) {
    g_longshot_active = NO;
    tgk_setLongshotIndicator(NO);
    tgk_dbg(@"[TGK][long] timer: 5s no capture -> dot off");
}

static void tgk_resetDotTimer(void) {
    [g_dotTimer invalidate];
    // v1.0.53：定时器从 5s 缩短到 2s（老板要求停止长截图后红点更快消失：
    // "别让它显示那么久才停"）。长截图进行中 capture 频率几百 ms 一次，
    // 2s 足够覆盖正常滚动停顿；停止后 2s 内必灭。
    g_dotTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:NO block:^(NSTimer *timer) {
        tgk_dotOffAfterDelay();
    }];
    [[NSRunLoop mainRunLoop] addTimer:g_dotTimer forMode:NSRunLoopCommonModes];
}

// 每个 provider 独立 hook 函数（各自转发原 IMP，互不干扰）
// v1.0.52：开关 snapVisionIndicator 关闭时只转发不亮红点（默认开）
static id tgk_hookedCaptureDefault(id self, SEL _cmd) {
    @try {
        if (tgk_bool(kSnapVisionKey, YES)) {
            tgk_dbg(@"[TGK][long] capture: hit _SBDefaultScreenshotProvider");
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
            tgk_dbg(@"[TGK][long] capture: hit _SBMainScreenScreenshotProvider");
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
        // ① _SBDefaultScreenshotProvider（SnapVision 二进制引用，最可能）
        Class cls = objc_getClass("_SBDefaultScreenshotProvider");
        if (!cls) { tgk_dbg(@"[TGK][long] capture: _SBDefault not loaded"); ready = NO; }
        else {
            Method m = class_getInstanceMethod(cls, NSSelectorFromString(@"captureScreenshot"));
            const char *enc = m ? method_getTypeEncoding(m) : NULL;
            tgk_dbg(@"[TGK][long] capture: _SBDefault encoding=%s", enc ? enc : "(none)");
            if (m && tgk_isNoArgIdEncoding(enc)) {
                MSHookMessageEx(cls, NSSelectorFromString(@"captureScreenshot"),
                                (IMP)tgk_hookedCaptureDefault, (IMP *)&g_capOrigDefault);
                tgk_dbg(@"[TGK][long] capture: HOOKED _SBDefaultScreenshotProvider captureScreenshot");
            } else {
                tgk_dbg(@"[TGK][long] capture: _SBDefault skip (non-noarg-id)");
            }
        }
        // ② _SBMainScreenScreenshotProvider（备用）
        Class cls2 = objc_getClass("_SBMainScreenScreenshotProvider");
        if (!cls2) { tgk_dbg(@"[TGK][long] capture: _SBMainScreen not loaded"); ready = NO; }
        else {
            Method m2 = class_getInstanceMethod(cls2, NSSelectorFromString(@"captureScreenshot"));
            const char *enc2 = m2 ? method_getTypeEncoding(m2) : NULL;
            tgk_dbg(@"[TGK][long] capture: _SBMainScreen encoding=%s", enc2 ? enc2 : "(none)");
            if (m2 && tgk_isNoArgIdEncoding(enc2)) {
                MSHookMessageEx(cls2, NSSelectorFromString(@"captureScreenshot"),
                                (IMP)tgk_hookedCaptureMain, (IMP *)&g_capOrigMain);
                tgk_dbg(@"[TGK][long] capture: HOOKED _SBMainScreenScreenshotProvider captureScreenshot");
            } else {
                tgk_dbg(@"[TGK][long] capture: _SBMainScreen skip (non-noarg-id)");
            }
        }
        if (ready) g_capHooked = YES;
    } @catch (NSException *e) {
        tgk_dbg(@"[TGK][long] capture hook exc %@", e.name);
    }
}
