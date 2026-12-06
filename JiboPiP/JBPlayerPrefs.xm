// 进入红果后自动套用：默认倍速 / 清晰度上限 / 关弹幕
// 键：JBDefaultRate(×100，0=不设) JBDefaultQuality(0=不设) JBDanmakuOff

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import "JBPrefs.h"
#import <objc/runtime.h>
#include <string.h>

static dispatch_source_t gPPTimer;
static __weak AVPlayer *gPlayer;
static CALayer *JBBallFindPlayerLayerSafe(CALayer *l, int d);
static NSInteger gTickCount;
static NSInteger gQuietHits;
static BOOL gFQVFound;
static CFTimeInterval gRateDeadline;
static NSMapTable<UIView *, NSNumber *> *gDmAlpha;
static NSString *gLastItemKey;

static NSString *JBLogPathPP(void) {
    static NSString *p;
    if (p) return p;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    p = docs ? [docs stringByAppendingPathComponent:@"JiboPiP.log"] : @"/tmp/JiboPiP.log";
    return p;
}

static void JBLogPP(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[JiboPiP] %@", m);
    @autoreleasepool {
        NSString *p = JBLogPathPP();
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

static double JBWantedRate(void) {
    NSInteger v = [JBPrefs intKey:"JBDefaultRate" default:0];
    if (v <= 0) return 0.0;
    double r = (double)v / 100.0;
    if (r < 0.5 || r > 3.0) return 0.0;
    return r;
}

static void JBApplyQuality(AVPlayerItem *item) {
    if (!item) return;
    NSInteger q = [JBPrefs intKey:"JBDefaultQuality" default:0];
    if (q <= 0) return;
    double bitrate = 0;
    switch (q) {
        case 360:  bitrate = 600000;  break;
        case 480:  bitrate = 1200000; break;
        case 540:  bitrate = 1800000; break;
        case 720:  bitrate = 2800000; break;
        case 1080: bitrate = 5500000; break;
        default:   bitrate = 0;       break;
    }
    if (bitrate <= 0) return;
    @try {
        item.preferredPeakBitRate = bitrate;
        if (@available(iOS 11.0, *)) {
            item.preferredMaximumResolution = CGSizeMake(q, q * 2);
        }
    } @catch (NSException *e) { (void)e; }
}

static void JBApplyRate(AVPlayer *p) {
    if (!p) return;
    double want = JBWantedRate();
    if (want <= 0.0) return;
    if (p.timeControlStatus != AVPlayerTimeControlStatusPlaying) return;
    if (fabs(p.rate - want) < 0.01) return;
    @try { p.rate = (float)want; } @catch (NSException *e) { (void)e; }
}

static void JBTouchPlayer(AVPlayer *p) {
    if (!p) return;
    gPlayer = p;
    gRateDeadline = CACurrentMediaTime() + 10.0;
    AVPlayerItem *item = p.currentItem;
    NSString *k = [NSString stringWithFormat:@"%p", item];
    if (item && ![k isEqualToString:gLastItemKey ?: @""]) {
        gLastItemKey = k;
        JBApplyQuality(item);
        NSInteger q = [JBPrefs intKey:"JBDefaultQuality" default:0];
        if (q > 0) JBLogPP(@"清晰度上限设为 %ldP", (long)q);
    }
}

#pragma mark - 红果播放页真实类名（由 0.9.0 日志确认）

static NSArray<NSString *> *JBFQVHideClasses(void) {
    static NSArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = @[@"FQVShortVideoPlayerBottomView",   // 底部：进度条 + 选集 + 互动按钮
              @"FQVShortVideoProgressView",       // 进度条
              @"FQVShortVideoProgressFloatView",  // 拖动进度浮层
              @"FQVShortVideoBaseInfoView",       // 剧名/热评/作者声明遮罩
              @"BDADShortVideoAdBottomGuideView"];// 广告引导条
    });
    return a;
}

static BOOL JBFQVClassNameMatches(UIView *v) {
    NSString *cn = NSStringFromClass([v class]);
    for (NSString *c in JBFQVHideClasses()) {
        if ([cn isEqualToString:c]) return YES;
    }
    return NO;
}

static void JBSweepQuietIn(UIView *v, NSMapTable *tbl, BOOL hide, int depth);

