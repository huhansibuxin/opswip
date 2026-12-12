#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>
#include <math.h>

// ====================================================================
// v1.3.0 双变体：TGK_NO_LOG=1 时整块日志代码与日志字符串都不编入二进制
//   · 日常版（TGK_NO_LOG=1）：无任何写盘、无日志字符串，日志开关也不显示效果
//   · 诊断版（默认）：按设置页开关决定是否写 /var/mobile/Documents/TGK_split.log
// ====================================================================
#ifndef TGK_NO_LOG
#define TGK_NO_LOG 0
#endif

#if TGK_NO_LOG
#define TGK_LOG(...) do { } while (0)
#else
#define TGK_LOG(...) do { if (g_splitDebug) tgk_splitLog(__VA_ARGS__); } while (0)
#endif

// 截图 provider hook 装配（定义在文件末尾）：长截图红点主逻辑
static void tgk_armCaptureHooks(void);

// v1.7.0：ARC 触发区下缘延伸带 - B 方法（定义在文件末尾，正式版与诊断版都编入）
static void tgk_installArcBand(void);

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

// 左上角落点（v1.2.3：完全贴边 + 可配置）
//   (0,0) = 窗口左上角与屏幕左上角完全重合，这是老板要的效果。
//   v1.2.2 的 4/63 是误采样：那是「手动把浮窗滑到极限」后量到的位置，
//   属于 TrollOpen 自己的最小吸附边距，不是屏幕边缘 → 作废。
//   设置页「分屏左边距 / 分屏上边距」可随时覆盖（0 = 完全贴边），改动立即生效。
static const CGFloat kSplitInsetDefault = 0.0;
static CGFloat g_splitLeftInset = 0.0;
static CGFloat g_splitTopInset  = 0.0;
// v1.2.4：屏幕尺寸不再缓存。v1.2.3 把首次取到的 430 永久缓存，
// 横屏（932x430）时仍按 430 判居中 → dx 恒为正几百 → 判成"不居中" → 横屏整体失效。
// 现在改为实时取：只有已通过 TOJB 类名 + 尺寸粗筛的调用才会问 UIScreen，频率极低。
// v1.4.2：上限 8 → 16。8 是小样本（实测单实例最多 n=3）估出来的，同一 app 长时间
// 反复旋屏/重排有可能撞上限，撞了就再也不掰（表现为之后不贴角）。16 仍是有界的：
// 已经在目标位会被前面的早退拦住且不计数，所以不存在无限纠正循环。
static const NSUInteger kSplitFixMax = 16;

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
// 做法（v1.4.0 定稿）：只给 TOJB* 浮窗类的 setFrame: 挂钩，命中「浮窗尺寸」时
//   把 origin 直接改成 (左上边距, 上边距)，size 一字不动。
//   · 不再全局 hook UIView -setFrame: ⇒ 非 TrollOpen 视图零调用、零比较、零开销
//   · 竖屏：只纠正「水平居中」（默认布局），用户拖过的位置不抢
//   · 横屏：TrollOpen 本身摆成「靠左留边距」，所以只要求仍在左侧 40% 内即拉到最左
//   · 每实例最多纠正 8 次 ⇒ TrollOpen 重排拉回中间时能再掰回来，又不会死循环
//   · 默认开；设置页可关。诊断日志默认关，命中时写
//   /var/mobile/Documents/TGK_split.log（SSH 读加 /rootfs/private 前缀）。
static char kSplitFixCountKey;

#if !TGK_NO_LOG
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
#endif

// ====================================================================
// v1.2.1 的诊断探针在 v1.2.2 已全部移除（结论已拿到，见 setFrame hook 处的注释）：
//   · UIWindow -setFrame:  → 所有窗口恒为整屏 430x932，与浮窗定位无关
//   · setCenter: / setTransform: → 只用于缩放与关闭动画，不决定最终位置
//   · 8 层视图链 dump、去重集合、400 行上限 → 诊断用，已无用
// 现在只保留 tgk_splitLog 记录"命中"那一行（每次分屏最多 3 行），便于核对落点。
// ====================================================================

// 设置页 PSEditTextCell 读数值。
// 走纯 CFPreferences（与 tgk_bool 同族）—— 本函数会在 %ctor 里被调用，
// 绝不能用 NSUserDefaults 之类的高层封装，避免重演 UIScreen 那类初始化期崩溃。
// 与 tgk_dotCoord 的关键区别：边距 0 是合法值（完全贴边），不能用 val > 0 判断。
// 空字符串 / 超范围 → 回退默认。
static CGFloat tgk_insetValue(NSString *key, CGFloat def) {
    CFPropertyListRef v = CFPreferencesCopyAppValue((CFStringRef)key,
                                                    (CFStringRef)kDefaultsDomain);
    if (!v) return def;
    double val = -1.0;
    CFTypeID t = CFGetTypeID(v);
    if (t == CFStringGetTypeID()) {
        val = [(__bridge NSString *)v doubleValue];
    } else if (t == CFNumberGetTypeID()) {
        CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &val);
    }
    CFRelease(v);
    if (val >= 0.0 && val <= 400.0) return (CGFloat)val;
    return def;
}

// 当前方向的屏幕尺寸（实时取，不缓存）。
//   %ctor 阶段禁止调用：dyld 执行初始化器时 UIKit 未就绪，+[UIScreen mainScreen] 会断言崩溃
//   （v1.2.0 SpringBoard SIGABRT 就是这么来的）。这里只会在 setFrame 命中路径上被调用。
//   非主线程直接返回兜底值，绝不跨线程碰 UIScreen。
static CGRect tgk_screenBounds(void) {
    if ([NSThread isMainThread]) {
        CGRect b = [UIScreen mainScreen].bounds;
        if (b.size.width > 0 && b.size.height > 0) return b;
    }
    return CGRectMake(0, 0, 430, 932);
}

