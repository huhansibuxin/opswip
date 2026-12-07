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
// v1.2.0：分屏浮窗默认位置改左上角（默认开）
static NSString *const kSplitTopLeftKey = @"splitDefaultTopLeft";
// v1.2.0：分屏位置诊断日志（默认关；写入 /var/mobile/TrollOpenJB/TGK_split.log）
static NSString *const kSplitDebugKey   = @"splitTopLeftDebugLog";
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static BOOL g_disableDrag = NO;
static BOOL g_disableTap  = NO;
// 缓存开关值：只在 reloadSettings（启动 + 设置变更通知）时刷新，
// 点击路径上零 CFPreferences 查询 → 零 XPC/零主线程开销。
static BOOL g_legacyShrink = YES;
// 长截图红点开关缓存：长截图期间每张图都会走到，查 CFPreferences 就是每张一次 XPC
static BOOL g_snapVision = YES;

// v1.2.0：分屏默认左上角（缓存开关；setFrame 高频路径上只做一次 BOOL 判断）
static BOOL g_splitTopLeft = YES;
// v1.2.0：分屏位置诊断日志（默认关；只在命中时写盘，非高频）
static BOOL g_splitDebug   = NO;

// 左上角落点：屏幕左上留 12pt 边距，顶部避开状态栏（iPhone 14 Pro Max 安全区 59pt）
static const CGFloat kSplitLeftInset = 12.0;
static const CGFloat kSplitTopInset  = 59.0;
// 屏幕物理宽度缓存（setFrame 高频路径上不做 UIScreen 消息发送）
static CGFloat g_splitScreenW = 0;
// 已校正次数上限（防止 TrollOpen 重排把我们拉回中间时反复纠正）
static const NSUInteger kSplitFixMax = 3;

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

// ====================================================================
// v1.2.0 分屏浮窗默认位置：居中 → 左上角（尺寸完全不动，只平移 center）
// --------------------------------------------------------------------
// 背景（实测 + 逆向坐实）：
//   TrollOpenJB 2.0.1 的浮窗窗口本身是整屏 430x932，视觉上的「小窗」是
//   TOJB 前缀的容器视图（历史日志：wetype=TOJBClass022 / 微信=TOJBClass015
//   / 抖音=TOJBW0）。首次打开的 app 没有 layout 记录 → 走默认布局 = 居中；
//   拖过一次后记录进 UserDefaults(TOJBFloatingWindowLayoutsV2) → 下次复原。
//   配置项里只有尺寸/缩放/圆角，没有任何位置键 ⇒ 改不了，只能 tweak。
//
// 做法：hook UIView -setFrame:，命中「TOJB 容器视图 + 小窗尺寸 + 水平居中」
//   时只平移 center 到左上角（12, 59），不碰 bounds/size/transform。
//   为什么改 center 不改 frame：带 transform 的视图设 frame 会反算 bounds，
//   会把 TrollOpen 的 0.65 缩放弄坏；改 center 只平移，零副作用。
//   ＊只在「水平居中」时动手 ⇒ 用户手动拖到别处的位置不会被抢回来。
//   ＊每实例最多纠正 3 次 ⇒ TrollOpen 重排拉回中间时能再掰回来，又不会死循环。
//   ＊默认开；设置页可关。诊断日志默认关，命中时写
//   /var/mobile/Documents/TGK_split.log（SSH 读加 /rootfs/private 前缀）。
static char kSplitFixCountKey;

static NSString *g_splitLogPath = nil;

static void tgk_splitLog(NSString *line) {
    if (!g_splitDebug) return;
    // 首行时确定可写路径（Documents 优先，SpringBoard 沙盒不允许则退到 Library/SpringBoard）
    if (!g_splitLogPath) {
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *p in @[@"/var/mobile/Documents/TGK_split.log",
                              @"/var/mobile/Library/SpringBoard/TGK_split.log"]) {
            if (![fm fileExistsAtPath:p]) {
                [[NSData data] writeToFile:p atomically:NO];
            }
            if ([fm isWritableFileAtPath:p]) { g_splitLogPath = p; break; }
        }
        if (!g_splitLogPath) return;   // 两处都不可写：静默放弃，不刷屏
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:g_splitLogPath];
    if (!fh) return;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:[[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    } @catch (NSException *e) {}
}

// ====================================================================
// v1.2.1 诊断探针：定位「居中」到底由谁决定（window frame / center / transform）
// 只在诊断版打开（TGK_SPLIT_PROBE=1），去重 + 上限 400 行，避免刷爆日志
// ====================================================================
#define TGK_SPLIT_PROBE 1
static NSMutableSet  *g_probeKeys  = nil;
static NSUInteger     g_probeLines = 0;
static BOOL           g_probeDumped = NO;
static const NSUInteger kProbeMaxLines = 400;