static NSString *JBChainOfPP(UIView *v) {
    NSMutableArray *a = [NSMutableArray array];
    UIView *cur = v;
    int i = 0;
    while (cur && i++ < 7) {
        [a addObject:NSStringFromClass([cur class])];
        cur = cur.superview;
    }
    return [a componentsJoinedByString:@" < "];
}

static void JBApplyQuietScreen(void) {
    NSMapTable *tbl = gDmAlpha;   // 复用同一张 alpha 记录表
    BOOL on = [JBPrefs boolKey:"JBHideBelow" default:YES];
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (w.hidden || [w isKindOfClass:NSClassFromString(@"JBBallWindow")]) continue;
            JBSweepQuietIn(w, tbl, on, 0);
        }
    }
}

static void JBSweepQuietIn(UIView *v, NSMapTable *tbl, BOOL hide, int depth) {
    if (!v || depth > 30) return;
    if (JBFQVClassNameMatches(v)) {
        if (hide) {
            if (![tbl objectForKey:v]) [tbl setObject:@(v.alpha) forKey:v];
            if (v.alpha != 0.0) {
                v.alpha = 0.0;
                gQuietHits++;
                JBLogPP(@"[QS] 隐藏 %@", NSStringFromClass([v class]));
            }
        } else {
            NSNumber *a = [tbl objectForKey:v];
            if (a) { v.alpha = a.doubleValue; [tbl removeObjectForKey:v]; }
        }
        return;
    }
    for (UIView *s in [v.subviews copy]) JBSweepQuietIn(s, tbl, hide, depth + 1);
}

#pragma mark - FQVPlayer 方法自省（一次性，供下一版对接）

static void JBIntrospectFQVPlayer(void) {
    if (gFQVFound) return;
    UIView *target = nil;
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (w.hidden) continue;
            NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
            int guard = 0;
            while (stack.count > 0 && guard++ < 4000) {
                UIView *v = stack.lastObject;
                [stack removeLastObject];
                if ([NSStringFromClass([v class]) isEqualToString:@"FQVPlayer"]) { target = v; break; }
                for (UIView *s in v.subviews) [stack addObject:s];
            }
            if (target) break;
        }
        if (target) break;
    }
    if (!target) return;
    gFQVFound = YES;

    JBLogPP(@"[FQV] 找到 FQVPlayer %p，类链：%@", target, JBChainOfPP(target));
    NSArray *kw = @[@"pip", @"picture", @"rate", @"speed", @"quality", @"definition", @"clear", @"danmu", @"float", @"small"];
    unsigned int cnt = 0;
    Method *ms = class_copyMethodList([target class], &cnt);
    for (unsigned int i = 0; i < cnt; i++) {
        NSString *n = NSStringFromSelector(method_getName(ms[i]));
        NSString *ln = [n lowercaseString];
        for (NSString *k in kw) {
            if ([ln rangeOfString:k].location != NSNotFound) { JBLogPP(@"[FQV] - %@", n); break; }
        }
    }
    free(ms);

    // 看看 ivar 里有没有现成的播放器对象
    unsigned int ic = 0;
    Ivar *ivs = class_copyIvarList([target class], &ic);
    for (unsigned int i = 0; i < ic && i < 60; i++) {
        const char *n = ivar_getName(ivs[i]);
        if (!n) continue;
        NSString *ns = [NSString stringWithUTF8String:n];
        NSString *ln = ns.lowercaseString;
        for (NSString *k in kw) {
            if ([ln rangeOfString:k].location != NSNotFound) { JBLogPP(@"[FQV] ivar %@ (%s)", ns, ivar_getTypeEncoding(ivs[i])); break; }
        }
    }
    free(ivs);

    // 全部 ivar（前 40 个）与子视图，方便定位真正的播放器对象
    unsigned int ic2 = 0;
    Ivar *ivs2 = class_copyIvarList([target class], &ic2);
    JBLogPP(@"[FQV] ivar 总数 %u", ic2);
    for (unsigned int i = 0; i < ic2 && i < 40; i++) {
        const char *n = ivar_getName(ivs2[i]);
        JBLogPP(@"[FQV] ivar[%u] %s : %s", i, n ? n : "?", ivar_getTypeEncoding(ivs2[i]) ?: "?");
    }
    free(ivs2);
    JBLogPP(@"[FQV] 子视图层级：%@", JBChainOfPP(target));
    for (UIView *sub in target.subviews) {
        JBLogPP(@"[FQV]   sub %@ f=%@ layer=%@", NSStringFromClass([sub class]),
                NSStringFromCGRect(sub.frame), NSStringFromClass([sub.layer class]));
    }
    CALayer *pl = JBBallFindPlayerLayerSafe(target.layer, 0);
    JBLogPP(@"[FQV] 播放层查找：%@", pl ? NSStringFromClass([pl class]) : @"无");
}

