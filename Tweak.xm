#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <unistd.h>
#include <stdarg.h>
#include <time.h>
#include <mach/mach.h>
#import <signal.h>

// 声明要用到的 SpringBoard 私有类/方法（仅声明，不导入私有头；
// 通过 objc_msgSend / %c 运行时取类，避免链接依赖与野指针反引用）。
// 判据一律走合法类名/selector，绝不反引用不可信指针（见 MEMORY 铁律）。
@interface SBApplication : NSObject
- (NSString *)bundleIdentifier;
- (void)suspend;   // 划后台（保留进程）——唯一需要的动作，绝不杀
@end

@interface SBApplicationController : NSObject
+ (instancetype)sharedInstance;
- (id)applicationWithBundleIdentifier:(NSString *)bundleIdentifier;
@end

/*
 * TrollGestureKiller v1.0.8 —— 基于稳定版 d892a38（不崩）改造
 *
 * 改造点（相对 d892a38）：只禁浮窗"拖动/点按"，放行区域截图手势。
 *   d892a38 原逻辑：遍历浮窗视图树，对所有 UIPan(拖动)+UITap(点按) 且 target 是
 *   TrollOpen(TOJB) 的手势置 enabled=NO。问题：区域截图的"框选"手势本质也是
 *   UIPanGestureRecognizer（action = handleTouchBlockerPan: / handleTouchBlockerSwipe:），
 *   被一并禁掉了 —— 即"截图也被禁了"。
 *   修复：在禁用判定前，先识别"区域截图手势"（action 含 TouchBlocker / Screenshot /
 *   Region / Crop / Select），直接放行；其余 UIPan+TOJB 才禁（浮窗不能移动）。
 *
 * 不崩的根因把握（来自多版实测）：
 *   - 只 disable 匹配的 UIPan/UITap，且只对匹配手势在 addGestureRecognizer: 里 return，
 *     其余照常 %orig —— 不破坏 TrollOpen 手势对象内部状态。
 *   - 不读 _targets 之外的任何内省；读 action 用 runtime ivar 偏移（iOS16 KVC 读
 *     _action 返回 nil，故改 ivar 偏移，见 86537d3）。
 *   - 开关默认 ON：装上即禁用拖动+点按，无需手动拨（区域截图已放行）。
 */

// 两个独立开关（与 PreferenceLoader 的 Root.plist 保持一致）
static NSString *const kDragKey  = @"disableFloatingSwipe"; // 禁用窗口拖动
static NSString *const kTapKey   = @"disableFloatingTap";   // 禁用窗口点按
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static BOOL g_disableDrag = NO;
static BOOL g_disableTap  = NO;

// ===== 微信输入法（com.tencent.wetype）分屏自动关闭（新功能，独立于手势逻辑）=====
static NSString *const kWxAutoCloseKey = @"wxKeyboardAutoClose";  // 总开关，默认 ON
static NSString *const kWxCloseModeKey = @"wxCloseMode";          // NO=复用TrollOpen关闭(A) YES=杀进程/划后台(B)
static NSString *const kWxBundle       = @"com.tencent.wetype";   // 微信输入法 bundle id
static const  NSTimeInterval kWxDelay  = 4.0;                     // 分屏出现后延迟秒数（原始回调关闭 1~2s 太短，语音没初始化完；分屏浮窗加载更慢故给 4s）
static BOOL      g_wxAutoClose = YES;
static BOOL      g_wxKillMode  = NO;
static int       g_wxGen       = 0;   // 计时代际令牌：每次触发/取消 +1，作废旧的待触发计时

// 分屏触发相关的运行时跟踪（见下方"触发器② 窗口出现"）：
//   - g_wxPersistentTOJB：tweak 加载时已可见的 TOJB 窗口（常驻控制窗等），排除误伤
//   - g_wxVisibleTOJB：当前可见的 TOJB 窗口（跟踪 show/hide 边沿）
//   - g_wxTargetWindow：窗口触发器记录到的"具体分屏窗口"，关闭时精准最小化它
//   - g_wxWindowTriggerReady：2s 快照完成后才允许窗口触发（避免加载早期误触发）
static NSHashTable *g_wxPersistentTOJB   = nil;
static NSHashTable *g_wxVisibleTOJB      = nil;
static __weak UIWindow *g_wxTargetWindow = nil;
static __weak UIWindow *g_wxCloseTarget = nil;    // v1.0.35: 关闭时刻确定的 wetype 分屏窗口（wetype-only 关闭）
// 打开分屏时动态捕获的“关闭控制器”与其关闭方法（v1.0.25 关键修正）
static __weak id g_wxOpenSelf = nil;     // 打开分屏的控制器实例(self)，弱引用避免强持有 VC
static SEL  g_wxCloseSel  = NULL;        // 动态扫出的关闭 selector（closeWindow.../minimize.../dismiss...）
static __weak id g_wxCloseView = nil;     // 打开分屏时捕获的 TOJBClass012 浮窗内容视图（弱引用），供精准关闭
// 缓存：扫描【所有类】后，响应关闭方法(closeWindowWithoutTerminatingProcessImmediately 等)的类，
// 这些即“浮窗管理器”候选。实测关闭方法不在 TOJB* 命名类上，故改为全类扫描（v1.0.29 修正）。
static NSMutableArray *g_closeMgrClasses = nil;
static BOOL      g_wxWindowTriggerReady  = NO;

// 我们已置 enabled=NO 的手势（拨回开关时恢复）
static NSHashTable *g_managedGestures = nil;

// 调试日志前向声明（定义见下文，因 disableMatchingInView/isTroll* 等会前置调用）
static void tgk_dbg(NSString *fmt, ...);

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

// 读手势真实绑定的 action selector。
// iOS16 上 gr._action / valueForKey(@"_action") 都返回 nil；真实 action 在
// _targets[]._action 里，须用 runtime ivar 偏移读取（见 86537d3 验证，这是能读到
// handleTouchBlockerPan: 等截图手势 action 的唯一可靠路径）。
static SEL tgk_gestureAction(UIGestureRecognizer *gr) {
    @try {
        NSArray *targets = [gr valueForKey:@"_targets"];
        for (id t in targets) {
            Ivar iv = class_getInstanceVariable(object_getClass(t), "_action");
            if (!iv) continue;
            ptrdiff_t off = ivar_getOffset(iv);
            if (off == 0 || off > 4096) continue; // 护栏：跳过可疑偏移，避免越界读
            SEL s = *((SEL *)((char *)(__bridge void *)t + off));
            if (s) return s;
        }
    } @catch (NSException *e) {}
    return NULL;
}

// 区域截图相关视图/窗口？（视图类或所在 window 类名含这些字样则整体放行，
// 兜底 action 名匹配不到、或 tgk_gestureAction 读不到真实 SEL 的情况）
static BOOL isRegionScreenshotView(UIView *v) {
    while (v) {
        const char *n = class_getName(object_getClass(v));
        if (n && (strstr(n, "TouchBlocker") || strstr(n, "Screenshot") ||
                 strstr(n, "Region") || strstr(n, "Crop") || strstr(n, "Select") ||
                 strstr(n, "Snapshot") || strstr(n, "Capture") ||
                 strstr(n, "Editor") || strstr(n, "Annotate")))
            return YES;
        // 所在 window 类名含截图语义关键词 —— 截图界面通常是独立 window
        UIWindow *w = v.window;
        if (w) {
            const char *wn = class_getName(object_getClass(w));
            if (wn && (strstr(wn, "Screenshot") || strstr(wn, "Snip") ||
                       strstr(wn, "Capture") || strstr(wn, "Region") ||
                       strstr(wn, "Annotate") || strstr(wn, "Editor") ||
                       strstr(wn, "Crop")))
                return YES;
        }
        v = v.superview;
    }
    return NO;
}

// 安全取选择器名（仅调试日志用）：绝不反引用不可信的 a。
// tgk_gestureAction 读到的 SEL 可能是野指针/垃圾，sel_getName/strstr 直接解引用会
// EXC_BAD_ACCESS（@try 抓不住硬件错）→ SpringBoard 崩进安全模式。
// 故：先用 vm_read_overwrite 探针安全读取 SEL 指向的字符串内容，验证像合法 selector
// 名才返回；任何一步失败都返回字面量，绝不解引用原始指针。
static const char *tgk_safeSelName(SEL a) {
    if (!a) return "(null)";
    if (a == @selector(handleTouchBlockerPan:))   return "handleTouchBlockerPan:";
    if (a == @selector(handleTouchBlockerSwipe:))  return "handleTouchBlockerSwipe:";
    if (a == @selector(handleTouchBlockerTap:))    return "handleTouchBlockerTap:";
    // 探针：把 SEL 当作指向字符串的指针，用 vm_read_overwrite 安全复制到本地 buffer。
    // vm_read_overwrite 对非法地址只返回错误码、不触发 SIGSEGV，可安全探测。
    char buf[160];
    memset(buf, 0, sizeof(buf));
    vm_size_t out = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(),
                                         (vm_address_t)a,
                                         sizeof(buf) - 1,
                                         (vm_address_t)buf, &out);
    if (kr == KERN_SUCCESS && out > 0) {
        buf[sizeof(buf) - 1] = '\0';
        // 校验整段内容都像合法 selector 名（字母/数字/_/:/-），中途遇 \0 即止
        BOOL looksValid = YES;
        for (vm_size_t i = 0; i < out; i++) {
            char c = buf[i];
            if (c == '\0') break;
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '_' || c == ':' || c == '-')) {
                looksValid = NO;
                break;
            }
        }
        char c0 = buf[0];
        if (looksValid && ((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_')) {
            static char g_name[160];
            strncpy(g_name, buf, sizeof(g_name) - 1);
            g_name[sizeof(g_name) - 1] = '\0';
            return g_name;
        }
    }
    return "(unknown)";
}