// 命中判定 + 目标 frame 输出；返回 YES 表示这一帧要校正
static BOOL tgk_splitFixFrame(UIView *v, CGRect f, CGRect *outFrame) {
    if (!g_splitTopLeft || !v) return NO;

    // v1.4.0：类名判定已前移到「挂钩时」——只有 TOJB* 浮窗类被挂钩，
    // 所以能走到这里的调用天然就是浮窗，不再需要每帧 class_getName + strncmp("TOJB")。
    // 日志证明承载位置的只有 TOJBClass012（横竖屏同一个类），全程无第二个类参与。

    // 零成本早退：已经在目标位（重排/动画里最常见的一类帧）。
    // 放在取屏幕尺寸之前——这类帧连一次 UIScreen 消息都不发，只做两个浮点比较。
    if (fabs(f.origin.x - g_splitLeftInset) < 0.5 &&
        fabs(f.origin.y - g_splitTopInset)  < 0.5) return NO;

    // 浮窗尺寸判定以「屏幕短边」为基准：竖屏短边=宽(430)，横屏短边=高(430)。
    // 实测浮窗 ∝ 短边：竖屏 279.5/430 = 65%，横屏 201/430 = 47%，同一区间都通过。
    // 若按「当前屏宽」算，横屏基准会变成 932，横屏浮窗永远达不到 30% → 整体漏判。
    CGRect sb = tgk_screenBounds();
    CGFloat shortSide = sb.size.width < sb.size.height ? sb.size.width : sb.size.height;
    BOOL landscape = sb.size.width > sb.size.height;

    CGFloat w = f.size.width, h = f.size.height;
    if (w < shortSide * 0.30 || w > shortSide * 0.96) return NO;   // 不是浮窗尺寸（按钮/整屏）
    // 竖长形；横屏另允许「高度接近满屏」的情况（老板实测横屏上下是满的，
    // 万一 TrollOpen 把横竖尺寸对调，这条能兜住，避免整块漏判）
    BOOL tallLike = (h > w) || (landscape && h >= sb.size.height * 0.90);
    if (!tallLike) return NO;

    CGRect nf = f;
    nf.origin.x = g_splitLeftInset;
    nf.origin.y = g_splitTopInset;

    if (landscape) {
        // v1.2.5 横屏专用分支。
        // 实测：横屏时 TrollOpen 不居中，而是自己摆在「靠左但留边距」的位置，
        // 所以竖屏的 dx 居中判定永远不成立 → 横屏一条日志都没有。
        // 老板要求：横屏上下已满屏，只要贴最左 → x=0、y=0。
        // 保护：只纠正还在屏幕左侧 40% 内的窗口；用户拖到右半边就不抢。
        if (f.origin.x >= sb.size.width * 0.40) return NO;
    } else {
        // 竖屏：只纠正“水平居中”（老板已实测 (0,0) 正确，此路不动）
        CGFloat dx = f.origin.x - (sb.size.width - w) / 2.0;
        if (dx < -6.0 || dx > 6.0) return NO;
    }

    NSUInteger cnt = [objc_getAssociatedObject(v, &kSplitFixCountKey) unsignedIntegerValue];
    if (cnt >= kSplitFixMax) return NO;
    objc_setAssociatedObject(v, &kSplitFixCountKey, @(cnt + 1),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    *outFrame = nf;

    TGK_LOG([NSString stringWithFormat:
        @"[split] %s f=(%.1f,%.1f,%.1f,%.1f) -> (%.1f,%.1f,%.1f,%.1f) n=%lu scr=%.0fx%.0f",
        class_getName(object_getClass(v)), f.origin.x, f.origin.y, w, h,
        nf.origin.x, nf.origin.y, nf.size.width, nf.size.height,
        (unsigned long)(cnt + 1), sb.size.width, sb.size.height]);
    return YES;
}

// ====================================================================
// v1.4.0：撤销全局 hook UIView -setFrame:，改为只挂 TOJB* 浮窗类
// --------------------------------------------------------------------
// 为什么必须撤：全局 %hook 会在 SpringBoard 里给 **每一个视图的每一次 setFrame**
//   加一层 trampoline + 栈帧，而实测日志证明需要纠正的只有 TOJB 前缀的浮窗容器
//   （TOJBClass012，横竖屏同一个类）。不开分屏时这套判断 100% 是白跑。
//
// 现在的做法：
//   · 启动后在主线程枚举一次 objc 类表（≈1ms，一次性），挑出「名字以 TOJB 开头
//     且是 UIView 子类」的类，逐个挂 setFrame:。
//   · 于是非 TOJB 视图（SpringBoard 99.99% 的调用）完全不经过我们的代码 —— 零调用、零比较。
//   · 一个 TOJB 类都找不到（TrollOpen 没装/没加载）→ 一个 hook 都不装，插件彻底静默。
//
// 为什么按前缀枚举而不是硬编码 TOJBClass012：类名是混淆产物，改版就会变；
//   前缀 TOJB(=TrollOpenJB) 稳定。按前缀挂，跨版本自适应，且不会因为类名变更而静默失效。
// ====================================================================
#define TGK_MAX_HOOKED 64
static Class g_hkCls[TGK_MAX_HOOKED];
static IMP   g_hkOrig[TGK_MAX_HOOKED];
static int   g_hkCount     = 0;
static BOOL  g_hkInstalled = NO;

typedef void (*TGKSetFrameIMP)(id, SEL, CGRect);

// 取「当前类或最近已挂祖先」的原始 setFrame: 实现。
//   v1.4.2 修复（真 bug）：旧代码只做 g_hkCls[i] == object_getClass(self) 的精确匹配，
//   匹配失败直接 return —— 那等于把整次 setFrame **吞掉**。触发条件很容易碰到：
//   TrollOpen 只要对浮窗做一次 KVO 或 object_setClass（动态子类会继承我们的 IMP，
//   但类指针不在表里），窗口就再也摆不正/尺寸不生效，而日志只记命中，完全看不出问题。
//   现在沿父类链向上找最近的已挂类，取其 orig（即该类的父类实现）继续调用：
//   语义完全等价于「照常执行原本的 setFrame:」，绝不吞帧。
static IMP tgk_origForClass(Class c) {
    for (Class k = c; k; k = class_getSuperclass(k)) {
        for (int i = 0; i < g_hkCount; i++) {
            if (g_hkCls[i] == k) return g_hkOrig[i];
        }
    }
    return NULL;
}

// 唯一的运行期入口：只有 TOJB 浮窗视图会进来
static void tgk_setFrameHook(id self, SEL _cmd, CGRect frame) {
    Class c = object_getClass(self);
    IMP orig = tgk_origForClass(c);
    // 兜底：理论不可达（我们的 IMP 只可能出现在已挂类及其子类上）。万一走到，
    // 也必须把这一帧交还父类实现，不能吞掉。
    if (!orig) {
        Class sup = class_getSuperclass(c);
        if (sup) {
            IMP si = class_getMethodImplementation(sup, @selector(setFrame:));
            if (si) ((TGKSetFrameIMP)si)(self, _cmd, frame);
        }
        return;
    }

    if (g_splitTopLeft) {
        CGRect target;
        if (tgk_splitFixFrame(self, frame, &target)) {
            ((TGKSetFrameIMP)orig)(self, _cmd, target);   // 只换 origin，size 原样
            return;
        }
    }
    ((TGKSetFrameIMP)orig)(self, _cmd, frame);
}

static void tgk_installSplitHooks(void) {
    if (g_hkInstalled) return;

    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *list = (Class *)calloc((size_t)n, sizeof(Class));
    if (!list) return;
    n = objc_getClassList(list, n);

    Class uiview = [UIView class];
    SEL   sel    = @selector(setFrame:);
    int   hooked = 0;

    for (int i = 0; i < n && g_hkCount < TGK_MAX_HOOKED; i++) {
        Class c = list[i];
        const char *nm = class_getName(c);
        if (!nm || strncmp(nm, "TOJB", 4) != 0) continue;

        BOOL isView = NO;
        for (Class s = c; s; s = class_getSuperclass(s)) {
            if (s == uiview) { isView = YES; break; }
        }
        if (!isView) continue;
        if (!class_getInstanceMethod(c, sel)) continue;

        IMP orig = NULL;
        Method m = class_getInstanceMethod(c, sel);
        if (!m) continue;
        const char *types = method_getTypeEncoding(m);

        // 显式分层挂钩，绝不动 UIView 基类：
        //   c 自己没有 setFrame: → class_addMethod 只加到 c 上，orig 取父类实现
        //   c 自己已有 setFrame: → method_setImplementation 只换 c 的实现
        // （不用 MSHookMessageEx 是为了不让实现细节决定作用域——万一它把基类方法换了，
        //   SpringBoard 所有视图都会走我们的函数，甚至帧被吞掉。）
        if (class_addMethod(c, sel, (IMP)tgk_setFrameHook, types)) {
            Class sup = class_getSuperclass(c);
            Method sm = sup ? class_getInstanceMethod(sup, sel) : NULL;
            orig = sm ? method_getImplementation(sm) : NULL;
        } else {
            // 兜底校验：确认 m 是 c 自己的实现再替换，否则宁可不挂也不能改到基类
            Class sup = class_getSuperclass(c);
            Method sm = sup ? class_getInstanceMethod(sup, sel) : NULL;
            if (!sm || method_getImplementation(m) == method_getImplementation(sm)) continue;
            orig = method_setImplementation(m, (IMP)tgk_setFrameHook);
        }
        if (!orig) continue;
        g_hkCls[g_hkCount]  = c;
        g_hkOrig[g_hkCount] = orig;
        g_hkCount++;
        hooked++;
    }
    free(list);

    if (hooked > 0) {
        g_hkInstalled = YES;
        TGK_LOG([NSString stringWithFormat:
            @"[hook] TOJB setFrame hooked, classes=%d (others zero-cost)", hooked]);
    }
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

// 只读设置：纯 CFPreferences，零 UIKit、零窗口遍历。
//   v1.4.2：%ctor 只准调用这个。旧代码在 %ctor 里调 reloadSettings()，它末尾会走
//   applyDisable() → enumerateAllWindows() → UIApplication.sharedApplication，
//   等于在 dyld 执行初始化器时碰 UIKit —— 和 v1.2.0 崩 SpringBoard 的
//   +[UIScreen mainScreen] 是同一类问题（当时只是侥幸没炸：sharedApplication
//   在初始化期返回 nil 而不像 UIScreen 那样断言）。现在彻底切断这条路径。
static void tgk_loadPrefs(void) {
    g_disableDrag = tgk_bool(kDragKey, YES);
    g_disableTap  = tgk_bool(kTapKey,  YES);
    g_legacyShrink = tgk_bool(kLegacyShrinkKey, YES);   // 缩小旧动画开关（缓存）
    g_snapVision   = tgk_bool(kSnapVisionKey,  YES);    // 长截图红点开关（缓存）
    g_splitTopLeft = tgk_bool(kSplitTopLeftKey, YES);   // 分屏默认左上（缓存）
    g_splitLeftInset = tgk_insetValue(@"splitLeftInset", kSplitInsetDefault);  // 落点 X（默认 0=贴左）
    g_splitTopInset  = tgk_insetValue(@"splitTopInset",  kSplitInsetDefault);  // 落点 Y（默认 0=贴顶）
#if TGK_NO_LOG
    g_splitDebug   = NO;   // 日常版：日志代码根本没编入，也不读这个开关（省一次 XPC 预读）
#else
    g_splitDebug   = tgk_bool(kSplitDebugKey,   YES);   // 命中日志（默认开，每次分屏最多 3 行）
#endif
}

// 读设置 + 立即生效。这里会遍历窗口（碰 UIKit），只能在启动完成后 / 主线程调用。
static void reloadSettings(void) {
    tgk_loadPrefs();
    applyDisable();
}

// 设置变更通知回调：签名必须与 CFNotificationCallback 完全一致（v1.4.2）。
//   旧代码把 0 参的 reloadSettings 强转成 5 参回调传进去 —— arm64 上多传的参数被忽略
//   所以能跑，但属于未定义行为。另外 Darwin 通知不保证一定在主线程投递，而
//   reloadSettings 会遍历窗口（UIKit 只能在主线程用）→ 这里统一主线程兜底。
static void tgk_settingsChangedCallback(CFNotificationCenterRef center, void *observer,
                                        CFStringRef name, const void *object,
                                        CFDictionaryRef userInfo) {
    if ([NSThread isMainThread]) {
        reloadSettings();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ reloadSettings(); });
    }
}