// 弹幕层隐藏
static CALayer *JBBallFindPlayerLayerSafe(CALayer *l, int d) {
    if (!l || d > 30) return nil;
    if ([l isKindOfClass:[AVPlayerLayer class]] || [l isKindOfClass:[AVSampleBufferDisplayLayer class]]) return l;
    for (CALayer *s in l.sublayers) {
        CALayer *r = JBBallFindPlayerLayerSafe(s, d + 1);
        if (r) return r;
    }
    return nil;
}

static BOOL JBIsDanmakuView(UIView *v) {
    NSString *cn = NSStringFromClass([v class]);
    if (cn.length == 0) return NO;
    static NSArray *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ keys = @[@"Danmaku", @"Danmu", @"Barrage", @"Bullet"]; });
    for (NSString *k in keys) {
        if ([cn rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

static void JBHideDanmakuIn(UIView *v, int depth) {
    if (!v || depth > 30) return;
    if (JBIsDanmakuView(v) && v.bounds.size.width > 40.0 && v.bounds.size.height > 20.0) {
        if (![gDmAlpha objectForKey:v]) [gDmAlpha setObject:@(v.alpha) forKey:v];
        if (v.alpha != 0.0) v.alpha = 0.0;
        return;
    }
    for (UIView *s in [v.subviews copy]) JBHideDanmakuIn(s, depth + 1);
}

static void JBRestoreDanmaku(void) {
    for (UIView *v in gDmAlpha) {
        NSNumber *a = [gDmAlpha objectForKey:v];
        if (a) v.alpha = a.doubleValue;
    }
    [gDmAlpha removeAllObjects];
}

static void JBTickPP(void) {
    gTickCount++;
    if (gTickCount % 10 == 0) {
        JBLogPP(@"[HB] tick=%ld 清屏命中=%ld FQVPlayer=%d 播放器=%d", (long)gTickCount,
                (long)gQuietHits, gFQVFound ? 1 : 0, gPlayer ? 1 : 0);
        gQuietHits = 0;
    }
    [JBPrefs invalidate];

    if (![JBPrefs boolKey:"JBDanmakuOff" default:YES]) {
        JBRestoreDanmaku();
    } else {
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                if (w.hidden) continue;
                JBHideDanmakuIn(w, 0);
            }
        }
    }

    JBApplyQuietScreen();
    JBIntrospectFQVPlayer();

    AVPlayer *p = gPlayer;
    if (!p) return;
    if (CACurrentMediaTime() > gRateDeadline) return;
    JBApplyRate(p);
}

#pragma mark - 诊断：导出视图树 / 控制器链 / 默认值键

static void JBDumpDefaults(void) {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryRepresentation];
    NSArray *keys = @[@"rate", @"speed", @"quality", @"definition", @"resolution", @"danmu", @"danmaku",
                      @"barrage", @"play", @"screen", @"clarity", @"bitrate"];
    NSMutableArray *hit = [NSMutableArray array];
    for (NSString *k in d) {
        NSString *lk = [k lowercaseString];
        for (NSString *kw in keys) {
            if ([lk rangeOfString:kw].location != NSNotFound) { [hit addObject:k]; break; }
        }
    }
    JBLogPP(@"[DEF] 默认值总数 %lu，命中 %lu 个", (unsigned long)d.count, (unsigned long)hit.count);
    for (NSString *k in hit) {
        id v = d[k];
        BOOL simple = [v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSNumber class]];
        JBLogPP(@"[DEF] %@ = %@", k, simple ? v : NSStringFromClass([v class]));
    }
}

