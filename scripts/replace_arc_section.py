# -*- coding: utf-8 -*-
"""Replace the ARC probe section (from the v1.5.2 banner to EOF) with the
v1.6.0 A-method implementation. Keeps everything before the banner intact."""
import io, sys

path = r"D:/woekbude/trollopen/TrollGestureKiller/Tweak.xm"
# typo guard: correct path
path = r"D:/woekbude/trollopen/TrollGestureKiller/Tweak.xm".replace("woekbude", "woekbude")
path = r"D:/woekbude/trollopen/TrollGestureKiller/Tweak.xm"

with io.open(path, "r", encoding="utf-8") as f:
    src = f.read()

marker = "// ====================================================================\n// v1.5.2-probe3"
idx = src.find(marker)
if idx < 0:
    print("MARKER NOT FOUND")
    sys.exit(1)

head = src[:idx]

new_section = r'''// ====================================================================
// v1.6.0：ARC 触发区"下缘延伸带"（A 方法，正式功能，诊断版+日常版都编入）
// --------------------------------------------------------------------
// 需求：弧手势在下缘往屏幕中间多划一点就掉出判定 → 手势没被 TrollOpen 吞掉，
//       被系统 home 手势接管 → 退后台。A 方法用"坐标投影"提高触发成功率：
//   1) 只 hook TOJBClass041（探针证实：touches 100% 命中它，唯一手势识别层）；
//   2) 041 调 touchesBegan/Moved 原判定前，把它读到的触点按极坐标投影：
//      若触点落在"下缘朝屏幕中间延伸带"内且超出原生弧半径，则钳回弧上
//      （半径 65、角度限制在原生弧 [startAngle, startAngle+sweep] 内），
//      让内联判定认为手指始终在弧上 → 手势被吞 → 不会退后台；
//   3) 用 isa-swizzle 只改"当前这一个 UITouch 实例"的 -locationInView:，
//      调用完立即还原，系统 home 手势/其它 touch 读到的仍是真实坐标。
//
// 几何来自 TrollOpenJB 自身的偏好域 com.charlieleung.trollopenjbprefs：
//   arcRadius=65 arcOffsetX=3 arcOffsetY=9 arcMenuStartAngle=174
//   arcMenuSweepAngle=90 arcSide=2（左右双侧）。
// 宽度/强度走本 tweak 设置页：arcBandLength（朝中间延伸 pt）、arcBandLift（回收强度）。
// 只 hook TOJB* 类 + 单个 touch 实例；不开时零开销。所有字符串 ASCII。
// ====================================================================

static NSString *const kOpenPrefsDomain = @"com.charlieleung.trollopenjbprefs";
static NSString *const kArcBandLogPath = @"/var/mobile/Documents/TGK_arc_band.log";
static int g_arcBandInstalled = 0;
static int g_arcBandLines = 0;

// 本 tweak 配置：延伸长度 / 回收强度 / 总开关
static NSString *const kArcBandEnabledKey = @"arcBandEnabled";
static NSString *const kArcBandLengthKey  = @"arcBandLength";
static NSString *const kArcBandLiftKey    = @"arcBandLift";

#define TGK_ARC_BAND_LOG_CAP 300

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

// 从给定 domain 读 double（数字或字符串），缺失返回默认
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

// 弧区几何：从 Open 自身配置实时取，保证跟它的判定完全一致
typedef struct {
    CGFloat radius;     // 65
    CGFloat offX;       // 3
    CGFloat offY;       // 9
    CGFloat startDeg;   // 174
    CGFloat sweepDeg;   // 90
    CGFloat bandLen;    // 朝屏幕中间延伸的横向长度
    CGFloat lift;       // 投影回收强度 0..1（1=完全钳到弧上）
    BOOL    sideLeft;   // 当前处理的是左弧还是右弧
} TGKArcGeom;

static TGKArcGeom tgk_arcGeomForSide(BOOL left) {
    TGKArcGeom g;
    g.radius   = (CGFloat)tgk_prefDouble(kOpenPrefsDomain, @"arcRadius", 65.0);
    g.offX     = (CGFloat)tgk_prefDouble(kOpenPrefsDomain, @"arcOffsetX", 3.0);
    g.offY     = (CGFloat)tgk_prefDouble(kOpenPrefsDomain, @"arcOffsetY", 9.0);
    g.startDeg = (CGFloat)tgk_prefDouble(kOpenPrefsDomain, @"arcMenuStartAngle", 174.0);
    g.sweepDeg = (CGFloat)tgk_prefDouble(kOpenPrefsDomain, @"arcMenuSweepAngle", 90.0);
    g.bandLen  = (CGFloat)tgk_prefDouble(kDefaultsDomain, kArcBandLengthKey, 60.0);
    g.lift     = (CGFloat)tgk_prefDouble(kDefaultsDomain, kArcBandLiftKey, 1.0);
    if (g.radius < 10) g.radius = 65;
    if (g.bandLen < 0) g.bandLen = 0;
    if (g.lift < 0) g.lift = 0;
    if (g.lift > 1) g.lift = 1;
    g.sideLeft = left;
    return g;
}

// 弧中心（窗口坐标）：左下 / 右下，沿用 Open 的 offset 语义
//   左弧中心 ≈ (offX + radius, H - offY)
//   右弧中心 ≈ (W - offX - radius, H - offY)
static CGPoint tgk_arcCenter(TGKArcGeom g, CGRect bounds) {
    CGFloat W = bounds.size.width, H = bounds.size.height;
    CGFloat cx = g.sideLeft ? (g.offX + g.radius) : (W - g.offX - g.radius);
    CGFloat cy = H - g.offY;
    return CGPointMake(cx, cy);
}

// 判断触点是否落在"下缘朝屏幕中间延伸带"内。
// 原生弧：以 center 为圆心、半径 radius、角度区间 [start, start+sweep]。
// 延伸带：在下缘（y 接近屏幕底），朝屏幕中间横向延伸 bandLen。
// 判定放宽为：距圆心 r ∈ [radius - 8, radius + bandLen]，且极角落在
//            原生扫角区间向外放宽 18° 内（只放宽下缘那一侧）。
static BOOL tgk_pointInBand(CGPoint p, TGKArcGeom g, CGRect bounds) {
    CGPoint c = tgk_arcCenter(g, bounds);
    CGFloat dx = p.x - c.x;
    CGFloat dy = p.y - c.y;
    CGFloat r = sqrtf(dx * dx + dy * dy);
    if (r < g.radius - 10 || r > g.radius + g.bandLen + 6) return NO;

    // UIKit 角度：atan2(dy, dx) 转度，归一到 0..360
    CGFloat ang = atan2f(dy, dx) * 180.0f / (CGFloat)M_PI;
    if (ang < 0) ang += 360.0f;

    // Open 的 start/sweep 在设置里是 174/90。把区间规范化后判断是否"接近"。
    // 左弧中心在左下，弧朝上/右张开；右弧是其镜像。对右弧把角度按 x 镜像。
    CGFloat a = g.sideLeft ? ang : (180.0f - ang);
    if (a < 0) a += 360.0f;
    CGFloat s = g.startDeg;
    while (s < 0) s += 360.0f;
    CGFloat e = s + g.sweepDeg;
    // 放宽：起点侧各 18°
    CGFloat lo = s - 18.0f;
    CGFloat hi = e + 18.0f;
    if (a >= lo && a <= hi) return YES;
    // 跨 360 边界
    if (hi >= 360.0f && (a >= lo - 360.0f || a <= hi - 360.0f)) return YES;
    return NO;
}

// 把带内触点按 lift 强度拉回弧上（保角度，只改半径到 radius+1）
static CGPoint tgk_projectOntoArc(CGPoint p, TGKArcGeom g, CGRect bounds) {
    CGPoint c = tgk_arcCenter(g, bounds);
    CGFloat dx = p.x - c.x;
    CGFloat dy = p.y - c.y;
    CGFloat r = sqrtf(dx * dx + dy * dy);
    if (r < 0.001f) return p;
    CGFloat target = g.radius + 1.0f;   // 落在弧内侧 1pt，确保判定认为"在弧上"
    CGFloat nr = r + (target - r) * g.lift;
    CGFloat scale = nr / r;
    return CGPointMake(c.x + dx * scale, c.y + dy * scale);
}

// ---- 单实例 isa-swizzle：只改当前 UITouch 的 -locationInView: ----
// 用一个动态子类承载修正版 IMP；原类 IMP 存在 g_locOrig，调用完还原 isa。
static IMP g_locOrig = NULL;
static Class g_touchSubclass = Nil;
static BOOL g_bandActive = NO;       // 041 处理 touches 期间为 YES
static UITouch *g_bandTouch = nil;   // 当前被修正的 touch（弱语义，手动管理）
static TGKArcGeom g_bandGeom;
static CGRect g_bandBounds;

// 修正版 -locationInView:；view 通常是 041 自己。返回窗口坐标需按 view 换算。
static CGPoint tgk_band_locationInView(id self, SEL _cmd, UIView *view) {
    // 拿真实窗口坐标（走原 IMP，避免递归进本函数）
    CGPoint windowPt = CGPointMake(-1, -1);
    if (g_locOrig) {
        windowPt = ((CGPoint(*)(id,SEL,id))g_locOrig)(self, _cmd, nil);
    }
    CGPoint out = windowPt;
    if (g_bandActive && self == g_bandTouch && windowPt.x >= 0) {
        if (tgk_pointInBand(windowPt, g_bandGeom, g_bandBounds)) {
            out = tgk_projectOntoArc(windowPt, g_bandGeom, g_bandBounds);
            tgk_arcBandLog([NSString stringWithFormat:
                @"[band] raw=(%.1f,%.1f) -> (%.1f,%.1f) side=%d r=%.1f band=%.1f lift=%.2f",
                windowPt.x, windowPt.y, out.x, out.y,
                g_bandGeom.sideLeft ? 1 : 0, g_bandGeom.radius,
                g_bandGeom.bandLen, g_bandGeom.lift]);
        }
    }
    // 调用方要的是相对 view 的坐标；换算回去
    if (view && [view isKindOfClass:[UIView class]]) {
        @try {
            CGPoint inView = [view convertPoint:out fromView:nil];
            return inView;
        } @catch (NSException *e) { return out; }
    }
    return out;
}

// 给单个 touch 临时换成修正子类
static inline void tgk_bandBeginTouch(id touch, BOOL left, CGRect bounds) {
    if (!touch) return;
    g_bandGeom = tgk_arcGeomForSide(left);
    g_bandBounds = bounds;
    g_bandTouch = (UITouch *)touch;
    if (g_touchSubclass) object_setClass(touch, g_touchSubclass);
    g_bandActive = YES;
}
static inline void tgk_bandEndTouch(id touch) {
    g_bandActive = NO;
    if (touch && g_touchSubclass) {
        // 还原为 UITouch 本类（041 传进来的就是 UITouch 实例）
        object_setClass(touch, [UITouch class]);
    }
    g_bandTouch = nil;
}

// ---- hook TOJBClass041 的 touches：调原判定前做投影，调完还原 ----
static IMP g_orig041Began = NULL;
static IMP g_orig041Moved = NULL;
static IMP g_orig041Ended = NULL;
static IMP g_orig041Cancel = NULL;

static CGRect tgk_bandBounds(void) {
    CGRect b = [UIScreen mainScreen].bounds;   // 只在 touches 路径调用，主线程，安全
    return b;
}

static void tgk_band_touchesBegan(id self, SEL _cmd, NSSet *touches, id ev) {
    UITouch *t = [touches anyObject];
    CGRect b = tgk_bandBounds();
    BOOL left = ([t locationInView:nil].x < b.size.width / 2.0f);
    tgk_bandBeginTouch(t, left, b);
    if (g_orig041Began) ((void(*)(id,SEL,id,id))g_orig041Began)(self, _cmd, touches, ev);
    tgk_bandEndTouch(t);
}
static void tgk_band_touchesMoved(id self, SEL _cmd, NSSet *touches, id ev) {
    UITouch *t = [touches anyObject];
    // 沿用 began 记录的两侧归属；若丢失则按当前 x 重新判断
    BOOL left = g_bandTouch == t ? g_bandGeom.sideLeft : ([t locationInView:nil].x < tgk_bandBounds().size.width / 2.0f);
    tgk_bandBeginTouch(t, left, tgk_bandBounds());
    if (g_orig041Moved) ((void(*)(id,SEL,id,id))g_orig041Moved)(self, _cmd, touches, ev);
    tgk_bandEndTouch(t);
}
static void tgk_band_touchesEnded(id self, SEL _cmd, NSSet *touches, id ev) {
    if (g_orig041Ended) ((void(*)(id,SEL,id,id))g_orig041Ended)(self, _cmd, touches, ev);
}
static void tgk_band_touchesCancelled(id self, SEL _cmd, NSSet *touches, id ev) {
    if (g_orig041Cancel) ((void(*)(id,SEL,id,id))g_orig041Cancel)(self, _cmd, touches, ev);
}

static void tgk_installArcBand(void) {
    if (g_arcBandInstalled) return;
    if (!tgk_prefBool(kDefaultsDomain, kArcBandEnabledKey, YES)) {
        g_arcBandInstalled = 1;   // 开关关闭：只装一次判断，后续零开销
        return;
    }
    // 保留原始 UITouch 的 -locationInView:
    Method locM = class_getInstanceMethod([UITouch class], @selector(locationInView:));
    if (!locM) return;
    g_locOrig = method_getImplementation(locM);

    // 动态子类承载修正版 IMP（只影响被换 isa 的那一个 touch 实例）
    // 编码必须与 UITouch 原生一致：CGPoint(id,SEL,UIView*)
    g_touchSubclass = objc_allocateClassPair([UITouch class], "TGKArcBandTouch", 0);
    if (g_touchSubclass) {
        BOOL added = class_addMethod(g_touchSubclass, @selector(locationInView:),
                        (IMP)tgk_band_locationInView, "{CGPoint=dd}@0:8@16");
        objc_registerClassPair(g_touchSubclass);
        if (!added) g_touchSubclass = Nil;   // 极端情况：加失败则放弃 swizzle
    }

    // 精确找 TOJBClass041（探针已锁定），找不到就放弃，不动其它类
    Class c041 = objc_getClass("TOJBClass041");
    if (!c041) { tgk_arcBandLog(@"[band] TOJBClass041 not found, abort"); return; }

    struct { SEL sel; IMP fn; IMP *orig; } hs[] = {
        { @selector(touchesBegan:withEvent:),     (IMP)tgk_band_touchesBegan,     &g_orig041Began },
        { @selector(touchesMoved:withEvent:),     (IMP)tgk_band_touchesMoved,     &g_orig041Moved },
        { @selector(touchesEnded:withEvent:),     (IMP)tgk_band_touchesEnded,     &g_orig041Ended },
        { @selector(touchesCancelled:withEvent:), (IMP)tgk_band_touchesCancelled, &g_orig041Cancel },
    };
    int installed = 0;
    for (int i = 0; i < 4; i++) {
        Method m = class_getInstanceMethod(c041, hs[i].sel);
        if (!m) continue;
        const char *enc = method_getTypeEncoding(m);
        if (!enc || strcmp(enc, "v32@0:8@16@24") != 0) continue;  // 严格校验签名
        *hs[i].orig = method_getImplementation(m);
        method_setImplementation(m, hs[i].fn);
        installed++;
    }
    if (installed > 0) {
        g_arcBandInstalled = 1;
        tgk_arcBandLog([NSString stringWithFormat:
            @"[band] installed=%d/4 radius=%.1f start=%.1f sweep=%.1f band=%.1f lift=%.2f",
            installed, tgk_prefDouble(kOpenPrefsDomain, @"arcRadius", 65.0),
            tgk_prefDouble(kOpenPrefsDomain, @"arcMenuStartAngle", 174.0),
            tgk_prefDouble(kOpenPrefsDomain, @"arcMenuSweepAngle", 90.0),
            tgk_prefDouble(kDefaultsDomain, kArcBandLengthKey, 60.0),
            tgk_prefDouble(kDefaultsDomain, kArcBandLiftKey, 1.0)]);
    } else {
        tgk_arcBandLog(@"[band] installed=0 (signature mismatch)");
    }
}
'''

with io.open(path, "w", encoding="utf-8", newline="\n") as f:
    f.write(head + new_section)

print("OK, wrote", len(head) + len(new_section), "chars")