%ctor {
    g_managedGestures = [NSHashTable weakObjectsHashTable];
    // ⚠️ v1.2.1：这里绝对不能访问 UIKit（+[UIScreen mainScreen]）。
    // dyld 执行初始化器时 UIKit 尚未就绪，会走 NSAssertionHandler 直接 abort，
    // 实测导致 SpringBoard 23:06 / 23:09 两次 SIGABRT（栈: UIScreen mainScreen → dylib initializer）。
    // 屏幕尺寸一律在 setFrame 命中路径上实时取（tgk_screenBounds()），此处不碰 UIKit。
    // ⚠️ v1.4.2：同理这里只调 tgk_loadPrefs()（纯 CFPreferences）。
    // reloadSettings() 末尾会遍历窗口（UIApplication.sharedApplication），只能在启动后调。
    tgk_loadPrefs();
    // 保险：浮窗可能在 tweak 加载后才出现，延迟再回扫一次
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        reloadSettings();
    });
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        tgk_settingsChangedCallback,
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

        // v1.4.0：分屏落点只给 TOJB* 浮窗类挂钩（不再全局 hook UIView）。
        // 首次立即扫，失败（TOJB 类还没注册）再补两次；装好即 return，后续空转。
        dispatch_async(dispatch_get_main_queue(), ^{ tgk_installSplitHooks(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_installSplitHooks(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_installSplitHooks(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_installSplitHooks(); });

        // v1.6.1：ARC 触发区下缘延伸带（正式功能，不依赖日志宏）。
        // hook UITouch + TOJBClass041 的 touches，等类注册完再装；多次重试，装好即 return。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_installArcBand(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_installArcBand(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ tgk_installArcBand(); });
    });
}

%hook UIView
// v1.4.0：-setFrame: 已从全局 hook 中移除 —— 改为运行期只给 TOJB* 浮窗类挂钩
// （见 tgk_installSplitHooks）。不开分屏时，SpringBoard 的任何布局都不再进我们的代码。
// 这里只留手势拦截：addGestureRecognizer: 是低频事件，全局 hook 代价可以忽略。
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

// v1.2.2 已删除：曾 hook UIWindow -setFrame: 做探针。
// 日志证明所有窗口（SBRootSceneWindow / TOJBClass015 / TOJBClass022 / SBBannerWindow…）
// 恒为整屏 430x932，浮窗定位与窗口 frame 无关，整块删除。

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

// ====================================================================
// ====================================================================
// v1.7.0：ARC 触发区「下缘延伸带」—— B 方法（直接改原生判定出口）
// --------------------------------------------------------------------
// 实机动态取证（frida 附 SpringBoard，2026-12-12）结论：
//   TOJBClass041 继承链 = TOJBClass041 -> UIPanGestureRecognizer -> UIGestureRecognizer
//   判定出口 = -gestureRecognizer:shouldReceiveTouch:
//     触点在原生弧区内 -> 返回 1 -> 手势 Began -> 弧菜单弹出
//     触点在弧区外       -> 返回 0 -> 手势不开始 -> 不弹菜单（老板要扩的就是这块）
//   实测：老板在"想新增的延伸带"划了 35 次，shouldReceiveTouch 全部返回 0，
//         仅原生弧区那 2 次返回 1 并成功弹菜单。判定出口就此锁定。
//   TOJBMETHOD182:(CGPoint) 在每次成功手势被调用一次，实参即触点（弧内点）。
//   旧 A 方法（改 UITouch locationInView 坐标投影）已实测证伪，本版彻底移除。
//
// B 方法做法（最小改动，只做加法）：
//   1) hook shouldReceiveTouch：原生返回 1 一律原样放行（零行为变化）；
//      原生返回 0 时，若触点落在「贴底延伸带」内，改为返回 1，
//      让 UIPanGestureRecognizer 开始跟踪 -> 手势 Began -> 菜单弹出。
//   2) hook TOJBMETHOD182:：延伸带手势期间把坐标映射到「该侧弧朝屏幕中间的那一端点」
//      后再转发（模式 1）；模式 2 = 保持方向只把半径钳到弧上；模式 0 = 不映射。
//   3) 延伸带只贴屏幕底边（y >= H - bandHeight），横向从该侧弧心朝屏幕
//      中间延伸 bandLength；不向上加高，不挡 App 顶部 tab。
//
// v1.8.0 追加取证（实测 v1.7.0 日志：pass 大量命中、p182 也被调用，但每回只调 1 次）：
//   => 延伸带触摸确实放行了、手势也进到 Open 内部了，但随后很快结束（原生手势 p182 调十几次）。
//   => 高度怀疑被系统 home 手势 prevent 掉。故本版加三路取证 + 一路修复：
//      · gestureRecognizerShouldBegin: 记录第二道闸返回
//      · canBePreventedByGestureRecognizer: 记录谁在抢；延伸带手势期间强制返回 NO 抢不走
//      · reset 记录手势被取消（Began 后夭折的硬证据）
//      · TOJBMETHOD381 记录触发区判定返回
//      · TOJBMETHOD182: 坐标映射（arcBandMapMode，默认 1）
//
// 几何实时取自 TrollOpen 自身配置（com.charlieleung.trollopenjbprefs）：
//   arcRadius=65 arcOffsetX=3 arcOffsetY=9 arcSide=2（左右双侧）
//   左弧心 x = offX + radius          右弧心 x = W - offX - radius
//   弧心 y   = H - offY
// 本 tweak 配置：arcBandEnabled（默认开）/ arcBandLength（默认 80）/ arcBandHeight（默认 44）
// 只 hook TOJBClass041 一个类；不开时每个触点只多一次 bool 判断。所有日志串 ASCII。
// ====================================================================

static NSString *const kOpenPrefsDomain = @"com.charlieleung.trollopenjbprefs";
static NSString *const kArcBandLogPath  = @"/var/mobile/Documents/TGK_arc_band.log";
static int g_arcBandInstalled = 0;
static int g_arcBandLines = 0;

static NSString *const kArcBandEnabledKey = @"arcBandEnabled";
static NSString *const kArcBandLengthKey  = @"arcBandLength";
static NSString *const kArcBandHeightKey  = @"arcBandHeight";

#define TGK_ARC_BAND_LOG_CAP 2000

static void tgk_arcBandLog(NSString *line) {
#if !TGK_NO_LOG
    if (g_arcBandLines++ >= TGK_ARC_BAND_LOG_CAP) return;
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:kArcBandLogPath]) [[NSData data] writeToFile:kArcBandLogPath atomically:NO];
        if (![fm isWritableFileAtPath:kArcBandLogPath]) return;
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kArcBandLogPath];
        if (!fh) return;
        [fh seekToEndOfFile];
        [fh writeData:[[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    } @catch (NSException *e) {}
#else
    (void)line;
#endif
}

// 从指定 domain 读 double（数字或字符串），缺失返回默认
static double tgk_prefDouble(NSString *domain, NSString *key, double def) {
    double val = def;
    CFPropertyListRef v = CFPreferencesCopyAppValue((CFStringRef)key, (CFStringRef)domain);
    if (v) {
        CFTypeID t = CFGetTypeID(v);
        if (t == CFNumberGetTypeID()) {
            CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &val);
        } else if (t == CFStringGetTypeID()) {
            val = [(__bridge NSString *)v doubleValue];
        }
        CFRelease(v);
    }
    return val;
}

static BOOL tgk_prefBool(NSString *domain, NSString *key, BOOL def) {
    Boolean exists = false;
    BOOL v = CFPreferencesGetAppBooleanValue((CFStringRef)key, (CFStringRef)domain, &exists);
    return exists ? v : def;
}

// 延伸带几何：半径/偏移取 Open 自身，长度/高度/开关取本 tweak
typedef struct {
    CGFloat radius;     // 65
    CGFloat offX;       // 3
    CGFloat offY;       // 9
    CGFloat bandLen;    // 朝屏幕中间延伸的横向长度
    CGFloat bandH;      // 贴底高度（从屏幕底往上）
    BOOL    sideLeft;   // YES=左弧 NO=右弧
} TGKArcGeom;

static TGKArcGeom tgk_arcGeomForSide(BOOL left) {
    TGKArcGeom g;
    g.radius  = (CGFloat)tgk_prefDouble(kOpenPrefsDomain, @"arcRadius", 65.0);
    g.offX    = (CGFloat)tgk_prefDouble(kOpenPrefsDomain, @"arcOffsetX", 3.0);
    g.offY    = (CGFloat)tgk_prefDouble(kOpenPrefsDomain, @"arcOffsetY", 9.0);
    g.bandLen = (CGFloat)tgk_prefDouble(kDefaultsDomain, kArcBandLengthKey, 80.0);
    g.bandH   = (CGFloat)tgk_prefDouble(kDefaultsDomain, kArcBandHeightKey, 44.0);
    if (g.radius < 10) g.radius = 65;
    if (g.offX < 0) g.offX = 0;
    if (g.offY < 0) g.offY = 0;
    if (g.bandLen < 0) g.bandLen = 0;
    if (g.bandH < 8) g.bandH = 8;
    g.sideLeft = left;
    return g;
}

// 该侧弧心 x（窗口坐标）
static CGFloat tgk_sideCenterX(BOOL left, CGFloat W, CGFloat offX, CGFloat radius) {
    return left ? (offX + radius) : (W - offX - radius);
}

