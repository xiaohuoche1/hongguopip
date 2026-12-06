// 0.9.7：直接操作红果自己的播放设置面板（当前倍速 / 清晰度 / 清屏播放 / 弹幕）
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "JBPrefs.h"

static NSString *JBLogPathSD(void) {
    static NSString *p;
    if (p) return p;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    p = docs ? [docs stringByAppendingPathComponent:@"JiboPiP.log"] : @"/tmp/JiboPiP.log";
    return p;
}
static void JBLogSD(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[JiboPiP] %@", m);
    @autoreleasepool {
        NSString *p = JBLogPathSD();
        NSData *d = [[m stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *a = [fm attributesOfItemAtPath:p error:NULL];
        if (a && [a fileSize] > 200 * 1024) { [d writeToFile:p atomically:YES]; return; }
        if (![fm fileExistsAtPath:p]) { [d writeToFile:p atomically:YES]; return; }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        @try { [fh seekToEndOfFile]; [fh writeData:d]; } @catch (NSException *e) { (void)e; } @finally { [fh closeFile]; }
    }
}

static NSArray *JBWinsSD(void) {
    NSMutableArray *a = [NSMutableArray array];
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) if (!w.hidden) [a addObject:w];
    }
    return a;
}

static UILabel *JBLabelExact(NSString *text, UIView *root, int d) {
    if (!root || d > 34) return nil;
    if ([root isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)root;
        if ([l.text isEqualToString:text]) return l;
    }
    for (UIView *s in [root.subviews copy]) {
        UILabel *r = JBLabelExact(text, s, d + 1);
        if (r) return r;
    }
    return nil;
}
static UILabel *JBLabelGlobal(NSString *text) {
    for (UIWindow *w in JBWinsSD()) { UILabel *l = JBLabelExact(text, w, 0); if (l) return l; }
    return nil;
}

// 真正触发一次手势点击：直接调用手势 target 的 action
static BOOL JBInvokeGesture(UIGestureRecognizer *g) {
    if (!g) return NO;
    Class tc = NSClassFromString(@"_UIGestureRecognizerTarget");
    if (!tc) return NO;
    NSArray *ts = nil;
    @try { ts = [g valueForKey:@"_targets"]; } @catch (NSException *e) { (void)e; }
    if (![ts isKindOfClass:[NSArray class]] || !ts.count) return NO;
    Ivar ivA = class_getInstanceVariable(tc, "_action");
    if (!ivA) return NO;
    Ivar ivT = class_getInstanceVariable(tc, "_target");
    BOOL done = NO;
    for (id t in ts) {
        SEL act = NULL;
        @try { act = *(SEL *)((char *)(__bridge void *)t + ivar_getOffset(ivA)); } @catch (NSException *e) { (void)e; }
        id tgt = ivT ? object_getIvar(t, ivT) : nil;
        if (!act || !tgt) continue;
        if (![tgt respondsToSelector:act]) continue;
        NSMethodSignature *sig = [tgt methodSignatureForSelector:act];
        if (!sig || sig.numberOfArguments < 3) continue;
        // 把状态置为 Ended，避免 handler 里判断 state
        Ivar ivS = class_getInstanceVariable([UIGestureRecognizer class], "_state");
        NSInteger oldState = 0;
        if (ivS) {
            NSInteger *sp = (NSInteger *)((char *)(__bridge void *)g + ivar_getOffset(ivS));
            oldState = *sp; *sp = 3; // Ended
        }
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        [inv setTarget:tgt]; [inv setSelector:act];
        id gg = g;
        [inv setArgument:&gg atIndex:2];
        @try { [inv invoke]; done = YES; } @catch (NSException *e) { (void)e; }
        if (ivS) *(NSInteger *)((char *)(__bridge void *)g + ivar_getOffset(ivS)) = oldState;
        if (done) break;
    }
    return done;
}