// 区域截图手势？满足其一即放行（不禁用）：
//   ① action 名含截图语义关键词（Screenshot/Region/TouchBlocker/Crop/Capture/Snapshot/
//      Annotate/Snip）—— tgk_safeSelName 已安全取出真实名，这里只做安全字符串比较
//   ② 手势所在视图类（含祖先）含 TouchBlocker/Screenshot/Region/Crop/Select/Capture 字样 —— 兜底
// 关键：tgk_gestureAction 读到的 SEL 可能野指针，绝不能 sel_getName/strstr 反引用，
//       否则 EXC_BAD_ACCESS（@try 抓不住硬件错）→ SpringBoard 崩进安全模式。
static BOOL isRegionScreenshotGR(UIGestureRecognizer *gr, UIView *view) {
    SEL a = tgk_gestureAction(gr);
    const char *an = tgk_safeSelName(a);
    if (an && an != (const char *)"(null)" && an != (const char *)"(unknown)") {
        if (strstr(an, "Screenshot") || strstr(an, "Region") ||
            strstr(an, "TouchBlocker") || strstr(an, "Crop") ||
            strstr(an, "Capture")    || strstr(an, "Snapshot") ||
            strstr(an, "Annotate")   || strstr(an, "Snip")) {
            return YES;
        }
    }
    if (view && isRegionScreenshotView(view)) return YES;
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

// 该窗口类名是否为"区域截图/裁剪"类浮窗（按类名白名单，绝不反引用野指针）。
// 用于分屏触发器排除：截图浮窗也是 TOJB，但不能被我们的 3s 自动关闭误伤。
static BOOL isRegionScreenshotWindowClass(const char *cn) {
    if (!cn) return NO;
    return strstr(cn, "Screenshot") || strstr(cn, "Snip")    || strstr(cn, "Capture") ||
           strstr(cn, "Region")     || strstr(cn, "Annotate")|| strstr(cn, "Editor")  ||
           strstr(cn, "Crop")       || strstr(cn, "TouchBlocker") || strstr(cn, "Select");
}
// TrollOpen 各类浮窗/全屏窗（混淆类 TOJB*、FullscreenTranslationFloatingWindow 等）。
// 注意：全屏窗类名可能是 FullscreenTranslationFloatingWindow（不含 TOJB），故需多关键词覆盖。
static BOOL tgk_isTrollOpenWindowClass(const char *cn) {
    if (!cn) return NO;
    return strstr(cn, "TOJB") || strstr(cn, "Troll") || strstr(cn, "Fullscreen") ||
           strstr(cn, "MultiScreen") || strstr(cn, "Translation") ||
           strstr(cn, "Floating") || strstr(cn, "Swap");
}
static NSString *tgk_targetClassNames(UIGestureRecognizer *gr) {
    NSMutableArray *names = [NSMutableArray array];
    @try {
        NSArray *targets = [gr valueForKey:@"_targets"];
        for (id t in targets) {
            id target = [t valueForKey:@"_target"];
            if (target) [names addObject:[NSString stringWithUTF8String:class_getName(object_getClass(target))]];
        }
    } @catch (NSException *e) {}
    return [names count] ? [names componentsJoinedByString:@","] : @"(none)";
}

// 诊断用：视图向上 4 层父类链（定位手势挂在浮窗的哪个子视图上）
static NSString *tgk_viewChain(UIView *v) {
    NSMutableArray *a = [NSMutableArray array];
    UIView *c = v; int i = 0;
    while (c && i < 4) { [a addObject:[NSString stringWithUTF8String:class_getName(object_getClass(c))]]; c = c.superview; i++; }
    return [a count] ? [a componentsJoinedByString:@"/"] : @"(nil)";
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

// 要被禁的“拖动”：UIPan + target 是 TOJB 类 + 不在系统手势层（放过后唤出）
//   + 不是区域截图手势（action 含 TouchBlocker/Screenshot 等 -> 放行）
static BOOL isTrollMovePanToBlock(UIGestureRecognizer *gr, UIView *view) {
    if (![gr isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
    if (view && [view isKindOfClass:[UIButton class]]) return NO;  // 放行功能按钮上的拖动（区域截图触发按钮的 UIPan 也挂这，禁了就起不来）
    if (gestureTargetsClass(gr, "TOJBClass046")) return NO;  // 放行：区域截图捕获视图（pan选框/tap截/pinch缩放），由 d892a38 行为确认其为截图
    if (isRegionScreenshotGR(gr, view)) return NO;  // 放行：区域截图框选
    if (!gestureTargetsTroll(gr)) return NO;
    if (isSystemGestureView(view)) return NO;
    return YES;
}

// 要被禁的“点按”：UITap + target 是 TOJB 类 + 不在系统手势层
//   + 区域截图相关点按也放行
//   + 功能按钮（UIButton 及其子类）的点击放行：区域截图等浮窗功能靠按钮 tap 触发，
//     一刀切禁点按会把截图按钮也禁掉导致截图卡死，故按钮点击放行、只禁背景/穿透点按。
static BOOL isTrollTapToBlock(UIGestureRecognizer *gr, UIView *view) {
    if (![gr isKindOfClass:[UITapGestureRecognizer class]]) return NO;
    if (view && [view isKindOfClass:[UIButton class]]) return NO;  // 放行功能按钮点击（含截图按钮）
    if (gestureTargetsClass(gr, "TOJBClass046")) return NO;  // 放行：区域截图捕获视图的点击
    if (isRegionScreenshotGR(gr, view)) return NO;  // 放行：截图相关点按
    if (!gestureTargetsTroll(gr)) return NO;
    if (isSystemGestureView(view)) return NO;
    return YES;
}

static void disableMatchingInView(UIView *view) {
    if (!view) return;
    if (!g_managedGestures) g_managedGestures = [NSHashTable weakObjectsHashTable];
    for (UIGestureRecognizer *gr in view.gestureRecognizers) {
        if (gestureTargetsTroll(gr)) {
            SEL a = tgk_gestureAction(gr);
            const char *an = tgk_safeSelName(a);
            BOOL region = isRegionScreenshotGR(gr, view);
            BOOL blocked = (!gr.enabled) ? NO :
                ((g_disableDrag && isTrollMovePanToBlock(gr, view)) ||
                 (g_disableTap  && isTrollTapToBlock(gr, view)));
            UIWindow *win = [view window];
            const char *wn = win ? class_getName(object_getClass(win)) : "(no-window)";
            tgk_dbg(@"[TGK] gr=%s action=%s region=%d block=%d enabled=%d view=%s chain=%s targets=%s win=%s",
                    class_getName(object_getClass(gr)), an, region, blocked,
                    gr.enabled, class_getName(object_getClass(view)),
                    [tgk_viewChain(view) UTF8String],
                    [tgk_targetClassNames(gr) UTF8String], wn);
        }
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

/*
 * 调试日志（默认关闭）：仅在设备存在 /var/mobile/Library/tgk_debug_on 时写。
 * 验证用：创建该文件 -> respring -> 操作浮窗/截图 -> 把
 * /var/mobile/Library/tgk_debug.log 发我，即可看到每个 TOJB 手势的
 * action 名、是否识别为区域截图、是否被禁用，确认放行/拦截判定是否命中。
 */
static void tgk_dbg(NSString *fmt, ...) {
    // 开关文件带 ~1s TTL 缓存：避免热路径（每个手势）每次 stat；创建/删除 tgk_debug_on 后约 1s 内生效。
    static int g_on = 0;
    static long g_ts = 0;
    long now = (long)time(NULL);
    if (now - g_ts > 1) {
        g_on = (access("/var/mobile/Library/tgk_debug_on", F_OK) == 0) ? 1 : 0;
        g_ts = now;
    }
    if (!g_on) return;
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *path = @"/var/mobile/Library/tgk_debug.log";
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        fh = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    if (fh) {
        [fh seekToEndOfFile];
        NSString *line = [NSString stringWithFormat:@"%@\n", s];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
}

// 默认 ON：装上即禁用浮动窗口的拖动+点按（区域截图手势已在判定里放行）
static void reloadSettings(void) {
    g_disableDrag = tgk_bool(kDragKey, YES);
    g_disableTap  = tgk_bool(kTapKey,  YES);
    g_wxAutoClose = tgk_bool(kWxAutoCloseKey, YES);
    g_wxKillMode  = tgk_bool(kWxCloseModeKey,  NO);
    tgk_dbg(@"[TGK] reloadSettings drag=%d tap=%d wxAuto=%d wxKill=%d",
            g_disableDrag, g_disableTap, g_wxAutoClose, g_wxKillMode);
    applyDisable();
}

// ===================== 微信输入法分屏自动关闭（新功能，独立于手势逻辑） =====================
// 反编译 TrollOpen 结论（字符串定位，确定性高）：
//   · "回调关闭" = fullscreenCallbackAutoCloseFloatingEnabled 开关；实现用的是
//     NSTimer（scheduledTimerWithTimeInterval:）+ 可调间隔 setTimeoutInterval（≈1~2s）。
//     本质是“计时器到点关闭分屏浮窗”，不是崩溃/安全模式。
//   · 分屏/全屏键盘的真正实现：pendingFullscreenLaunchBundleID +
//     SBDeviceApplicationSceneHandle + UIWindowSceneActivationConfiguration +
//     launchApplicationWithIdentifier:suspended: + FBSOpenApplicationOptionKeyActivateSuspended
//     → 是把 wetype 主程序以“先 suspended 再 activate”的方式 launch 成**前台全屏场景**。
//   · 关闭 API 双套：closeWindowWithoutTerminatingProcessImmediately / minimizeCurrentFloatingWindow
//     （保留进程）vs terminate（杀进程）。我们要的是前者——关分屏且保住 wetype 进程。
//
// 为什么 v1.0.21 失效（已实测“不行”）：
//   TrollOpen 走的是 suspended→activate 路径，iOS16 上这次激活**不**经过
//   setActivated:/setForeground:/_setForeground:，而是走 SBApplicationProcessState
//   （setProcessState: / _noteProcess:didChangeToState:）。v1.0.21 只钩了那几个
//   不动的 setter + 钩 TOJB 浮窗 setHidden:（但分屏是 wetype 真实场景不是 TOJB 浮窗）
//   → 两个触发器全没命中 → 任何模式都没效果。
//
// 本版触发（主信号从“猜测 wetype 前台”改为“直接 hook TrollOpen 打开全屏方法”，确定性高）：
//   触发器③（主，ground-truth）：运行时定位 TrollOpen 混淆类(TOJB*)，swizzle 其
//     handleKeyboardFullscreenButtonTap: / showWithBundleIDForMultiScreenSwap: /
//     performMultiScreenSwapToFullscreen。用户点开全屏的那一下必调到其中之一 → 调度 3s 关闭。
//     无论分屏最终是 wetype 前台 App 还是 TOJB 浮窗，此信号 100% 命中，且 swizzle 保原方法不崩。
//   触发器②（兜底，iOS16 前台信号）：SBApplication setProcessState: —— wetype processState
//     变前台(foreground)时调度；离开取消。再加 setActivated:/_setActivated:/setForeground:/_setForeground: 兜底。
//   触发器①（浮窗，secondary）：UIWindow setHidden:/makeKeyAndVisible 检测 TOJB 浮窗出现。
//     常驻控制窗快照排除、截图浮窗按类名排除，防误伤。
//   三条任一命中即调度；多命中只是重置 3s 计时，无害。
//   延迟 kWxDelay 秒（默认 3s，留足语音初始化）再关，等价“全屏跳转只生效一次”，
//   避免 TrollOpen 自带回调关闭 1~2s 太短导致语音没初始化→下次又重跳的死循环。
//   ★ 用户侧配合：请在 TrollOpen 里把“回调关闭(fullscreenCallbackAutoCloseFloatingEnabled)”
//     关掉，让 TGK 成为唯一关分屏的人，避免两边抢着关。
//
// 关闭方式（设置 wxCloseMode 切换）：
//   核心前提：微信输入法必须“后台运行”才能保住语音初始化状态，
//   下次点语音按钮才不会重新跳分屏。因此两种模式都**只划后台、绝不杀进程**。
//   A=NO（默认）：调 TrollOpen 自己的收起方法关掉分屏浮窗（沿 窗口→VC链→delegate 找
//         真正响应 closeWindowWithoutTerminatingProcessImmediately/minimizeCurrentFloatingWindow
//         的对象再调；这些方法内部会把 wetype 干净退后台、进程保留，与全屏 callback 关闭
//         同一套逻辑）+ 再补一刀把 wetype 主程序退后台（双保险，绝不杀）。
//   B=YES：只把微信输入法主程序退后台、不碰浮窗（仍只划后台绝不杀）。
//   关键教训（v1.0.23→v1.0.24）：关闭 selector 在 TrollOpen 浮窗“控制器”上、不在 UIWindow 上；
//   iOS16 上 SBApplication 没有 suspend selector，需用 SBMainWorkspace.deactivateApplication:
//   等可用路径。两者都打日志，便于定位。

static void tgk_closeWxViaTrollOpen(void);  // 前向声明
static void tgk_wxBackgroundWetype(void);   // 前向声明（B：划后台，不杀）

// 取消所有待触发的计时（作废当前代际）
static void tgk_cancelWxClose(void) {
    ++g_wxGen;
}

// 触发关闭（3s 后由 dispatch 回调调用，已校验代际）
static void tgk_fireWxClose(void) {
    if (!g_wxAutoClose) return;
    tgk_dbg(@"[TGK][wx] fire close suspendMode=%d", g_wxKillMode);
    // 用户硬指标：必须真正收起分屏浮窗。无论 wxCloseMode 设什么，关浮窗这一步都做——
    // 旧逻辑 mode=B(g_wxKillMode=1) 时只划后台、不关窗，正是长期“关不掉分屏”的死因
    // （日志 suspendMode=1 跳过 tgk_closeWxViaTrollOpen，浮窗永远收不起来；
    //  根因是设备偏好文件里 wxCloseMode 被误设成 1=Mode B）。
    // 关浮窗用 TrollOpen 自己的收起方法，但【保活优先】：优先 minimizeCurrentFloatingWindow
    // （收起到迷你场景，wetype 进程+CPU 保留，等同 TrollOpen 自带“自动消失”，下次语音不重弹）；
    // 仅在目标不响应 minimize 时才兜底 closeWindow...Immediately。绝不主动把 wetype 退后台——
    // 退后台会让 iOS 挂起 wetype→CPU 停→下次语音冷启动重弹分屏（实测坑），故下面不再调 background。
    tgk_closeWxViaTrollOpen();
}

// 安排一次延迟关闭（每次激活都重设，3s 从最后一次激活算起）
static void tgk_scheduleWxClose(void) {
    if (!g_wxAutoClose) return;
    int myGen = ++g_wxGen;
    tgk_dbg(@"[TGK][wx] schedule close gen=%d delay=%.1f", myGen, kWxDelay);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kWxDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (myGen != g_wxGen) return;   // 已被新激活/取消覆盖
        tgk_fireWxClose();
    });
}

// ============ 关闭分屏浮窗：关键修正（v1.0.24）============
// v1.0.23 死穴：在 UIWindow 上直接调 minimizeCurrentFloatingWindow / closeWindow...，
// 但这些 selector 实际在 TrollOpen 的浮窗控制器(VC/全屏窗自己)上，UIWindow 不响应
// → "no TOJB window minimized"，浮窗永远关不掉；且 backup 用 SBApplication suspend，
// iOS16 上 suspend selector 不存在 → 空操作 → wetype 没被干净退后台 → 语音初始化
// 状态没留住 → 下次点语音又重跳（对比全屏模式：全屏时 iOS 自己把 wetype 退后台，所以不重弹）。
// 修正：① 沿 窗口→rootViewController→presented→childVC→delegate 链找“真正响应关闭
//       selector 的对象”，调 TrollOpen 自己的收起（它内部会把 wetype 干净退后台、进程保留，
//       与全屏 callback 关闭是同一套能用的逻辑）；找不到就全局再扫一遍所有窗口的 VC 链。
//       ② backup 退后台改用 iOS16 可用的候选并打日志，便于定位。

static SEL tgk_closeSelArr[3] = {0};
static SEL *tgk_closeSels(void) {
    if (!tgk_closeSelArr[0]) {
        // 保活优先（同 tgk_bestCloseSel）：先 minimize 收起迷你场景保留进程，再兜底整窗关闭
        tgk_closeSelArr[0] = @selector(minimizeCurrentFloatingWindow);
        tgk_closeSelArr[1] = @selector(closeWindowWithoutTerminatingProcessImmediately);
        tgk_closeSelArr[2] = @selector(closeCurrentFloatingWindow);
    }
    return tgk_closeSelArr;
}
// 在某个对象及其“浮窗 VC 链 / windowScene.delegate / window.delegate”上找第一个能关分屏的对象
static id tgk_findCloseTargetInChain(id obj) {
    if (!obj) return nil;
    SEL *cs = tgk_closeSels();
    for (int i = 0; i < 3; i++) if ([obj respondsToSelector:cs[i]]) return obj;
    if ([obj isKindOfClass:[UIWindow class]]) {
        UIWindow *w = (UIWindow *)obj;
        // windowScene 的 delegate（如 UIWindowSceneDelegate 子类，常是浮窗场景的管理者）
        if ([w respondsToSelector:@selector(windowScene)]) {
            id ws = ((id (*)(id, SEL))objc_msgSend)(w, @selector(windowScene));
            if (ws && [ws respondsToSelector:@selector(delegate)]) {
                id d = ((id (*)(id, SEL))objc_msgSend)(ws, @selector(delegate));
                if (d) for (int i = 0; i < 3; i++) if ([d respondsToSelector:cs[i]]) return d;
            }
        }
        if ([w respondsToSelector:@selector(delegate)]) {
            id d = ((id (*)(id, SEL))objc_msgSend)(w, @selector(delegate));
            if (d) for (int i = 0; i < 3; i++) if ([d respondsToSelector:cs[i]]) return d;
        }
        UIViewController *vc = [w rootViewController];
        while (vc) {
            for (int i = 0; i < 3; i++) if ([vc respondsToSelector:cs[i]]) return vc;
            for (UIViewController *ch in vc.childViewControllers)
                for (int i = 0; i < 3; i++) if ([ch respondsToSelector:cs[i]]) return ch;
            vc = vc.presentedViewController;
        }
    }
    return nil;
}
// 前向声明：wetype-only 过滤辅助（定义见下方 tgk_windowBundleIsWetype 之后），供本函数及全局扫描使用
static BOOL tgk_isWetypeSplitWindow(UIWindow *w);
static UIWindow *tgk_pickWetypeSplitWindow(void);
// 全局找 TrollOpen 分屏关闭目标：优先具体记录的窗口，其次所有 TOJB 浮窗，最后兜底扫全部窗口 VC 链
static id tgk_findAnyTrollOpenCloseTarget(void) {
    __block id found = nil;
    if (g_wxCloseTarget) found = tgk_findCloseTargetInChain(g_wxCloseTarget);
    if (!found) {
        enumerateAllWindows(^(UIWindow *w){
            if (found) return;
            if (tgk_isWetypeSplitWindow(w))   // v1.0.35: 只关 wetype 分屏，绝不波及其它 App
                found = tgk_findCloseTargetInChain(w);
        });
    }
    if (!found) {
        enumerateAllWindows(^(UIWindow *w){
            if (!found && tgk_isWetypeSplitWindow(w)) found = tgk_findCloseTargetInChain(w);
        });
    }
    return found;
}

// 深度搜索：从 obj 出发，枚举其 property + ivar，找到“响应关闭方法的对象”即返回。
// 关键修正（v1.0.30）：关闭方法不在 window/VC 自身，而在它们某 property/ivar 持有的
// TOJBClass012 实例上；旧逻辑只查自身漏掉。递归深度有限，且不再下钻 UIView 视图树
// （避免无限遍历子视图），但会下钻 UIViewController/TOJB* 等控制器以查其属性。
static SEL tgk_bestCloseSel(Class c);   // 前向声明（定义见下方，供深度搜索调用）
static BOOL tgk_shouldSkipDescend(id v) {
    if (!v) return YES;
    Class c = object_getClass(v);
    const char *n = class_getName(c);
    // 基础值/容器类不深入
    if (strcmp(n, "NSString")==0 || strcmp(n, "NSNumber")==0 || strcmp(n, "NSValue")==0 ||
        strcmp(n, "NSArray")==0 || strcmp(n, "NSMutableArray")==0 ||
        strcmp(n, "NSDictionary")==0 || strcmp(n, "NSMutableDictionary")==0 ||
        strcmp(n, "NSSet")==0 || strcmp(n, "NSMutableSet")==0 ||
        strcmp(n, "NSData")==0 || strcmp(n, "NSDate")==0 || strcmp(n, "NSNull")==0 ||
        strcmp(n, "__NSCFString")==0 || strcmp(n, "__NSCFArray")==0 || strcmp(n, "__NSCFDictionary")==0)
        return YES;
    // UIView 视图树庞大且管理器不住在子视图上，跳过下钻（仍会检查 UIView 自身是否响应）
    if (strcmp(n, "UIView")==0 || strcmp(n, "UIImageView")==0 || strcmp(n, "UILabel")==0 ||
        strcmp(n, "UIButton")==0 || strcmp(n, "UIScrollView")==0)
        return YES;
    return NO;
}
static id tgk_findCloseTargetDeep(id obj, int depth) {
    if (!obj || depth > 4) return nil;
    // 自身
    SEL cs = tgk_bestCloseSel(object_getClass(obj));
    if (cs && [obj respondsToSelector:cs]) return obj;
    Class c = object_getClass(obj);
    NSMutableArray *next = [NSMutableArray array];
    // ① property（KVC 取值，包 @try 防副作用）；仅对象类型
    unsigned pc = 0;
    objc_property_t *props = class_copyPropertyList(c, &pc);
    for (unsigned i = 0; i < pc; i++) {
        const char *pn = property_getName(props[i]);
        NSString *key = [NSString stringWithUTF8String:pn];
        @try {
            id v = [obj valueForKey:key];
            if (v && v != obj) {
                SEL vcs = tgk_bestCloseSel(object_getClass(v));
                if (vcs && [v respondsToSelector:vcs]) {
                    tgk_dbg(@"[TGK][wx] deep-reach: found %s via property %s (close sel %s)",
                            class_getName(object_getClass(v)), pn, sel_getName(vcs));
                    free(props); return v;
                }
                if (!tgk_shouldSkipDescend(v)) [next addObject:v];
            }
        } @catch (NSException *e) {}
    }
    free(props);
    // ② ivar（直接读，无副作用）；仅对象类型
    unsigned ic = 0;
    Ivar *ivs = class_copyIvarList(c, &ic);
    for (unsigned i = 0; i < ic; i++) {
        Ivar iv = ivs[i];
        const char *type = ivar_getTypeEncoding(iv);
        if (type && type[0] == '@') {
            id v = object_getIvar(obj, iv);
            if (v && v != obj) {
                SEL vcs = tgk_bestCloseSel(object_getClass(v));
                if (vcs && [v respondsToSelector:vcs]) {
                    tgk_dbg(@"[TGK][wx] deep-reach: found %s via ivar %s (close sel %s)",
                            class_getName(object_getClass(v)), ivar_getName(iv), sel_getName(vcs));
                    free(ivs); return v;
                }
                if (!tgk_shouldSkipDescend(v) && ![next containsObject:v]) [next addObject:v];
            }
        }
    }
    free(ivs);
    // ③ 递归一层
    for (id v in next) {
        id r = tgk_findCloseTargetDeep(v, depth + 1);
        if (r) return r;
    }
    return nil;
}

// v1.0.38：从根对象递归扫描 子视图+property+ivar（含父类链），找 TOJBClass012 关闭目标。
// 关键修复：tgk_shouldSkipDescend 对 UIView 返回 YES 而停止下钻，导致 wetype 的 TOJBClass012
// （挂在 TOJBClass022 的 UIView 容器 property 里，非直接子视图）够不到。此处不跳过 TOJB*/UIView，
// 仅跳过 NSString/NSNumber 等叶子，用指针集合去重防环，深度受限(≤6)。命中后用 bundleID 二次确认 wetype。
static id tgk_findCloseObjInTree(id root, NSMutableSet *seen, int depth) {
    if (!root || depth > 6) return nil;
    NSValue *ptr = [NSValue valueWithPointer:(__bridge const void *)root];
    if ([seen containsObject:ptr]) return nil;
    [seen addObject:ptr];
    // 叶子值不递归（避免 NSString/NSNumber/集合等无限展开）
    if ([root isKindOfClass:[NSString class]] || [root isKindOfClass:[NSNumber class]] ||
        [root isKindOfClass:[NSValue class]] || [root isKindOfClass:[NSData class]] ||
        [root isKindOfClass:[NSDate class]] || [root isKindOfClass:[NSArray class]] ||
        [root isKindOfClass:[NSDictionary class]] || [root isKindOfClass:[NSSet class]] ||
        [root isKindOfClass:[NSNull class]]) return nil;
    Class c = object_getClass(root);
    const char *cn = c ? class_getName(c) : NULL;
    if (cn && strcmp(cn, "TOJBClass012") == 0) {
        id b = nil;
        @try { SEL bs = NSSelectorFromString(@"bundleID"); if ([root respondsToSelector:bs]) b = ((id (*)(id,SEL))objc_msgSend)(root, bs); } @catch (NSException *e) {}
        NSString *bs = (b && [b isKindOfClass:[NSString class]]) ? b : nil;
        if (bs) {
            tgk_dbg(@"[TGK][wx] tree: TOJBClass012 bundle=%@ wetype=%d", bs, [bs isEqualToString:kWxBundle] ? 1 : 0);
            if ([bs isEqualToString:kWxBundle]) return root;   // 确认 wetype → 收
            // bundle 可读但非 wetype：继续找（本函数只扫 wetype 窗口，正常不会到这）
        } else {
            tgk_dbg(@"[TGK][wx] tree: TOJBClass012 bundle=nil (信任窗口范围)");
            return root;  // 无 bundle 可读，信任 wetype 窗口范围
        }
    }
    // 子视图
    if ([root isKindOfClass:[UIView class]]) {
        for (UIView *sub in [(UIView *)root subviews]) {
            id r = tgk_findCloseObjInTree(sub, seen, depth + 1);
            if (r) return r;
        }
    }
    // property + ivar（含父类链）
    Class cc = c;
    while (cc && strcmp(class_getName(cc), "NSObject") != 0) {
        unsigned pc = 0;
        objc_property_t *props = class_copyPropertyList(cc, &pc);
        for (unsigned i = 0; i < pc; i++) {
            const char *pn = property_getName(props[i]);
            @try {
                id v = [root valueForKey:[NSString stringWithUTF8String:pn]];
                if (v && v != root) {
                    id r = tgk_findCloseObjInTree(v, seen, depth + 1);
                    if (r) { free(props); return r; }
                }
            } @catch (NSException *e) {}
        }
        free(props);
        unsigned ic = 0;
        Ivar *ivs = class_copyIvarList(cc, &ic);
        for (unsigned i = 0; i < ic; i++) {
            Ivar iv = ivs[i];
            const char *type = ivar_getTypeEncoding(iv);
            if (type && type[0] == '@') {
                id v = object_getIvar(root, iv);
                if (v && v != root) {
                    id r = tgk_findCloseObjInTree(v, seen, depth + 1);
                    if (r) { free(ivs); return r; }
                }
            }
        }
        free(ivs);
        cc = class_getSuperclass(cc);
    }
    return nil;
}

// 递归遍历视图树，找 class 名 == "TOJBClass012" 的实例（带 closeWindowWithoutTerminatingProcessImmediately 的浮窗内容视图）。
// 关键修正（v1.0.32）：TOJBClass012 是 UIView 子类（有 layoutSubviews/hitTest:/didMoveToWindow），
// 作为分屏浮窗的内容视图挂在分屏窗口 TOJBClass022 的子视图里；旧逻辑 tgk_shouldSkipDescend 跳过
// UIView 子树 + 只枚举自身 property/ivar，永远找不到它。这里专门下钻子视图树找它。
static id tgk_findCloseViewInSubviews(UIView *view, int depth) {
    if (!view || depth > 16) return nil;
    Class c = object_getClass(view);
    const char *n = c ? class_getName(c) : NULL;
    if (n && strcmp(n, "TOJBClass012") == 0) {
        SEL cs = tgk_bestCloseSel(c);
        if (cs && [view respondsToSelector:cs]) return view;
    }
    for (UIView *sub in [view subviews])
        { id r = tgk_findCloseViewInSubviews(sub, depth + 1); if (r) return r; }
    return nil;
}
// 诊断：递归 dump 某窗口的子视图树（含 TOJBClass012 命中标识）
static void tgk_diagSubviews(UIView *v, int depth) {
    if (!v || depth > 12) return;
    const char *cn = class_getName(object_getClass(v));
    SEL cs = cn ? tgk_bestCloseSel(object_getClass(v)) : NULL;
    tgk_dbg(@"[TGK][wx]   diag-subview(%d): %s%s", depth, cn ? cn : "?", cs ? " (HAS close sel!)" : "");
    for (UIView *s in [v subviews]) tgk_diagSubviews(s, depth + 1);
}

// v1.0.36 诊断：dump 某窗口及其 rootVC 的全部属性（NSString/NSNumber 取值，对象类型取类名），
// 目的：找 wetype 分屏窗口 与 微信/抖音分屏窗口 在对象层面的【区分特征】。
// 本机 bundle 检测全返回 0、打开钩死钩、process/frontmost 不触发，只能靠属性层面差异识别 wetype。
static void tgk_diagWindowProps(UIWindow *w) {
    if (!w) return;
    Class c = object_getClass(w);
    tgk_dbg(@"[TGK][diag-win] window=%s", class_getName(c));
    unsigned pc = 0;
    objc_property_t *props = class_copyPropertyList(c, &pc);
    for (unsigned i = 0; i < pc; i++) {
        const char *pn = property_getName(props[i]);
        @try {
            id v = [w valueForKey:[NSString stringWithUTF8String:pn]];
            if ([v isKindOfClass:[NSString class]])
                tgk_dbg(@"[TGK][diag-win]   prop %s = \"%@\"", pn, (NSString *)v);
            else if ([v isKindOfClass:[NSNumber class]])
                tgk_dbg(@"[TGK][diag-win]   prop %s = (num)%@", pn, v);
            else if (v)
                tgk_dbg(@"[TGK][diag-win]   prop %s = (obj)%s", pn, class_getName(object_getClass(v)));
        } @catch (NSException *e) {}
    }
    free(props);
    id rvc = w.rootViewController;
    if (rvc) {
        Class rc = object_getClass(rvc);
        tgk_dbg(@"[TGK][diag-win] rootVC=%s", class_getName(rc));
        unsigned rpc = 0;
        objc_property_t *rprops = class_copyPropertyList(rc, &rpc);
        for (unsigned i = 0; i < rpc; i++) {
            const char *pn = property_getName(rprops[i]);
            @try {
                id v = [rvc valueForKey:[NSString stringWithUTF8String:pn]];
                if ([v isKindOfClass:[NSString class]])
                    tgk_dbg(@"[TGK][diag-win]   rootVC prop %s = \"%@\"", pn, (NSString *)v);
                else if ([v isKindOfClass:[NSNumber class]])
                    tgk_dbg(@"[TGK][diag-win]   rootVC prop %s = (num)%@", pn, v);
                else if (v)
                    tgk_dbg(@"[TGK][diag-win]   rootVC prop %s = (obj)%s", pn, class_getName(object_getClass(v)));
            } @catch (NSException *e) {}
        }
        free(rprops);
    }
}

// 已知 TrollOpen 关闭 selector（按"保进程"优先级精确匹配）。
// 取自对 TrollOpenJB.dylib 的字符串提取：closeWindowWithoutTerminatingProcessImmediately
// 等显式"不杀进程"，是用户硬指标（关分屏必须保 wetype 进程、下次语音不重跳）。
// 绝不再用关键词扫（关键词会误中 setCloseButton: 之类属性访问器）。
// v1.0.33 修正：原 cand[0]=closeWindow...Immediately 虽“不杀进程”但整窗拆除→iOS 挂起 wetype→CPU 停→
// 下次语音冷启动重弹分屏。改保活优先：cand[0]=minimizeCurrentFloatingWindow（收起迷你场景、CPU 保留，
// 等同 TrollOpen 自动消失），closeWindow...Immediately 降为兜底（仅当目标不响应 minimize 时）。
static SEL tgk_bestCloseSel(Class c) {
    static SEL cand[6] = {0};
    if (!c) return NULL;
    if (!cand[0]) {
        // 保活优先：minimize=收起到迷你场景，wetype 进程+CPU 保留（等同 TrollOpen 自动消失，不重弹）。
        // closeWindow...Immediately 仅作兜底：它整窗拆除→iOS 挂起 wetype→CPU 停→下次语音冷启动重弹，故排后。
        cand[0] = @selector(minimizeCurrentFloatingWindow);
        cand[1] = @selector(closeWindowWithoutTerminatingProcessImmediately);
        cand[2] = @selector(closeWindowWithoutTerminatingProcessWithoutAnimation);
        cand[3] = @selector(closeWindowWithoutTerminatingProcessSkippingAnimationAndBackgroundUpdate:);
        cand[4] = @selector(closeCurrentFloatingWindow);
        cand[5] = @selector(closeFloatingWindow);
    }
    for (int i = 0; i < 6; i++)
        if (class_respondsToSelector(c, cand[i])) return cand[i];
    return NULL;
}

// 判断某对象(管理器/窗口/VC)是否归属 wetype 分屏（best-effort，读常见 bundle 属性）。
// splitBundleID 是 TrollOpen 记录"被管理 App"的 bundle 的属性，命中即确认是微信输入法。
static BOOL tgk_objBundleIsWetype(id o) {
    if (!o) return NO;
    NSArray *keys = @[@"splitBundleID", @"bundleIdentifier", @"floatingBundleID", @"pendingFullscreenBundleID", @"bundleID"];
    for (NSString *k in keys) {
        SEL s = NSSelectorFromString(k);
        if ([o respondsToSelector:s]) {
            id v = ((id (*)(id, SEL))objc_msgSend)(o, s);
            if (v && [v isKindOfClass:[NSString class]] && [v isEqualToString:kWxBundle]) return YES;
        }
    }
    return NO;
}
static BOOL tgk_windowBundleIsWetype(UIWindow *w) {
    if (tgk_objBundleIsWetype(w)) return YES;
    UIViewController *vc = w.rootViewController;
    while (vc) { if (tgk_objBundleIsWetype(vc)) return YES; vc = vc.presentedViewController; }
    return NO;
}
// v1.0.37：TGK 只应自动关闭【微信输入法(wetype)的分屏浮窗】，绝不动微信/抖音等其它 App 的分屏。
// 判定主键：窗口/rootVC 类名 —— 本设备 TrollOpen 中 wetype 分屏固定为 TOJBClass022（rootVC=TOJBClass023），
// 而微信=TOJBClass015/TOJBClass014、抖音=TOJBW0/TOJBV0（v1.0.36 三 App 同开日志坐实）。
// 注：本设备 splitBundleID 等属性一律为 0（v1.0.35 曾据此判定致 wetype 也不关），故改走类名判别。
// 触发侧照常记录/调度任意 TOJB 浮窗（v1.0.26 教训：触发时绝不能提前过滤，否则浮窗永关不掉），
// 真正的"认归属"放在关窗前这一刻——只在关闭目标确为 wetype(TOJBClass022) 时才动手。
static BOOL tgk_isWetypeSplitWindow(UIWindow *w) {
    if (!w) return NO;
    const char *cn = class_getName(object_getClass(w));
    if (!cn || !tgk_isTrollOpenWindowClass(cn)) return NO;       // 必须是 TrollOpen 浮窗
    if (isRegionScreenshotWindowClass(cn)) return NO;            // 排除区域截图浮窗
    if ([g_wxPersistentTOJB containsObject:w]) return NO;        // 排除常驻控制窗
    // v1.0.37：本设备 TrollOpen 中，微信输入法(wetype)分屏窗口固定为 TOJBClass022（rootVC=TOJBClass023）。
    // 证据：v1.0.35 仅 wetype 分屏开着时触发恒为 TOJBClass022；v1.0.36 三 App 同开时 TOJBClass022
    // 仍稳定出现，而微信=TOJBClass015/TOJBClass014、抖音=TOJBW0/TOJBV0。
    // 本设备 splitBundleID 等属性一律为 0（无法靠 bundle 区分，v1.0.35 因此翻车），
    // 故改以【窗口/rootVC 类名】为判别主键；bundle 属性仅作兜底（其它设备/版本可能可读）。
    if (strcmp(cn, "TOJBClass022") == 0) return YES;
    id rvc = w.rootViewController;
    if (rvc) {
        const char *rcn = class_getName(object_getClass(rvc));
        if (rcn && strcmp(rcn, "TOJBClass023") == 0) return YES;
    }
    if (tgk_windowBundleIsWetype(w)) return YES;                 // 兜底：bundle 可读时也能命中
    return NO;
}
// 在所有候选里挑一个真正归属 wetype 的分屏窗口（关闭目标）。
// 优先用触发器记录的具体窗口，其次可见集合，最后全盘枚举——任一处命中 wetype 即采用。
static UIWindow *tgk_pickWetypeSplitWindow(void) {
    if (g_wxTargetWindow && tgk_isWetypeSplitWindow(g_wxTargetWindow)) return g_wxTargetWindow;
    for (UIWindow *w in g_wxVisibleTOJB)
        if (tgk_isWetypeSplitWindow(w)) return w;
    __block UIWindow *res = nil;
    enumerateAllWindows(^(UIWindow *w){ if (!res && tgk_isWetypeSplitWindow(w)) res = w; });
    return res;
}

// 按 selector 名正确传参调用关闭方法（SkippingAnimationAndBackgroundUpdate: 需带 BOOL 参数）。
// 返回 YES=已调用。统一走这里避免参数个数不匹配导致未定义行为。
static BOOL tgk_tryCloseSel(id target, SEL cs) {
    if (!target || !cs || ![target respondsToSelector:cs]) return NO;
    const char *nm = sel_getName(cs);
    if (strstr(nm, "SkippingAnimationAndBackgroundUpdate")) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(target, cs, YES);
    } else {
        ((void (*)(id, SEL))objc_msgSend)(target, cs);
    }
    return YES;
}
// 候选“浮窗管理器”单例访问器
static NSArray *tgk_singletonAccessors(void) {
    return @[@"sharedInstance", @"defaultManager", @"sharedManager",
             @"sharedFloatingManager", @"defaultFloatingManager", @"currentFloatingManager",
             @"sharedFloatingWindowManager", @"floatingWindowManager", @"manager",
             @"sharedFloatingController", @"defaultFloatingController", @"sharedController",
             @"defaultController", @"mainFloatingController", @"sharedFloatingWindowController",
             @"sharedFloatingWindow", @"defaultFloatingWindow", @"floatingController"];
}
// 候选“指向当前分屏窗口”的属性（用于判断管理器是否持有我们要关的那个浮窗）
static NSArray *tgk_windowBackingKeys(void) {
    return @[@"floatingWindow", @"currentFloatingWindow", @"window", @"splitWindow",
             @"floatingViewController", @"currentWindow", @"fullscreenWindow",
             @"splitViewController", @"floatingWindowController"];
}
// 扫描【所有类】找响应关闭方法的类，缓存为“浮窗管理器”候选（v1.0.29：不再只认 TOJB*）。
// 实测关闭方法并不在 TOJB* 命名类上，而在某个非 TOJB* 前缀的浮窗管理器单例上。
static void tgk_cacheCloseMgrClasses(void) {
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) { g_closeMgrClasses = nil; return; }
    Class *buf = (Class *)malloc(n * sizeof(Class));
    if (!buf) { g_closeMgrClasses = nil; return; }
    objc_getClassList(buf, n);
    NSMutableArray *arr = [NSMutableArray array];
    for (int i = 0; i < n; i++) {
        Class c = buf[i];
        if (!c || class_isMetaClass(c)) continue;
        if (tgk_bestCloseSel(c)) [arr addObject:c];
    }
    free(buf);
    g_closeMgrClasses = arr;
    tgk_dbg(@"[TGK][wx] cached %lu close-mgr candidate classes", (unsigned long)arr.count);
    for (Class c in arr) tgk_dbg(@"[TGK][wx]   close-mgr-candidate: %s", class_getName(c));
}
// 从缓存的候选类里取“浮窗管理器”单例：优先持有当前分屏窗口 / 归属 wetype / TrollOpen 系类名，最后退化任意。
// 枚举某类的【全部类方法】，找“0 参、返回对象/指针、名字像 getter（shared/default/current/
// manager/controller/float/split/window/troll…）”的类方法，调它取实例，若响应关闭方法则用之。
// 覆盖任意名字的单例访问器（v1.0.31：不再只认固定名字列表），安全（调用类方法、仅检查返回对象）。
static id tgk_findManagerViaClassMethods(Class c) {
    if (!c) return nil;
    Class mc = objc_getMetaClass(class_getName(c));
    if (!mc) return nil;
    NSArray *keys = @[@"shared",@"default",@"current",@"manager",@"controller",
                      @"instance",@"singleton",@"float",@"split",@"window",@"troll",
                      @"mgr",@"get",@"trollopen",@"floating"];
    unsigned n = 0;
    Method *ms = class_copyMethodList(mc, &n);
    for (unsigned i = 0; i < n; i++) {
        Method m = ms[i];
        if (method_getNumberOfArguments(m) != 2) continue;   // 仅 0 参类方法（self+_cmd）
        const char *ret = method_getTypeEncoding(m);
        if (!ret || (ret[0] != '@' && ret[0] != '^')) continue; // 返回对象或指针
        const char *name = sel_getName(method_getName(m));
        NSString *ns = [NSString stringWithUTF8String:name];
        BOOL likeGetter = NO;
        for (NSString *k in keys)
            if ([ns rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) { likeGetter = YES; break; }
        if (!likeGetter) continue;
        @try {
            id inst = ((id (*)(Class, SEL))objc_msgSend)(c, method_getName(m));
            if (inst) {
                SEL cs = tgk_bestCloseSel(object_getClass(inst));
                if (cs && [inst respondsToSelector:cs]) {
                    tgk_dbg(@"[TGK][wx] mgr: class-method %s returned %s (close sel %s)",
                            name, class_getName(object_getClass(inst)), sel_getName(cs));
                    free(ms);
                    return inst;
                }
            }
        } @catch (NSException *e) {}
    }
    free(ms);
    return nil;
}
static id tgk_findTrollOpenCloseManager(void) {
    if (!g_closeMgrClasses || g_closeMgrClasses.count == 0) tgk_cacheCloseMgrClasses(); // 惰性兜底：首次/类未就绪时重扫
    if (!g_closeMgrClasses || g_closeMgrClasses.count == 0) return nil;
    NSArray *acc = tgk_singletonAccessors();
    NSArray *wkeys = tgk_windowBackingKeys();
    id bestLinked = nil, bestWetype = nil, bestTroll = nil, bestAny = nil;
    for (Class c in g_closeMgrClasses) {
        const char *cn = class_getName(c);
        BOOL trollish = cn && (strstr(cn,"Troll")||strstr(cn,"TOJB")||strstr(cn,"Floating")||
                               strstr(cn,"Split")||strstr(cn,"MultiScreen")||strstr(cn,"Window")||strstr(cn,"Swap"));
        Class mc = objc_getMetaClass(cn);
        id inst = nil;
        for (NSString *an in acc) {
            SEL as = NSSelectorFromString(an);
            if (mc && class_respondsToSelector(mc, as)) {
                inst = ((id (*)(Class, SEL))objc_msgSend)(c, as);
                if (inst) break;
            }
        }
        if (!inst) inst = tgk_findManagerViaClassMethods(c);  // 兜底：枚举全部类方法找单例
        if (!inst) continue;
        SEL cs = tgk_bestCloseSel(object_getClass(inst));
        if (!cs || ![inst respondsToSelector:cs]) continue;
        // 持有当前分屏窗口？
        if (g_wxCloseTarget && !bestLinked) {
            for (NSString *k in wkeys) {
                SEL ks = NSSelectorFromString(k);
                if ([inst respondsToSelector:ks]) {
                    id v = ((id (*)(id,SEL))objc_msgSend)(inst, ks);
                    if (v == g_wxCloseTarget) { bestLinked = inst; break; }
                }
            }
        }
        if (!bestWetype && tgk_objBundleIsWetype(inst)) bestWetype = inst;
        if (!bestTroll && trollish) bestTroll = inst;
        if (!bestAny) bestAny = inst;
    }
    if (bestLinked) { tgk_dbg(@"[TGK][wx] mgr: use linked-to-window %s", class_getName(object_getClass(bestLinked))); return bestLinked; }
    if (bestWetype) { tgk_dbg(@"[TGK][wx] mgr: use wetype %s", class_getName(object_getClass(bestWetype))); return bestWetype; }
    // v1.0.37：只关 wetype，绝不回退到 bestTroll/bestAny（它们可能是微信/抖音的浮窗管理器，会误关其它 App 分屏）。
    // 链接到 wetype 窗口或 bundle 属 wetype 时才是 wetype 管理器；否则安全返回 nil，由前面已限定到
    // tgkWxWin(=TOJBClass022) 的 ②/②b 深度/子视图扫描完成关闭。
    tgk_dbg(@"[TGK][wx] mgr: no wetype-linked/wetype manager -> nil (safe; leave other apps' splits alone)");
    return nil;
}

// 保活查找（v1.0.34）：找真正响应 minimizeCurrentFloatingWindow 的浮窗管理器单例。
// 日志已实锤 minimize 不在窗口(TOJBClass022)/子视图(TOJBClass012) 上，而在某浮窗管理器单例上；
// 它收起迷你场景、保 wetype 进程+CPU（等同 TrollOpen 自动消失的保活）。ctor 时缓存的类可能
// 未含 TrollOpen 已加载的类，故这里重新全类扫描筛 minimize 候选，优先持有 wetype 分屏窗口者。
static id tgk_findMinimizeTarget(void) {
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return nil;
    Class *buf = (Class *)malloc(n * sizeof(Class));
    if (!buf) return nil;
    objc_getClassList(buf, n);
    NSMutableArray *minClasses = [NSMutableArray array];
    for (int i = 0; i < n; i++) {
        Class c = buf[i];
        if (!c || class_isMetaClass(c)) continue;
        if (class_respondsToSelector(c, @selector(minimizeCurrentFloatingWindow)))
            [minClasses addObject:c];
    }
    free(buf);
    tgk_dbg(@"[TGK][wx] min-candidates: %lu", (unsigned long)minClasses.count);
    for (Class c in minClasses)
        tgk_dbg(@"[TGK][wx]   min-class: %s", class_getName(c));
    if (minClasses.count == 0) return nil;
    NSArray *acc = tgk_singletonAccessors();
    NSArray *wkeys = tgk_windowBackingKeys();
    id bestLinked = nil, bestWetype = nil, bestAny = nil;
    for (Class c in minClasses) {
        Class mc = objc_getMetaClass(class_getName(c));
        id inst = nil;
        for (NSString *an in acc) {
            SEL as = NSSelectorFromString(an);
            if (mc && class_respondsToSelector(mc, as)) {
                inst = ((id (*)(Class, SEL))objc_msgSend)(c, as);
                if (inst) break;
            }
        }
        if (!inst) inst = tgk_findManagerViaClassMethods(c);
        if (!inst) continue;
        if (![inst respondsToSelector:@selector(minimizeCurrentFloatingWindow)]) continue;
        if (g_wxCloseTarget && !bestLinked) {
            for (NSString *k in wkeys) {
                SEL ks = NSSelectorFromString(k);
                if ([inst respondsToSelector:ks]) {
                    id v = ((id (*)(id,SEL))objc_msgSend)(inst, ks);
                    if (v == g_wxCloseTarget) { bestLinked = inst; break; }
                }
            }
        }
        if (!bestWetype && tgk_objBundleIsWetype(inst)) bestWetype = inst;
        if (!bestAny) bestAny = inst;
    }
    if (bestLinked) { tgk_dbg(@"[TGK][wx] min: use linked %s", class_getName(object_getClass(bestLinked))); return bestLinked; }
    if (bestWetype) { tgk_dbg(@"[TGK][wx] min: use wetype %s", class_getName(object_getClass(bestWetype))); return bestWetype; }
    // v1.0.37：只收起 wetype，绝不回退到 bestAny（可能是其它 App 的浮窗管理器，会误收起）。
    tgk_dbg(@"[TGK][wx] min: no wetype-linked/wetype minimize target -> nil (safe)");
    return nil;
}
// A：调用 TrollOpen 自己的收起方法关掉分屏浮窗（它会把 wetype 干净退后台、进程保留，
//   与全屏 callback 关闭是同一套能用的逻辑）。找不到关闭目标则记详细诊断，绝不杀进程。
// v1.0.37：本函数【只关 wetype(TOJBClass022) 的分屏浮窗】。进入即先用 tgk_pickWetypeSplitWindow 认归属
// （按窗口/rootVC 类名判别），非 wetype（微信/抖音等其它 App 分屏）一律 SKIP，绝不波及。保活优先逻辑不变。
// 三级查找：① 打开时捕获的管理器实例 → ② 全类扫描的浮窗管理器单例 → ③ 窗口→VC 链。
static void tgk_closeWxViaTrollOpen(void) {
    @try {
        BOOL closed = NO;
        // v1.0.35：先认归属，确定本次要关的 wetype 窗口（关闭时刻 bundle 已就绪，判定可靠）。
        UIWindow *tgkWxWin = tgk_pickWetypeSplitWindow();
        g_wxCloseTarget = tgkWxWin;
        // v1.0.33 遥测：记录各候选目标各自响应哪些关闭 selector，确认走保活(minimize)还是兜底(closeWindow)
        if (g_wxOpenSelf) {
            Class co = object_getClass(g_wxOpenSelf);
            tgk_dbg(@"[TGK][wx] tel openSelf=%s minimize=%d closeImm=%d",
                    class_getName(co),
                    class_respondsToSelector(co, @selector(minimizeCurrentFloatingWindow)) ? 1 : 0,
                    class_respondsToSelector(co, @selector(closeWindowWithoutTerminatingProcessImmediately)) ? 1 : 0);
        }
        if (g_wxCloseView) {
            Class cv = object_getClass(g_wxCloseView);
            tgk_dbg(@"[TGK][wx] tel closeView=%s minimize=%d closeImm=%d closeCur=%d",
                    class_getName(cv),
                    class_respondsToSelector(cv, @selector(minimizeCurrentFloatingWindow)) ? 1 : 0,
                    class_respondsToSelector(cv, @selector(closeWindowWithoutTerminatingProcessImmediately)) ? 1 : 0,
                    class_respondsToSelector(cv, @selector(closeCurrentFloatingWindow)) ? 1 : 0);
        }
        if (tgkWxWin) {
            Class cw = object_getClass(tgkWxWin);
            tgk_dbg(@"[TGK][wx] tel targetWindow=%s minimize=%d closeImm=%d",
                    class_getName(cw),
                    class_respondsToSelector(cw, @selector(minimizeCurrentFloatingWindow)) ? 1 : 0,
                    class_respondsToSelector(cw, @selector(closeWindowWithoutTerminatingProcessImmediately)) ? 1 : 0);
        }
        // v1.0.37：wetype-only 关闭闸门——只在关闭时刻确认目标归属 wetype(TOJBClass022)，绝不波及其它 App 的分屏。
        // 触发侧照常记录/调度任意 TOJB 浮窗（v1.0.26：触发时绝不能提前过滤，否则浮窗永关不掉），
        // 这里才是真正"认归属"的地方：按窗口/rootVC 类名判别，wetype=TOJBClass022 才动手。
        // （tgkWxWin / g_wxCloseTarget 已在函数开头声明并赋值）
        // 诊断：打印所有可见 TOJB 浮窗及其 wetype 归属，便于确认过滤正确（其它 App 分屏应 wetype=0）
        for (UIWindow *w in g_wxVisibleTOJB) {
            tgk_dbg(@"[TGK][wx] fire: visible TOJB %s wetype=%d",
                    class_getName(object_getClass(w)), tgk_isWetypeSplitWindow(w) ? 1 : 0);
        }
        // 只在"既无 wetype 窗口、又无 wetype 打开钩捕获的管理器"时才跳过——
        // g_wxOpenSelf 由打开钩(仅 wetype 触发)设置，是可靠的 wetype 信号，即使窗口 bundle 检测失效也要放行，
        // 避免回退 wetype 关闭；而只出现其它 App 分屏时二者皆空，必跳过，绝不波及。
        if (!tgkWxWin && !g_wxOpenSelf) {
            tgk_dbg(@"[TGK][wx] A: no wetype target (window nor captured manager) -> SKIP (leave other apps' splits alone)");
            return;
        }
        // 0. 保活优先（v1.0.34）：找响应 minimizeCurrentFloatingWindow 的浮窗管理器单例，
        //    收起迷你场景→保 wetype 进程+CPU（等同 TrollOpen 自动消失的保活）。minimize 不在
        //    窗口/子视图(TOJBClass012)上，而在管理器单例上；找不到才退回 closeWindow...Immediately 兜底。
        if (!closed) {
            id minT = tgk_findMinimizeTarget();
            if (minT) {
                tgk_tryCloseSel(minT, @selector(minimizeCurrentFloatingWindow));
                tgk_dbg(@"[TGK][wx] A closed %s via MINIMIZE (keep-alive)", class_getName(object_getClass(minT)));
                closed = YES;
            }
        }
        // ① 优先：用打开分屏时动态捕获的 wetype 管理器实例 + 关闭方法
        if (g_wxOpenSelf && g_wxCloseSel && [g_wxOpenSelf respondsToSelector:g_wxCloseSel]) {
            tgk_tryCloseSel(g_wxOpenSelf, g_wxCloseSel);
            tgk_dbg(@"[TGK][wx] A closed %s via captured sel %s (process kept)",
                    class_getName(object_getClass(g_wxOpenSelf)), sel_getName(g_wxCloseSel));
            closed = YES;
        }
        // ①b 优先：打开时捕获的 TOJBClass012 浮窗内容视图（子视图扫描命中），直接关。
        // 仅当捕获它的窗口正是本次要关的 wetype 窗口时才用——否则那是其它 App 的浮窗内容视图，绝不动。
        if (!closed && g_wxCloseView && g_wxTargetWindow == tgkWxWin) {
            SEL cs = tgk_bestCloseSel(object_getClass(g_wxCloseView));
            if (cs && [g_wxCloseView respondsToSelector:cs] && tgk_tryCloseSel(g_wxCloseView, cs)) {
                tgk_dbg(@"[TGK][wx] A closed %s via captured-subview sel %s (process kept)",
                        class_getName(object_getClass(g_wxCloseView)), sel_getName(cs));
                closed = YES;
            }
        }
        // ② 深度搜索：从分屏窗口及其 rootVC 出发，枚举 property/ivar 找“持有关闭方法的
        //    TOJBClass012 实例”（关闭方法不在 window/VC 自身，而在它们属性指向的管理器实例上）。
        if (!closed) {
            __block id deep = nil;
            if (tgkWxWin) {
                deep = tgk_findCloseObjInTree(tgkWxWin, [NSMutableSet set], 0);
                if (!deep && tgkWxWin.rootViewController)
                    deep = tgk_findCloseObjInTree(tgkWxWin.rootViewController, [NSMutableSet set], 0);
                if (!deep && tgkWxWin.windowScene)
                    deep = tgk_findCloseObjInTree(tgkWxWin.windowScene, [NSMutableSet set], 0);
            }
            if (!deep) { // 退化：所有 wetype 归属的 TOJB 浮窗（绝不波及其它 App 分屏）
                enumerateAllWindows(^(UIWindow *w){
                    if (deep) return;
                    if (tgk_isWetypeSplitWindow(w)) {
                        deep = tgk_findCloseObjInTree(w, [NSMutableSet set], 0);
                    }
                });
            }
            if (deep) {
                SEL cs = tgk_bestCloseSel(object_getClass(deep));
                if (cs && tgk_tryCloseSel(deep, cs)) {
                    tgk_dbg(@"[TGK][wx] A closed %s via deep-reach sel %s (process kept)",
                            class_getName(object_getClass(deep)), sel_getName(cs));
                    closed = YES;
                }
            }
        }
        // ②b 子视图扫描：TOJBClass012 是分屏窗口的子视图，旧逻辑漏。优先目标窗口，其次所有非持久 TOJB 浮窗
        if (!closed) {
            __block id closeView = nil;
            if (tgkWxWin) closeView = tgk_findCloseViewInSubviews(tgkWxWin, 0);
            if (!closeView) { // 仅扫 wetype 归属的 TOJB 浮窗，其它 App 分屏一律不动
                enumerateAllWindows(^(UIWindow *w){
                    if (closeView) return;
                    if (tgk_isWetypeSplitWindow(w))
                        closeView = tgk_findCloseViewInSubviews(w, 0);
                });
            }
            if (closeView) {
                SEL cs = tgk_bestCloseSel(object_getClass(closeView));
                if (cs && tgk_tryCloseSel(closeView, cs)) {
                    tgk_dbg(@"[TGK][wx] A closed %s via subview-scan sel %s (process kept)",
                            class_getName(object_getClass(closeView)), sel_getName(cs));
                    closed = YES;
                }
            }
        }
        // ③ 兜底：全类扫描找浮窗管理器单例（优先持有当前窗口/归属 wetype），调其关闭方法
        if (!closed) {
            id mgr = tgk_findTrollOpenCloseManager();
            if (mgr) {
                SEL cs = tgk_bestCloseSel(object_getClass(mgr));
                if (cs && tgk_tryCloseSel(mgr, cs)) {
                    tgk_dbg(@"[TGK][wx] A closed %s via manager sel %s (process kept)",
                            class_getName(object_getClass(mgr)), sel_getName(cs));
                    closed = YES;
                }
            }
        }
        // ③ 最后兜底：沿窗口→VC 链找关闭目标（含 windowScene.delegate / window.delegate）
        if (!closed) {
            id target = tgk_findAnyTrollOpenCloseTarget();
            if (target) {
                SEL cs = tgk_bestCloseSel(object_getClass(target));
                if (cs && tgk_tryCloseSel(target, cs)) {
                    tgk_dbg(@"[TGK][wx] A closed %s via chain sel %s (process kept)",
                            class_getName(object_getClass(target)), sel_getName(cs));
                    closed = YES;
                }
            }
        }
        if (!closed) {
            // 详细诊断：候选管理器类 + 当前分屏窗口的链结构，供下一步精准定位
            tgk_dbg(@"[TGK][wx] A: NO close target found (captured=%@ cachedMgr=%lu)",
                     g_wxOpenSelf ? @"yes" : @"nil",
                     (unsigned long)(g_closeMgrClasses ? g_closeMgrClasses.count : 0));
            if (g_closeMgrClasses) for (Class c in g_closeMgrClasses)
                tgk_dbg(@"[TGK][wx]   diag-mgr: %s", class_getName(c));
            // 无条件：枚举所有可见 TOJB 浮窗，dump property + ivar（含类型编码）树，
            // 直接暴露“哪个属性/ivar 持有响应关闭方法的 TOJB 管理器实例”（裸指针 ivar 也能看到类型）。
            enumerateAllWindows(^(UIWindow *w) {
                const char *cn = class_getName(object_getClass(w));
                if (!cn || !tgk_isTrollOpenWindowClass(cn)) return;
                tgk_dbg(@"[TGK][wx]   diag-win: %s rootVC=%s", cn,
                         w.rootViewController ? class_getName(object_getClass(w.rootViewController)) : "(nil)");
                tgk_diagSubviews(w, 0);   // 暴露子视图树里的 TOJBClass012（带 HAS close sel 标识）
                Class wc = object_getClass(w);
                // property
                unsigned pc = 0;
                objc_property_t *props = class_copyPropertyList(wc, &pc);
                for (unsigned i = 0; i < pc; i++) {
                    const char *pn = property_getName(props[i]);
                    @try {
                        id v = [w valueForKey:[NSString stringWithUTF8String:pn]];
                        const char *vn = v ? class_getName(object_getClass(v)) : "(nil)";
                        SEL vcs = v ? tgk_bestCloseSel(object_getClass(v)) : NULL;
                        tgk_dbg(@"[TGK][wx]   diag-prop(%s): %s -> %s %s", cn, pn, vn, vcs ? "(HAS close sel!)" : "");
                    } @catch (NSException *e) {}
                }
                free(props);
                // ivar（含类型编码，定位裸指针 ivar）
                unsigned ic = 0;
                Ivar *ivs = class_copyIvarList(wc, &ic);
                for (unsigned i = 0; i < ic; i++) {
                    Ivar iv = ivs[i];
                    const char *tn = ivar_getTypeEncoding(iv);
                    @try {
                        id v = object_getIvar(w, iv);
                        const char *vn = v ? class_getName(object_getClass(v)) : "(nil)";
                        SEL vcs = v ? tgk_bestCloseSel(object_getClass(v)) : NULL;
                        tgk_dbg(@"[TGK][wx]   diag-ivar(%s): %s (type=%s) -> %s %s",
                                 cn, ivar_getName(iv), tn ? tn : "?", vn, vcs ? "(HAS close sel!)" : "");
                    } @catch (NSException *e) {}
                }
                free(ivs);
                // 也查 rootVC 的 property/ivar
                id rvc = w.rootViewController;
                if (rvc) {
                    Class rc = object_getClass(rvc);
                    unsigned rpc = 0;
                    objc_property_t *rprops = class_copyPropertyList(rc, &rpc);
                    for (unsigned i = 0; i < rpc; i++) {
                        const char *pn = property_getName(rprops[i]);
                        @try {
                            id v = [rvc valueForKey:[NSString stringWithUTF8String:pn]];
                            const char *vn = v ? class_getName(object_getClass(v)) : "(nil)";
                            SEL vcs = v ? tgk_bestCloseSel(object_getClass(v)) : NULL;
                            tgk_dbg(@"[TGK][wx]   diag-prop(%s): %s -> %s %s", class_getName(rc), pn, vn, vcs ? "(HAS close sel!)" : "");
                        } @catch (NSException *e) {}
                    }
                    free(rprops);
                    unsigned ric = 0;
                    Ivar *rivs = class_copyIvarList(rc, &ric);
                    for (unsigned i = 0; i < ric; i++) {
                        Ivar iv = rivs[i];
                        const char *tn = ivar_getTypeEncoding(iv);
                        @try {
                            id v = object_getIvar(rvc, iv);
                            const char *vn = v ? class_getName(object_getClass(v)) : "(nil)";
                            SEL vcs = v ? tgk_bestCloseSel(object_getClass(v)) : NULL;
                            tgk_dbg(@"[TGK][wx]   diag-ivar(%s): %s (type=%s) -> %s %s",
                                     class_getName(rc), ivar_getName(iv), tn ? tn : "?", vn, vcs ? "(HAS close sel!)" : "");
                        } @catch (NSException *e) {}
                    }
                    free(rivs);
                }
            });
            // 关键类的全部方法名（类方法 + 实例方法），找单例访问器 / 关闭方法真实签名
            for (NSString *cls in @[@"TOJBClass012", @"TOJBClass022", @"TOJBClass023"]) {
                Class c = objc_getClass([cls UTF8String]);
                if (!c) { tgk_dbg(@"[TGK][wx]   diag: class %@ not found", cls); continue; }
                Class mc = objc_getMetaClass([cls UTF8String]);
                unsigned cm = 0; Method *cms = class_copyMethodList(mc, &cm);
                NSMutableString *cnm = [NSMutableString stringWithString:@""];
                for (unsigned i = 0; i < cm; i++) [cnm appendFormat:@" +%s", sel_getName(method_getName(cms[i]))];
                free(cms);
                tgk_dbg(@"[TGK][wx]   diag-%@ classMethods:%@", cls, cnm);
                unsigned im = 0; Method *ims = class_copyMethodList(c, &im);
                NSMutableString *inm = [NSMutableString stringWithString:@""];
                for (unsigned i = 0; i < im; i++) [inm appendFormat:@" -%s", sel_getName(method_getName(ims[i]))];
                free(ims);
                tgk_dbg(@"[TGK][wx]   diag-%@ instMethods:%@", cls, inm);
            }
            if (!g_wxCloseTarget) tgk_dbg(@"[TGK][wx]   diag: g_wxCloseTarget is nil at fire time");
        }
        // 注意：这里【不再】把 wetype 退后台！退后台会让 iOS 挂起 wetype→CPU 停→下次语音冷启动重弹分屏。
        // 保活目标 = 让 wetype 的迷你场景保持活跃（CPU 持续），正是 TrollOpen 自动消失的行为。
    } @catch (NSException *e) {
        tgk_dbg(@"[TGK][wx] A exception %s (no kill)", [[e description] UTF8String]);
    }
}

// B / 双保险：把微信输入法主程序干净退后台（保留进程，绝不杀）。
// 优先靠 TrollOpen 自己的收起已处理；这里补一刀可用的后台化方式并打日志以定位 iOS16 可用 API。
static void tgk_wxBackgroundWetype(void) {
    @try {
        Class C = %c(SBApplicationController);   // 运行时取类，无链接依赖
        if (!C) { tgk_dbg(@"[TGK][wx] bg: no SBApplicationController"); return; }
        id ctrl = ((id (*)(Class, SEL))objc_msgSend)(C, @selector(sharedInstance));
        if (!ctrl) { tgk_dbg(@"[TGK][wx] bg: no controller instance"); return; }
        id app = ((id (*)(id, SEL, id))objc_msgSend)(ctrl,
                                                      @selector(applicationWithBundleIdentifier:),
                                                      kWxBundle);
        if (!app) { tgk_dbg(@"[TGK][wx] bg: no SBApplication %s", [kWxBundle UTF8String]); return; }
        // 仅当 wetype 当前确为前台时才主动退后台；已后台则跳过，避免重复操作干扰。
        if ([app respondsToSelector:@selector(isForeground)]) {
            BOOL fg = ((BOOL (*)(id, SEL))objc_msgSend)(app, @selector(isForeground));
            if (!fg) { tgk_dbg(@"[TGK][wx] bg: wetype already backgrounded, skip"); return; }
        }
        // 候选①：老系统 suspend
        if ([app respondsToSelector:@selector(suspend)]) {
            ((void (*)(id, SEL))objc_msgSend)(app, @selector(suspend));
            tgk_dbg(@"[TGK][wx] bg: suspend ok (process kept)");
            return;
        }
        // 候选②：deactivate（部分 iOS 版本无参形式）
        if ([app respondsToSelector:@selector(deactivate)]) {
            ((void (*)(id, SEL))objc_msgSend)(app, @selector(deactivate));
            tgk_dbg(@"[TGK][wx] bg: deactivate ok (process kept)");
            return;
        }
        // 候选③：SBMainWorkspace 退前台 App（iOS16 常见可用路径）
        Class W = %c(SBMainWorkspace);
        if (W) {
            id ws = ((id (*)(Class, SEL))objc_msgSend)(W, @selector(sharedInstance));
            if (ws && [ws respondsToSelector:@selector(deactivateApplication:)]) {
                ((void (*)(id, SEL, id))objc_msgSend)(ws, @selector(deactivateApplication:), app);
                tgk_dbg(@"[TGK][wx] bg: SBMainWorkspace.deactivateApplication ok (process kept)");
                return;
            }
        }
        tgk_dbg(@"[TGK][wx] bg: NO available background method (iOS16 suspend missing) -> wetype may stay foreground");
    } @catch (NSException *e) {
        tgk_dbg(@"[TGK][wx] bg exception %s (no kill)", [[e description] UTF8String]);
    }
}

// ===================== 运行时定位并勾住 TrollOpen“打开全屏/分屏”的方法 =====================
// 这是最确定的触发信号：无论分屏最终是“wetype 前台 App”还是“TOJB 浮窗”，
// 用户点开全屏的那一下一定会调到 TrollOpen 的这几个方法。直接 hook 它们，命中即调度关闭。
// 用 method_exchangeImplementations（swizzle）保原方法，绝不丢原行为、不崩。
static void tgk_wxOpenRepl0(id self, SEL _cmd);
static void tgk_wxOpenRepl1(id self, SEL _cmd, id a);

static SEL tgk_wxOrigSel(SEL _cmd) {
    return NSSelectorFromString([NSString stringWithFormat:@"tgk_orig_%@", NSStringFromSelector(_cmd)]);
}
// 打开分屏的那一下，self 即打开管理器（如 TOJBClass012 实例，或类方法下的单例）。
// 它的类上才有真正的“关闭”方法（closeWindowWithoutTerminatingProcessImmediately /
// minimizeCurrentFloatingWindow / closeCurrentFloatingWindow 等，来自 TrollOpenJB.dylib 字符串提取）。
// 用精确已知 selector 列表按“保进程”优先级匹配，绝不再靠关键词扫（关键词会误中 setCloseButton: 等）。
// 若打开入口是类方法（self 是类），则尝试用单例访问器取真实实例再缓存。
static void tgk_wxCaptureClose(id self) {
    if (!self) return;
    id target = self;
    if (class_isMetaClass(object_getClass(self))) {
        // self 是类（类方法打开路径），尝试取单例实例
        Class c = (Class)self;
        NSArray *acc = @[@"sharedInstance", @"defaultManager", @"sharedManager",
                         @"sharedFloatingManager", @"defaultFloatingManager", @"currentFloatingManager",
                         @"sharedFloatingWindowManager", @"floatingWindowManager", @"manager",
                         @"sharedFloatingController", @"defaultFloatingController", @"sharedController",
                         @"defaultController", @"mainFloatingController", @"sharedFloatingWindowController",
                         @"sharedFloatingWindow", @"defaultFloatingWindow", @"floatingController"];
        for (NSString *an in acc) {
            SEL as = NSSelectorFromString(an);
            if (class_respondsToSelector(c, as)) {
                id inst = ((id (*)(Class, SEL))objc_msgSend)(c, as);
                if (inst) { target = inst; break; }
            }
        }
    }
    g_wxOpenSelf = target;
    SEL cs = tgk_bestCloseSel(object_getClass(target));
    if (cs) {
        g_wxCloseSel = cs;
        tgk_dbg(@"[TGK][wx] captured close sel=%s on %s", sel_getName(cs), class_getName(object_getClass(target)));
    } else {
        g_wxCloseSel = NULL;
        tgk_dbg(@"[TGK][wx] no close sel on %s (will rely on manager-scan fallback)",
                class_getName(object_getClass(target)));
    }
}

// 打开分屏时统一处理：先调原方法（让 TrollOpen 正常打开），再（仅 wetype）捕获管理器并调度关闭。
static void tgk_wxOnOpen(id self, id a) {
    // a = 第一个参数；toj_showWithBundleID:skipOnlineLimitClose: 的首参即 bundle id，
    // 据此精准只接管微信输入法，绝不误关其它 App 的分屏浮窗。
    BOOL confirmedWetype = (a && [a isKindOfClass:[NSString class]] && [a isEqualToString:kWxBundle]);
    if (!confirmedWetype) {
        tgk_dbg(@"[TGK][wx] TRIGGER=open %s arg=%s (not wetype, skip)",
                class_getName(object_getClass(self)),
                (a && [a isKindOfClass:[NSString class]]) ? [a UTF8String] : "?");
        return;
    }
    tgk_wxCaptureClose(self);   // 抓住打开管理器实例 + 动态找出它的关闭方法
    tgk_scheduleWxClose();
    tgk_dbg(@"[TGK][wx] TRIGGER=open %s -> schedule (wetype)", class_getName(object_getClass(self)));
}
static void tgk_wxOpenRepl0(id self, SEL _cmd)                { SEL o=tgk_wxOrigSel(_cmd); ((void(*)(id,SEL))objc_msgSend)(self,o); tgk_wxOnOpen(self, nil); }
static void tgk_wxOpenRepl1(id self, SEL _cmd, id a)         { SEL o=tgk_wxOrigSel(_cmd); ((void(*)(id,SEL,id))objc_msgSend)(self,o,a); tgk_wxOnOpen(self, a); }
static void tgk_wxOpenRepl2(id self, SEL _cmd, id a, BOOL b) { SEL o=tgk_wxOrigSel(_cmd); ((void(*)(id,SEL,id,BOOL))objc_msgSend)(self,o,a,b); tgk_wxOnOpen(self, a); }

// 对某个类把 sel 换成我们的 repl（原方法保留在 tgk_orig_<sel> 下）。
// 按参数个数选 repl（0/1/2 参），避免多参方法（如 toj_showWithBundleID:skipOnlineLimitClose: 两个参数）
// 因参数不匹配而调错原方法。
static void tgk_swizzleOpen(Class cls, SEL sel) {
    if (!cls || !sel || class_isMetaClass(cls)) return;
    if (!class_respondsToSelector(cls, sel)) return;
    SEL origSel = tgk_wxOrigSel(sel);
    if (class_respondsToSelector(cls, origSel)) return;  // 已 swizzle，跳过
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    unsigned nargs = method_getNumberOfArguments(m);
    IMP repl = NULL;
    if (nargs == 2)      repl = (IMP)tgk_wxOpenRepl0;
    else if (nargs == 3) repl = (IMP)tgk_wxOpenRepl1;
    else if (nargs == 4) repl = (IMP)tgk_wxOpenRepl2;
    else return;  // 参数过多，跳过避免签名不匹配
    const char *types = method_getTypeEncoding(m);
    if (!class_addMethod(cls, origSel, repl, types)) return;   // origSel 暂存 repl IMP
    Method mOrig = class_getInstanceMethod(cls, origSel);
    method_exchangeImplementations(m, mOrig);                  // 交换：sel→repl，origSel→原IMP
}
// 同时尝试实例方法 + 类方法（类方法在 meta-class 上），确保打开入口无论实例还是类方法都能钩住。
static void tgk_hookOpenSelOn(Class cls, SEL sel) {
    if (class_respondsToSelector(cls, sel)) tgk_swizzleOpen(cls, sel);
    Class meta = objc_getMetaClass(class_getName(cls));
    if (meta && class_respondsToSelector(meta, sel)) tgk_swizzleOpen(meta, sel);
}

// 扫描 TrollOpen 混淆类（类名含 TOJB），勾住其“打开分屏/全屏”方法。
// 关键修正（v1.0.26）：语音分屏走 toj_showWithBundleID:skipOnlineLimitClose: 这条入口，
// 此前钩的 performMultiScreenSwapToFullscreen / handleKeyboardFullscreenButtonTap: 是另一条路径，
// 语音浮窗从未命中（日志 TRIGGER=openFullscreen 从不出现）。
static void tgk_hookTrollOpenOpen(void) {
    NSArray *openSels = @[
        @"toj_showWithBundleID:skipOnlineLimitClose:",   // 语音分屏主入口（首参=bundle id）
        @"showWithBundleIDForMultiScreenSwap:",
        @"handleKeyboardFullscreenButtonTap:",
        @"handleSplitOpenButtonTap:",
        @"performMultiScreenSwapToFullscreen",
        @"openInSplit:"
    ];
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *buf = (Class*)malloc(n * sizeof(Class));
    if (!buf) return;
    objc_getClassList(buf, n);
    int hooked = 0;
    for (int i = 0; i < n; i++) {
        Class c = buf[i];
        if (!c || class_isMetaClass(c)) continue;
        const char *nm = class_getName(c);
        if (!nm || !strstr(nm, "TOJB")) continue;   // 只扫 TrollOpen 混淆类，快且安全
        for (NSString *s in openSels) {
            SEL sel = NSSelectorFromString(s);
            if (class_respondsToSelector(c, sel)) {
                tgk_hookOpenSelOn(c, sel);
                hooked++;
                tgk_dbg(@"[TGK][wx] hooked open %s %s", nm, [s UTF8String]);
            }
        }
    }
    // toj_showWithBundleID:skipOnlineLimitClose: 未必在 TOJB 命名的类上（可能在其它 TrollOpen 类）。
    // 单独对“所有类”扫描这一条，确保语音分屏的真实打开入口被钩住（实测只扫 TOJB* 会漏掉）。
    SEL tojSel = NSSelectorFromString(@"toj_showWithBundleID:skipOnlineLimitClose:");
    {
        int n2 = objc_getClassList(NULL, 0);
        if (n2 > 0) {
            Class *b2 = (Class *)malloc(n2 * sizeof(Class));
            if (b2) {
                objc_getClassList(b2, n2);
                for (int i = 0; i < n2; i++) {
                    Class c = b2[i];
                    if (!c || class_isMetaClass(c)) continue;
                    if (class_respondsToSelector(c, tojSel)) {
                        tgk_hookOpenSelOn(c, tojSel);
                        hooked++;
                        tgk_dbg(@"[TGK][wx] hooked open(ALL) %s toj_showWithBundleID:", class_getName(c));
                    }
                }
                free(b2);
            }
        }
    }
    free(buf);
    tgk_dbg(@"[TGK][wx] open-hook scan done, hooked=%d", hooked);
}

// 版本切换时自动清空上一版日志（满足“推送下一版清上一版日志”的要求）：
// 若日志首行不含当前版本号，说明是旧版残留，先截断再写新日志。
static void tgk_maybeTruncateLog(const char *ver) {
    NSString *path = @"/var/mobile/Library/tgk_debug.log";
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) return;
    NSData *head = [NSData dataWithContentsOfFile:path options:NSDataReadingUncached error:nil];
    if (!head || head.length == 0) return;
    NSUInteger len = MIN((NSUInteger)head.length, (NSUInteger)256);
    NSString *s = [[NSString alloc] initWithData:[head subdataWithRange:NSMakeRange(0, len)]
                                         encoding:NSUTF8StringEncoding];
    if (s.length && ![s containsString:[NSString stringWithUTF8String:ver]]) {
        [@"" writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil];
        NSLog(@"[TGK] log truncated for new version %s", ver);
    }
}

%ctor {
    tgk_maybeTruncateLog("v1.0.38");   // 先清上一版日志（若版本变更）
    g_managedGestures = [NSHashTable weakObjectsHashTable];
    // 分屏触发器跟踪表（窗口触发器②用）：先建空表，避免钩子里访问 nil
    g_wxPersistentTOJB = [NSHashTable weakObjectsHashTable];
    g_wxVisibleTOJB    = [NSHashTable weakObjectsHashTable];
    tgk_dbg(@"[TGK] ctor loaded v1.0.38");
    reloadSettings();
    // 保险：浮窗可能在 tweak 加载后才出现，延迟再回扫一次；同时在此快照"加载时已可见的
    // TOJB 窗口"（常驻控制窗）并开启窗口触发器，避免把常驻控制窗当成新建分屏误关。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        reloadSettings();
        tgk_hookTrollOpenOpen();   // 运行时勾住 TrollOpen 打开全屏的方法（主触发）
        tgk_cacheCloseMgrClasses(); // 全类扫描缓存“浮窗管理器”候选类（关闭方法不在 TOJB* 类上）
        enumerateAllWindows(^(UIWindow *w) {
            const char *cn = class_getName(object_getClass(w));
            if (cn && tgk_isTrollOpenWindowClass(cn)) [g_wxPersistentTOJB addObject:w];
        });
        g_wxWindowTriggerReady = YES;
        tgk_dbg(@"[TGK][wx] window trigger armed; persistent TOJB snapshots=%lu",
                (unsigned long)g_wxPersistentTOJB.count);
    });
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        (CFNotificationCallback)reloadSettings,
        (__bridge CFStringRef)kSettingsChanged, NULL,
        CFNotificationSuspensionBehaviorCoalesce);
}