static void tgk_probeLog(NSString *key, NSString *line) {
#if TGK_SPLIT_PROBE
    if (!g_splitDebug) return;
    if (g_probeLines >= kProbeMaxLines) return;
    if (!g_probeKeys) g_probeKeys = [NSMutableSet new];
    if (key) {
        if ([g_probeKeys containsObject:key]) return;
        [g_probeKeys addObject:key];
    }
    g_probeLines++;
    tgk_splitLog(line);
#endif
}

// 从小窗向上打 8 层视图链：类名 / frame / center / bounds / transform
static void tgk_probeChain(UIView *v, const char *tag) {
    NSMutableString *s = [NSMutableString stringWithFormat:@"[chain:%s] 视图链（自下向上）", tag];
    UIView *cur = v;
    for (int i = 0; i < 8 && cur; i++) {
        CGRect f = cur.frame;
        CGAffineTransform t = cur.transform;
        BOOL isWin = [cur isKindOfClass:[UIWindow class]];
        [s appendFormat:@"\n  %d %s%s f=(%.0f,%.0f,%.0f,%.0f) c=(%.0f,%.0f) b=(%.0f,%.0f) sx=%.3f%@",
            i, class_getName(object_getClass(cur)), isWin ? "(WIN)" : "",
            f.origin.x, f.origin.y, f.size.width, f.size.height,
            cur.center.x, cur.center.y,
            cur.bounds.size.width, cur.bounds.size.height, t.a,
            cur.hidden ? @" HIDDEN" : @""];
        cur = cur.superview;
    }
    tgk_splitLog(s);
}

// 探针快判：只看类名前缀，不遍历父类链（setCenter/setTransform 在 SpringBoard 里调用极频繁）
static inline BOOL tgk_isTOJB(UIView *v) {
    const char *n = class_getName(object_getClass(v));
    return n && strncmp(n, "TOJB", 4) == 0;
}

// 屏宽懒取：只有真的走到 setFrame/center 判定时才问 UIKit（此时 App 已完全就绪）。
// 非主线程一律返回兜底值，绝不跨线程碰 UIScreen。
static CGFloat tgk_screenWidth(void) {
    if (g_splitScreenW > 0) return g_splitScreenW;
    if ([NSThread isMainThread]) {
        CGFloat w = [UIScreen mainScreen].bounds.size.width;
        if (w > 0) { g_splitScreenW = w; return w; }
    }
    return 430.0;
}

