#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

// ====================================================================
// SnapVision 指示器（独立分支）
// 只做一件事：Snap Vision 长截图插件进行长截图时，在状态栏显示红色指示点。
//  - 触发：hook 系统 _SBDefaultScreenshotProvider / _SBMainScreenScreenshotProvider
//    的 captureScreenshot（长截图每张截图都调，系统类 hook 安全）。
//  - 红点：长截图期间持续显示（2s 定时器被持续重置），停止后 2s 内自动灭。
//  - 位置：设置里 snapVisionDotX / snapVisionDotY 可调（默认 294 / 29.4）。
//  - 开关：设置里 snapVisionIndicator（默认开）。
//  - 注入：MobileSubstrate/DynamicLibraries 路径（ellekit 兼容）。
// 不依赖 URL 机制、不遍历视图树、事件驱动零 CPU 开销。
// ====================================================================

static NSString *const kSnapVisionKey = @"snapVisionIndicator";
static NSString *const kDefaultsDomain = @"com.boss.snapindicator";
static NSString *const kSettingsChanged = @"com.boss.snapindicator-updated";

// 读 BOOL 开关（直连 cfprefsd 取新鲜值）
static BOOL tgk_bool(NSString *key, BOOL def) {
    Boolean valid = false;
    Boolean v = CFPreferencesGetAppBooleanValue((CFStringRef)key,
                                                 (CFStringRef)kDefaultsDomain, &valid);
    return valid ? (BOOL)v : def;
}

// 可配置红点坐标：设置里 snapVisionDotX / snapVisionDotY 可调（默认 294 / 29.4）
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

static BOOL g_longshot_active = NO;
static UIWindow *g_longshotDotWin = nil;
static UIView  *g_longshotDotView = nil;
static NSTimer *g_dotTimer = nil;
static BOOL g_capHooked = NO;
static id (*g_capOrigDefault)(id, SEL) = NULL;
static id (*g_capOrigMain)(id, SEL) = NULL;

// arm64 extended type encoding: @<n>@<m>:<k> 等效标准 @@:（无参返回 id）
// 教训：写死 strcmp "@@:" 会把 @16@0:8 误判 skip → hook 从未装上。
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
            // 坐标可配置：设置里 snapVisionDotX/snapVisionDotY，默认 294 / 29.4
            // （灵动岛右侧外、与系统绿点同水平线、距信号格 ~11pt）。
            CGFloat centerX = tgk_dotCoord(@"snapVisionDotX", 294.0);
            CGFloat centerY = tgk_dotCoord(@"snapVisionDotY", 29.4);
            g_longshotDotWin = [[UIWindow alloc] initWithWindowScene:scene];
            // windowLevel=2001（Alert+1）：盖过灵动岛窗口（StatusBar+5 会被盖住）。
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

%ctor {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // SnapVision dylib 可能晚于本 tweak 加载，延迟 1s/4s 重试保证 hook 装上
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_armCaptureHooks(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_armCaptureHooks(); });
    });
}
