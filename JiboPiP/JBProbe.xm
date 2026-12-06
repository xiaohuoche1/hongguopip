// 0.9.6：用红果自己的 FQVPlayer 接口真正改倍速；并探测清屏/面板入口
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "JBPrefs.h"

@interface FQVPlayer : UIView
- (void)setPlayRate:(double)rate;
- (double)playRate;
@end

static NSString *JBLogPathPB2(void) {
    static NSString *p;
    if (p) return p;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    p = docs ? [docs stringByAppendingPathComponent:@"JiboPiP.log"] : @"/tmp/JiboPiP.log";
    return p;
}
static void JBLogPB(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[JiboPiP] %@", m);
    @autoreleasepool {
        NSString *p = JBLogPathPB2();
        NSData *d = [[m stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *a = [fm attributesOfItemAtPath:p error:NULL];
        if (a && [a fileSize] > 200 * 1024) { [d writeToFile:p atomically:YES]; return; }
        if (![fm fileExistsAtPath:p]) { [d writeToFile:p atomically:YES]; return; }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        @try { [fh seekToEndOfFile]; [fh writeData:d]; } @catch (NSException *e) { (void)e; } @finally { [fh closeFile]; }
    }
}

static NSArray *JBWinsPB(void) {
    NSMutableArray *arr = [NSMutableArray array];
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) if (!w.hidden) [arr addObject:w];
    }
    return arr;
}

static UIView *JBFindClassPB(NSString *cls, int maxHit) {
    for (UIWindow *w in JBWinsPB()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
        int guard = 0;
        while (stack.count && guard++ < 8000) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if ([NSStringFromClass([v class]) isEqualToString:cls]) return v;
            for (UIView *c in v.subviews) [stack addObject:c];
        }
    }
    return nil;
}

static void JBDumpMethodsPB(Class c, NSString *tag) {
    if (!c) return;
    static NSArray *kw;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ kw = @[@"screen", @"clear", @"pure", @"quiet", @"hide", @"show", @"panel", @"menu",
                                   @"more", @"rate", @"speed", @"quality", @"definition", @"danmu", @"setti",
                                   @"toggle", @"pip", @"picture", @"small", @"float", @"expand", @"full"]; });
    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    NSMutableString *buf = [NSMutableString string];
    for (unsigned int i = 0; i < n; i++) {
        NSString *name = NSStringFromSelector(method_getName(ms[i]));
        NSString *ln = name.lowercaseString;
        for (NSString *k in kw) {
            if ([ln rangeOfString:k].location != NSNotFound) { [buf appendFormat:@"  %@\n", name]; break; }
        }
    }
    free(ms);
    unsigned int n2 = 0;
    Method *ms2 = class_copyMethodList(object_getClass(c), &n2);
    for (unsigned int i = 0; i < n2; i++) {
        NSString *name = NSStringFromSelector(method_getName(ms2[i]));
        if ([name hasPrefix:@"shared"] || [name hasPrefix:@"default"]) [buf appendFormat:@"  +%@\n", name];
    }
    free(ms2);
    JBLogPB(@"[PRB] ===== %@ (%@) %u 个方法，命中如下 =====\n%@", tag, NSStringFromClass(c), n, buf.length ? buf : @"  (无)");
}

static BOOL gProbeDone;

static void JBProbeOnce(void) {
    if (gProbeDone) return;
    UIView *info = JBFindClassPB(@"FQVShortVideoBaseInfoView", 1);
    UIView *cell = JBFindClassPB(@"FQVShortVideoPlayerCellView", 1);
    UIView *ctrl = JBFindClassPB(@"FQVShortVideoVPlayerSingleSeriesControlView", 1);
    if (!info && !cell && !ctrl) return;
    gProbeDone = YES;

    JBLogPB(@"[PRB] 起点 info=%d cell=%d ctrl=%d", info ? 1 : 0, cell ? 1 : 0, ctrl ? 1 : 0);

    // 顶部「1.0x」那一块：类名、祖先、手势
    UILabel *rate = nil;
    if (ctrl) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:ctrl];
        int g = 0;
        while (stack.count && g++ < 4000) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]] && [((UILabel *)v).text hasSuffix:@"x"]) { rate = (UILabel *)v; break; }
            for (UIView *c in v.subviews) [stack addObject:c];
        }
    }
    if (rate) {
        UIView *cur = rate; int i = 0;
        while (cur && i++ < 7) {
            JBLogPB(@"[PRB] 倍速控件链[%d] %@ f=%@ 手势=%lu", i, NSStringFromClass([cur class]),
                    NSStringFromCGRect(cur.frame), (unsigned long)cur.gestureRecognizers.count);
            for (UIGestureRecognizer *gr in cur.gestureRecognizers) {
                JBLogPB(@"[PRB]   手势 %@ enabled=%d", NSStringFromClass([gr class]), (int)gr.enabled);
            }
            cur = cur.superview;
        }
    } else {
        JBLogPB(@"[PRB] 没找到「1.0x」标签");
    }

    JBDumpMethodsPB([ctrl class], @"控制层");
    if (cell) JBDumpMethodsPB([cell class], @"播放单元格");
    UIView *p = JBFindClassPB(@"FQVPlayer", 1);
    if (p && [p respondsToSelector:NSSelectorFromString(@"playRate")]) {
        id v = [p valueForKey:@"portraitControlView"];
        JBLogPB(@"[PRB] portraitControlView = %@", v ? NSStringFromClass([v class]) : @"nil");
        if (v) JBDumpMethodsPB([v class], @"竖屏控制视图");
    }
}

// 用 FQVPlayer 自带的 playRate 真正改倍速
static void JBApplyRatePB(void) {
    NSInteger raw = [JBPrefs intKey:"JBDefaultRate" default:0];
    if (raw <= 0) return;
    double want = raw / 100.0;
    UIView *p = JBFindClassPB(@"FQVPlayer", 1);
    if (!p) return;
    if (![p respondsToSelector:NSSelectorFromString(@"setPlayRate:")]) return;
    double cur = 0;
    if ([p respondsToSelector:NSSelectorFromString(@"playRate")]) {
        NSMethodSignature *sig = [p methodSignatureForSelector:NSSelectorFromString(@"playRate")];
        if (sig) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:p]; [inv setSelector:NSSelectorFromString(@"playRate")];
            [inv invoke]; [inv getReturnValue:&cur];
        }
    }
    if (fabs(cur - want) < 0.01) return;
    NSMethodSignature *sig = [p methodSignatureForSelector:NSSelectorFromString(@"setPlayRate:")];
    if (!sig) return;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setTarget:p]; [inv setSelector:NSSelectorFromString(@"setPlayRate:")];
    [inv setArgument:&want atIndex:2];
    [inv invoke];
    JBLogPB(@"[RATE] FQVPlayer playRate %.2f → %.2f", cur, want);
}

%hook FQVPlayer
- (void)setPlayRate:(double)rate {
    NSInteger raw = [JBPrefs intKey:"JBDefaultRate" default:0];
    if (raw > 0) {
        double want = raw / 100.0;
        if (fabs(rate - want) > 0.01) {
            static int n; if (n++ < 40) JBLogPB(@"[RATE] 拦截 setPlayRate:%.2f → %.2f", rate, want);
            rate = want;
        }
    }
    %orig(rate);
}
%end

%ctor {
    static dispatch_source_t t;
    t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                              (uint64_t)(1.0 * NSEC_PER_SEC), (uint64_t)(0.3 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(t, ^{
        JBProbeOnce();
        JBApplyRatePB();
    });
    dispatch_resume(t);
}