// 命中判定 + 目标 frame 输出；返回 YES 表示这一帧要校正
static BOOL tgk_splitFixFrame(UIView *v, CGRect f, CGRect *outFrame) {
    if (!g_splitTopLeft || !v) return NO;

    // 快路径：先按类名首 4 字符过滤（TOJB 前缀），不中再走父类链
    Class c = object_getClass(v);
    const char *cn = c ? class_getName(c) : NULL;
    if (!cn || strncmp(cn, "TOJB", 4) != 0) {
        if (!isTrollClass(v)) return NO;
    }

    CGFloat sw = tgk_screenWidth();

    CGFloat w = f.size.width, h = f.size.height;
    if (w < sw * 0.30 || w > sw * 0.96) return NO;    // 不是浮窗尺寸（按钮/整屏）
    if (h <= w) return NO;                            // 浮窗是竖长形
    CGFloat dx = f.origin.x - (sw - w) / 2.0;
    if (dx < -2.0 || dx > 2.0) return NO;             // 只纠正“水平居中”

    NSUInteger cnt = [objc_getAssociatedObject(v, &kSplitFixCountKey) unsignedIntegerValue];
    if (cnt >= kSplitFixMax) return NO;
    objc_setAssociatedObject(v, &kSplitFixCountKey, @(cnt + 1),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    CGRect nf = f;
    nf.origin.x = kSplitLeftInset;
    nf.origin.y = kSplitTopInset;
    *outFrame = nf;

    if (g_splitDebug) {
        tgk_splitLog([NSString stringWithFormat:
            @"[split] %s f=(%.1f,%.1f,%.1f,%.1f) -> (%.1f,%.1f,%.1f,%.1f) n=%lu",
            cn ? cn : "?", f.origin.x, f.origin.y, w, h,
            nf.origin.x, nf.origin.y, nf.size.width, nf.size.height,
            (unsigned long)(cnt + 1)]);
    }
    return YES;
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
    g_splitTopLeft = tgk_bool(kSplitTopLeftKey, YES);   // 分屏默认左上（缓存）
    g_splitDebug   = tgk_bool(kSplitDebugKey,   YES) || (TGK_SPLIT_PROBE != 0);  // 诊断版强制开
    applyDisable();
}

%ctor {
    g_managedGestures = [NSHashTable weakObjectsHashTable];
    // ⚠️ v1.2.1：这里绝对不能访问 UIKit（+[UIScreen mainScreen]）。
    // dyld 执行初始化器时 UIKit 尚未就绪，会走 NSAssertionHandler 直接 abort，
    // 实测导致 SpringBoard 23:06 / 23:09 两次 SIGABRT（栈: UIScreen mainScreen → dylib initializer）。
    // 屏宽改为首次真正需要时懒取（tgk_screenWidth()）。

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
- (void)setFrame:(CGRect)frame {
#if TGK_SPLIT_PROBE
    // 诊断版：只要 TOJB 视图的尺寸像浮窗（屏宽 30%~96% 且竖长）就记一笔，
    // 无论是否居中 —— 用来确认 setFrame 到底有没有被调用到。
    if (g_splitDebug && tgk_isTOJB(self)) {
        CGFloat sw = tgk_screenWidth();
        CGFloat w = frame.size.width, h = frame.size.height;
        if (w >= sw * 0.30 && w <= sw * 0.96 && h > w) {
            const char *cn = class_getName(object_getClass(self));
            tgk_probeLog([NSString stringWithFormat:@"F|%s|%.0f,%.0f,%.0f,%.0f", cn,
                          frame.origin.x, frame.origin.y, w, h],
                [NSString stringWithFormat:@"[setFrame] %s f=(%.1f,%.1f,%.1f,%.1f) center=(%.1f,%.1f) sx=%.3f",
                 cn, frame.origin.x, frame.origin.y, w, h,
                 self.center.x, self.center.y, self.transform.a]);
            if (!g_probeDumped) {
                g_probeDumped = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ tgk_probeChain(self, "setFrame"); });
            }
        }
    }
#endif
    // v1.2.0：分屏浮窗首次摆放（水平居中）→ 平移 center 到左上角，size 不变。
    // 开关关闭时只有一次 BOOL 判断，直接透传，零额外开销。
    if (g_splitTopLeft) {
        CGRect target;
        if (tgk_splitFixFrame(self, frame, &target)) {
            %orig(target);          // 只换 origin，size 原样（transform 由 UIKit 反解，视觉尺寸不变）
            return;
        }
    }
    %orig;
}
#if TGK_SPLIT_PROBE
// 诊断：位置是否走 setCenter: 而不是 setFrame:
- (void)setCenter:(CGPoint)center {
    if (g_splitDebug && tgk_isTOJB(self)) {
        CGFloat sw = tgk_screenWidth();
        CGSize b = self.bounds.size;
        if (b.width >= sw * 0.30 && b.width <= sw * 0.96 && b.height > b.width) {
            const char *cn = class_getName(object_getClass(self));
            tgk_probeLog([NSString stringWithFormat:@"C|%s|%.0f,%.0f", cn, center.x, center.y],
                [NSString stringWithFormat:@"[setCenter] %s c=(%.1f,%.1f) b=(%.1f,%.1f) sx=%.3f",
                 cn, center.x, center.y, b.width, b.height, self.transform.a]);
            if (!g_probeDumped) {
                g_probeDumped = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ tgk_probeChain(self, "setCenter"); });
            }
        }
    }
    %orig;
}
// 诊断：位置是否走 transform（缩放/平移）
- (void)setTransform:(CGAffineTransform)transform {
    if (g_splitDebug && tgk_isTOJB(self)) {
        CGFloat sw = tgk_screenWidth();
        CGSize b = self.bounds.size;
        if (b.width >= sw * 0.30 && b.width <= sw * 0.96 && b.height > b.width) {
            const char *cn = class_getName(object_getClass(self));
            tgk_probeLog([NSString stringWithFormat:@"T|%s|%.2f,%.2f,%.2f", cn, transform.a, transform.tx, transform.ty],
                [NSString stringWithFormat:@"[setTransform] %s sx=%.3f tx=%.1f ty=%.1f b=(%.1f,%.1f) c=(%.1f,%.1f)",
                 cn, transform.a, transform.tx, transform.ty, b.width, b.height,
                 self.center.x, self.center.y]);
        }
    }
    %orig;
}
#endif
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

