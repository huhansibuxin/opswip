#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

static void tgk_dbg(NSString *fmt, ...);   // v1.0.40 长截图调试日志（定义在文件末尾）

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
    tgk_dbg(@"[TGK][long] ctor v1.0.43 loaded (longshot red-dot armed)");

    // v1.0.43 诊断：全类扫描定位 SnapVision 真实 hook 目标
    // 防崩铁律：后台队列(不卡主线程) + 全程 @try + 只用只读 runtime API
    // (class_getInstanceMethod 查方法表不发消息；class_copyMethodList 的 SEL 是
    //  runtime 注册的合法 SEL，sel_getName 安全，绝不反引用野指针)
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @try {
            SEL selOpen = NSSelectorFromString(@"applicationOpenURL:withApplication:animating:activationSettings:origin:notifyLSOnFailure:withResult:");
            SEL selCap  = NSSelectorFromString(@"captureScreenshot");
            SEL selDid  = NSSelectorFromString(@"applicationDidFinishLaunching:");
            int n = objc_getClassList(NULL, 0);
            Class *classes = (Class *)malloc(sizeof(Class) * n);
            objc_getClassList(classes, n);
            tgk_dbg(@"[TGK][scan] begin full scan (%d classes)", n);
            // pass1: 全类找响应 openURL/capture 的类（hook 目标候选）
            for (int i = 0; i < n; i++) {
                Class c = classes[i];
                if (!c) continue;
                BOOL hasOpen = class_getInstanceMethod(c, selOpen) != NULL;
                BOOL hasCap  = class_getInstanceMethod(c, selCap)  != NULL;
                if (hasOpen || hasCap) {
                    tgk_dbg(@"[TGK][scan] RESP cls=%s openURL=%d capture=%d didFinish=%d",
                            class_getName(c), hasOpen, hasCap,
                            class_getInstanceMethod(c, selDid) != NULL);
                }
            }
            // pass2: SB 核心类 + SnapVision 类，dump 相关方法名
            for (int i = 0; i < n; i++) {
                Class c = classes[i];
                if (!c) continue;
                const char *cn = class_getName(c);
                if (!cn) continue;
                BOOL isSB   = strstr(cn, "SBMainWorkspace") || strstr(cn, "SBWorkspace") ||
                              strstr(cn, "SpringBoard") || strstr(cn, "SBApplication") ||
                              strstr(cn, "ScreenshotProvider") || strstr(cn, "Screenshotter") ||
                              strstr(cn, "SBRecordingIndicator");
                BOOL isSnap = strstr(cn, "SnapVision") || strstr(cn, "Screenshot") ||
                              strstr(cn, "LongCapture") || strstr(cn, "LongScreenshot") ||
                              strstr(cn, "ScreenshotCanvas") || strstr(cn, "ScreenshotController");
                if (!isSB && !isSnap) continue;
                tgk_dbg(@"[TGK][scan] CLS %s", cn);
                if (isSnap) {
                    @try {
                        unsigned mc = 0;
                        Method *ms = class_copyMethodList(c, &mc);
                        for (unsigned m = 0; m < mc; m++) {
                            SEL s = method_getName(ms[m]);
                            const char *mn = s ? sel_getName(s) : "";
                            if (mn && (strstr(mn, "URL") || strstr(mn, "url") ||
                                       strstr(mn, "capture") || strstr(mn, "screenshot") ||
                                       strstr(mn, "Screenshot") || strstr(mn, "session") ||
                                       strstr(mn, "Session") || strstr(mn, "long") ||
                                       strstr(mn, "Long") || strstr(mn, "start") ||
                                       strstr(mn, "Start") || strstr(mn, "stop") ||
                                       strstr(mn, "Stop") || strstr(mn, "toggle") ||
                                       strstr(mn, "begin") || strstr(mn, "finish") ||
                                       strstr(mn, "present") || strstr(mn, "open"))) {
                                tgk_dbg(@"[TGK][scan]   %s -[%s %s]", cn, cn, mn);
                            }
                        }
                        if (ms) free(ms);
                    } @catch (NSException *e) {
                        tgk_dbg(@"[TGK][scan]   (methodlist exception %@)", e.name);
                    }
                }
            }
            free(classes);
            tgk_dbg(@"[TGK][scan] end scan");
        } @catch (NSException *e) {
            tgk_dbg(@"[TGK][scan] scan exception: %@", e.name);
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
// v1.0.42 长截图红点提示（SnapVision 长截图插件配套）
// ====================================================================
// 需求：点 `prefs:root=long-screenshot` 开始长截图时，灵动岛内偏右挂一个
// 小红点（仿相机绿点位置，老板指定样式），再点一次（停止长截图）红点消失。
//
// 实现要点（全部 Ghidra 反编译 SnapVision arm64e 坐实，不再猜）：
//  - SnapVision（Swift，_TtC10SnapVision15SpringBoardHook）hook 的是
//    **SBMainWorkspace** 的
//    `applicationOpenURL:withApplication:animating:activationSettings:origin:notifyLSOnFailure:withResult:`
//    （Ghidra 交叉引用：SBMainWorkspace@0x42f48、完整 selector@FUN_000316e0），
//    在 applicationDidFinishLaunching: 时注册；长截图用 _SBDefaultScreenshotProvider.captureScreenshot。
//  - prefs:root=long-screenshot 由 SpringBoard 的 workspace 层分发（0x20d1c 有字符串
//    比较分支），**不经过 UIApplication/LSApplicationWorkspace 的 openURL**——这就是
//    v1.0.40/41 四个 openURL 钩子全部扑空的原因。
//  - TGK 与 SnapVision hook 同一个类同一个方法 → URL 到达 100% 同步；过滤
//    含 "long-screenshot" 的 URL，每次命中翻转开关。
//  - 红点：自定义 UIWindow（8pt 系统红圆角，windowLevel=UIWindowLevelStatusBar+1，
//    位置 screenW/2+18, statusBarH/2-4，仿相机绿点）。老板明确"截图截进去也没问题"，
//    故用自定义 UIWindow 即可（比 SBRecordingIndicatorManager 的大红胶囊好看得多）。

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
        UIWindowScene *scene = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene*)s; break; }
        }
        if (!scene) { tgk_dbg(@"[TGK][long] dot: no UIWindowScene"); return; }
        CGFloat screenW = UIScreen.mainScreen.bounds.size.width;            // iPhone15,3 = 393
        CGFloat safeTop = UIApplication.sharedApplication.statusBarFrame.size.height;
        if (safeTop <= 1.0) safeTop = 49.0;                                 // 灵动岛机型 fallback
        // 位置：动态岛中心偏右 ~18pt（仿相机绿点），垂直居中于状态栏
        CGFloat x = screenW/2.0 + 18.0;                                     // ~214.5
        CGFloat y = safeTop/2.0 - 4.0;                                      // ~20.5
        g_longshotDotWin = [[UIWindow alloc] initWithWindowScene:scene];
        g_longshotDotWin.windowLevel = UIWindowLevelStatusBar + 1.0;        // 比状态栏高
        g_longshotDotWin.backgroundColor = UIColor.clearColor;
        g_longshotDotWin.userInteractionEnabled = NO;
        g_longshotDotView = [[UIView alloc] initWithFrame:CGRectMake(x, y, 8, 8)];
        g_longshotDotView.backgroundColor = UIColor.systemRedColor;
        g_longshotDotView.layer.cornerRadius = 4.0;
        g_longshotDotView.layer.masksToBounds = YES;
        [g_longshotDotWin addSubview:g_longshotDotView];
        g_longshotDotWin.hidden = NO;
        tgk_dbg(@"[TGK][long] dot: shown x=%.1f y=%.1f (screenW=%.1f safeTop=%.1f)",
                x, y, screenW, safeTop);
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

// v1.0.42 精确触发点（Ghidra 反编译 SnapVision 坐实）：
// SnapVision hook 的是 SBMainWorkspace 的
//   applicationOpenURL:withApplication:animating:activationSettings:origin:notifyLSOnFailure:withResult:
// （URL 由 SpringBoard 的 workspace 层分发，不经过 UIApplication/LSApplicationWorkspace 的 openURL，
//  这就是 v1.0.40/41 四个 openURL 钩子全部扑空的原因）。
// TGK 与 SnapVision hook 同一个类同一个方法 → URL 到达 100% 同步。
%hook SBMainWorkspace
- (void)applicationOpenURL:(NSURL *)url
           withApplication:(id)application
                 animating:(BOOL)animating
        activationSettings:(id)settings
                    origin:(id)origin
         notifyLSOnFailure:(BOOL)notify
              withResult:(id)result {
    if (tgk_isLongshotURL(url)) {
        tgk_dbg(@"[TGK][long] hook=SBMainWorkspace-openURL");
        tgk_onLongshotURL(url);
    }
    %orig;
}
%end