// 触点是否落在「贴底延伸带」内（含原生弧在下缘的那部分）
//   条件：y >= H - bandH（只贴底，不向上加高）
//         左弧：x <= 左弧心 + bandLen（朝屏幕中间= x 增大方向）
//         右弧：x >= 右弧心 - bandLen（朝屏幕中间= x 减小方向）
static BOOL tgk_inBottomBand(CGPoint p, TGKArcGeom g, CGRect b) {
    CGFloat W = b.size.width, H = b.size.height;
    if (b.size.width < 10 || b.size.height < 10) return NO;
    if (p.y < H - g.bandH) return NO;
    if (p.x < 0 || p.x > W) return NO;
    CGFloat cx = tgk_sideCenterX(g.sideLeft, W, g.offX, g.radius);
    if (g.sideLeft) return (p.x <= cx + g.bandLen);
    return (p.x >= cx - g.bandLen);
}

// ---- v1.8.5 核心：在 UITouch 层统一改写坐标 ----
// 实测 v1.8.4：TOJBMETHOD081 就是动作入口（1297 次调用），它内部走 func_5cd40 取坐标，
// 该函数不经过 -[UIGestureRecognizer locationInView:]（hook 计数为 0），最终仍落回 UITouch。
// 所以唯一能覆盖「所有判定」的注入点是 UITouch 自己。
// 当年 A 方法被判"无效"其实是映射把轨迹压成单点（translation=0），不是 hook 不生效。
// ---- 共享状态：本次手势起点是否落在延伸带内（供后续 hook 判定上下文）----
static int g_bandSide = 0;              // 0=无 1=左 2=右
static CFAbsoluteTime g_bandTime = 0;

// v1.8.1：手势期间的「上下文窗口」。
// 实测 v1.8.0：pass 后 [m381] 连续 0、[begin] 0、[reset] —— 手势活不到 3s，
// 窗口只要覆盖到手势结束即可；短窗口可避免污染紧随其后的原生手势。
#define TGK_BAND_FLAG_WINDOW 1.2

static BOOL tgk_bandFlagActive(void) {
    if (g_bandSide == 0) return NO;
    return (CFAbsoluteTimeGetCurrent() - g_bandTime) < TGK_BAND_FLAG_WINDOW;
}

static void tgk_bandFlagTouch(void) {
    g_bandTime = CFAbsoluteTimeGetCurrent();   // 命中即续命，覆盖整段手势
}

// 日志降噪：m381 只记跳变、prevent 只记类名变化（否则几秒钟就灌满 2000 行上限）
static int  g_m381Last = -1;
static char g_prevPreventName[96] = {0};

// v1.9.0：trackingGestureActive（整条链总开关）取证状态
static int   g_tgaLast = -1;
static IMP   g_origTgaGet = NULL;
static IMP   g_origTgaSet = NULL;

static IMP g_origTouchLoc = NULL;

static CGPoint tgk_mapBandPoint(CGPoint raw, BOOL left);   // 前向声明（定义在后面）

static CGPoint tgk_touchLocationInView(id self, SEL _cmd, UIView *view) {
    // v1.9.0：坐标改写统一收拢到 041 的 -locationInView:（081 真正取值的地方）。
    // UITouch 层保持 100% 透传，避免两处同时改写把轨迹算歪。
    if (!g_origTouchLoc) return CGPointMake(-1, -1);
    return ((CGPoint(*)(id,SEL,id))g_origTouchLoc)(self, _cmd, view);
}

static CGPoint tgk_touchRawLocation(UITouch *touch) {
    if (!touch) return CGPointMake(-1, -1);
    if (g_origTouchLoc) return ((CGPoint(*)(id,SEL,id))g_origTouchLoc)(touch, @selector(locationInView:), nil);
    return [touch locationInView:nil];
}

static BOOL tgk_arcBandEnabled(void) {
    return tgk_prefBool(kDefaultsDomain, kArcBandEnabledKey, YES);
}

// 只对本目标类生效（防止万一 hook 到与父类共享的 IMP 时污染其它手势识别器）
static BOOL tgk_isArcRecognizer(id obj) {
    if (!obj) return NO;
    const char *nm = class_getName(object_getClass(obj));
    return (nm && strcmp(nm, "TOJBClass041") == 0);
}

// 该侧弧锚点角：朝屏幕中间的那一端。角度取 Open 自身 arcMenuStartAngle（默认 174）；
// 左弧按 180-θ 镜像。
static double tgk_sideAnchorAngle(BOOL left) {
    double start = tgk_prefDouble(kOpenPrefsDomain, @"arcMenuStartAngle", 174.0);
    if (start <= 0.0 || start >= 360.0) start = 174.0;
    return left ? (180.0 - start) : start;
}

// v1.9.0：弧上任意角度对应的屏幕点（窗口坐标）。
// 角度约定按 Open 自身：0°=+x，顺时针为正（y 向下）；左弧按 180-θ 镜像。
static CGPoint tgk_arcPointAtAngle(BOOL left, double ang) {
    CGRect b = tgk_screenBounds();
    double radius = tgk_prefDouble(kOpenPrefsDomain, @"arcRadius", 65.0);
    double offX   = tgk_prefDouble(kOpenPrefsDomain, @"arcOffsetX", 3.0);
    double offY   = tgk_prefDouble(kOpenPrefsDomain, @"arcOffsetY", 9.0);
    if (radius < 10.0) radius = 65.0;
    double rad = ang * 3.14159265358979323846 / 180.0;
    CGFloat cx = (CGFloat)(left ? (offX + radius) : (b.size.width - offX - radius));
    CGFloat cy = (CGFloat)(b.size.height - offY - radius);
    return CGPointMake(cx + (CGFloat)(radius * cos(rad)), cy + (CGFloat)(radius * sin(rad)));
}

// v1.8.3：映射必须按「纵向位移」算！
// 实测 v1.8.2 日志：老板在带内是往上滑的（from y 902 -> 731，纵向 170pt，横向 x 几乎不动），
// 而 v1.8.2 用 raw.x 算进度 => 映射点几乎恒定 (301.7,833.7) => translation ≈ 0
// => Open 认为「手指没动」，手势虽 Began->Changed->Ended 走完，菜单也不弹。
// 现在改成：把「向上滑多远」换算成「沿弧扫多少度」，让 locationInView 返回一串沿弧推进的点，
// 完整复刻原生手势在弧上扫过的轨迹。
static CGPoint g_bandStartPt = {0, 0};
static CGPoint g_lastRaw = {0, 0};        // v1.9.2：手指最新的原始窗口坐标（选菜换算用）
static int g_locLogCnt = 0;               // 映射日志降噪：每 4 次记 1 次
static int g_m081Cnt = 0;                 // 081 日志降噪（每 32 次记 1 次）

// v1.9.1：映射必须「连续且可逆」！
// v1.9.0 实测：菜单能弹出（182/trackingGestureActive 那条链已通），但菜单"卡住"选不了。
// 日志证据：手指一直在动 raw y = 899 -> 832 -> 807 -> 783，而 map 恒定 (77.0,793.6)。
// 原因：t = (start.y - raw.y)/60，上滑 100pt+ 后 t 早就 >1 被 clamp，
//       映射点钉死在弧末端（-82°）。Open 的选菜 handler（081 里 g_flag==1 分支
//       调到 0xc50，传 p 和 anchor）每次都收到这个恒定点 => 选中项永不移动 => 卡住。
// 修法：把「扫角量程」放大到真实滑动距离（默认 130pt），且保持线性可逆
//       —— 手指下移角度就回退，p 全程跟着手指走，才能像原生一样连续选菜单。
static double g_lastAmp = 0.0;            // 供日志显示本次映射扫过的角度
static double g_lastT   = 0.0;            // 手指行程比例 0..1（选菜索引换算用）

// ---- v1.9.3：按钮中心标定 ----
// v1.9.2 实测：TOJBMETHOD098（按钮 frame 命中测试）在带内手势中一次都没被调用，
// 说明选菜走的是 081 的 g_flag==1 分支：handler[0xc50](p, anchor)。
// 而 p 就是我们 041 -locationInView: 返回的点。
// 弧映射（r=65、88° 均分）与真实按钮中心不重合 => 能滑到全部项，但「位置对不上」，
// 手指稍微一动就错位好几项。修法：把 p 插值到「按钮中心链」上，
// 手指行程 t 与按钮顺序严格一一对应，p 必然穿过每个按钮中心。
#define TGK_MAX_BTN 16
static CGPoint g_btnCtr[TGK_MAX_BTN];
static int     g_btnN     = 0;            // 0 = 未标定
static int     g_btnSide  = 0;            // 1=左 2=右
static int     g_btnRetry = 0;            // 标定失败重试计数