static BOOL JBTapView(UIView *v) {
    if (!v) return NO;
    UIView *cur = v; int i = 0;
    while (cur && i++ < 9) {
        if ([cur isKindOfClass:[UIControl class]]) {
            [(UIControl *)cur sendActionsForControlEvents:UIControlEventTouchUpInside];
            JBLogSD(@"[SD] 点 UIControl %@", NSStringFromClass([cur class]));
            return YES;
        }
        cur = cur.superview;
    }
    cur = v; i = 0;
    while (cur && i++ < 9) {
        for (UIGestureRecognizer *g in cur.gestureRecognizers) {
            if ([g isKindOfClass:[UITapGestureRecognizer class]] && JBInvokeGesture(g)) {
                JBLogSD(@"[SD] 触发手势 @ %@", NSStringFromClass([cur class]));
                return YES;
            }
        }
        cur = cur.superview;
    }
    // 最后试一遍自定义方法
    NSArray *sel = @[@"showSettingPanel", @"showMorePanel", @"showMenuPanel", @"showRatePanel",
                     @"showSpeedPanel", @"showSettingView", @"showMenu", @"didClickRate", @"clickRate"];
    cur = v; i = 0;
    while (cur && i++ < 5) {
        for (NSString *s in sel) {
            SEL a = NSSelectorFromString(s);
            if ([cur respondsToSelector:a] && [cur methodSignatureForSelector:a].numberOfArguments == 2) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[cur methodSignatureForSelector:a]];
                [inv setTarget:cur]; [inv setSelector:a];
                @try { [inv invoke]; JBLogSD(@"[SD] 调用 %@ 于 %@", s, NSStringFromClass([cur class])); return YES; } @catch (NSException *e) { (void)e; }
            }
        }
        cur = cur.superview;
    }
    JBLogSD(@"[SD] 点不动 %@", NSStringFromClass([v class]));
    return NO;
}

static NSString *JBRateText(NSInteger v) {
    switch (v) {
        case 75: return @"0.75x";
        case 100: return @"1x";
        case 125: return @"1.25x";
        case 150: return @"1.5x";
        case 200: return @"2x";
        case 300: return @"3x";
        default: return nil;
    }
}
static NSString *JBQualText(NSInteger v) {
    switch (v) {
        case 360: return @"360P";
        case 480: return @"480P";
        case 540: return @"540P";
        case 720: return @"720P";
        case 1080: return @"1080P";
        default: return nil;
    }
}

static BOOL JBPanelOpen(void) { return JBLabelGlobal(@"当前倍速") != nil; }

static void JBDumpPanelOnce(void) {
    static BOOL done;
    if (done) return;
    UILabel *l = JBLabelGlobal(@"清屏播放");
    if (!l) return;
    done = YES;
    // 找到面板容器（往上 8 层）
    UIView *c = l; int i = 0;
    while (c.superview && i++ < 8) c = c.superview;
    JBLogSD(@"[PNL] 面板容器 %@ f=%@", NSStringFromClass([c class]), NSStringFromCGRect(c.frame));
    NSMutableArray *stack = [NSMutableArray arrayWithObject:c];
    int guard = 0;
    while (stack.count && guard++ < 300) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        NSString *txt = @"";
        if ([v isKindOfClass:[UILabel class]]) txt = [NSString stringWithFormat:@" text=《%@》", ((UILabel *)v).text];
        if ([v isKindOfClass:[UISwitch class]]) txt = [NSString stringWithFormat:@" on=%d", (int)((UISwitch *)v).isOn];
        JBLogSD(@"[PNL] %@ f=%@ g=%lu%@", NSStringFromClass([v class]), NSStringFromCGRect(v.frame),
                (unsigned long)v.gestureRecognizers.count, txt);
        for (UIView *s in v.subviews) [stack addObject:s];
    }
}

static NSInteger gPhase;
static CFTimeInterval gNext;
static NSInteger gTries;

