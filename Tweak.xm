#import <UIKit/UIKit.h>
#include <substrate.h>
#import <objc/runtime.h>

// ===== 诊断版：只抓不拦，定位“拖动”与“唤出”手势的真实身份 =====
static NSString *const kDisableKey = @"disableFloatingSwipe";
static NSString *const kDefaultsDomain = @"com.boss.trollgesturekiller";
static NSString *const kSettingsChanged = @"com.boss.trollgesturekiller-updated";
static NSString *const kLogPath = @"/var/mobile/Library/Caches/trollgesturekiller.log";

static BOOL isTrollClass(id obj) {
    Class c = object_getClass(obj);
    while (c) {
        const char *name = class_getName(c);
        if (name && (strstr(name, "TOJB") || strstr(name, "Troll"))) return YES;
        c = class_getSuperclass(c);
    }
    return NO;
}

static NSString *firstTrollTarget(UIGestureRecognizer *gr) {
    @try {
        NSArray *targets = [gr valueForKey:@"_targets"];
        for (id t in targets) {
            id target = [t valueForKey:@"_target"];
            if (target && isTrollClass(target))
                return [NSString stringWithUTF8String:class_getName(object_getClass(target))];
        }
    } @catch (NSException *e) {}
    return nil;
}

static NSString *superviewChain(UIView *v) {
    NSMutableString *s = [NSMutableString string];
    UIView *c = v; int d = 0;
    while (c && d < 6) {
        [s appendFormat:@"<%s>", class_getName(object_getClass(c))];
        c = c.superview; d++;
    }
    return s;
}

static void tgk_log(NSString *msg) {
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kLogPath];
    if (fh) { [fh seekToEndOfFile]; [fh writeData:[msg dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    else { [msg writeToFile:kLogPath atomically:NO encoding:NSUTF8StringEncoding error:nil]; }
}

static BOOL involvesTroll(UIGestureRecognizer *gr, UIView *view) {
    if (isTrollClass(gr)) return YES;
    if (isTrollClass(view)) return YES;
    if (firstTrollTarget(gr)) return YES;
    return NO;
}

%hook UIView
- (void)addGestureRecognizer:(UIGestureRecognizer *)gr {
    if (involvesTroll(gr, self)) {
        BOOL edge = [gr isKindOfClass:[UIScreenEdgePanGestureRecognizer class]];
        NSString *grCls = [NSString stringWithUTF8String:class_getName(object_getClass(gr))];
        NSString *viewCls = [NSString stringWithUTF8String:class_getName(object_getClass(self))];
        NSString *tgt = firstTrollTarget(gr) ?: @"-";
        NSString *winCls = self.window ? [NSString stringWithUTF8String:class_getName(object_getClass(self.window))] : @"(no-window-yet)";
        tgk_log([NSString stringWithFormat:
            @"[TGK-DIAG] gr=<%@>%s target=<%@> view=<%@> chain=%@ win=<%@>\n",
            grCls, edge?"(EDGE)":"", tgt, viewCls, superviewChain(self), winCls]);
    }
    %orig;
}
%end

%ctor {
    tgk_log(@"[TGK-DIAG] LOADED (diagnostic, no blocking)\n");
}