static id tgk_findMenuInView(id v, int depth) {
    if (!v || depth > 14) return nil;
    const char *cn = object_getClassName(v);
    if (cn && (strcmp(cn, "TOJBClass004") == 0 || strcmp(cn, "TOJBClass009") == 0)) return v;
    SEL sSub = @selector(subviews);
    if (![v respondsToSelector:sSub]) return nil;
    id subs = ((id(*)(id,SEL))objc_msgSend)(v, sSub);
    NSUInteger n = subs ? ((NSUInteger(*)(id,SEL))objc_msgSend)(subs, @selector(count)) : 0;
    for (NSUInteger i = 0; i < n; i++) {
        id s = ((id(*)(id,SEL,NSUInteger))objc_msgSend)(subs, @selector(objectAtIndexedSubscript:), i);
        id r = tgk_findMenuInView(s, depth + 1);
        if (r) return r;
    }
    return nil;
}

// 在指定侧读一个菜单实例的按钮中心，成功返回按钮数（>0），失败返回 0
static int tgk_readButtons(id menu, int side, CGPoint *out, int cap) {
    if (!menu) return 0;
    SEL sBtns = NSSelectorFromString(@"buttons");
    if (![menu respondsToSelector:sBtns]) return 0;
    id btns = ((id(*)(id,SEL))objc_msgSend)(menu, sBtns);
    if (!btns) return 0;
    NSUInteger cnt = ((NSUInteger(*)(id,SEL))objc_msgSend)(btns, @selector(count));
    if (cnt < 2) return 0;
    if (cnt > (NSUInteger)cap) cnt = (NSUInteger)cap;

    SEL sBg = NSSelectorFromString(@"backgroundView");
    id bg = [menu respondsToSelector:sBg] ? ((id(*)(id,SEL))objc_msgSend)(menu, sBg) : nil;

    CGRect scr = tgk_screenBounds();
    double sumX = 0.0;
    int k = 0;
    NSInteger tags[TGK_MAX_BTN];
    CGPoint  tmp[TGK_MAX_BTN];
    for (NSUInteger i = 0; i < cnt; i++) {
        id btn = ((id(*)(id,SEL,NSUInteger))objc_msgSend)(btns, @selector(objectAtIndexedSubscript:), i);
        if (!btn) continue;
        CGRect f = ((CGRect(*)(id,SEL))objc_msgSend)(btn, @selector(frame));
        if (f.size.width <= 0.0 || f.size.height <= 0.0) continue;
        CGPoint c = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
        CGPoint w = c;
        if (bg && [bg respondsToSelector:@selector(convertPoint:toView:)]) {
            w = ((CGPoint(*)(id,SEL,CGPoint,id))objc_msgSend)(bg, @selector(convertPoint:toView:), c, nil);
        }
        NSInteger tg = ((NSInteger(*)(id,SEL))objc_msgSend)(btn, NSSelectorFromString(@"tag"));
        // 按 tag 插入排序：原生 098 用 button.tag 作 items 索引，tag 顺序才是逻辑顺序
        int j = k - 1;
        while (j >= 0 && tags[j] > tg) {
            tags[j+1] = tags[j]; tmp[j+1] = tmp[j]; j--;
        }
        tags[j+1] = tg; tmp[j+1] = w; k++;
        sumX += w.x;
    }
    if (k < 2) return 0;
    double avgX = sumX / (double)k;
    // 左右侧校验：左侧按钮整体应在屏幕左半，右侧在右半
    if (side == 1 && avgX > scr.size.width * 0.5) return 0;
    if (side == 2 && avgX < scr.size.width * 0.5) return 0;
    for (int i = 0; i < k; i++) out[i] = tmp[i];
    return k;
}

static void tgk_calibrateButtons(int side) {
    g_btnSide  = side;
    g_btnN     = 0;
    id app = ((id(*)(id,SEL))objc_msgSend)((id)objc_getClass("UIApplication"), @selector(sharedApplication));
    if (!app) return;
    SEL sWin = @selector(windows);
    if (![app respondsToSelector:sWin]) return;
    id wins = ((id(*)(id,SEL))objc_msgSend)(app, sWin);
    NSUInteger wn = wins ? ((NSUInteger(*)(id,SEL))objc_msgSend)(wins, @selector(count)) : 0;
    for (NSUInteger i = 0; i < wn && g_btnN == 0; i++) {
        id w = ((id(*)(id,SEL,NSUInteger))objc_msgSend)(wins, @selector(objectAtIndexedSubscript:), i);
        id menu = tgk_findMenuInView(w, 0);
        if (!menu) continue;
        CGPoint buf[TGK_MAX_BTN];
        int n = tgk_readButtons(menu, side, buf, TGK_MAX_BTN);
        if (n >= 2) {
            memcpy(g_btnCtr, buf, sizeof(CGPoint) * (size_t)n);
            g_btnN = n;
        }
    }
    if (g_btnN >= 2) {
        tgk_arcBandLog([NSString stringWithFormat:
            @"[mbtn] n=%d side=%d first=(%.1f,%.1f) last=(%.1f,%.1f)",
            g_btnN, side, g_btnCtr[0].x, g_btnCtr[0].y,
            g_btnCtr[g_btnN-1].x, g_btnCtr[g_btnN-1].y]);
    } else {
        // 标定失败：保持 g_btnRetry 递增，让 locationInView 的节流重试继续生效
    }
}

// 滑多少 pt 视为滑完整个菜单（默认 220pt，较 130 更不敏感，便于逐项定位）
static double tgk_bandSweepDistance(void) {
    double d = tgk_prefDouble(kDefaultsDomain, @"arcBandSweepDist", 220.0);
    if (d < 20.0) d = 220.0;
    return d;
}

static CGPoint tgk_mapBandPoint(CGPoint raw, BOOL left) {
    double up = g_bandStartPt.y - raw.y;      // 向上滑为正，向下滑为负（可逆）
    double t = up / tgk_bandSweepDistance();
    g_lastT = t = (t < 0.0) ? 0.0 : (t > 1.0 ? 1.0 : t);

    // 优先：按钮中心链插值（位置与图标严格对应）
    if (g_btnN >= 2 && g_btnSide == (left ? 1 : 2)) {
        double idx = t * (double)(g_btnN - 1);
        int i = (int)idx;
        if (i >= g_btnN - 1) i = g_btnN - 2;
        if (i < 0) i = 0;
        double f = idx - (double)i;
        CGPoint a = g_btnCtr[i], b2 = g_btnCtr[i + 1];
        g_lastAmp = idx;                      // 复用该字段：日志显示当前落到的项序号
        return CGPointMake(a.x + (b2.x - a.x) * f, a.y + (b2.y - a.y) * f);
    }

    // 退化：沿弧映射（按钮标定不到时保持原行为，不回归）
    double amp = t * 90.0;
    if (amp > 88.0) amp = 88.0;
    g_lastAmp = amp;

    double ang = tgk_sideAnchorAngle(left) + (left ? -amp : amp);
    return tgk_arcPointAtAngle(left, ang);
}

// 手指纵向行程比例 0..1（选菜索引换算用，与映射同量程）
static double tgk_bandTravelT(void) {
    double up = g_bandStartPt.y - g_lastRaw.y;
    double t = up / tgk_bandSweepDistance();
    if (t < 0.0) t = 0.0;
    if (t > 1.0) t = 1.0;
    return t;
}

static void tgk_tryInstall098(void);      // 前向：菜单选菜 hook 的懒装配兜底
static IMP g_orig098a = NULL;             // 前向：TOJBClass004 选菜原始 IMP
static IMP g_orig098b = NULL;             // 前向：TOJBClass009 选菜原始 IMP

// 映射模式：0=不映射 1=固定到该侧弧内侧端点 2=保持方向、半径钳到弧上
static int tgk_bandMapMode(void) {
    return (int)tgk_prefDouble(kDefaultsDomain, @"arcBandMapMode", 0.0);  // v1.8.5 起默认关：坐标改在 UITouch 层
}

// ---- hook 1：- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldReceiveTouch:(UITouch *)touch ----
static IMP g_origShouldReceive = NULL;

static BOOL tgk_shouldReceiveTouch(id self, SEL _cmd, id gr, UITouch *touch) {
    BOOL orig = YES;
    if (g_origShouldReceive) {
        orig = ((BOOL(*)(id,SEL,id,id))g_origShouldReceive)(self, _cmd, gr, touch);
    }
    if (orig) return YES;                 // 原生已放行：零干预
    if (!tgk_isArcRecognizer(self)) return NO;   // 不是目标识别器：完全透传
    BOOL bandOn = tgk_arcBandEnabled();
    if (!bandOn) return NO;               // 开关关闭：完全走原生

    CGPoint p = CGPointMake(-1, -1);
    // 必须取「未经我们映射」的原始坐标，否则会拿映射点去判带内，永远判不中
    @try { p = tgk_touchRawLocation(touch); } @catch (NSException *e) {}
    if (p.x < 0 || p.y < 0) return NO;

    CGRect b = tgk_screenBounds();
    TGKArcGeom gl = tgk_arcGeomForSide(YES);
    TGKArcGeom gr2 = tgk_arcGeomForSide(NO);
    BOOL hitL = tgk_inBottomBand(p, gl, b);
    BOOL hitR = tgk_inBottomBand(p, gr2, b);
    if (hitL || hitR) {
        g_bandSide = hitL ? 1 : 2;
        g_bandTime = CFAbsoluteTimeGetCurrent();
        g_bandStartPt = p;                // 记录起点：映射按纵向位移换算扫角
        g_lastRaw = p;
        g_locLogCnt = 0;
        g_m381Last = -1;
        g_tgaLast = -1;
        g_prevPreventName[0] = '\0';      // 新手势：降噪基线重置
        if (!g_orig098a || !g_orig098b) tgk_tryInstall098();   // 菜单类懒加载兜底
        tgk_calibrateButtons(hitL ? 1 : 2);                    // v1.9.3：标定该侧菜单按钮中心链
        tgk_arcBandLog([NSString stringWithFormat:
            @"[pass] pt=(%.1f,%.1f) side=%@ len=%.0f scr=%.0fx%.0f",
            p.x, p.y, hitL ? @"L" : @"R",
            hitL ? gl.bandLen : gr2.bandLen, b.size.width, b.size.height]);
        return YES;                        // 放行：让识别器开始跟踪 -> 手势 Began -> 菜单弹出
    }
    tgk_arcBandLog([NSString stringWithFormat:
        @"[reject] pt=(%.1f,%.1f) scr=%.0fx%.0f", p.x, p.y, b.size.width, b.size.height]);
    return NO;
}