/*
 * 行为：
 *  - 开关开（默认开）时：
 *    · 已存在的命中手势（含常驻、tweak 加载前加好的）→ 拨开关/启动时主动遍历全窗口树置 enabled=NO。
 *    · 新创建的手势（浮窗重建）→ 在 addGestureRecognizer: 里直接拦截（return，不 %orig）。
 *  - 开关关时：恢复我们置过的手势。
 *  只动 UIPan(拖动)/UITap(点按)，其中区域截图手势(action 含 TouchBlocker/Screenshot 等) 不放行；
 *  不拦“系统手势层”上的手势（TrollOpen 的边缘唤出手势 TOJBClass041 挂在那里），唤出照常。
 *  识别“属于 TrollOpen”：手势的 target 回调类是 TOJB/Troll。
 */
%hook UIView
- (void)addGestureRecognizer:(UIGestureRecognizer *)gr {
    BOOL blocked = NO;
    if ((g_disableDrag && isTrollMovePanToBlock(gr, self)) ||
        (g_disableTap  && isTrollTapToBlock(gr, self))) {
        blocked = YES;
    }
    // 诊断：记录【所有】动态添加手势的视图层级 + target 类（不限 TOJB），用于精准区分
    // “浮窗移动” vs “滑开截图” 这两个同是 UIPan 的手势
    {
        UIWindow *win = [self window];
        const char *wn = win ? class_getName(object_getClass(win)) : "(no-window)";
        tgk_dbg(@"[TGK][hook] gr=%s blk=%d view=%s chain=%s targets=%s win=%s",
                class_getName(object_getClass(gr)), blocked,
                class_getName(object_getClass(self)),
                [tgk_viewChain(self) UTF8String],
                [tgk_targetClassNames(gr) UTF8String], wn);
    }
    if (blocked) return; // 直接拦掉这个手势（覆盖浮窗重建场景）
    %orig;
}
%end