static void JBDumpClasses(void) {
    static const char *kw[] = {"Player", "Video", "Vod", "TTS", "Danmu", "Barrage", "Bullet", "Speed", "Quality", "Resolution"};
    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    total = objc_getClassList(list, total);
    NSMutableArray *hits = [NSMutableArray array];
    for (int i = 0; i < total; i++) {
        const char *n = class_getName(list[i]);
        if (!n) continue;
        for (int k = 0; k < (int)(sizeof(kw) / sizeof(kw[0])); k++) {
            if (strstr(n, kw[k])) { [hits addObject:[NSString stringWithUTF8String:n]]; break; }
        }
    }
    free(list);
    [hits sortUsingSelector:@selector(compare:)];
    JBLogPP(@"[CLS] 类总数 %d，命中 %lu 个", total, (unsigned long)hits.count);
    NSUInteger limit = MIN(hits.count, (NSUInteger)260);
    for (NSUInteger i = 0; i < limit; i++) JBLogPP(@"[CLS] %@", hits[i]);
}

static void JBDumpTree(UIView *v, int depth, NSString *prefix, NSInteger *budget) {
    if (!v || depth > 12 || *budget <= 0) return;
    CGRect r = v.frame;
    if (r.size.width < 18.0 || r.size.height < 18.0) return;
    (*budget)--;
    NSString *extra = @"";
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)v).text;
        if (t.length > 0 && t.length < 24) extra = [NSString stringWithFormat:@" text=«%@»", t];
    } else if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = [((UIButton *)v) titleForState:UIControlStateNormal];
        if (t.length) extra = [NSString stringWithFormat:@" title=«%@»", t];
    }
    JBLogPP(@"[VD] %@%@ a=%.2f f=(%.0f,%.0f,%.0f,%.0f)%@", prefix, NSStringFromClass([v class]),
            v.alpha, r.origin.x, r.origin.y, r.size.width, r.size.height, extra);
    NSString *childPrefix = [prefix stringByAppendingString:@"  "];
    for (UIView *c in [v.subviews copy]) {
        JBDumpTree(c, depth + 1, childPrefix, budget);
    }
}

static void JBDumpViewTree(NSString *why) {
    JBLogPP(@"===== 视图树 dump（%@）=====", why);
    NSInteger budget = 400;
    NSInteger idx = 0;
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (w.hidden) continue;
            JBLogPP(@"[VD] 窗口#%ld %@ level=%.0f", (long)idx++, NSStringFromClass([w class]), w.windowLevel);
            if ([w isKindOfClass:[UIWindow class]]) {
                NSString *vcChain = @"";
                UIViewController *vc = w.rootViewController;
                int g = 0;
                while (vc && g++ < 8) {
                    vcChain = [vcChain stringByAppendingFormat:@"%@ < ", NSStringFromClass([vc class])];
                    vc = vc.presentedViewController ?: vc.childViewControllers.firstObject;
                }
                if (vcChain.length) JBLogPP(@"[VD]   VC: %@", vcChain);
            }
            JBDumpTree(w, 0, @"[VD]   ", &budget);
        }
    }
    JBLogPP(@"===== dump 结束，剩余预算 %ld =====", (long)budget);
}

%hook AVPlayer

- (void)play {
    %orig;
    JBTouchPlayer(self);
}

%end

%hook AVPlayerLayer

- (void)setPlayer:(AVPlayer *)player {
    %orig;
    if (player) JBTouchPlayer(player);
}

%end

%hook AVPlayer

- (void)setRate:(float)rate {
    %orig;
    if (!gPlayer) {
        gPlayer = self;
        JBLogPP(@"[AVP] 捕获 AVPlayer（setRate %.2f）", rate);
    }
    if (rate > 0.01) gRateDeadline = CACurrentMediaTime() + 8.0;
}

- (void)replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item {
    %orig;
    gPlayer = self;
    JBLogPP(@"[AVP] 换片源，捕获 AVPlayer");
    JBTouchPlayer(self);
}

%end

%ctor {
    gDmAlpha = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory
                                     valueOptions:NSPointerFunctionsStrongMemory];
    dispatch_queue_t q = dispatch_get_main_queue();
    gPPTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(gPPTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                              (uint64_t)(1.0 * NSEC_PER_SEC), (uint64_t)(0.3 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(gPPTimer, ^{ JBTickPP(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        JBDumpDefaults();
        JBDumpClasses();
        JBDumpViewTree(@"启动 5s");
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        JBDumpViewTree(@"启动 35s");
    });
    dispatch_resume(gPPTimer);
    JBLogPP(@"=== 播放偏好模块已加载（倍速/清晰度/弹幕） ===");
}
