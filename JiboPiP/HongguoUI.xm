// 红果播放页「纯视频模式」：隐藏视频下方所有内容（剧名/热评/进度条/选集栏/右侧互动按钮）
// 开关：JBHideBelow（默认开）。仅作用于 com.phoenix.video。

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import "JBPrefs.h"

static NSMapTable<UIView *, NSNumber *> *gOrigAlpha;
static UIView *gKeepView;

static BOOL JBIsHongguo(void) {
    static int cached = -1;
    if (cached < 0) {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        cached = [bid isEqualToString:@"com.phoenix.video"] ? 1 : 0;
    }
    return cached == 1;
}

static UIWindow *JBKeyWindow(void) {
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (w.isKeyWindow) return w;
        }
    }
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isKeyWindow) return w;
    }
    return [UIApplication sharedApplication].windows.firstObject;
}

static CALayer *JBFindPlayerLayer(CALayer *layer, int depth) {
    if (!layer || depth > 60) return nil;
    if ([layer isKindOfClass:[AVPlayerLayer class]]) return layer;
    Class pl = NSClassFromString(@"AVPlayerLayer");
    if (pl && [layer isKindOfClass:pl]) return layer;
    for (CALayer *s in [layer.sublayers copy]) {
        CALayer *r = JBFindPlayerLayer(s, depth + 1);
        if (r) return r;
    }
    return nil;
}

static UIView *JBViewFromLayer(CALayer *layer) {
    CALayer *l = layer;
    int guard = 0;
    while (l && guard++ < 12) {
        id d = l.delegate;
        if ([d isKindOfClass:[UIView class]]) return (UIView *)d;
        l = l.superlayer;
    }
    return nil;
}

// 兜底：按几何挑一个"视频样"的视图（满宽、高度 0.25~0.9 倍宽、靠上、面积最大）
static void JBPickVideoView(UIView *v, CGRect screen, UIView **best, CGFloat *bestArea, int depth) {
    if (!v || depth > 30) return;
    CGRect r = [v convertRect:v.bounds toView:nil];
    CGFloat w = r.size.width, h = r.size.height;
    if (w >= screen.size.width * 0.88 && h >= w * 0.2 && h <= w * 0.95 && r.origin.y <= screen.size.height * 0.45) {
        CGFloat area = w * h;
        if (area > *bestArea) {
            *best = v;
            *bestArea = area;
        }
    }
    for (UIView *s in [v.subviews copy]) {
        JBPickVideoView(s, screen, best, bestArea, depth + 1);
    }
}

static UIView *JBResolveVideoView(UIWindow *win) {
    CALayer *pl = JBFindPlayerLayer(win.layer, 0);
    if (pl) {
        UIView *v = JBViewFromLayer(pl);
        if (v) return v;
    }
    UIView *best = nil;
    CGFloat area = 0;
    JBPickVideoView(win, win.bounds, &best, &area, 0);
    return best;
}

static void JBHideBelow(UIView *root, UIView *keep, CGRect keepRect, UIView *win) {
    for (UIView *sub in [root.subviews copy]) {
        if (sub == keep || [sub isDescendantOfView:keep]) continue;
        if ([keep isDescendantOfView:sub]) {
            JBHideBelow(sub, keep, keepRect, win);
            continue;
        }
        CGRect r = [sub convertRect:sub.bounds toView:win];
        if (r.size.height < 2.0 || r.size.width < 2.0) continue;
        if (r.origin.y < CGRectGetMaxY(keepRect) - 2.0) continue;
        if (![gOrigAlpha objectForKey:sub]) {
            [gOrigAlpha setObject:@(sub.alpha) forKey:sub];
        }
        if (sub.alpha != 0.0) sub.alpha = 0.0;
    }
}

static void JBRestoreAll(void) {
    for (UIView *v in gOrigAlpha) {
        NSNumber *a = [gOrigAlpha objectForKey:v];
        if (a) v.alpha = a.doubleValue;
    }
    [gOrigAlpha removeAllObjects];
    gKeepView = nil;
}

static void JBTick(void) {
    if (!JBIsHongguo()) return;
    [JBPrefs invalidate];
    BOOL on = [JBPrefs boolKey:"JBHideBelow" default:YES];
    if (!on) {
        JBRestoreAll();
        return;
    }
    UIWindow *win = JBKeyWindow();
    if (!win) return;
    UIView *video = JBResolveVideoView(win);
    if (!video) {
        JBRestoreAll();
        return;
    }
    CGRect r = [video convertRect:video.bounds toView:win];
    if (r.size.height < 60.0 || r.size.width < 60.0) return;
    gKeepView = video;
    JBHideBelow(win, video, r, win);
}

%ctor {
    gOrigAlpha = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory
                                       valueOptions:NSPointerFunctionsStrongMemory];
    dispatch_queue_t q = dispatch_get_main_queue();
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                              (uint64_t)(0.8 * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(t, ^{
        JBTick();
    });
    dispatch_resume(t);
    NSLog(@"[红果小窗] 播放页纯视频模式已加载");
}