static void JBSettingTick(void) {
    CFTimeInterval now = CACurrentMediaTime();
    if (now < gNext) return;

    NSInteger rate = [JBPrefs intKey:"JBDefaultRate" default:0];
    NSInteger qual = [JBPrefs intKey:"JBDefaultQuality" default:0];
    BOOL quiet = [JBPrefs boolKey:"JBNativeQuiet" default:NO];
    BOOL danmuOff = [JBPrefs boolKey:"JBDanmakuOff" default:NO];
    if (rate <= 0 && qual <= 0 && !quiet && !danmuOff) return;

    if (gPhase == 0) {
        if (JBPanelOpen()) { JBDumpPanelOnce(); gPhase = 2; gNext = now + 0.2; return; }
        if (gTries >= 4) return;
        gTries++;
        UILabel *r = JBLabelGlobal(@"1.0x");
        if (!r) r = JBLabelGlobal(@"1x");
        if (r && JBTapView(r)) { gPhase = 1; gNext = now + 1.0; }
        else gNext = now + 6.0;
        return;
    }
    if (gPhase == 1) {
        if (!JBPanelOpen()) { gNext = now + 2.0; gPhase = 0; return; }
        JBDumpPanelOnce();
        gPhase = 2; gNext = now + 0.2;
        return;
    }
    if (gPhase == 2) {
        NSString *rt = JBRateText(rate);
        if (rt) {
            UILabel *l = JBLabelGlobal(rt);
            if (l) { JBTapView(l); JBLogSD(@"[SD] 倍速选 %@", rt); }
            else JBLogSD(@"[SD] 面板里没有 %@", rt);
        }
        gPhase = 3; gNext = now + 0.35; return;
    }
    if (gPhase == 3) {
        NSString *qt = JBQualText(qual);
        if (qt) {
            UILabel *l = JBLabelGlobal(qt);
            if (l) { JBTapView(l); JBLogSD(@"[SD] 清晰度选 %@", qt); }
            else JBLogSD(@"[SD] 面板里没有 %@", qt);
        }
        gPhase = 4; gNext = now + 0.35; return;
    }
    if (gPhase == 4) {
        if (quiet) {
            UILabel *l = JBLabelGlobal(@"清屏播放");
            if (l) { JBTapView(l); JBLogSD(@"[SD] 点清屏播放"); }
        }
        gPhase = 5; gNext = now + 0.35; return;
    }
    if (gPhase == 5) {
        if (danmuOff) {
            UILabel *l = JBLabelGlobal(@"弹幕");
            if (l) {
                UIView *cur = l; int i = 0; UISwitch *sw = nil;
                while (cur && i++ < 5 && !sw) {
                    for (UIView *s in cur.subviews) if ([s isKindOfClass:[UISwitch class]]) { sw = (UISwitch *)s; break; }
                    cur = cur.superview;
                }
                if (sw && sw.isOn) {
                    [sw setOn:NO animated:YES];
                    [sw sendActionsForControlEvents:UIControlEventValueChanged];
                    JBLogSD(@"[SD] 弹幕开关置关");
                }
            }
        }
        gPhase = 6; gNext = now + 1.5; return;
    }
    if (gPhase == 6) {
        // 尝试收起面板：点屏幕顶部空白
        UIWindow *w = JBWinsSD().firstObject;
        if (w) {
            CGPoint p = CGPointMake(20, 120);
            UIView *hit = [w hitTest:p withEvent:nil];
            if (hit) JBTapView(hit);
        }
        JBLogSD(@"[SD] 面板流程结束");
        gPhase = 0;
        gNext = now + 3600.0; // 一次启动只做一次
    }
}

%ctor {
    static dispatch_source_t t;
    t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(7.0 * NSEC_PER_SEC)),
                              (uint64_t)(1.0 * NSEC_PER_SEC), (uint64_t)(0.3 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(t, ^{ JBSettingTick(); });
    dispatch_resume(t);
}