/*
 * 微信输入法（com.tencent.wetype）分屏自动关闭 —— 触发器②（激活，兜底）。
 * iOS16 上 App 前后台状态走 SBApplicationProcessState，老的 setActivated: 多半不被调用，
 * 故把常见候选 setter 全钩上（不存在的方法 Logos 静默不挂、不崩），任一命中即处理：
 *   - wetype 变前台/激活：调度一次延迟关闭（3s 内再次激活则重设计时）
 *   - wetype 变后台/失活：取消待触发的关闭
 * 主触发器是下方的 UIWindow 出现钩（见 trigger ① 注释），本钩仅作兜底。
 */
static void tgk_wxAppActivation(NSString *bid, BOOL active) {
    if (bid && [bid isEqualToString:kWxBundle]) {
        if (active) {
            tgk_dbg(@"[TGK][wx] trigger=activation %@ active -> schedule", bid);
            tgk_scheduleWxClose();
        } else {
            tgk_dbg(@"[TGK][wx] trigger=activation %@ inactive -> cancel", bid);
            tgk_cancelWxClose();
        }
    }
}

// 从 SBApplicationProcessState 取 foreground 标志（iOS16 真实入口）。
// 不同版本可能是 -isForeground 或 -foreground，按 respondsToSelector 兜底。
static BOOL tgk_wxProcessStateForeground(id state) {
    if (!state) return NO;
    SEL fg = @selector(isForeground);
    if ([state respondsToSelector:fg])
        return ((BOOL (*)(id,SEL))objc_msgSend)(state, fg);
    SEL fgc = @selector(foreground);
    if ([state respondsToSelector:fgc])
        return ((BOOL (*)(id,SEL))objc_msgSend)(state, fgc);
    return NO;
}

