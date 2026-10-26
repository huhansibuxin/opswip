#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <unistd.h>
#include <stdint.h>

// 截图 provider hook 装配（定义在文件末尾）：长截图红点主逻辑
static void tgk_armCaptureHooks(void);

// v1.0.66 探针（定义在 %hook 块之后，此处前向声明供 %ctor / %hook 使用）
static void tgk_probeLog(NSString *fmt, ...);
static void tgk_installCloseProbes(void);
static NSString *const kProbeLogPath;     // tentative，实际定义在探针段
static int  g_animLogCount;      // tentative definition，实际初值 0
static NSTimeInterval g_lastInteractTs;   // 最近一次点击/手势/关闭动作时间戳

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
    @try {
        [[NSFileManager defaultManager] removeItemAtPath:kProbeLogPath error:nil];
        tgk_probeLog(@"[boot] === TGK probe build, pid=%d ===", (int)getpid());
        tgk_probeLog(@"[boot] floatingUseLegacyCloseAnimation=%d",
                     (int)CFPreferencesGetAppBooleanValue(
                         CFSTR("floatingUseLegacyCloseAnimation"),
                         CFSTR("com.charlieleung.trollopenjbprefs"), NULL));
    } @catch (NSException *e) {}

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

        // v1.0.66 探针：等 TrollOpenJB.dylib 类全部注册完再挂（2s/6s 两次机会）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_installCloseProbes(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_installCloseProbes(); });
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

// 探针：点缩小按钮/点四周时提交的动画（无动画则一条都不打）
// 只在「最近 3 秒内有点击/手势/关闭动作」时记录，避免 SB 日常动画刷爆日志
+ (void)animateWithDuration:(NSTimeInterval)duration animations:(void (^)(void))animations {
    @try {
        if (g_animLogCount < 500 &&
            CFAbsoluteTimeGetCurrent() - g_lastInteractTs < 3.0) {
            g_animLogCount++;
            tgk_probeLog(@"[anim] UIView animateWithDuration:%.3f", duration);
        }
    } @catch (NSException *e) {}
    %orig;
}

// 探针：TOJB 浮窗被隐藏（判断"瞬间消失"时点）
- (void)setHidden:(BOOL)hidden {
    %orig;
    if (hidden) {
        const char *n = class_getName(object_getClass(self));
        if (n && (strstr(n, "TOJB") || strstr(n, "Troll"))) {
            tgk_probeLog(@"[window] setHidden:YES on %s", n);
        }
    }
}
%end

// 探针：任意触摸都打开 3 秒「观察窗口」，让 animation 探针能捕获点击后的动画
// （缩小按钮若是纯 C 层处理、既无 action 也无手势，这条是唯一兜底信号）
%hook UIWindow
- (void)sendEvent:(UIEvent *)event {
    @try {
        if (event.type == UIEventTypeTouches) {
            g_lastInteractTs = CFAbsoluteTimeGetCurrent();
        }
    } @catch (NSException *e) {}
    %orig;
}
%end

// 探针：按钮/控件 action 派发 → 直接暴露缩小按钮绑定的 SEL 与宿主类
%hook UIApplication
- (BOOL)sendAction:(SEL)action to:(id)target from:(id)sender forEvent:(UIEvent *)event {
    @try {
        if (action && (uintptr_t)action > 0x1000) {
            g_lastInteractTs = CFAbsoluteTimeGetCurrent();
            tgk_probeLog(@"[action] sender=%s target=%s action=%s",
                         sender ? class_getName(object_getClass(sender)) : "nil",
                         target ? class_getName(object_getClass(target)) : "nil",
                         sel_getName(action));
        }
    } @catch (NSException *e) {}
    return %orig;
}
%end

// 探针：手势结束（点四周走手势而非 UIControl 时靠这条抓）
%hook UIGestureRecognizer
- (void)setState:(UIGestureRecognizerState)state {
    %orig;
    @try {
        if (state == UIGestureRecognizerStateEnded ||
            state == UIGestureRecognizerStateRecognized) {
            NSMutableString *tgts = [NSMutableString string];
            BOOL interesting = NO;
            NSArray *arr = [self valueForKey:@"_targets"];
            for (id t in arr) {
                id tg = [t valueForKey:@"_target"];
                if (!tg) continue;
                const char *tn = class_getName(object_getClass(tg));
                if (tn && (strstr(tn, "TOJB") || strstr(tn, "Troll"))) {
                    interesting = YES;
                    [tgts appendFormat:@"%s ", tn];
                }
            }
            if (interesting) {
                const char *gn = class_getName(object_getClass(self));
                g_lastInteractTs = CFAbsoluteTimeGetCurrent();
                tgk_probeLog(@"[gesture] %s targets=[%@] view=%s",
                             gn ? gn : "?",
                             tgts,
                             self.view ? class_getName(object_getClass(self.view)) : "nil");
            }
        }
    } @catch (NSException *e) {}
}
%end