// ---- hook 2：- (BOOL)gestureRecognizerShouldBegin: —— 第二道闸 ----
// v1.9.0 关键发现（静态反汇编 TOJBClass041 全部 17 个方法后确认）：
//   · TOJBMETHOD182:(CGPoint) 是全二进制里**唯一**把 trackingGestureActive 置 YES 的地方，
//     它同时把实参存成全局 anchor 点（0x948c90）、把 g_flag 清零。
//   · gestureRecognizerShouldBegin: 第一句就是 if (!trackingGestureActive) return NO;
//   · TOJBMETHOD081:（真正的动作体）第一句是 if (!trackingGestureActive) return;
//   · TOJBMETHOD381 只是派生 getter（trackingGestureActive || flag || state==1/2），不是闸门。
//   => 延伸带之所以「有反应但不弹菜单」：我们从没走过 182，trackingGestureActive 永远是 NO，
//      081 每帧空转返回，自然既没有 [loc] 也没有 [p182]。
//   本版：带内手势 Began 时自己调一次原生 182（anchor 取该侧弧起始角上的点），把开关打开。
static IMP g_origShouldBegin = NULL;
static IMP g_orig182 = NULL;              // 前向：shouldBegin 里要主动调用原生 182
static IMP g_setAdjIMP = NULL;            // setIsAdjustingMode: 的原生 IMP（装配时填入）

static BOOL tgk_shouldBegin(id self, SEL _cmd, id gr) {
    BOOL r = YES;
    if (g_origShouldBegin) r = ((BOOL(*)(id,SEL,id))g_origShouldBegin)(self, _cmd, gr);
    if (tgk_isArcRecognizer(self) && tgk_bandFlagActive()) {
        BOOL left = (g_bandSide == 1);
        CGPoint anchor = tgk_arcPointAtAngle(left, tgk_sideAnchorAngle(left));
        if (g_orig182) {
            ((void(*)(id,SEL,CGPoint))g_orig182)(self, NSSelectorFromString(@"TOJBMETHOD182:"), anchor);
        }
        // 182 内部会通过一个 block 决定 isAdjustingMode（长按调整菜单时才是 YES）。
        // 延伸带是「新起手势」，强制关掉，避免 081 走调整分支。
        SEL sAdj = NSSelectorFromString(@"setIsAdjustingMode:");
        if (g_setAdjIMP) {
            ((void(*)(id,SEL,BOOL))g_setAdjIMP)(self, sAdj, NO);
        }
        tgk_arcBandLog([NSString stringWithFormat:
            @"[begin] orig=%d -> YES p182anchor=(%.1f,%.1f)",
            r ? 1 : 0, anchor.x, anchor.y]);
        tgk_bandFlagTouch();
        return YES;                       // 带内手势一律放行 Began
    }
    return r;
}

// ---- hook 3：- (BOOL)canBePreventedByGestureRecognizer: —— 谁在抢这个手势 ----
// 原生返回 1 = 本识别器可被对方 prevent。延伸带手势期间强制 0（不让系统 home 手势抢走）。
// 实测抢手：UIImmediateEdgeSwipe / _UIPendingEdgeSwipe / SBFluidSwitcherScreenEdgePan /
//           UIScreenEdgePan / _UIDirectTouchObserver
static IMP g_origCanBePrevented = NULL;

static BOOL tgk_canBePreventedBy(id self, SEL _cmd, id other) {
    BOOL r = YES;
    if (g_origCanBePrevented) r = ((BOOL(*)(id,SEL,id))g_origCanBePrevented)(self, _cmd, other);
    if (!tgk_isArcRecognizer(self)) return r;
    if (!tgk_bandFlagActive()) return r;
    const char *nm = other ? class_getName(object_getClass(other)) : "nil";
    if (strncmp(nm, g_prevPreventName, sizeof(g_prevPreventName) - 1) != 0) {
        strncpy(g_prevPreventName, nm, sizeof(g_prevPreventName) - 1);
        g_prevPreventName[sizeof(g_prevPreventName) - 1] = '\0';
        tgk_arcBandLog([NSString stringWithFormat:@"[prevent] other=%s orig=%d -> NO", nm, r ? 1 : 0]);
    }
    tgk_bandFlagTouch();
    return NO;
}

// ---- hook 4：- (void)reset —— 手势被取消时唯一会走这里，是「Began 后夭折」的硬证据 ----
static IMP g_origReset = NULL;

static void tgk_reset(id self, SEL _cmd) {
    if (tgk_isArcRecognizer(self) && tgk_bandFlagActive()) {
        tgk_arcBandLog(@"[reset] gesture reset");
        // v1.8.3 关键修复：手势一结束立刻清 flag。
        // v1.8.2 靠 1.2s 时间窗，结果紧随其后的「原生弧区手势」被误判成带内手势，
        // locationInView 被我们改掉 => 老板实测「原生菜单偶尔错位」。
        g_bandSide = 0;
        g_bandTime = 0;
    }
    if (g_origReset) ((void(*)(id,SEL))g_origReset)(self, _cmd);
}

// ---- hook 5：- (BOOL)TOJBMETHOD381 —— 触发区判定 ----
// v1.8.4 实测：带内手势 [m381] 恒为 0；且 081（动作入口）在带内被调 1297 次，
// 说明 target 确实在跑，只是判定为「不在区内」。
// v1.8.5：不再强制 YES —— 坐标已在 UITouch 层换成弧内点，此判定应自然翻成 1。
// 保留日志用来验证映射是否真的被它读到。
static IMP g_orig381 = NULL;

static BOOL tgk_method381(id self, SEL _cmd) {
    BOOL r = YES;
    if (g_orig381) r = ((BOOL(*)(id,SEL))g_orig381)(self, _cmd);
    if (tgk_isArcRecognizer(self) && tgk_bandFlagActive()) {
        int cur = r ? 1 : 0;
        if (cur != g_m381Last) {
            g_m381Last = cur;
            tgk_arcBandLog([NSString stringWithFormat:@"[m381] %d", cur]);
        }
        tgk_bandFlagTouch();
    }
    return r;
}

// ---- hook 5b（v1.8.4）：- (void)TOJBMETHOD081:(id) —— 041 自己的单参方法 ----
// 041 无 handler，但 081 签名 v24@0:8@16 恰好是「action 收到识别器」的形状，
// 极可能就是目标动作入口。记录它是否被调、参数是什么类。
static IMP g_orig081 = NULL;

static void tgk_method081(id self, SEL _cmd, id arg) {
    if (tgk_isArcRecognizer(self) && tgk_bandFlagActive()) {
        // v1.9.3 降噪：081 每帧调几十次，原来把 2000 行日志上限刷满，看不到 m098/mbtn
        if ((g_m081Cnt++ & 31) == 0) {
            const char *nm = arg ? class_getName(object_getClass(arg)) : "nil";
            tgk_arcBandLog([NSString stringWithFormat:@"[m081] arg=%s", nm]);
        }
        tgk_bandFlagTouch();
    }
    if (g_orig081) ((void(*)(id,SEL,id))g_orig081)(self, _cmd, arg);
}

// ---- hook 6b：- (CGPoint)locationInView:(UIView *)view —— ★ 081 的取坐标来源 ----
// 反汇编确认：081 -> func_5cd40 -> 最终就是 [self locationInView:]（041 自己），
// 不是 UITouch。所以这里必须返回合成轨迹，否则 Open 拿到的永远是带外的原始点。
// 合成方式：起点 = 该侧弧起始角；随后随纵向位移沿弧扫 88°，复刻原生手势在弧上的轨迹。
static IMP g_origLocation = NULL;

