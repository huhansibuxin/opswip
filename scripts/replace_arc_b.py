# -*- coding: utf-8 -*-
"""把 Tweak.xm 末尾的 A 方法整段替换为 B 方法（hook shouldReceiveTouch 放行延伸带）"""
import io, re

P = r"D:/woekbude/trollopen/TrollGestureKiller/Tweak.xm"
src = io.open(P, encoding='utf-8').read()

anchor = '// v1.6.1：ARC 触发区"下缘延伸带"（A 方法'
i = src.find(anchor)
if i < 0:
    raise SystemExit('anchor not found')

head = src[:i]

NEW = r'''// ====================================================================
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
//   2) hook TOJBMETHOD182:：只记录实参坐标（不改值），用于确认放行后
//      菜单逻辑拿到的点落在哪，必要时下一版再做坐标映射。
//   3) 延伸带只贴屏幕底边（y >= H - bandHeight），横向从该侧弧心朝屏幕
//      中间延伸 bandLength；不向上加高，不挡 App 顶部 tab。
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

#define TGK_ARC_BAND_LOG_CAP 800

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

static BOOL tgk_arcBandEnabled(void) {
    return tgk_prefBool(kDefaultsDomain, kArcBandEnabledKey, YES);
}

// ---- hook 1：- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldReceiveTouch:(UITouch *)touch ----
static IMP g_origShouldReceive = NULL;

static BOOL tgk_shouldReceiveTouch(id self, SEL _cmd, id gr, UITouch *touch) {
    BOOL orig = YES;
    if (g_origShouldReceive) {
        orig = ((BOOL(*)(id,SEL,id,id))g_origShouldReceive)(self, _cmd, gr, touch);
    }
    if (orig) return YES;                 // 原生已放行：零干预
    if (!tgk_arcBandEnabled()) return NO; // 开关关闭：完全走原生

    CGPoint p = CGPointMake(-1, -1);
    @try { p = [touch locationInView:nil]; } @catch (NSException *e) {}
    if (p.x < 0 || p.y < 0) return NO;

    CGRect b = tgk_screenBounds();
    TGKArcGeom gl = tgk_arcGeomForSide(YES);
    TGKArcGeom gr2 = tgk_arcGeomForSide(NO);
    BOOL hitL = tgk_inBottomBand(p, gl, b);
    BOOL hitR = tgk_inBottomBand(p, gr2, b);
    if (hitL || hitR) {
        tgk_arcBandLog([NSString stringWithFormat:
            @"[pass] pt=(%.1f,%.1f) side=%@ band=%d/%.0f scr=%.0fx%.0f",
            p.x, p.y, hitL ? @"L" : @"R", tgk_arcBandEnabled() ? 1 : 0,
            hitL ? gl.bandLen : gr2.bandLen, b.size.width, b.size.height]);
        return YES;                        // 放行：让识别器开始跟踪 -> 手势 Began -> 菜单弹出
    }
    tgk_arcBandLog([NSString stringWithFormat:
        @"[reject] pt=(%.1f,%.1f) scr=%.0fx%.0f", p.x, p.y, b.size.width, b.size.height]);
    return NO;
}

// ---- hook 2：- (void)TOJBMETHOD182:(CGPoint)p —— 只记实参，不改值 ----
static IMP g_orig182 = NULL;

static void tgk_method182(id self, SEL _cmd, CGPoint p) {
    tgk_arcBandLog([NSString stringWithFormat:@"[p182] (%.1f,%.1f)", p.x, p.y]);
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
    // 只 hook 041 自己的实现（若与父类同一 IMP 说明是继承来的，跳过以免影响别处）
    Class sup = class_getSuperclass(c);
    Method mSup = sup ? class_getInstanceMethod(sup, selRecv) : NULL;
    if (mSup && method_getImplementation(mSup) == method_getImplementation(mRecv)) return;

    g_origShouldReceive = method_setImplementation(mRecv, (IMP)tgk_shouldReceiveTouch);

    SEL sel182 = NSSelectorFromString(@"TOJBMETHOD182:");
    Method m182 = class_getInstanceMethod(c, sel182);
    if (m182) {
        g_orig182 = method_setImplementation(m182, (IMP)tgk_method182);
    }

    g_arcBandInstalled = 1;
    CGRect b = tgk_screenBounds();
    tgk_arcBandLog([NSString stringWithFormat:
        @"[install] ok scr=%.0fx%.0f enabled=%d len=%.0f h=%.0f radius=%.0f off=(%.0f,%.0f) p182=%@",
        b.size.width, b.size.height, tgk_arcBandEnabled() ? 1 : 0,
        tgk_arcGeomForSide(YES).bandLen, tgk_arcGeomForSide(YES).bandH,
        tgk_arcGeomForSide(YES).radius, tgk_arcGeomForSide(YES).offX, tgk_arcGeomForSide(YES).offY,
        m182 ? @"hook" : @"miss"]);
}
'''

io.open(P, 'w', encoding='utf-8').write(head + NEW)
print('replaced. new total lines:', (head + NEW).count('\n') + 1)