#if TGK_SPLIT_PROBE
// 诊断：UIWindow 自己重写了 setFrame:，不经过 UIView 的 hook，必须单独挂
%hook UIWindow
- (void)setFrame:(CGRect)frame {
    if (g_splitDebug) {
        const char *cn = class_getName(object_getClass(self));
        id sc = self.windowScene;
        NSString *scn = sc ? [NSString stringWithUTF8String:class_getName(object_getClass(sc))] : @"nil";
        tgk_probeLog([NSString stringWithFormat:@"WF|%s|%.0f,%.0f,%.0f,%.0f", cn,
                      frame.origin.x, frame.origin.y, frame.size.width, frame.size.height],
            [NSString stringWithFormat:@"[win.setFrame] %s f=(%.1f,%.1f,%.1f,%.1f) scene=%@ lvl=%.1f hidden=%d",
             cn, frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
             scn, (double)self.windowLevel, (int)self.hidden]);
    }
    %orig;
}
%end
#endif

// ====================================================================
// v1.0.68 缩小按钮 → 原版「上移缩进灵动岛」旧动画（生产版，点击路径零开销）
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
// v1.0.71 临时诊断：调用点返回地址探针（已随 v1.0.72 定案删除）
// v1.0.72 定案（老板实测 + 探针坐实）：
//   4 次缩小 → 4 条 ra0=+0x4210（唯一调用点）
//   4 次回调关闭 → 0 条日志 ⇒ 回调关闭根本不经过 WithoutAnimation 这条入口，
//   它走的是 SkippingAnimationAndBackgroundUpdate:（v1.0.67 那个"保险"改道把它也拽进来了），
//   被改道到 TOJBMETHOD254（完整关闭语义）→ 从"把主体移到后台"变成"把主体进程清掉"。
//   所以：① 只对 ra0==+0x4210 这一个调用点改道；② Skipping 那条彻底不 hook、原生透传。
// ====================================================================
static uintptr_t g_dylibBase = 0;
#define TGK_SHRINK_CALLSITE  0x4210UL   // 缩小按钮调用点（相对 TrollOpenJB 基址，实测 4/4 稳定）

static Class  g_floatCls     = Nil;    // TOJBClass012（浮窗控制器）
static IMP    g_impNoAnim    = NULL;   // closeWindowWithoutTerminatingProcessWithoutAnimation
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

// 缩小按钮入口（v1.0.72：按调用点白名单改道，其余一律原生透传）
static void __attribute__((noinline)) tgk_hkNoAnim(id self, SEL _cmd) {
    if (g_inLegacy) return;   // legacy 路径内部回调：吞掉，避免重复关闭打断动画
    if (tgk_bridgeReady()) {
        uintptr_t ra0 = (uintptr_t)__builtin_return_address(0);
        // 只有「缩小」那一个调用点才改道；回调关闭 / 批量关闭 / 其它内部调用全部原生
        if (g_dylibBase && (ra0 - g_dylibBase) == TGK_SHRINK_CALLSITE &&
            !tgk_isKeepAliveClose(self)) {
            tgk_callLegacy(self);
            return;
        }
    }
    if (g_impNoAnim) ((void (*)(id, SEL))g_impNoAnim)(self, _cmd);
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
    if (g_impNoAnim && g_impLegacy254 && g_impKeepAlive) return;   // 已装好

    if (!g_floatCls) g_floatCls = tgk_locateFloatingClass();
    if (!g_floatCls) return;   // TrollOpen 还没加载完，等下一次重试

    SEL sNo   = sel_registerName("closeWindowWithoutTerminatingProcessWithoutAnimation");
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

    // 记录 TrollOpenJB 的加载基址：把调用点返回地址换算成静态偏移（白名单判据）
    if (!g_dylibBase) {
        Dl_info di;
        if (dladdr((void *)g_impLegacy254, &di) && di.dli_fbase)
            g_dylibBase = (uintptr_t)di.dli_fbase;
    }

    // 签名用 method_getNumberOfArguments 校验，参数错传会崩
    // v1.0.72：SkippingAnimationAndBackgroundUpdate: 不再 hook —— 那是回调关闭（微信输入法
    // 语音键调起主体、跳转其它 App、微信登录等）真正走的入口，必须 100% 原生透传。
    if (!g_impNoAnim) {
        Method m = class_getInstanceMethod(g_floatCls, sNo);
        if (m && method_getNumberOfArguments(m) == 2) {
            MSHookMessageEx(g_floatCls, sNo, (IMP)tgk_hkNoAnim, (IMP *)&g_impNoAnim);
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