static CGPoint tgk_locationInView(id self, SEL _cmd, UIView *view) {
    if (!g_origLocation || !self) return CGPointMake(-1, -1);
    if (!tgk_isArcRecognizer(self) || !tgk_bandFlagActive()) {
        return ((CGPoint(*)(id,SEL,id))g_origLocation)(self, _cmd, view);   // 非带内：零干预
    }
    CGPoint raw = ((CGPoint(*)(id,SEL,id))g_origLocation)(self, _cmd, nil); // 窗口坐标原始点
    g_lastRaw = raw;                                                       // 选菜索引换算基准
    BOOL left = (g_bandSide == 1);
    // 按钮链还没标定（菜单可能是本次手势才创建）：节流重试
    if (g_btnN < 2 && (g_btnRetry++ & 15) == 0) tgk_calibrateButtons(g_bandSide);
    CGPoint np = tgk_mapBandPoint(raw, left);
    tgk_bandFlagTouch();
    if ((g_locLogCnt++ & 7) == 0) {
        if (g_btnN >= 2) {
            tgk_arcBandLog([NSString stringWithFormat:
                @"[loc] raw=(%.1f,%.1f) t=%.2f idx=%.2f map=(%.1f,%.1f) n=%d",
                raw.x, raw.y, g_lastT, g_lastAmp, np.x, np.y, g_btnN]);
        } else {
            tgk_arcBandLog([NSString stringWithFormat:
                @"[loc] raw=(%.1f,%.1f) amp=%.1f map=(%.1f,%.1f) n=0(arc)",
                raw.x, raw.y, g_lastAmp, np.x, np.y]);
        }
    }
    if (view == nil) return np;
    return [(UIView *)view convertPoint:np fromView:nil];
}

// ---- hook 6e（v1.9.2）：- (id)TOJBMETHOD098:(CGPoint)p —— ★ 真正的选菜判定 ----
// 静态反汇编 TOJBClass004 / TOJBClass009 的 TOJBMETHOD098:(CGPoint) 得到其全部逻辑：
//     pv = [backgroundView convertPoint:p fromView:self]
//     for (button in buttons)
//         if (CGRectContainsPoint(button.frame, pv)) return items[button.tag];
//     return nil;
// 也就是说「选中哪一项」是**纯矩形命中测试**（不是按角度算的）。
// 这就解释了为什么延伸带只能点动两个图标：我们合成的点沿 r=65 的环走，
// 只擦过两个按钮的 frame，其余全在矩形外 -> 高亮永远停在那一两个上。
// 修法（对应老板「只喂给原本那个区域」的要求）：只在延伸带手势期间，
// 按手指纵向行程把菜单项索引导出来，直接返回 items[idx]，
// 不再依赖我们这个点在不在按钮矩形里。原生弧区手势完全不受影响。
static BOOL tgk_isMenuMesh(id obj) {
    if (!obj) return NO;
    const char *nm = class_getName(object_getClass(obj));
    if (!nm) return NO;
    return (strcmp(nm, "TOJBClass004") == 0 || strcmp(nm, "TOJBClass009") == 0);
}

// g_orig098a / g_orig098b 已在上面前向声明（shouldReceiveTouch 兜底要用）。

static id tgk_method098_core(id self, SEL _cmd, CGPoint pt, IMP o) {
    id hit = NULL;
    if (o) hit = ((id(*)(id,SEL,CGPoint))o)(self, _cmd, pt);

    if (!tgk_bandFlagActive() || !tgk_isMenuMesh(self)) return hit;

    id items = ((id(*)(id,SEL))objc_msgSend)(self, NSSelectorFromString(@"items"));
    NSUInteger n = 0;
    if (items) n = ((NSUInteger(*)(id,SEL))objc_msgSend)(items, @selector(count));
    if (n == 0) return hit;

    double t = tgk_bandTravelT();
    NSUInteger idx = (NSUInteger)llround(t * (double)(n - 1));
    if (idx >= n) idx = n - 1;
    id ours = ((id(*)(id,SEL,NSUInteger))objc_msgSend)(items,
                 @selector(objectAtIndexedSubscript:), idx);

    if ((g_locLogCnt++ & 7) == 0) {
        NSUInteger hi = NSNotFound;
        if (hit) hi = ((NSUInteger(*)(id,SEL,id))objc_msgSend)(
                          items, @selector(indexOfObjectIdenticalTo:), hit);
        NSInteger hitIdx = (hi == NSNotFound) ? -1 : (NSInteger)hi;
        tgk_arcBandLog([NSString stringWithFormat:
            @"[m098] n=%lu t=%.2f idx=%lu hit=%ld pt=(%.1f,%.1f)",
            (unsigned long)n, t, (unsigned long)idx, (long)hitIdx, pt.x, pt.y]);
    }
    tgk_bandFlagTouch();
    return ours ? ours : hit;
}

static id tgk_method098_a(id self, SEL _cmd, CGPoint pt) {
    return tgk_method098_core(self, _cmd, pt, g_orig098a);
}

static id tgk_method098_b(id self, SEL _cmd, CGPoint pt) {
    return tgk_method098_core(self, _cmd, pt, g_orig098b);
}

// 菜单类可能是懒加载的（首次弹菜单才注册），装配时找不到就再试一次
static void tgk_tryInstall098(void) {
    SEL sel098 = NSSelectorFromString(@"TOJBMETHOD098:");
    if (!g_orig098a) {
        Class m4 = objc_getClass("TOJBClass004");
        if (m4) {
            Method x = class_getInstanceMethod(m4, sel098);
            if (x) g_orig098a = method_setImplementation(x, (IMP)tgk_method098_a);
        }
    }
    if (!g_orig098b) {
        Class m9 = objc_getClass("TOJBClass009");
        if (m9) {
            Method x = class_getInstanceMethod(m9, sel098);
            if (x) g_orig098b = method_setImplementation(x, (IMP)tgk_method098_b);
        }
    }
}

// ---- hook 6c：- (void)setState:(long long)s —— 状态机取证（0=Possible 1=Began 2=Changed 3=Ended 4=Cancelled 5=Failed）----
static IMP g_origSetState = NULL;

static void tgk_setState(id self, SEL _cmd, long long st) {
    if (tgk_isArcRecognizer(self) && tgk_bandFlagActive()) {
        tgk_arcBandLog([NSString stringWithFormat:@"[state] -> %lld", st]);
        tgk_bandFlagTouch();
    }
    if (g_origSetState) ((void(*)(id,SEL,long long))g_origSetState)(self, _cmd, st);
}

// ---- hook 6d：- (void)touchesCancelled:(id)withEvent: —— 被谁取消的直接证据 ----
static IMP g_origTouchesCancelled = NULL;

static void tgk_touchesCancelled(id self, SEL _cmd, id touches, id event) {
    if (tgk_isArcRecognizer(self) && tgk_bandFlagActive()) {
        tgk_arcBandLog(@"[cancel] touchesCancelled");
        tgk_bandFlagTouch();
    }
    if (g_origTouchesCancelled) ((void(*)(id,SEL,id,id))g_origTouchesCancelled)(self, _cmd, touches, event);
}

// ---- hook 5c（v1.9.0）：trackingGestureActive —— 整条链的总开关，只记变化 ----
// 状态变量已上移到共享状态区（shouldReceiveTouch 里要重置 g_tgaLast）。

static BOOL tgk_tgaGetter(id self, SEL _cmd) {
    BOOL r = NO;
    if (g_origTgaGet) r = ((BOOL(*)(id,SEL))g_origTgaGet)(self, _cmd);
    if (tgk_isArcRecognizer(self) && tgk_bandFlagActive()) {
        int cur = r ? 1 : 0;
        if (cur != g_tgaLast) {
            g_tgaLast = cur;
            tgk_arcBandLog([NSString stringWithFormat:@"[tga] GET -> %d", cur]);
        }
        tgk_bandFlagTouch();
    }
    return r;
}

static void tgk_tgaSetter(id self, SEL _cmd, BOOL v) {
    if (tgk_isArcRecognizer(self) && tgk_bandFlagActive()) {
        tgk_arcBandLog([NSString stringWithFormat:@"[tga] SET %d", v ? 1 : 0]);
        tgk_bandFlagTouch();
    }
    if (g_origTgaSet) ((void(*)(id,SEL,BOOL))g_origTgaSet)(self, _cmd, v);
}

// ---- hook 6：- (void)TOJBMETHOD182:(CGPoint)p —— 「开始跟踪」入口（置 trackingGestureActive=YES + 存 anchor）----
// g_orig182 已在前面前向声明（shouldBegin 需要主动调用它）。
static void tgk_method182(id self, SEL _cmd, CGPoint p) {
    if (tgk_isArcRecognizer(self) && tgk_bandFlagActive()) {
        tgk_bandFlagTouch();              // 手势仍在推进：窗口续命
        if ((g_locLogCnt++ & 7) == 0) {
            tgk_arcBandLog([NSString stringWithFormat:@"[p182] (%.1f,%.1f)", p.x, p.y]);
        }
        int mode = tgk_bandMapMode();
        if (mode == 0) {                  // 不做二次映射：UITouch 层已处理
            if (g_orig182) ((void(*)(id,SEL,CGPoint))g_orig182)(self, _cmd, p);
            return;
        }
        CGPoint np = p;
        if (mode == 1) {
            np = tgk_mapBandPoint(p, g_bandSide == 1);
        } else if (mode == 2) {
            CGRect b = tgk_screenBounds();
            double radius = tgk_prefDouble(kOpenPrefsDomain, @"arcRadius", 65.0);
            double offX   = tgk_prefDouble(kOpenPrefsDomain, @"arcOffsetX", 3.0);
            double offY   = tgk_prefDouble(kOpenPrefsDomain, @"arcOffsetY", 9.0);
            if (radius < 10.0) radius = 65.0;
            CGFloat cx = (CGFloat)((g_bandSide == 1) ? (offX + radius)
                                                     : (b.size.width - offX - radius));
            CGFloat cy = (CGFloat)(b.size.height - offY - radius);
            double dx = p.x - cx, dy = p.y - cy;
            double len = sqrt(dx * dx + dy * dy);
            if (len > 1.0) {
                np = CGPointMake(cx + (CGFloat)(dx / len * radius),
                                 cy + (CGFloat)(dy / len * radius));
            }
        }
        if ((g_locLogCnt++ & 3) == 0) {
            tgk_arcBandLog([NSString stringWithFormat:
                @"[p182-map] m=%d from=(%.1f,%.1f) to=(%.1f,%.1f)",
                mode, p.x, p.y, np.x, np.y]);
        }
        p = np;
    }
    if (g_orig182) ((void(*)(id,SEL,CGPoint))g_orig182)(self, _cmd, p);
}

