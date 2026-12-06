// 调用红果自带的播放面板开关（清屏播放 / 弹幕）
// 思路：自动打开顶部「倍速」弹出面板 → 找到「清屏播放」这一行的 UISwitch → 直接置位并触发 valueChanged
// 开关：JBNativeQuiet（默认关）

#import <UIKit/UIKit.h>
#import "JBPrefs.h"

static NSString *JBLogPathPD(void) {
    static NSString *p;
    if (p) return p;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    p = docs ? [docs stringByAppendingPathComponent:@"JiboPiP.log"] : @"/tmp/JiboPiP.log";
    return p;
}

static void JBLogPD(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[JiboPiP] %@", m);
    @autoreleasepool {
        NSString *p = JBLogPathPD();
        NSString *line = [m stringByAppendingString:@"\n"];
        NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *a = [fm attributesOfItemAtPath:p error:NULL];
        if (a && [a fileSize] > 200 * 1024) { [d writeToFile:p atomically:YES]; return; }
        if (![fm fileExistsAtPath:p]) { [d writeToFile:p atomically:YES]; return; }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        @try { [fh seekToEndOfFile]; [fh writeData:d]; } @catch (NSException *e) { (void)e; } @finally { [fh closeFile]; }
    }
}

static NSArray *JBPDAllWindows(void) {
    NSMutableArray *arr = [NSMutableArray array];
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (!w.hidden) [arr addObject:w];
        }
    }
    return arr;
}

static UILabel *JBPDFindLabel(UIView *root, NSString *text, int depth) {
    if (!root || depth > 34) return nil;
    if ([root isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)root;
        if (l.text.length && ([l.text isEqualToString:text] || [l.text containsString:text])) return l;
    }
    for (UIView *s in [root.subviews copy]) {
        UILabel *r = JBPDFindLabel(s, text, depth + 1);
        if (r) return r;
    }
    return nil;
}

static UILabel *JBPDFindLabelGlobal(NSString *text) {
    for (UIWindow *w in JBPDAllWindows()) {
        UILabel *l = JBPDFindLabel(w, text, 0);
        if (l) return l;
    }
    return nil;
}

static BOOL JBPDTapAncestor(UIView *v) {
    UIView *cur = v;
    int i = 0;
    while (cur && i++ < 8) {
        if ([cur isKindOfClass:[UIControl class]]) {
            [(UIControl *)cur sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
        cur = cur.superview;
    }
    return NO;
}

static UISwitch *JBPDFindSwitchNear(UIView *v) {
    UIView *cur = v;
    int i = 0;
    while (cur && i++ < 6) {
        NSMutableArray *stack = [NSMutableArray arrayWithArray:cur.subviews];
        int guard = 0;
        while (stack.count && guard++ < 200) {
            UIView *s = stack.lastObject;
            [stack removeLastObject];
            if ([s isKindOfClass:[UISwitch class]]) return (UISwitch *)s;
            for (UIView *c in s.subviews) [stack addObject:c];
        }
        cur = cur.superview;
    }
    return nil;
}

/// 顶部那个「1.0x」控件，点它弹出面板
static BOOL JBPDOpenPanel(void) {
    for (UIWindow *w in JBPDAllWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
        int guard = 0;
        while (stack.count && guard++ < 6000) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]]) {
                NSString *t = ((UILabel *)v).text;
                if ([t hasSuffix:@"x"] && t.length <= 6 && ([t containsString:@"."] || [t hasSuffix:@"x"])) {
                    if (JBPDTapAncestor(v)) {
                        JBLogPD(@"[PD] 已点击倍速控件「%@」，等待面板", t);
                        return YES;
                    }
                }
            }
            for (UIView *c in v.subviews) [stack addObject:c];
        }
    }
    return NO;
}

static BOOL JBPDSetSwitchFor(NSString *labelText, BOOL on) {
    UILabel *l = JBPDFindLabelGlobal(labelText);
    if (!l) return NO;
    UISwitch *sw = JBPDFindSwitchNear(l);
    if (!sw) {
        JBLogPD(@"[PD] 找到「%@」但没找到开关", labelText);
        return NO;
    }
    if (sw.isOn == on) {
        JBLogPD(@"[PD] 「%@」已是 %@", labelText, on ? @"开" : @"关");
        return YES;
    }
    [sw setOn:on animated:YES];
    [sw sendActionsForControlEvents:UIControlEventValueChanged];
    JBLogPD(@"[PD] 已把「%@」切到 %@", labelText, on ? @"开" : @"关");
    return YES;
}

static NSInteger gPDPhase;
static NSInteger gPDAttempts;
static CFTimeInterval gPDNextTime;

static void JBPDTick(void) {
    if (![JBPrefs boolKey:"JBNativeQuiet" default:NO]) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (now < gPDNextTime) return;

    if (gPDPhase == 0) {
        // 面板已开？直接设
        if (JBPDSetSwitchFor(@"清屏播放", YES)) {
            gPDNextTime = now + 30.0;
            return;
        }
        if (gPDAttempts >= 3) return;
        gPDAttempts++;
        if (JBPDOpenPanel()) {
            gPDPhase = 1;
            gPDNextTime = now + 1.2;
        } else {
            gPDNextTime = now + 20.0;
        }
        return;
    }

    if (gPDPhase == 1) {
        JBPDSetSwitchFor(@"清屏播放", YES);
        gPDPhase = 0;
        gPDNextTime = now + 30.0;
    }
}

%ctor {
    static dispatch_source_t t;
    dispatch_queue_t q = dispatch_get_main_queue();
    t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                              (uint64_t)(1.5 * NSEC_PER_SEC), (uint64_t)(0.4 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(t, ^{ JBPDTick(); });
    dispatch_resume(t);
}
