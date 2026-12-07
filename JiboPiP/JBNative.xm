// 0.9.8：直接调用红果自己的清屏 / 倍速接口，并把配置与可用方法打到日志
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "JBPrefs.h"

@interface FQVNativeCtrl : UIView
- (void)tryEnterAutoClearMode;
- (void)setTryEnterAutoClearMode:(BOOL)v;
- (void)setDefaultBottomViewHiden:(BOOL)v;
- (void)updatePlayRateText:(id)v;
@end

@interface FQVPlayer : UIView
- (void)setPlayRate:(double)rate;
- (double)playRate;
@end

@interface FQVPlayer (JBNativeRate)
- (void)setPlayRate:(double)rate;
- (double)playRate;
@end

static NSString *JBLogPathNT(void) {
    static NSString *p;
    if (p) return p;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    p = docs ? [docs stringByAppendingPathComponent:@"JiboPiP.log"] : @"/tmp/JiboPiP.log";
    return p;
}
static void JBLogNT(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[JiboPiP] %@", m);
    @autoreleasepool {
        NSString *p = JBLogPathNT();
        NSData *d = [[m stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *a = [fm attributesOfItemAtPath:p error:NULL];
        if (a && [a fileSize] > 200 * 1024) { [d writeToFile:p atomically:YES]; return; }
        if (![fm fileExistsAtPath:p]) { [d writeToFile:p atomically:YES]; return; }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        @try { [fh seekToEndOfFile]; [fh writeData:d]; } @catch (NSException *e) { (void)e; } @finally { [fh closeFile]; }
    }
}

static NSArray *JBWinsNT(void) {
    NSMutableArray *a = [NSMutableArray array];
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) if (!w.hidden) [a addObject:w];
    }
    return a;
}

static UIView *JBFindClassNT(NSString *cls) {
    for (UIWindow *w in JBWinsNT()) {
        NSMutableArray *st = [NSMutableArray arrayWithObject:w];
        int g = 0;
        while (st.count && g++ < 9000) {
            UIView *v = st.lastObject; [st removeLastObject];
            if ([NSStringFromClass([v class]) isEqualToString:cls]) return v;
            for (UIView *c in v.subviews) [st addObject:c];
        }
    }
    return nil;
}

static void JBDumpAllMethods(Class c, NSString *tag) {
    if (!c) return;
    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    NSMutableString *buf = [NSMutableString string];
    for (unsigned int i = 0; i < n && i < 200; i++) {
        [buf appendFormat:@"  %@\n", NSStringFromSelector(method_getName(ms[i]))];
    }
    free(ms);
    JBLogNT(@"[MTH] ===== %@ (%@) %u 个方法 =====\n%@", tag, NSStringFromClass(c), n, buf);
}

static BOOL gCfgLogged, gMthLogged;
static void *kClearDone = &kClearDone;

static void JBNativeTick(void) {
    NSInteger rate = [JBPrefs intKey:"JBDefaultRate" default:0];
    NSInteger qual = [JBPrefs intKey:"JBDefaultQuality" default:0];
    BOOL quiet = [JBPrefs boolKey:"JBNativeQuiet" default:NO];
    BOOL hideInfo = [JBPrefs boolKey:"JBHideInfo" default:NO];
    BOOL hideProg = [JBPrefs boolKey:"JBHideProgress" default:NO];
    BOOL danmu = [JBPrefs boolKey:"JBDanmakuOff" default:NO];

    if (!gCfgLogged) {
        gCfgLogged = YES;
        JBLogNT(@"[CFG] 倍速=%ld 清晰度=%ld 清屏自带=%d 隐剧名=%d 隐进度=%d 弹幕=%d",
                (long)rate, (long)qual, (int)quiet, (int)hideInfo, (int)hideProg, (int)danmu);
    }

    UIView *ctrl = JBFindClassNT(@"FQVShortVideoVPlayerSingleSeriesControlView");
    if (ctrl && ![objc_getAssociatedObject(ctrl, kClearDone) boolValue]) {
        objc_setAssociatedObject(ctrl, kClearDone, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!gMthLogged) {
            gMthLogged = YES;
            JBDumpAllMethods([ctrl class], @"控制层全量");
            UIView *p = JBFindClassNT(@"FQVPlayer");
            if (p) {
                id pc = nil;
                @try { pc = [p valueForKey:@"portraitControlView"]; } @catch (NSException *e) { (void)e; }
                if (pc) JBDumpAllMethods([pc class], @"FQVPlayerBaseControlView");
            }
        }
        if (quiet && [ctrl respondsToSelector:NSSelectorFromString(@"tryEnterAutoClearMode")]) {
            [(FQVNativeCtrl *)ctrl tryEnterAutoClearMode];
            JBLogNT(@"[CLR] 已调用红果自带 tryEnterAutoClearMode");
        }
    }

    if (rate > 0) {
        UIView *p = JBFindClassNT(@"FQVPlayer");
        if (p && [p respondsToSelector:NSSelectorFromString(@"setPlayRate:")]) {
            double want = rate / 100.0, cur = -1;
            SEL gs = NSSelectorFromString(@"playRate");
            if ([p respondsToSelector:gs]) {
                NSMethodSignature *s = [p methodSignatureForSelector:gs];
                NSInvocation *iv = [NSInvocation invocationWithMethodSignature:s];
                [iv setTarget:p]; [iv setSelector:gs];
                @try { [iv invoke]; [iv getReturnValue:&cur]; } @catch (NSException *e) { (void)e; }
            }
            if (fabs(cur - want) > 0.01) {
                SEL ss = NSSelectorFromString(@"setPlayRate:");
                NSMethodSignature *s = [p methodSignatureForSelector:ss];
                NSInvocation *iv = [NSInvocation invocationWithMethodSignature:s];
                [iv setTarget:p]; [iv setSelector:ss]; [iv setArgument:&want atIndex:2];
                @try { [iv invoke]; JBLogNT(@"[RATE] setPlayRate %.2f → %.2f", cur, want); }
                @catch (NSException *e) { JBLogNT(@"[RATE] 调用异常 %@", e.reason); }
            }
        }
    }
}

%ctor {
    static dispatch_source_t t;
    t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                              (uint64_t)(1.0 * NSEC_PER_SEC), (uint64_t)(0.3 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(t, ^{ JBNativeTick(); });
    dispatch_resume(t);
}