// ====================================================================
// v1.0.66 探针：TrollOpen 2.0.1「缩小按钮」无动画取证
// ====================================================================
// 背景（2026-10-26 静态逆向结论）：
//  - 旧版「上移缩小进灵动岛」动画仍在二进制里：C 函数 0xa1f7c（起点），
//    内部 @0xa2038 读 floatingUseLegacyCloseAnimation：
//        YES → bl 0xa24ec（旧版 legacy 动画）
//        NO  → bl 0xd159c + adaptive intake 新路径
//  - 该 C 函数全局唯一调用者 @0xb73e0，位于 objc 方法 **TOJBMETHOD254**（imp 0xb70cc）。
//  - 缩小按钮走的是另一族 closeWindowWithoutTerminatingProcess*（无动画），
//    因此改 floatingUseLegacyCloseAnimation 对缩小按钮无效。
// 本探针目的：运行时抓出「点缩小按钮」与「点四周」分别命中哪些方法，
// 以便下一版把缩小按钮改走 TOJBMETHOD254（= 原版旧动画，非自造）。
// 日志：/var/mobile/Library/tgk_debug.log（标签 [TGK][probe]）

static NSString *const kProbeLogPath = @"/var/mobile/Library/tgk_debug.log";

static void tgk_probeLog(NSString *fmt, ...) {
    @try {
        va_list ap; va_start(ap, fmt);
        NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss.SSS";
        NSString *line = [NSString stringWithFormat:@"%@ [TGK][probe] %@\n",
                          [df stringFromDate:[NSDate date]], body];
        NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:kProbeLogPath]) {
            [fm createFileAtPath:kProbeLogPath contents:nil attributes:nil];
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kProbeLogPath];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:d]; [fh closeFile]; }
    } @catch (NSException *e) {}
}

// 数方法参数个数（type encoding 里 ':' 之后的 type token 数）
static int tgk_argCount(const char *enc) {
    if (!enc) return -1;
    const char *p = strchr(enc, ':');
    if (!p) return -1;
    p++;
    int n = 0;
    while (*p) {
        if ((*p >= '0' && *p <= '9') || strchr("rnNoORV", *p)) { p++; continue; }
        n++;
        if (*p == '@') {
            p++;
            if (*p == '"') { p++; while (*p && *p != '"') p++; if (*p) p++; }
            else if (*p == '?') { p++; while (*p && *p != '>') p++; if (*p) p++; }
        } else if (*p == '{') {
            int d = 1; p++;
            while (*p && d) { if (*p == '{') d++; else if (*p == '}') d--; p++; }
        } else if (*p == '^') {
            p++;   // 指针：下一个 token 继续算（^v 算 1 个参数）
        } else {
            p++;
        }
    }
    return n;
}

// 签名安全分类：0=无参  1=恰好一个 BOOL  其它=-1（不 hook，避免参数错传崩溃）
// 严格解析（不能像 strchr(enc,'c') 那样误判 CGRect 里的 'c'）
static int tgk_sigSafe(const char *enc) {
    if (!enc) return -1;
    const char *p = strchr(enc, ':');
    if (!p) return -1;
    p++;
    int n = 0;
    char first = 0;
    while (*p) {
        if ((*p >= '0' && *p <= '9') || strchr("rnNoORV", *p)) { p++; continue; }
        if (n == 0) first = *p;
        n++;
        if (*p == '@') {
            p++;
            if (*p == '"') { p++; while (*p && *p != '"') p++; if (*p) p++; }
            else if (*p == '?') { p++; while (*p && *p != '>') p++; if (*p) p++; }
        } else if (*p == '{') {
            int d = 1; p++;
            while (*p && d) { if (*p == '{') d++; else if (*p == '}') d--; p++; }
        } else {
            p++;
        }
    }
    if (n == 0) return 0;
    if (n == 1 && (first == 'c' || first == 'B')) return 1;
    return -1;
}

// ---- hook 登记表（self 是子类实例时也能按 isKindOfClass 找回原 IMP）----
#define TGK_MAX_HOOKS 64
static Class       g_hCls[TGK_MAX_HOOKS];
static SEL         g_hSel[TGK_MAX_HOOKS];
static IMP         g_hOrig[TGK_MAX_HOOKS];
static const char *g_hName[TGK_MAX_HOOKS];
static int         g_hCount = 0;

static IMP tgk_origFor(id self, SEL sel) {
    for (int i = 0; i < g_hCount; i++) {
        if (g_hSel[i] == sel && [self isKindOfClass:g_hCls[i]]) return g_hOrig[i];
    }
    return NULL;
}

