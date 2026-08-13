#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <CoreFoundation/CoreFoundation.h>

/*
 * TrollGestureKiller v1.0.4 —— 物理盖层方案 v2（彻底不碰 TrollOpenJB 任何手势对象）
 *
 * ── v1.0.3 失败的两点根因（Frida 实测）──
 *  1) 盖层从未被贴上: tgk_coverFloatWindows 用 [UIApplication windows]/connectedScenes
 *     枚举, 漏掉了 TrollOpenJB 的 window(TrollOpen 用自己的 window 管理方式)。-> 看加载了
 *     但根本没盖层, 当然还能滑。
 *  2) 即使贴上也没用: 拖动手势 UIPanGestureRecognizer 挂在**全屏背景 UIView(430x932)** 上,
 *     不是 2pt 边框。只盖边框环拦不住"从任意背景处拖整窗"。
 *
 * ── v1.0.4 结构（Frida 实测确认）──
 *  TOJB window 是全屏 430x932; 内部一个全屏 UIView 挂着拖动手势(pan);
 *  真正装 app 的浮窗面板(约 270x586)是那个全屏 view 的**兄弟**(非子视图)。
 *  => 点面板(装 app)不会触发拖动; 只有点全屏背景才拖动。
 *  => 方案: 在 TOJB window 上盖全屏透明盖层, hitTest 里把全屏背景的触摸吞掉,
 *     面板/按钮/app 内容全部穿透。既不滑窗, 又照常用 app。全程不读/不改任何手势对象 -> 不崩。
 *
 * ── 可靠捕获 window ──
 *  除了 1s 兜底定时器, 额外 hook -[UIWindow makeKeyAndVisible]: TrollOpen 浮窗
 *  makeKeyAndVisible 时被我们立刻识别并盖层(类名含 TOJB/TrollOpen 且非 Screenshot)。
 */

// 两个独立开关（与 PreferenceBundle 的 Root.plist 保持一致）
static NSString *const kDragKey  = @"disableFloatingSwipe"; // 禁用窗口拖动
static NSString *const kTapKey   = @"disableFloatingTap";   // 禁用窗口点按
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static BOOL g_disableDrag = YES;
static BOOL g_disableTap  = YES;

static void *kOverlayKey = &kOverlayKey;

// 读开关：CFPreferencesGetAppBooleanValue 绕过 SpringBoard 进程内缓存, 拨开关实时生效.
static BOOL tgk_bool(NSString *key, BOOL def) {
    Boolean valid = false;
    Boolean v = CFPreferencesGetAppBooleanValue((CFStringRef)key,
                                                 (CFStringRef)kDefaultsDomain, &valid);
    return valid ? (BOOL)v : def;
}

static void tgk_reloadSettings(void) {
    g_disableDrag = tgk_bool(kDragKey, YES);  // 默认 ON
    g_disableTap  = tgk_bool(kTapKey,  YES);  // 默认 ON
}

// 透明盖层: 覆盖整个浮窗 window; hitTest 中只吞"全屏背景"的触摸, 面板/app 内容穿透.
@interface TGKShieldOverlay : UIView
@end
@implementation TGKShieldOverlay
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.userInteractionEnabled || self.hidden || self.alpha < 0.01f) return nil;
    UIView *win = self.superview;
    if (win == nil) return nil;
    // 临时隐藏自己, 让 window 报告该点"原本"会命中哪个 view(盖层不参与).
    self.hidden = YES;
    UIView *real = [win hitTest:point withEvent:event];
    self.hidden = NO;
    if (real == nil) return self;            // 命中背景空隙 -> 吞
    if (real == win) return self;            // 直接命中 window 本身(背景) -> 吞
    CGRect wb = win.bounds;
    // 仅当命中"全屏背景视图"(frame 等于 window bounds)时才吞, 其余(面板/按钮/app)全放行.
    if (CGRectEqualToRect(real.frame, wb) && CGSizeEqualToSize(real.bounds.size, wb.size))
        return self;
    return nil;                              // 面板/app 内容 -> 穿透
}
@end

// 识别 TrollOpenJB 浮窗 window: 类名含 TOJB/TrollOpen, 且非 Screenshot 截图窗(截图 UI 整体放行).
static BOOL tgk_isFloatWindow(UIWindow *w) {
    NSString *c = NSStringFromClass([w class]);
    NSString *up = [c uppercaseString];
    if (!([up containsString:@"TOJB"] || [up containsString:@"TROLLOPEN"])) return NO;
    if ([up containsString:@"SCREENSHOT"]) return NO;
    return YES;
}

// 扫描并给浮窗 window 增/删透明盖层.
static void tgk_coverFloatWindows(void) {
    @autoreleasepool {
        UIApplication *app = UIApplication.sharedApplication;
        NSMutableSet *seen = [NSMutableSet set];
        BOOL enabled = (g_disableDrag || g_disableTap);
        void (^scan)(UIWindow *) = ^(UIWindow *w) {
            if (!w || [seen containsObject:w]) return;
            [seen addObject:w];
            if (!tgk_isFloatWindow(w)) return;
            UIView *existing = objc_getAssociatedObject(w, kOverlayKey);
            if (enabled) {
                if (!existing) {
                    TGKShieldOverlay *ov = [[TGKShieldOverlay alloc] initWithFrame:w.bounds];
                    ov.backgroundColor = [UIColor clearColor];
                    ov.userInteractionEnabled = YES;
                    ov.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
                    objc_setAssociatedObject(w, kOverlayKey, ov, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    [w addSubview:ov];
                }
                [w bringSubviewToFront:(UIView *)objc_getAssociatedObject(w, kOverlayKey)];
            } else {
                if (existing) {
                    [existing removeFromSuperview];
                    objc_setAssociatedObject(w, kOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
        };
        if ([app respondsToSelector:@selector(connectedScenes)]) {
            for (UIScene *s in app.connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    for (UIWindow *w in [(UIWindowScene *)s windows]) scan(w);
                }
            }
        }
        for (UIWindow *w in app.windows) scan(w);
    }
}

// CFNotificationCenter 回调必须用正确的 5 参数签名.
static void tgk_settingsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    tgk_reloadSettings();
    tgk_coverFloatWindows();
}

%hook UIWindow
// 浮窗 makeKeyAndVisible 时立刻盖层(兜底定时器之外的最可靠捕获点).
- (void)makeKeyAndVisible {
    %orig;
    NSString *c = NSStringFromClass([self class]);
    NSString *up = [c uppercaseString];
    if (([up containsString:@"TOJB"] || [up containsString:@"TROLLOPEN"]) && ![up containsString:@"SCREENSHOT"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            tgk_coverFloatWindows();
        });
    }
}
%end

%ctor {
    tgk_reloadSettings();
    // 轻量定时器: 每 1s 扫描浮窗 window 并补盖(覆盖浮窗重建/重唤出场景).
    // 本方案完全不碰 TrollOpenJB 任何手势对象, 故开机早注入(TweakInject)也不会崩.
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 1.0 * NSEC_PER_SEC, 0.5 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        tgk_coverFloatWindows();
    });
    dispatch_resume(timer);

    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        tgk_settingsChanged,
        (__bridge CFStringRef)kSettingsChanged, NULL,
        CFNotificationSuspensionBehaviorCoalesce);
}