// ---- 装配 ----
static void tgk_installArcBand(void) {
    if (g_arcBandInstalled) return;
    Class c = objc_getClass("TOJBClass041");
    if (!c) return;

    SEL selRecv = @selector(gestureRecognizer:shouldReceiveTouch:);
    Method mRecv = class_getInstanceMethod(c, selRecv);
    if (!mRecv) return;
    // 记录是否与父类共享 IMP（共享时仍可 hook：函数内有 tgk_isArcRecognizer 保护）
    Class sup = class_getSuperclass(c);
    Method mSup = sup ? class_getInstanceMethod(sup, selRecv) : NULL;
    BOOL shared = (mSup && method_getImplementation(mSup) == method_getImplementation(mRecv));

    g_origShouldReceive = method_setImplementation(mRecv, (IMP)tgk_shouldReceiveTouch);

    SEL sel182 = NSSelectorFromString(@"TOJBMETHOD182:");
    Method m182 = class_getInstanceMethod(c, sel182);
    if (m182) {
        g_orig182 = method_setImplementation(m182, (IMP)tgk_method182);
    }

    // v1.8.0：手势竞争链取证 —— Began 闸 / 被谁 prevent / 中途 reset / 触发区判定
    SEL selBegin = @selector(gestureRecognizerShouldBegin:);
    Method mBegin = class_getInstanceMethod(c, selBegin);
    if (mBegin) g_origShouldBegin = method_setImplementation(mBegin, (IMP)tgk_shouldBegin);

    SEL selPrev = @selector(canBePreventedByGestureRecognizer:);
    Method mPrev = class_getInstanceMethod(c, selPrev);
    if (mPrev) g_origCanBePrevented = method_setImplementation(mPrev, (IMP)tgk_canBePreventedBy);

    SEL selReset = @selector(reset);
    Method mReset = class_getInstanceMethod(c, selReset);
    if (mReset) g_origReset = method_setImplementation(mReset, (IMP)tgk_reset);

    SEL sel381 = NSSelectorFromString(@"TOJBMETHOD381");
    Method m381 = class_getInstanceMethod(c, sel381);
    if (m381) g_orig381 = method_setImplementation(m381, (IMP)tgk_method381);

    // v1.9.0：总开关取证（getter + setter）
    SEL selTgaG = NSSelectorFromString(@"trackingGestureActive");
    Method mTgaG = class_getInstanceMethod(c, selTgaG);
    if (mTgaG) g_origTgaGet = method_setImplementation(mTgaG, (IMP)tgk_tgaGetter);

    SEL selTgaS = NSSelectorFromString(@"setTrackingGestureActive:");
    Method mTgaS = class_getInstanceMethod(c, selTgaS);
    if (mTgaS) g_origTgaSet = method_setImplementation(mTgaS, (IMP)tgk_tgaSetter);

    SEL selAdj = NSSelectorFromString(@"setIsAdjustingMode:");
    Method mAdj = class_getInstanceMethod(c, selAdj);
    if (mAdj) g_setAdjIMP = method_getImplementation(mAdj);

    // v1.8.2：locationInView:（核心候选）+ 状态机/取消取证
    // 基类方法一律走 addMethod，避免把 UIGestureRecognizer 全局改掉。
    BOOL locOK = NO, stateOK = NO, cancelOK = NO;

    SEL selLoc = @selector(locationInView:);
    Method mLoc = class_getInstanceMethod(c, selLoc);
    if (mLoc) {
        IMP o = method_getImplementation(mLoc);
        if (class_addMethod(c, selLoc, (IMP)tgk_locationInView, method_getTypeEncoding(mLoc))) {
            g_origLocation = o;
        } else {
            g_origLocation = method_setImplementation(mLoc, (IMP)tgk_locationInView);
        }
        locOK = (g_origLocation != NULL);
    }

    SEL selState = NSSelectorFromString(@"setState:");
    Method mState = class_getInstanceMethod(c, selState);
    if (mState) {
        IMP o = method_getImplementation(mState);
        if (class_addMethod(c, selState, (IMP)tgk_setState, method_getTypeEncoding(mState))) {
            g_origSetState = o;
        } else {
            g_origSetState = method_setImplementation(mState, (IMP)tgk_setState);
        }
        stateOK = (g_origSetState != NULL);
    }

    SEL selCanc = @selector(touchesCancelled:withEvent:);
    Method mCanc = class_getInstanceMethod(c, selCanc);
    if (mCanc) {
        IMP o = method_getImplementation(mCanc);
        if (class_addMethod(c, selCanc, (IMP)tgk_touchesCancelled, method_getTypeEncoding(mCanc))) {
            g_origTouchesCancelled = o;
        } else {
            g_origTouchesCancelled = method_setImplementation(mCanc, (IMP)tgk_touchesCancelled);
        }
        cancelOK = (g_origTouchesCancelled != NULL);
    }

    // v1.8.4：081（动作入口）
    SEL sel081 = NSSelectorFromString(@"TOJBMETHOD081:");
    Method m081 = class_getInstanceMethod(c, sel081);
    if (m081) g_orig081 = method_setImplementation(m081, (IMP)tgk_method081);

    // v1.9.0：UITouch 层只保留 hook 以便取「未映射的原始坐标」，改写统一在 041 层做
    Class tc = objc_getClass("UITouch");
    SEL selTL = @selector(locationInView:);
    Method mTL = tc ? class_getInstanceMethod(tc, selTL) : NULL;
    if (mTL) {
        g_origTouchLoc = method_setImplementation(mTL, (IMP)tgk_touchLocationInView);
    }

    // v1.9.2：菜单选菜判定（纯 frame 命中测试）——延伸带手势期间改按行程给索引
    BOOL m098 = NO;
    SEL sel098 = NSSelectorFromString(@"TOJBMETHOD098:");
    Class m4 = objc_getClass("TOJBClass004");
    if (m4) {
        Method x = class_getInstanceMethod(m4, sel098);
        if (x) { g_orig098a = method_setImplementation(x, (IMP)tgk_method098_a); m098 = YES; }
    }
    Class m9 = objc_getClass("TOJBClass009");
    if (m9) {
        Method x = class_getInstanceMethod(m9, sel098);
        if (x) { g_orig098b = method_setImplementation(x, (IMP)tgk_method098_b); m098 = YES; }
    }

    g_arcBandInstalled = 1;
    CGRect b = tgk_screenBounds();
    tgk_arcBandLog([NSString stringWithFormat:
        @"[install] v1.9.3 scr=%.0fx%.0f enabled=%d len=%.0f h=%.0f radius=%.0f off=(%.0f,%.0f) anchorL=(%.0f,%.0f) anchorR=(%.0f,%.0f) p182=%@ shared=%d begin=%@ prev=%@ reset=%@ m381=%@ loc=%@ state=%@ cancel=%@ m081=%@ tga=%@/%@ adj=%@ sweep=%.0f m098=%@ btnN=%d",
        b.size.width, b.size.height, tgk_arcBandEnabled() ? 1 : 0,
        tgk_arcGeomForSide(YES).bandLen, tgk_arcGeomForSide(YES).bandH,
        tgk_arcGeomForSide(YES).radius, tgk_arcGeomForSide(YES).offX, tgk_arcGeomForSide(YES).offY,
        tgk_arcPointAtAngle(YES, tgk_sideAnchorAngle(YES)).x,
        tgk_arcPointAtAngle(YES, tgk_sideAnchorAngle(YES)).y,
        tgk_arcPointAtAngle(NO, tgk_sideAnchorAngle(NO)).x,
        tgk_arcPointAtAngle(NO, tgk_sideAnchorAngle(NO)).y,
        m182 ? @"hook" : @"miss", shared ? 1 : 0,
        mBegin ? @"hook" : @"miss", mPrev ? @"hook" : @"miss",
        mReset ? @"hook" : @"miss", m381 ? @"hook" : @"miss",
        locOK ? @"hook" : @"miss", stateOK ? @"hook" : @"miss", cancelOK ? @"hook" : @"miss",
        m081 ? @"hook" : @"miss",
        mTgaG ? @"hook" : @"miss", mTgaS ? @"hook" : @"miss", mAdj ? @"hook" : @"miss",
        tgk_bandSweepDistance(), m098 ? @"hook" : @"miss", g_btnN]);
}