static const char *tgk_nameFor(id self, SEL sel) {
    for (int i = 0; i < g_hCount; i++) {
        if (g_hSel[i] == sel && [self isKindOfClass:g_hCls[i]]) return g_hName[i];
    }
    return "?";
}

// 无参方法 hook
static void tgk_hk0(id self, SEL _cmd) {
    IMP o = NULL;
    @try {
        o = tgk_origFor(self, _cmd);
        g_lastInteractTs = CFAbsoluteTimeGetCurrent();
        tgk_probeLog(@"[close] HIT -[%s %s]",
                     class_getName(object_getClass(self)), tgk_nameFor(self, _cmd));
    } @catch (NSException *e) {}
    if (o) ((void (*)(id, SEL))o)(self, _cmd);
}

// 单 BOOL 参数方法 hook
static void tgk_hk1b(id self, SEL _cmd, BOOL a) {
    IMP o = NULL;
    @try {
        o = tgk_origFor(self, _cmd);
        tgk_probeLog(@"[close] HIT -[%s %s] arg=%d",
                     class_getName(object_getClass(self)), tgk_nameFor(self, _cmd), (int)a);
    } @catch (NSException *e) {}
    if (o) ((void (*)(id, SEL, BOOL))o)(self, _cmd, a);
}

// 候选关闭/缩小组（静态逆向得到的全部家族）
static const char *kProbeSels[] = {
    "minimizeCurrentFloatingWindow",
    "closeCurrentFloatingWindow",
    "closeFloatingWindow",
    "closeWindowWithoutTerminatingProcessImmediately",
    "closeWindowWithoutTerminatingProcessWithoutAnimation",
    "closeWindowWithoutTerminatingProcessSkippingAnimationAndBackgroundUpdate:",
    "shrinkFloatingWindows",
    "cmd_shrink_floating_windows",
    "TOJBMETHOD254",
    NULL
};

static void tgk_installCloseProbes(void) {
    if (g_hCount >= TGK_MAX_HOOKS - 8) return;

    static NSMutableSet *doneImps = nil;
    if (!doneImps) doneImps = [NSMutableSet set];

    // selector 只想注册一次
    static SEL selList[16] = {0};
    if (!selList[0]) {
        for (int s = 0; kProbeSels[s] && s < 16; s++) selList[s] = sel_registerName(kProbeSels[s]);
    }

    int nclass = objc_getClassList(NULL, 0);
    if (nclass <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)nclass);
    if (!classes) return;
    nclass = objc_getClassList(classes, nclass);

    int found = 0;
    for (int i = 0; i < nclass; i++) {
        Class cls = classes[i];
        if (!cls) continue;
        const char *cn = class_getName(cls);
        if (!cn || cn[0] == '\0') continue;
        for (int s = 0; kProbeSels[s] && s < 16; s++) {
            SEL sel = selList[s];
            Method m = class_getInstanceMethod(cls, sel);   // 不发消息，安全
            if (!m) continue;
            IMP imp = method_getImplementation(m);
            const char *enc = method_getTypeEncoding(m);
            int argc = tgk_argCount(enc);
            int safe = tgk_sigSafe(enc);
            found++;
            tgk_probeLog(@"[scan] -[%s %s] argc=%d safe=%d enc=%s",
                         cn, kProbeSels[s], argc, safe, enc ? enc : "?");
            if (g_hCount >= TGK_MAX_HOOKS) continue;
            NSValue *key = [NSValue valueWithPointer:imp];
            if ([doneImps containsObject:key]) continue;
            [doneImps addObject:key];

            void (*hk)(void) = NULL;
            if (safe == 0) {
                hk = (void (*)(void))tgk_hk0;
            } else if (safe == 1) {
                hk = (void (*)(void))tgk_hk1b;
            }
            if (!hk) {
                tgk_probeLog(@"[scan] SKIP hook (unsafe sig) -[%s %s]", cn, kProbeSels[s]);
                continue;
            }
            g_hCls[g_hCount]   = cls;
            g_hSel[g_hCount]   = sel;
            g_hName[g_hCount]  = kProbeSels[s];
            g_hOrig[g_hCount]  = NULL;
            MSHookMessageEx(cls, sel, (IMP)hk, (IMP *)&g_hOrig[g_hCount]);
            tgk_probeLog(@"[scan] HOOKED -[%s %s]", cn, kProbeSels[s]);
            g_hCount++;
        }
    }
    free(classes);
    tgk_probeLog(@"[scan] pass done: found=%d hooked=%d", found, g_hCount);
}

static int g_animLogCount = 0;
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
