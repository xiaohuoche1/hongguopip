// 红果播放页「纯视频模式」：隐藏视频下方所有内容
// 开关：JBHideBelow（默认开）。仅作用于 com.phoenix.video。
// 0.8.6：跨所有窗口找视频（不再只扫 key window）；被遮罩/非祖先分支也递归下去找下方元素。

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import "JBPrefs.h"

static dispatch_source_t gUITimer;
static NSMapTable<UIView *, NSNumber *> *gOrigAlpha;

static NSString *JBLogPathUI(void) {
    static NSString *p;
    if (p) return p;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    p = docs ? [docs stringByAppendingPathComponent:@"JiboPiP.log"] : @"/tmp/JiboPiP.log";
    return p;
}

static void JBLogUI(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[JiboPiP] %@", m);
    @autoreleasepool {
        NSString *p = JBLogPathUI();
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *a = [fm attributesOfItemAtPath:p error:NULL];
        NSString *line = [m stringByAppendingString:@"\n"];
        NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (a && [a fileSize] > 200 * 1024) { [d writeToFile:p atomically:YES]; return; }
        if (![fm fileExistsAtPath:p]) { [d writeToFile:p atomically:YES]; return; }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        @try { [fh seekToEndOfFile]; [fh writeData:d]; } @catch (NSException *e) { (void)e; } @finally { [fh closeFile]; }
    }
}

static BOOL JBIsHongguo(void) {
    static int c = -1;
    if (c < 0) {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        c = [bid isEqualToString:@"com.phoenix.video"] ? 1 : 0;
    }
    return c == 1;
}

static NSArray *JBAllWindows(void) {
    NSMutableArray *arr = [NSMutableArray array];
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (!w.hidden && w.alpha > 0.01) [arr addObject:w];
        }
    }
    if (arr.count == 0) {
        for (UIWindow *w in [UIApplication sharedApplication].windows) [arr addObject:w];
    }
    return arr;
}

static CALayer *JBFindPlayerLayer(CALayer *layer, int depth) {
    if (!layer || depth > 70) return nil;
    if ([layer isKindOfClass:[AVPlayerLayer class]]) return layer;
    if ([layer isKindOfClass:[AVSampleBufferDisplayLayer class]]) return layer;
    for (CALayer *s in [layer.sublayers copy]) {
        CALayer *r = JBFindPlayerLayer(s, depth + 1);
        if (r) return r;
    }
    return nil;
}

static UIView *JBViewFromLayer(CALayer *layer) {
    CALayer *l = layer;
    int guard = 0;
    while (l && guard++ < 14) {
        id d = l.delegate;
        if ([d isKindOfClass:[UIView class]]) return (UIView *)d;
        l = l.superlayer;
    }
    return nil;
}

static void JBPickVideoView(UIView *v, CGRect screen, UIView **best, CGFloat *bestArea, int depth) {
    if (!v || depth > 34) return;
    CGRect r = [v convertRect:v.bounds toView:nil];
    CGFloat w = r.size.width, h = r.size.height;
    if (w >= screen.size.width * 0.85 && h >= w * 0.18 && h <= w * 1.05 && r.origin.y <= screen.size.height * 0.5) {
        CGFloat area = w * h;
        if (area > *bestArea) { *best = v; *bestArea = area; }
    }
    for (UIView *s in [v.subviews copy]) JBPickVideoView(s, screen, best, bestArea, depth + 1);
}

/// 跨窗口找视频：AVPlayerLayer / AVSampleBufferDisplayLayer 优先，其次按几何挑
static UIView *JBResolveVideoView(UIWindow **owner) {
    UIView *best = nil;
    CGFloat bestArea = 0;
    UIWindow *bestWin = nil;

    for (UIWindow *w in JBAllWindows()) {
        CALayer *pl = JBFindPlayerLayer(w.layer, 0);
        if (!pl) continue;
        UIView *v = JBViewFromLayer(pl);
        if (!v) continue;
        CGRect r = [v convertRect:v.bounds toView:w];
        CGFloat area = r.size.width * r.size.height;
        if (area > bestArea) { best = v; bestArea = area; bestWin = w; }
    }
    if (best) { if (owner) *owner = bestWin; return best; }

    for (UIWindow *w in JBAllWindows()) {
        UIView *v = nil;
        CGFloat area = 0;
        JBPickVideoView(w, w.bounds, &v, &area, 0);
        if (v && area > bestArea) { best = v; bestArea = area; bestWin = w; }
    }
    if (owner) *owner = bestWin;
    return best;
}

static NSUInteger JBHideBelow(UIView *root, UIView *keep, CGRect keepRect, UIView *space, int depth) {
    if (depth > 26) return 0;
    NSUInteger n = 0;
    for (UIView *sub in [root.subviews copy]) {
        if (sub == keep || [sub isDescendantOfView:keep]) continue;
        CGRect r = [sub convertRect:sub.bounds toView:space];
        if (r.size.height < 1.0 || r.size.width < 1.0) continue;

        BOOL below = (r.origin.y >= CGRectGetMaxY(keepRect) - 2.0);
        if (below) {
            if (![gOrigAlpha objectForKey:sub]) [gOrigAlpha setObject:@(sub.alpha) forKey:sub];
            if (sub.alpha != 0.0) sub.alpha = 0.0;
            n++;
            continue;
        }
        n += JBHideBelow(sub, keep, keepRect, space, depth + 1);
    }
    return n;
}

static void JBRestoreAll(void) {
    for (UIView *v in gOrigAlpha) {
        NSNumber *a = [gOrigAlpha objectForKey:v];
        if (a) v.alpha = a.doubleValue;
    }
    [gOrigAlpha removeAllObjects];
}

static void JBTick(void) {
    if (!JBIsHongguo()) return;
    [JBPrefs invalidate];
    BOOL on = [JBPrefs boolKey:"JBHideBelow" default:YES];
    if (!on) { JBRestoreAll(); return; }

    UIWindow *win = nil;
    UIView *video = JBResolveVideoView(&win);
    if (!video || !win) { JBRestoreAll(); return; }
    CGRect r = [video convertRect:video.bounds toView:win];
    if (r.size.height < 50.0) return;

    static NSString *lastKey;
    NSString *key = [NSString stringWithFormat:@"%@ %.0fx%.0f y=%.0f", NSStringFromClass([video class]),
                     r.size.width, r.size.height, r.origin.y];
    if (![key isEqualToString:lastKey]) {
        lastKey = key;
        JBLogUI(@"纯视频：视频视图 %@，窗口 %@", key, NSStringFromClass([win class]));
    }
    JBHideBelow(win, video, r, win, 0);
}

%ctor {
    gOrigAlpha = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory
                                       valueOptions:NSPointerFunctionsStrongMemory];
    dispatch_queue_t q = dispatch_get_main_queue();
    gUITimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(gUITimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                              (uint64_t)(0.8 * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(gUITimer, ^{ JBTick(); });
    dispatch_resume(gUITimer);
    JBLogUI(@"=== 纯视频模块已加载 ===");
}
