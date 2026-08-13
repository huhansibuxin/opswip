#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <CoreFoundation/CoreFoundation.h>

/*
 * TrollGestureKiller v1.0.3 —— 物理盖层方案（彻底不碰 TrollOpenJB 任何手势对象）
 *
 * ── 为什么换方案 ──
 *  v1.0.1 / v1.0.2 通过把手势对象 enabled=NO / valueForKey:@"_targets" 内省来禁用,
 *  实测都会让 SpringBoard 崩溃(SIGBUS / NSUnknownKeyException)。老板干净对照铁证:
 *  “单独 Open 不管 Inject/DYN 双份都不崩, 只有装 TGK 才崩” -> 崩 100% 是 TGK 之过。
 *  根因: TrollOpenJB 内部强依赖其手势对象的完整状态(某些手势 enabled/某个关联结构),
 *  任何 enabled=NO 改动或 KVC 内省都会让它后续遍历手势时走到错分支而崩;
 *  且 valueForKey 内省是 KVC, 闭源手势对象上可能直接触发 SIGBUS(硬件信号, @try/@catch 抓不住)。
 *
 * ── 新方案(v1.0.3, 完全不动手势对象)──
 *  - 识别 TrollOpenJB 浮窗 window(类名含 TOJB/TrollOpen, 且非 Screenshot 截图窗)。
 *  - 在其上盖一个透明、覆盖整个浮窗的 overlay(userInteractionEnabled=YES),
 *    但 -(UIView*)hitTest:withEvent: 只在“回字形边框环”(四边各 kBorderPt 宽)内返回自身 -> 吞掉边框触摸;
 *    中心镂空区返回 nil -> 触摸穿透给下层 app(小窗内 app 手势正常) / 区域截图选框正常。
 *  - 边框手势(拖窗/缩放/边框点按)全都发生在边框环 -> 被吞 -> 浮窗不能拖动/缩放, 但浮窗与截图功能正常。
 *  - 我们全程不读/不改 TrollOpenJB 任何 UIGestureRecognizer -> 不会破坏其内部结构 -> 不再崩。
 *
 * ── 边框宽度 ──
 *  老板在 TrollOpenJB 里把“手势区域大小”设为最小值 0.8。14PM(@3x)截图实测黄绿描边 ≈2px ≈0.67pt,
 *  与设置值 0.8pt 吻合(0.8pt=2.4px, 取整后一致)。
 *  kBorderPt 取 2.0pt: 略宽于实测 0.67pt, 确保完全覆盖边框(0.8pt)+手指命中容差;
 *  对约 380x588pt 的浮窗只占 0.5%, 绝不吞到中心 app 内容或区域截图选框。
 *
 * 部署: Makefile INSTALL_PATH=/usr/lib/TweakInject。本方案不碰手势对象, 早注入也不崩。
 */

// 两个独立开关（与 PreferenceBundle 的 Root.plist 保持一致）
static NSString *const kDragKey  = @"disableFloatingSwipe"; // 禁用窗口拖动
static NSString *const kTapKey   = @"disableFloatingTap";   // 禁用窗口点按
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static BOOL g_disableDrag = YES;
static BOOL g_disableTap  = YES;

// 回字形边框宽度(pt). 见文件头注释.
static const CGFloat kBorderPt = 2.0;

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

// 透明盖层: 覆盖整个浮窗, 但只在四边 kBorderPt 环内吞触摸, 中心镂空穿透.
@interface TGKBorderOverlay : UIView
@end
@implementation TGKBorderOverlay
- (BOOL)pointInRing:(CGPoint)p {
    CGRect b = self.bounds;
    if (p.x < 0 || p.y < 0 || p.x > b.size.width || p.y > b.size.height) return NO;
    return (p.x <= kBorderPt) ||
           (p.x >= b.size.width  - kBorderPt) ||
           (p.y <= kBorderPt) ||
           (p.y >= b.size.height - kBorderPt);
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.userInteractionEnabled || self.hidden || self.alpha < 0.01) return nil;
    if ([self pointInRing:point]) return self;    // 边框环: 吞掉触摸 -> 浮窗不能拖动/缩放/点按
    return nil;                                    // 中心镂空: 穿透给下层(app 内部手势 / 区域截图选框正常)
}
@end

// 识别 TrollOpenJB 浮窗 window: 类名含 TOJB/TrollOpen, 且非 Screenshot 截图窗(截图 UI 整体放行).
static BOOL tgk_isFloatWindow(UIWindow *w) {
    NSString *c = NSStringFromClass([w class]);
    NSString *up = [c uppercaseString];
    if (!([up containsString:@"TOJB"] || [up containsString:@"TROLLOOPEN"])) return NO;
    if ([up containsString:@"SCREENSHOT"]) return NO;
    return YES;
}

// 扫描所有浮窗 window: 按开关状态增/删透明盖层.
static void tgk_coverFloatWindows(void) {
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
                TGKBorderOverlay *ov = [[TGKBorderOverlay alloc] initWithFrame:w.bounds];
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

// CFNotificationCenter 回调必须用正确的 5 参数签名.
static void tgk_settingsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    tgk_reloadSettings();
    tgk_coverFloatWindows();
}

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