/*
 * 触发器①（窗口出现，主）的核心判定，供 setHidden:/makeKeyAndVisible 两条路径共用。
 * 一个"新建的、非截图类的 TOJB 浮动窗"变可见 = TrollOpen 把分屏画出来了：
 *   记录该具体窗口(g_wxTargetWindow)并调度 3s 关闭；变隐藏则取消。
 *   - 常驻控制窗在加载时快照进 g_wxPersistentTOJB，排除误伤；
 *   - 截图/裁剪类浮窗按类名排除，绝不误伤区域截图；
 *   - g_wxWindowTriggerReady 在加载 2s 快照完成后才置 YES，避免加载早期误触发。
 */
static void tgk_wxWindowBecameVisible(UIWindow *w) {
    if (!g_wxWindowTriggerReady) return;
    const char *cn = class_getName(object_getClass(w));
    if (cn && tgk_isTrollOpenWindowClass(cn) &&
        ![g_wxPersistentTOJB containsObject:w] && !isRegionScreenshotWindowClass(cn)) {
        // 注意：bundle 过滤放到"关闭时"（路径②按 splitBundleID 找归属 wetype 的管理器单例，
        // 路径①用打开钩捕获的 wetype 管理器），触发器侧不再因拿不到 bundle 而放弃调度——
        // 否则浮窗永远关不掉（实测 v1.0.26 就因这里跳过导致 fire close 从不触发）。
        // 这里仅记录 wetype 归属判定结果用于诊断（判别主键=窗口类名 TOJBClass022，见 tgk_isWetypeSplitWindow）。
        BOOL wetypeWin = tgk_isWetypeSplitWindow(w);
        [g_wxVisibleTOJB addObject:w];
        g_wxTargetWindow = w;   // 记录具体分屏窗口，供精准关闭
        g_wxCloseView = tgk_findCloseViewInSubviews(w, 0);  // 同时捕获子视图里的 TOJBClass012 关闭目标
        tgk_dbg(@"[TGK][wx] trigger=window shown %s (wetype=%d) -> schedule", cn, wetypeWin);
        tgk_scheduleWxClose();
    }
}
static void tgk_wxWindowBecameHidden(UIWindow *w) {
    if (!g_wxWindowTriggerReady) return;
    if ([g_wxVisibleTOJB containsObject:w]) {
        [g_wxVisibleTOJB removeObject:w];
        const char *cn = class_getName(object_getClass(w));
        if (g_wxTargetWindow == w) g_wxTargetWindow = nil;
        tgk_dbg(@"[TGK][wx] trigger=window hidden %s -> cancel", cn);
        tgk_cancelWxClose();
    }
}

%hook SBApplication
- (void)setActivated:(BOOL)arg1 {
    tgk_wxAppActivation([self bundleIdentifier], arg1);
    %orig;
}
- (void)_setActivated:(BOOL)arg1 {
    tgk_wxAppActivation([self bundleIdentifier], arg1);
    %orig;
}
- (void)setForeground:(BOOL)arg1 {
    tgk_wxAppActivation([self bundleIdentifier], arg1);
    %orig;
}
- (void)_setForeground:(BOOL)arg1 {
    tgk_wxAppActivation([self bundleIdentifier], arg1);
    %orig;
}
// iOS16 真实前台入口：suspended→activate 走这里，setActivated:/setForeground: 不一定被调用。
// wetype 主程序被 launch 成前台全屏场景时，processState 变 foreground → 调度关闭。
- (void)setProcessState:(id)arg1 {
    NSString *bid = [self bundleIdentifier];
    if (bid && [bid isEqualToString:kWxBundle]) {
        BOOL fg = tgk_wxProcessStateForeground(arg1);
        tgk_dbg(@"[TGK][wx] trigger=processState %@ fg=%d", bid, fg);
        tgk_wxAppActivation(bid, fg);
    }
    %orig;
}
%end

// 兜底信号：前台 App 切换（高层、跨版本稳定）。wetype 成为最前台 App → 调度关闭；
// 失去最前台 → 取消。与上面 setProcessState 互补，任一命中即可。方法不存在时 Logos 静默跳过。
%hook SBMainWorkspace
- (void)application:(id)arg1 didChangeFrontmostAppFrom:(id)from to:(id)to {
    NSString *bidTo = [to bundleIdentifier];
    if (bidTo && [bidTo isEqualToString:kWxBundle]) {
        tgk_dbg(@"[TGK][wx] trigger=frontmost to=%@ -> schedule", bidTo);
        tgk_wxAppActivation(bidTo, YES);
    }
    NSString *bidFrom = [from bundleIdentifier];
    if (bidFrom && [bidFrom isEqualToString:kWxBundle]) {
        tgk_dbg(@"[TGK][wx] trigger=frontmost from=%@ -> cancel", bidFrom);
        tgk_wxAppActivation(bidFrom, NO);
    }
    %orig;
}
%end

/*
 * 微信输入法分屏自动关闭 —— 触发器①（窗口出现，主）。
 * 直接检测 TrollOpen 把分屏画出来的瞬间：SpringBoard 里 TrollOpen 的浮动窗是类名含 TOJB 的
 * UIWindow。分屏浮窗可能经由 setHidden:NO 或 makeKeyAndVisible 显示，两条路径都钩，避免漏掉。
 * 这条完全绕过 SBApplication，无论 wetype 主程序是否"激活"都能命中分屏。
 */
%hook UIWindow
- (void)setHidden:(BOOL)arg1 {
    if (!arg1) tgk_wxWindowBecameVisible(self);
    else       tgk_wxWindowBecameHidden(self);
    %orig;
}
- (void)makeKeyAndVisible {
    tgk_wxWindowBecameVisible(self);
    %orig;
}
%end
