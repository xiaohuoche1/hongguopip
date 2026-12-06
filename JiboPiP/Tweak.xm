// 红果小窗 / JiboPiP 0.2.0
//
// 功能：
//   1. 红果前台常驻一个「红果」悬浮球，点一下 = 立刻开 / 关系统画中画小窗；
//   2. 小窗比例与初始尺寸可在设置里指定（16:9 横窗 / 9:16 竖窗 / 1:1 / 跟随片源）；
//   3. 悬浮球可拖动、贴边吸附，大小与透明度可调；
//   4. 全程诊断日志，任何一步异常都吞掉，绝不影响 App 本体。
//
// 注入目标：com.phoenix.video（红果免费短剧 / 红果短剧）
// 架构：仅 arm64（第三方 App 进程本身即 arm64，无需 arm64e 切片）

#import <UIKit/UIKit.h>
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <stdarg.h>
#import "JBPrefs.h"

#pragma mark - 全局状态

static BOOL gPipActive       = NO;    // 画中画是否进行中
static CFTimeInterval gSleepDeadline = 0;  // 定时关闭的时间点（0 = 未设置）
static BOOL gHooksInstalled  = NO;    // 比例钩子是否已挂

static NSHashTable *gPipTable = nil;  // 弱引用登记所有 AVPictureInPictureController
static __weak AVPictureInPictureController *gLastPip = nil;

static void JBBallSetActive(BOOL active);
static void JBTogglePip(void);
static void JBBallFailFeedback(void);
static void JBBallFlashText(NSString *text);
static BOOL JBToggleFloat(void);
static void JBApplyFloatSize(NSInteger preset);
static void JBToggleFloatFill(void);
static AVPlayer *JBFindAnyPlayer(void);
static __weak AVPlayer *gLastPlayer;
static void JBHideFloatWindow(void);
static BOOL JBChromeEnabled(void);
static void JBApplyAppChrome(BOOL hide);

#pragma mark - 日志

static NSString *JBLogPath(void) {
    static NSString *path = nil;
    if (path) return path;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    path = docs ? [docs stringByAppendingPathComponent:@"JiboPiP.log"] : @"/tmp/JiboPiP.log";
    return path;
}

static void JBLog(NSString *fmt, ...) {
    if (![JBPrefs boolKey:kJBLogEnabled default:YES]) return;

    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (!msg) return;

    NSLog(@"[JiboPiP] %@", msg);

    @autoreleasepool {
        NSString *line = [msg stringByAppendingString:@"\n"];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *p = JBLogPath();

        // 日志超过 256KB 就重开一个，避免长期使用无限膨胀
        NSDictionary *attrs = [fm attributesOfItemAtPath:p error:NULL];
        if (attrs && [attrs fileSize] > 256 * 1024) {
            [data writeToFile:p atomically:YES];
            return;
        }

        if (![fm fileExistsAtPath:p]) {
            [data writeToFile:p atomically:YES];
            return;
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        if (!fh) return;
        @try {
            [fh seekToEndOfFile];
            [fh writeData:data];
        } @catch (NSException *e) {
            (void)e;
        } @finally {
            [fh closeFile];
        }
    }
}

static void JBLogReset(NSString *header) {
    NSData *d = [[header stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    [d writeToFile:JBLogPath() atomically:YES];
}

#pragma mark - 小窗控制器登记 / 查找

static void JBRegisterPip(id c) {
    if (!c) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gPipTable = [NSHashTable weakObjectsHashTable];
    });
    [gPipTable addObject:c];
    gLastPip = (AVPictureInPictureController *)c;
    JBLog(@"登记画中画控制器 %@", NSStringFromClass([c class]));
}

static AVPictureInPictureController *JBFindPipInVC(UIViewController *vc, NSInteger depth) {
    if (!vc || depth > 12) return nil;

    if ([vc isKindOfClass:[AVPlayerViewController class]]) {
        AVPlayerViewController *pvc = (AVPlayerViewController *)vc;
        NSArray *keys = @[@"pipController", @"pictureInPictureController", @"_pipController"];
        for (NSString *k in keys) {
            @try {
                id v = [pvc valueForKey:k];
                if ([v isKindOfClass:[AVPictureInPictureController class]]) {
                    JBRegisterPip(v);
                    return (AVPictureInPictureController *)v;
                }
            } @catch (NSException *e) {
                (void)e;
            }
        }
    }

    for (UIViewController *c in vc.childViewControllers) {
        AVPictureInPictureController *r = JBFindPipInVC(c, depth + 1);
        if (r) return r;
    }
    if (vc.presentedViewController) {
        return JBFindPipInVC(vc.presentedViewController, depth + 1);
    }
    return nil;
}

static AVPictureInPictureController *JBFindPip(void) {
    for (AVPictureInPictureController *c in gPipTable.allObjects) {
        if ([c isPictureInPictureActive]) return c;
    }
    if (gLastPip) return gLastPip;

    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        AVPictureInPictureController *r = JBFindPipInVC(w.rootViewController, 0);
        if (r) return r;
    }
    return nil;
}

static void JBStartPipRetry(NSInteger left) {
    AVPictureInPictureController *c = JBFindPip();
    if (!c) {
        JBLog(@"未找到画中画控制器，无法开小窗");
        return;
    }
    if ([c isPictureInPictureActive]) return;

    if ([c isPictureInPicturePossible]) {
        JBLog(@"调用 startPictureInPicture");
        @try {
            [c startPictureInPicture];
        } @catch (NSException *e) {
            JBLog(@"startPictureInPicture 异常：%@", e.reason);
        }
        return;
    }

    if (left <= 0) {
        JBLog(@"isPictureInPicturePossible = NO，放弃（当前没有可开小窗的播放器）");
        JBBallFailFeedback();
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        JBStartPipRetry(left - 1);
    });
}

static void JBStopPip(void) {
    AVPictureInPictureController *c = JBFindPip();
    if (!c || ![c isPictureInPictureActive]) return;
    @try {
        [c stopPictureInPicture];
    } @catch (NSException *e) {
        JBLog(@"stopPictureInPicture 异常：%@", e.reason);
    }
}


#pragma mark - 系统画中画窗口定位（尽力而为，失败不影响功能）

/// PiP 会话由 SpringBoard 托管，但 App 进程里能看到它的 PGHostedWindow（level -1e7）
static UIWindow *JBFindPipHostedWindow(void) {
    UIWindow *fallback = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        NSString *cn = NSStringFromClass([w class]);
        if ([cn isEqualToString:@"PGHostedWindow"]) return w;
        if ([cn containsString:@"PictureInPicture"] || [cn containsString:@"HostedWindow"]) fallback = w;
    }
    return fallback;
}

static BOOL JBReadSavedRect(CGRect *out, NSString **raw) {
    NSString *saved = [JBPrefs stringKey:kJBWinRect default:@""];
    if (raw) *raw = saved;
    if (saved.length == 0) return NO;
    NSArray *parts = [saved componentsSeparatedByString:@","];
    if (parts.count != 4) return NO;
    CGRect sb = [UIScreen mainScreen].bounds;
    CGRect r = CGRectMake([parts[0] doubleValue] * sb.size.width,
                          [parts[1] doubleValue] * sb.size.height,
                          [parts[2] doubleValue] * sb.size.width,
                          [parts[3] doubleValue] * sb.size.height);
    if (r.size.width < 40.0 || r.size.height < 40.0) return NO;
    if (out) *out = r;
    return YES;
}

/// 把系统画中画窗口挪到用户上次停的位置（做得到就做，做不到只记日志）
static void JBRepositionPipWindow(NSString *why) {
    UIWindow *w = JBFindPipHostedWindow();
    if (!w) {
        NSMutableArray *names = [NSMutableArray array];
        for (UIWindow *x in [UIApplication sharedApplication].windows) {
            [names addObject:[NSString stringWithFormat:@"%@(%.0f)", NSStringFromClass([x class]), x.windowLevel]];
        }
        JBLog(@"PiP 定位[%@]：没找到托管窗口，现有窗口 %@", why, [names componentsJoinedByString:@","]);
        return;
    }
    CGRect sb = [UIScreen mainScreen].bounds;
    CGRect saved;
    if (!JBReadSavedRect(&saved, NULL)) {
        JBLog(@"PiP 定位[%@]：还没有保存位置，跳过（窗口 %@）", why, NSStringFromCGRect(w.frame));
        return;
    }
    CGPoint wantCenter = CGPointMake(CGRectGetMidX(saved), CGRectGetMidY(saved));
    CGRect f = w.frame;
    CGRect target = CGRectMake(wantCenter.x - f.size.width * 0.5,
                               wantCenter.y - f.size.height * 0.5,
                               f.size.width, f.size.height);
    target.origin.x = MAX(8.0, MIN(sb.size.width - f.size.width - 8.0, target.origin.x));
    target.origin.y = MAX(sb.size.height * 0.10, MIN(sb.size.height - f.size.height - 60.0, target.origin.y));
    w.frame = target;
    JBLog(@"PiP 定位[%@]：%@ -> %@", why, NSStringFromCGRect(f), NSStringFromCGRect(w.frame));
}


/// 小窗方式：App 内的覆盖值优先（长按菜单切换用，永远读得到），其次设置项，默认自建
static void JBSetWindowModeOverride(NSInteger mode) {
    NSUserDefaults *d = [JBPrefs defaults];
    [d setInteger:mode forKey:@"JBWinModeOverride"];
    [d synchronize];
    JBLog(@"小窗方式覆盖为 %ld（0=系统 1=自建）", (long)mode);
}

static NSInteger JBEffectiveWindowMode(void) {
    NSUserDefaults *d = [JBPrefs defaults];
    if ([d objectForKey:@"JBWinModeOverride"]) {
        return [d integerForKey:@"JBWinModeOverride"];
    }
    return [JBPrefs intKey:kJBWindowMode default:1];
}

/// 悬浮球点击入口
static void JBTogglePip(void) {
    AVPictureInPictureController *c = JBFindPip();
    BOOL running = c ? [c isPictureInPictureActive] : gPipActive;

    NSInteger action = [JBPrefs intKey:kJBTapAction default:0];
    JBLog(@"点击悬浮球：当前小窗 = %@，动作 = %ld", running ? @"进行中" : @"无", (long)action);

    if (running) {
        JBStopPip();
        return;
    }
    if (action == 2) {          // 只关
        JBStopPip();
        return;
    }
    JBStartPipRetry(3);         // 切换 / 只开
}

#pragma mark - 小窗比例与尺寸

static CGFloat JBWantedAspect(void) {
    switch ([JBPrefs intKey:kJBAspect default:0]) {
        case 1:  return 16.0 / 9.0;
        case 2:  return 9.0 / 16.0;
        case 3:  return 1.0;
        default: return 0.0;     // 跟随片源
    }
}

static CGRect JBAspectRect(CGRect r) {
    if (!gPipActive) return r;
    if (r.size.width < 1.0 || r.size.height < 1.0) return r;

    CGFloat a = JBWantedAspect();
    if (a <= 0.0) return r;

    CGRect nr = r;
    nr.size.width = r.size.height * a;
    nr.origin.x = r.origin.x + (r.size.width - nr.size.width) * 0.5;
    return nr;
}

// AVPlayerLayer.videoRect（公开）/ AVSampleBufferDisplayLayer.videoRect（私有）
// 采用运行时替换 IMP，方法不存在时直接跳过，绝不制造崩溃。

static IMP gPlayerVideoRectIMP = NULL;
static CGRect JBPlayerVideoRect(id self_, SEL _cmd) {
    CGRect (*orig)(id, SEL) = (CGRect (*)(id, SEL))gPlayerVideoRectIMP;
    CGRect r = orig ? orig(self_, _cmd) : CGRectZero;
    return JBAspectRect(r);
}

static IMP gBufferVideoRectIMP = NULL;
static CGRect JBBufferVideoRect(id self_, SEL _cmd) {
    CGRect (*orig)(id, SEL) = (CGRect (*)(id, SEL))gBufferVideoRectIMP;
    CGRect r = orig ? orig(self_, _cmd) : CGRectZero;
    return JBAspectRect(r);
}

static void JBInstallAspectHooks(void) {
    if (gHooksInstalled) return;
    gHooksInstalled = YES;

    Class playerCls = NSClassFromString(@"AVPlayerLayer");
    if (playerCls) {
        Method m = class_getInstanceMethod(playerCls, @selector(videoRect));
        if (m && !gPlayerVideoRectIMP) {
            gPlayerVideoRectIMP = method_setImplementation(m, (IMP)JBPlayerVideoRect);
            JBLog(@"已挂 AVPlayerLayer.videoRect 比例钩子");
        }
    }

    Class bufCls = NSClassFromString(@"AVSampleBufferDisplayLayer");
    if (bufCls) {
        Method m = class_getInstanceMethod(bufCls, @selector(videoRect));
        if (m && !gBufferVideoRectIMP) {
            gBufferVideoRectIMP = method_setImplementation(m, (IMP)JBBufferVideoRect);
            JBLog(@"已挂 AVSampleBufferDisplayLayer.videoRect 比例钩子");
        } else if (!m) {
            JBLog(@"AVSampleBufferDisplayLayer 无 videoRect，跳过（比例走容器尺寸）");
        }
    }
}

static UIViewController *JBSearchPipContentVC(UIViewController *vc, NSInteger depth) {
    if (!vc || depth > 14) return nil;

    NSString *cn = NSStringFromClass([vc class]);
    if ([cn rangeOfString:@"PictureInPicture" options:NSCaseInsensitiveSearch].location != NSNotFound &&
        ![cn isEqualToString:@"AVPictureInPictureController"]) {
        return vc;
    }

    for (UIViewController *c in vc.childViewControllers) {
        UIViewController *r = JBSearchPipContentVC(c, depth + 1);
        if (r) return r;
    }
    if (vc.presentedViewController) {
        return JBSearchPipContentVC(vc.presentedViewController, depth + 1);
    }
    return nil;
}

static UIViewController *JBPipContentViewController(void) {
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        UIViewController *r = JBSearchPipContentVC(w.rootViewController, 0);
        if (r) return r;
    }
    return nil;
}

static void JBApplyWindowScaleOnce(void) {
    CGFloat scale = [JBPrefs doubleKey:kJBWindowScale default:0.42];
    if (scale < 0.15) scale = 0.42;

    CGRect sb = [UIScreen mainScreen].bounds;
    CGFloat w = sb.size.width * scale;
    CGFloat a = JBWantedAspect();
    CGFloat h = (a > 0.0) ? (w / a) : (w * 9.0 / 16.0);

    UIViewController *vc = JBPipContentViewController();
    if (!vc) {
        JBLog(@"未取到小窗内容视图控制器，尺寸请求未下发");
        return;
    }
    @try {
        vc.preferredContentSize = CGSizeMake(w, h);
        JBLog(@"下发小窗尺寸 %.0f x %.0f（容器 %@）", w, h, NSStringFromClass([vc class]));
    } @catch (NSException *e) {
        JBLog(@"设置小窗尺寸异常：%@", e.reason);
    }
}

static void JBApplyWindowScale(void) {
    if ([JBPrefs intKey:kJBAspect default:0] == 0) return;  // 跟随片源时交给系统

    NSArray<NSNumber *> *delays = @[@0.25, @0.7, @1.4];
    for (NSNumber *d in delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([d doubleValue] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            JBApplyWindowScaleOnce();
        });
    }
}

#pragma mark - 播放器访问

static AVPlayer *JBFindPlayerInVC(UIViewController *vc, NSInteger depth) {
    if (!vc || depth > 12) return nil;

    if ([vc isKindOfClass:[AVPlayerViewController class]]) {
        AVPlayer *p = [(AVPlayerViewController *)vc player];
        if (p) return p;
    }
    for (UIViewController *c in vc.childViewControllers) {
        AVPlayer *p = JBFindPlayerInVC(c, depth + 1);
        if (p) return p;
    }
    if (vc.presentedViewController) {
        return JBFindPlayerInVC(vc.presentedViewController, depth + 1);
    }
    return nil;
}

/// 优先从小窗内容源里拿 playerLayer.player，其次遍历 AVPlayerViewController
static AVPlayer *JBFindPlayer(void) {
    for (AVPictureInPictureController *c in gPipTable.allObjects) {
        @try {
            id cs = [c valueForKey:@"contentSource"];
            if (!cs) continue;
            id pl = [cs valueForKey:@"playerLayer"];
            if ([pl isKindOfClass:[AVPlayerLayer class]]) {
                AVPlayer *p = [(AVPlayerLayer *)pl player];
                if (p) return p;
            }
        } @catch (NSException *e) {
            (void)e;
        }
    }
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        AVPlayer *p = JBFindPlayerInVC(w.rootViewController, 0);
        if (p) return p;
    }
    return nil;
}

static void JBApplyRate(double rate) {
    AVPlayer *p = JBFindPlayer();
    if (!p) return;
    if (p.rate > 0.01) {
        [p setRate:(float)rate];
    } else {
        // 暂停状态改 defaultRate，避免 setRate 直接把片子跑起来
        @try {
            [p setValue:@(rate) forKey:@"defaultRate"];
        } @catch (NSException *e) {
            (void)e;
        }
    }
    JBLog(@"设置倍速 %.2fx", rate);

    // 倍速记忆：把这次倍速记下来，下次开小窗自动套用
    if ([JBPrefs boolKey:kJBRememberRate default:YES] && rate >= 1.0) {
        NSUserDefaults *d = [JBPrefs defaults];
        [d setDouble:rate forKey:[NSString stringWithUTF8String:kJBLastRate]];
        [d synchronize];
        [JBPrefs invalidate];
    }
}

#pragma mark - 静音记忆 / 观看统计

static void JBSaveMute(BOOL muted) {
    if (![JBPrefs boolKey:kJBRememberMute default:YES]) return;
    NSUserDefaults *d = [JBPrefs defaults];
    [d setBool:muted forKey:[NSString stringWithUTF8String:kJBLastMuted]];
    [d synchronize];
    [JBPrefs invalidate];
}

static NSString *JBTodayString(void) {
    static NSDateFormatter *f = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        f = [[NSDateFormatter alloc] init];
        f.dateFormat = @"yyyy-MM-dd";
    });
    return [f stringFromDate:[NSDate date]];
}

/// 边播边计时：只在真的在播的时候累加，暂停/后台不计
static void JBStatTick(void) {
    AVPlayer *p = JBFindPlayer();
    if (!p || p.rate <= 0.01) return;

    NSUserDefaults *d = [JBPrefs defaults];
    NSString *day = JBTodayString();
    if (![day isEqualToString:([d stringForKey:@"JBStatDate"] ?: @"")]) {
        [d setObject:day forKey:@"JBStatDate"];
        [d setDouble:0.0 forKey:@"JBStatSeconds"];
        [d setInteger:0 forKey:@"JBStatPipCount"];
    }

    double sec = [d doubleForKey:@"JBStatSeconds"] + 1.0;
    [d setDouble:sec forKey:@"JBStatSeconds"];
    if (fmod(sec, 15.0) < 0.5) [d synchronize];
}

static void JBStatCountPip(void) {
    NSUserDefaults *d = [JBPrefs defaults];
    NSString *day = JBTodayString();
    if (![day isEqualToString:([d stringForKey:@"JBStatDate"] ?: @"")]) {
        [d setObject:day forKey:@"JBStatDate"];
        [d setDouble:0.0 forKey:@"JBStatSeconds"];
        [d setInteger:0 forKey:@"JBStatPipCount"];
    }
    [d setInteger:[d integerForKey:@"JBStatPipCount"] + 1 forKey:@"JBStatPipCount"];
    [d synchronize];
}

static NSString *JBStatSummary(void) {
    NSUserDefaults *d = [JBPrefs defaults];
    if (![JBTodayString() isEqualToString:([d stringForKey:@"JBStatDate"] ?: @"")]) return nil;
    double sec = [d doubleForKey:@"JBStatSeconds"];
    NSInteger cnt = [d integerForKey:@"JBStatPipCount"];
    if (sec < 60.0 && cnt == 0) return nil;
    return [NSString stringWithFormat:@"今天看了 %.0f 分钟 · 开窗 %ld 次", sec / 60.0, (long)cnt];
}

#pragma mark - 剧集识别 / 上下集切换

static void JBCollectLabels(UIView *v, NSInteger depth, NSMutableArray *out) {
    if (!v || depth > 24) return;
    if ([v isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)v;
        if (l.text.length > 0 && !l.hidden && l.alpha > 0.01 && l.text.length < 40) {
            [out addObject:l.text];
        }
    }
    for (UIView *s in v.subviews) JBCollectLabels(s, depth + 1, out);
}

/// 从当前界面文字里拼出「第 N 集 / 共 M 集」
static NSString *JBFindEpisodeInfo(void) {
    NSMutableArray *texts = [NSMutableArray array];
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        JBCollectLabels(w, 0, texts);
    }
    if (texts.count == 0) return nil;

    NSRegularExpression *reCur = [NSRegularExpression regularExpressionWithPattern:@"第\\s*(\\d{1,4})\\s*集" options:0 error:NULL];
    NSRegularExpression *reAll = [NSRegularExpression regularExpressionWithPattern:@"共\\s*(\\d{1,4})\\s*集" options:0 error:NULL];

    NSString *cur = nil, *total = nil;
    for (NSString *t in texts) {
        if (!cur) {
            NSTextCheckingResult *m = [reCur firstMatchInString:t options:0 range:NSMakeRange(0, t.length)];
            if (m && m.numberOfRanges > 1) cur = [t substringWithRange:[m rangeAtIndex:1]];
        }
        if (!total) {
            NSTextCheckingResult *m = [reAll firstMatchInString:t options:0 range:NSMakeRange(0, t.length)];
            if (m && m.numberOfRanges > 1) total = [t substringWithRange:[m rangeAtIndex:1]];
        }
        if (cur && total) break;
    }

    if (!cur && !total) return nil;
    if (cur && total) return [NSString stringWithFormat:@"第 %@ 集 / 共 %@ 集", cur, total];
    if (cur) return [NSString stringWithFormat:@"第 %@ 集", cur];
    return [NSString stringWithFormat:@"共 %@ 集", total];
}

/// 找出文案命中关键词的视图（含 UILabel 本体），再往上找可点击的祖先
static UIView *JBFindViewForKeywords(UIView *v, NSArray<NSString *> *keywords, NSInteger depth) {
    if (!v || depth > 24) return nil;

    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = [(UILabel *)v text];
        if (t.length > 0) {
            for (NSString *k in keywords) {
                if ([t isEqualToString:k] || [t containsString:k]) {
                    return v;
                }
            }
        }
    }
    for (UIView *s in v.subviews) {
        UIView *r = JBFindViewForKeywords(s, keywords, depth + 1);
        if (r) return r;
    }
    return nil;
}

static BOOL JBJumpEpisode(NSInteger delta) {
    static CFTimeInterval lastJump = 0;
    if (CACurrentMediaTime() - lastJump < 3.0) {
        JBLog(@"切换剧集过于频繁，已忽略");
        return NO;
    }
    NSArray<NSString *> *keys = (delta > 0)
        ? @[@"下一集", @"下集", @"下一话"]
        : @[@"上一集", @"上集", @"上一话"];

    NSArray<UIWindow *> *wins = [UIApplication sharedApplication].windows;

    // 1) 优先走 UIControl 的点击事件
    for (UIWindow *w in wins) {
        UIView *label = JBFindViewForKeywords(w, keys, 0);
        if (!label) continue;

        UIView *p = label;
        for (NSInteger i = 0; i < 12 && p; i++) {
            if ([p isKindOfClass:[UIControl class]]) {
                @try {
                    [(UIControl *)p sendActionsForControlEvents:UIControlEventTouchUpInside];
                    lastJump = CACurrentMediaTime();
                    JBLog(@"切换剧集：命中控件 %@（delta=%ld）", NSStringFromClass([p class]), (long)delta);
                    return YES;
                } @catch (NSException *e) {
                    JBLog(@"切换剧集点击异常：%@", e.reason);
                }
            }
            p = p.superview;
        }

        // 2) 自定义视图没有 UIControl，试无障碍激活（多数 App 都实现了）
        @try {
            if ([label.superview respondsToSelector:@selector(accessibilityActivate)] && [label.superview accessibilityActivate]) {
                JBLog(@"切换剧集：无障碍激活成功（delta=%ld）", (long)delta);
                return YES;
            }
        } @catch (NSException *e) {
            (void)e;
        }
    }
    JBLog(@"切换剧集：没找到「%@」按钮", keys.firstObject);
    return NO;
}

#pragma mark - 悬浮球视图

/// 球上的文字，默认「红果」，可在设置里改成任意两三个字
static NSString *JBBallLabelText(void) {
    NSString *s = [JBPrefs stringKey:kJBBallText default:@"红果"];
    if (s.length > 3) s = [s substringToIndex:3];
    return s;
}

@interface JBBallView : UIView
@property (nonatomic, strong) CAGradientLayer *grad;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, strong) CAShapeLayer *ring;
@property (nonatomic, assign) BOOL activeState;
@property (nonatomic, assign) CGFloat progress;
@property (nonatomic, assign) NSInteger flashToken;
- (void)flashText:(NSString *)text;
- (void)flashFail;
- (void)applyIdleStyle;
@end

@implementation JBBallView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = YES;
        self.backgroundColor = [UIColor clearColor];

        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.30;
        self.layer.shadowRadius = 6.0;
        self.layer.shadowOffset = CGSizeMake(0, 2);

        _grad = [CAGradientLayer layer];
        _grad.startPoint = CGPointMake(0.0, 0.0);
        _grad.endPoint = CGPointMake(1.0, 1.0);
        [self.layer addSublayer:_grad];

        _ring = [CAShapeLayer layer];
        _ring.fillColor = [UIColor clearColor].CGColor;
        _ring.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.95].CGColor;
        _ring.lineCap = kCALineCapRound;
        _ring.strokeStart = 0.0;
        _ring.strokeEnd = 0.0;
        _ring.hidden = YES;
        [self.layer addSublayer:_ring];

        _label = [[UILabel alloc] initWithFrame:CGRectZero];
        _label.text = @"红果";
        _label.textColor = [UIColor whiteColor];
        _label.textAlignment = NSTextAlignmentCenter;
        _label.userInteractionEnabled = NO;
        [self addSubview:_label];

        [self applyIdleStyle];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat side = MIN(self.bounds.size.width, self.bounds.size.height);
    self.layer.cornerRadius = side * 0.5;
    self.grad.frame = self.bounds;
    self.grad.cornerRadius = side * 0.5;
    self.label.frame = self.bounds;
    self.label.font = [UIFont systemFontOfSize:side * 0.30 weight:UIFontWeightHeavy];

    self.ring.frame = self.bounds;
    self.ring.lineWidth = MAX(2.0, side * 0.055);
    CGFloat inset = self.ring.lineWidth * 0.5 + 1.0;
    UIBezierPath *path = [UIBezierPath bezierPathWithArcCenter:CGPointMake(side * 0.5, side * 0.5)
                                                       radius:side * 0.5 - inset
                                                   startAngle:-M_PI_2
                                                     endAngle:M_PI * 1.5
                                                    clockwise:YES];
    self.ring.path = path.CGPath;
}

- (void)applyIdleStyle {
    NSInteger theme = [JBPrefs intKey:kJBTheme default:0];

    if (theme == 1) {                       // 墨黑
        self.grad.colors = @[(id)[UIColor colorWithWhite:0.13 alpha:1.0].CGColor,
                             (id)[UIColor colorWithWhite:0.24 alpha:1.0].CGColor];
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
        self.label.textColor = [UIColor whiteColor];
        self.ring.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.95].CGColor;
    } else if (theme == 2) {                // 纯白
        self.grad.colors = @[(id)[UIColor colorWithWhite:1.00 alpha:1.0].CGColor,
                             (id)[UIColor colorWithWhite:0.92 alpha:1.0].CGColor];
        self.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.18].CGColor;
        self.label.textColor = [UIColor colorWithWhite:0.12 alpha:1.0];
        self.ring.strokeColor = [UIColor colorWithWhite:0.10 alpha:0.85].CGColor;
    } else {                                // 红（默认）
        self.grad.colors = @[(id)[UIColor colorWithRed:1.00 green:0.23 blue:0.19 alpha:1.0].CGColor,
                             (id)[UIColor colorWithRed:1.00 green:0.42 blue:0.27 alpha:1.0].CGColor];
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
        self.label.textColor = [UIColor whiteColor];
        self.ring.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.95].CGColor;
    }
    self.layer.borderWidth = 1.0;
    self.label.text = JBBallLabelText();
}

- (void)setActiveState:(BOOL)activeState {
    _activeState = activeState;
    if (!activeState) {
        [self applyIdleStyle];
        return;
    }
    NSInteger theme = [JBPrefs intKey:kJBTheme default:0];
    if (theme == 2) {
        self.layer.borderColor = [UIColor colorWithRed:1.00 green:0.23 blue:0.19 alpha:1.0].CGColor;
    } else {
        self.grad.colors = @[(id)[UIColor colorWithRed:0.72 green:0.05 blue:0.09 alpha:1.0].CGColor,
                             (id)[UIColor colorWithRed:0.94 green:0.20 blue:0.22 alpha:1.0].CGColor];
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.95].CGColor;
    }
    self.layer.borderWidth = 2.0;
}

/// 任何手指按下都通知控制器：重置闲置淡化计时
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"JBBallTouched" object:nil];
}

- (void)setProgress:(CGFloat)progress {
    if (!isfinite(progress)) progress = 0.0;
    progress = MAX(0.0, MIN(1.0, progress));
    if (fabs(progress - _progress) < 0.004) return;
    _progress = progress;
    [CATransaction begin];
    [CATransaction setAnimationDuration:0.35];
    self.ring.strokeEnd = progress;
    [CATransaction commit];
    self.ring.hidden = (progress <= 0.0001);
}

- (void)flashText:(NSString *)text {
    if (text.length == 0) return;
    self.flashToken++;
    NSInteger token = self.flashToken;

    self.label.text = text;
    self.label.font = [UIFont systemFontOfSize:self.bounds.size.height * 0.26 weight:UIFontWeightHeavy];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token != self.flashToken) return;
        self.label.text = JBBallLabelText();
        [self setNeedsLayout];
    });
}

- (void)flashFail {
    CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
    shake.values = @[@0.0, @-6.0, @6.0, @-4.0, @4.0, @0.0];
    shake.duration = 0.36;
    [self.layer addAnimation:shake forKey:@"jb.shake"];
    [self flashText:@"无小窗"];
}

@end

#pragma mark - 悬浮球控制器

@interface JBBallController : NSObject
@property (nonatomic, strong) UIWindow *win;
@property (nonatomic, strong) JBBallView *ball;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, assign) CFTimeInterval lastTouch;
@property (nonatomic, assign) BOOL faded;
@property (nonatomic, strong) UIView *menuOverlay;
+ (instancetype)shared;
- (void)refresh;
- (void)setActive:(BOOL)active;
- (void)failFeedback;
@end

static __weak JBBallController *gBallCtrl = nil;

@implementation JBBallController

+ (instancetype)shared {
    static JBBallController *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[JBBallController alloc] init];
        gBallCtrl = inst;
    });
    return inst;
}

static void JBBallSetActive(BOOL active) {
    JBBallController *c = gBallCtrl;
    if (!c) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [c setActive:active];
    });
}

static void JBBallFailFeedback(void) {
    JBBallController *c = gBallCtrl;
    if (!c) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [c failFeedback];
    });
}

static void JBBallFlashText(NSString *text) {
    JBBallController *c = gBallCtrl;
    if (!c) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[c ball] flashText:text];
    });
}

#pragma mark 尺寸与位置

- (CGRect)screenBounds {
    UIScreen *s = self.win.windowScene.screen ?: [UIScreen mainScreen];
    if (s) return s.bounds;
    return [UIScreen mainScreen].bounds;
}

- (CGFloat)ballSize {
    CGFloat size = [JBPrefs doubleKey:kJBBallSize default:46.0];
    if (size < 30.0) size = 46.0;
    if (size > 96.0) size = 96.0;
    return size;
}

- (CGRect)windowRectForSize:(CGFloat)size side:(NSInteger)side ratio:(CGFloat)ratio {
    CGRect sb = [self screenBounds];
    CGFloat margin = 8.0;
    CGFloat win = size + 16.0;

    // 自由定位：停在用户松手的位置，中间也行
    if (![JBPrefs boolKey:kJBSnapEdge default:NO]) {
        CGFloat nx = [JBPrefs doubleKey:kJBFreeX default:-1.0];
        CGFloat ny = [JBPrefs doubleKey:kJBFreeY default:-1.0];
        if (nx >= 0.0 && ny >= 0.0) {
            CGFloat cx = nx * sb.size.width;
            CGFloat cy = ny * sb.size.height;
            CGFloat x = cx - win * 0.5;
            CGFloat y = cy - win * 0.5;
            x = MAX(margin, MIN(sb.size.width - win - margin, x));
            y = MAX(60.0, MIN(sb.size.height - win - 40.0, y));
            return CGRectMake(x, y, win, win);
        }
    }

    CGFloat minY = 88.0;
    CGFloat maxY = sb.size.height - win - 120.0;
    if (maxY < minY) maxY = minY;

    CGFloat x = (side == 1) ? (sb.size.width - win - margin) : margin;
    CGFloat y = minY + (maxY - minY) * MAX(0.0, MIN(1.0, ratio));
    return CGRectMake(x, y, win, win);
}

- (void)applyPositionAnimated:(BOOL)animated {
    if (!self.win) return;
    CGFloat size = [self ballSize];
    NSInteger side = [JBPrefs intKey:kJBEdgeSide default:1] == 0 ? 0 : 1;
    CGFloat ratio = [JBPrefs doubleKey:kJBBallY default:0.62];
    CGRect target = [self windowRectForSize:size side:side ratio:ratio];

    self.ball.frame = CGRectMake(8.0, 8.0, size, size);
    [self.ball layoutSubviews];

    if (animated) {
        [UIView animateWithDuration:0.22
                              delay:0.0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self.win.frame = target;
        } completion:nil];
    } else {
        self.win.frame = target;
    }
}

- (void)resetPosition {
    NSUserDefaults *d = [JBPrefs defaults];
    [d setInteger:1 forKey:[NSString stringWithUTF8String:kJBEdgeSide]];
    [d setDouble:0.62 forKey:[NSString stringWithUTF8String:kJBBallY]];
    [d setDouble:-1.0 forKey:[NSString stringWithUTF8String:kJBFreeX]];
    [d setDouble:-1.0 forKey:[NSString stringWithUTF8String:kJBFreeY]];
    [d synchronize];
    [JBPrefs invalidate];
    [self applyPositionAnimated:YES];
    [self.ball flashText:@"归位"];
}

- (CGPoint)clampCenter:(CGPoint)c {
    CGRect sb = [self screenBounds];
    CGFloat halfW = self.win.bounds.size.width * 0.5;
    CGFloat halfH = self.win.bounds.size.height * 0.5;
    CGFloat x = MAX(halfW, MIN(sb.size.width - halfW, c.x));
    CGFloat y = MAX(halfH + 40.0, MIN(sb.size.height - halfH - 60.0, c.y));
    return CGPointMake(x, y);
}

#pragma mark 手势

- (void)onPan:(UIPanGestureRecognizer *)g {
    if (!self.win) return;
    CGPoint t = [g translationInView:nil];
    CGPoint c = CGPointMake(self.win.center.x + t.x, self.win.center.y + t.y);
    self.win.center = [self clampCenter:c];
    [g setTranslation:CGPointZero inView:nil];

    if (g.state == UIGestureRecognizerStateBegan) {
        self.ball.alpha = 0.72;      // 拖动时降透明，防误触
    }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        self.ball.alpha = [JBPrefs doubleKey:kJBBallAlpha default:1.0];

        CGRect sb = [self screenBounds];
        NSInteger side = (self.win.center.x < sb.size.width * 0.5) ? 0 : 1;

        if (![JBPrefs boolKey:kJBSnapEdge default:NO]) {
            CGFloat nx = MAX(0.0, MIN(1.0, self.win.center.x / MAX(1.0, sb.size.width)));
            CGFloat ny = MAX(0.0, MIN(1.0, self.win.center.y / MAX(1.0, sb.size.height)));
            NSUserDefaults *d = [JBPrefs defaults];
            [d setDouble:nx forKey:[NSString stringWithUTF8String:kJBFreeX]];
            [d setDouble:ny forKey:[NSString stringWithUTF8String:kJBFreeY]];
            [d synchronize];
            [JBPrefs invalidate];
            [self applyPositionAnimated:NO];
            return;
        }

        CGFloat size = [self ballSize];
        CGFloat win = size + 16.0;
        CGFloat minY = 88.0;
        CGFloat maxY = sb.size.height - win - 120.0;
        CGFloat ratio = (maxY > minY) ? ((self.win.frame.origin.y - minY) / (maxY - minY)) : 0.62;

        [[JBPrefs defaults] setInteger:side forKey:[NSString stringWithUTF8String:kJBEdgeSide]];
        [[JBPrefs defaults] setDouble:MAX(0.0, MIN(1.0, ratio)) forKey:[NSString stringWithUTF8String:kJBBallY]];
        [[JBPrefs defaults] synchronize];

        [self applyPositionAnimated:YES];
    }
}

- (void)onTap:(UITapGestureRecognizer *)g {
    if (!self.win) return;
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [gen impactOccurred];

    [UIView animateWithDuration:0.08 animations:^{
        self.ball.transform = CGAffineTransformMakeScale(0.88, 0.88);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.12 animations:^{
            self.ball.transform = CGAffineTransformIdentity;
        }];
    }];

    NSInteger wm = JBEffectiveWindowMode();
    JBLog(@"点击悬浮球：小窗方式 = %ld（0=系统 1=自建）", (long)wm);
    if (wm == 1) {
        if (JBToggleFloat()) return;
        JBLog(@"自建窗没打开，回退系统画中画");
    }

    JBTogglePip();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self setActive:gPipActive];
    });
}

- (void)onDoubleTap:(UITapGestureRecognizer *)g {
    if (!self.win) return;

    NSInteger mode = [JBPrefs intKey:kJBDoubleTap default:0];
    if (mode == 2) return;                     // 已关闭双击

    AVPlayer *p = JBFindPlayer();
    if (!p) {
        [self.ball flashText:@"无播放器"];
        return;
    }

    if (mode == 1) {                           // 双击静音
        p.muted = !p.muted;
        JBSaveMute(p.muted);
        [self.ball flashText:p.muted ? @"静音" : @"有声"];
        JBLog(@"双击：静音 = %@", p.muted ? @"是" : @"否");
        return;
    }

    float cur = p.rate > 0.01 ? p.rate : 1.0f;
    if (p.rate <= 0.01) {
        id dr = nil;
        @try {
            dr = [p valueForKey:@"defaultRate"];
        } @catch (NSException *e) {
            (void)e;
        }
        if ([dr isKindOfClass:[NSNumber class]] && [dr floatValue] > 0.01) cur = [dr floatValue];
    }
    NSArray<NSNumber *> *seq = @[@1.0, @1.25, @1.5, @2.0, @2.5];
    NSUInteger idx = 0;
    for (NSUInteger i = 0; i < seq.count; i++) {
        if (fabs(seq[i].doubleValue - cur) < 0.06) { idx = i; break; }
        if (seq[i].doubleValue < cur) idx = i;
    }
    double next = seq[(idx + 1) % seq.count].doubleValue;
    JBApplyRate(next);
    [self.ball flashText:[NSString stringWithFormat:@"%g×", next]];
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    JBLog(@"长按触发，准备弹菜单（win=%@）", self.win ? NSStringFromCGRect(self.win.bounds) : @"nil");
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [gen impactOccurred];
    [self showMenu];
}

- (void)dismissMenu {
    [self.menuOverlay removeFromSuperview];
    self.menuOverlay = nil;
}

static const void *kJBMenuRowHandler = &kJBMenuRowHandler;

- (void)jbMenuRowTapped:(UIControl *)row {
    void (^handler)(void) = objc_getAssociatedObject(row, kJBMenuRowHandler);
    [self dismissMenu];
    if (handler) handler();
}

- (void)showMenu {
    if (self.menuOverlay) { [self dismissMenu]; return; }
    if (!self.win) { JBLog(@"长按：悬浮球窗口不存在"); return; }

    CGRect full = [UIScreen mainScreen].bounds;
    if (self.win.frame.size.width < full.size.width - 1.0 || self.win.frame.size.height < full.size.height - 1.0) {
        self.win.frame = full;                       // 窗口尺寸不对的话触摸根本进不来
    }
    if (self.win.rootViewController.view.frame.size.width < 1.0) {
        self.win.rootViewController.view.frame = full;
    }
    self.win.userInteractionEnabled = YES;

    CGRect sb = self.win.bounds;
    if (sb.size.width < 100.0 || sb.size.height < 100.0) sb = full;
    JBLog(@"菜单：window=%@ overlay=%@", NSStringFromCGRect(self.win.frame), NSStringFromCGRect(sb));

    UIControl *ov = [[UIControl alloc] initWithFrame:sb];
    ov.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.35];
    [ov addTarget:self action:@selector(dismissMenu) forControlEvents:UIControlEventTouchUpInside];
    [self.win addSubview:ov];
    self.menuOverlay = ov;

    CGFloat cardW = MIN(300.0, sb.size.width - 56.0);
    CGFloat rowH = 44.0;

    BOOL running = gPipActive;
    AVPlayer *p = JBFindAnyPlayer();
    NSInteger curMode = JBEffectiveWindowMode();
    NSUserDefaults *d = [JBPrefs defaults];
    BOOL hasOverride = ([d objectForKey:@"JBWinModeOverride"] != nil);
    BOOL fill = [d objectForKey:@"JBWinFill"] ? [d boolForKey:@"JBWinFill"] : NO;
    NSInteger sizePreset = [d objectForKey:@"JBWinSize"] ? [d integerForKey:@"JBWinSize"] : 1;

    NSMutableArray *titles = [NSMutableArray array];
    NSMutableArray *handlers = [NSMutableArray array];
    __weak JBBallController *weakSelf = self;

    void (^add)(NSString *, void (^)(void)) = ^(NSString *title, void (^h)(void)) {
        [titles addObject:title];
        [handlers addObject:[h copy]];
    };

    add(running ? @"关掉小窗" : @"打开小窗", ^{
        JBBallController *ss = weakSelf;
        if (running) { JBStopPip(); JBHideFloatWindow(); return; }
        if (curMode == 1) { if (JBToggleFloat()) return; }
        JBStartPipRetry(3);
        (void)ss;
    });
    add(@"上一集", ^{
        BOOL ok = JBJumpEpisode(-1);
        JBBallFlashText(ok ? @"上一集" : @"没找到");
    });
    add(@"下一集", ^{
        BOOL ok = JBJumpEpisode(1);
        JBBallFlashText(ok ? @"下一集" : @"没找到");
    });
    if (p) {
        add(p.muted ? @"取消静音" : @"静音", ^{
            AVPlayer *pp = JBFindAnyPlayer();
            if (!pp) return;
            pp.muted = !pp.muted;
            JBSaveMute(pp.muted);
            JBBallFlashText(pp.muted ? @"静音" : @"有声");
        });
        add([NSString stringWithFormat:@"倍速 %.1f×（点击切换）", (double)p.rate], ^{
            AVPlayer *pp = JBFindAnyPlayer();
            double r = pp ? (double)pp.rate : 1.0;
            double next = (r < 1.2) ? 1.5 : (r < 1.7 ? 2.0 : 1.0);
            JBApplyRate(next);
            JBBallFlashText([NSString stringWithFormat:@"%.1f×", next]);
        });
    }
    add(fill ? @"画面：铺满（点击改适应）" : @"画面：适应（点击改铺满）", ^{
        JBToggleFloatFill();
        JBBallFlashText(fill ? @"改为适应" : @"改为铺满");
    });
    add([NSString stringWithFormat:@"窗口大小：%@（点击切换）", sizePreset == 0 ? @"小" : (sizePreset == 1 ? @"中" : @"大")], ^{
        NSInteger next = (sizePreset + 1) % 3;
        NSUserDefaults *dd = [JBPrefs defaults];
        [dd setInteger:next forKey:@"JBWinSize"];
        [dd synchronize];
        JBApplyFloatSize(next);
        JBBallFlashText(next == 0 ? @"小窗" : (next == 1 ? @"中窗" : @"大窗"));
    });
    add(curMode == 1 ? @"小窗方式：自建窗（点击改系统）" : @"小窗方式：系统画中画（点击改自建）", ^{
        NSInteger nv = (curMode == 1) ? 0 : 1;
        JBSetWindowModeOverride(nv);
        JBBallFlashText(nv == 1 ? @"自建窗" : @"系统画中画");
    });
    if (hasOverride) {
        add(@"小窗方式：改回跟随设置", ^{
            NSUserDefaults *dd = [JBPrefs defaults];
            [dd removeObjectForKey:@"JBWinModeOverride"];
            [dd synchronize];
            JBBallFlashText(@"跟随设置");
        });
    }
    add(JBChromeEnabled() ? @"隐藏 App 控件：已开（点击关闭）" : @"隐藏 App 控件：已关（点击开启纯净全屏）", ^{
        NSUserDefaults *dd = [JBPrefs defaults];
        BOOL now = JBChromeEnabled();
        [dd setBool:!now forKey:@"JBHideAppUI"];
        [dd synchronize];
        JBApplyAppChrome(!now);
        JBBallFlashText(!now ? @"纯净全屏" : @"恢复控件");
    });
    add(@"悬浮球归位", ^{
        JBBallController *ss = weakSelf;
        [ss resetPosition];
    });
    add(@"取消", ^{});

    CGFloat cardH = rowH * titles.count + 16.0;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((sb.size.width - cardW) * 0.5,
                                                            (sb.size.height - cardH) * 0.5,
                                                            cardW, cardH)];
    card.backgroundColor = [UIColor colorWithWhite:0.09 alpha:0.97];
    card.layer.cornerRadius = 18.0;
    card.layer.masksToBounds = YES;
    [ov addSubview:card];

    CGFloat y = 8.0;
    for (NSUInteger i = 0; i < titles.count; i++) {
        NSString *title = titles[i];
        BOOL isCancel = [title isEqualToString:@"取消"];
        UIControl *row = [[UIControl alloc] initWithFrame:CGRectMake(0, y, cardW, rowH)];
        [row addTarget:self action:@selector(jbMenuRowTapped:) forControlEvents:UIControlEventTouchUpInside];
        objc_setAssociatedObject(row, kJBMenuRowHandler, handlers[i], OBJC_ASSOCIATION_COPY_NONATOMIC);
        [card addSubview:row];

        UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(18.0, 0, cardW - 36.0, rowH)];
        lab.text = title;
        lab.font = [UIFont systemFontOfSize:14.5 weight:isCancel ? UIFontWeightRegular : UIFontWeightMedium];
        lab.textColor = isCancel ? [UIColor colorWithWhite:1.0 alpha:0.55] : [UIColor whiteColor];
        lab.userInteractionEnabled = NO;
        [row addSubview:lab];

        if (i > 0) {
            UIView *line = [[UIView alloc] initWithFrame:CGRectMake(0, 0, cardW, 0.5)];
            line.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
            [row addSubview:line];
        }
        y += rowH;
    }
    JBLog(@"长按：菜单 %lu 项", (unsigned long)titles.count);
}

#pragma mark 播放进度

static __weak AVPlayerItem *gSkipItem = nil;
static NSString *gSkipKey = nil;
static BOOL gSkippedIntro = NO;
static BOOL gSkippedOutro = NO;

/// 自动跳片头 / 片尾：每集只跳一次，手动拖回去不会被强行拉走
- (void)autoSkipTick {
    if ([JBPrefs boolKey:kJBQuietMode default:NO]) return;
    double intro = [JBPrefs doubleKey:kJBSkipIntro default:0.0];
    double outro = [JBPrefs doubleKey:kJBSkipOutro default:0.0];
    if (intro < 0.5 && outro < 0.5) return;

    AVPlayer *p = JBFindPlayer();
    AVPlayerItem *item = p.currentItem;
    if (!p || !item) return;

    double durForKey = CMTimeGetSeconds(item.duration);
    NSString *key = [NSString stringWithFormat:@"%@|%.0f", (JBFindEpisodeInfo() ?: @"?"), isfinite(durForKey) ? durForKey : 0.0];
    if (item != gSkipItem || ![key isEqualToString:(gSkipKey ?: @"")]) {
        gSkipItem = item;
        gSkipKey = key;
        gSkippedIntro = NO;
        gSkippedOutro = NO;
    }

    double dur = CMTimeGetSeconds(item.duration);
    double cur = CMTimeGetSeconds(p.currentTime);
    if (!isfinite(cur)) return;

    if (intro > 0.5 && !gSkippedIntro && cur > 0.15 && cur < intro - 0.4) {
        gSkippedIntro = YES;
        [p seekToTime:CMTimeMakeWithSeconds(intro, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
        JBLog(@"自动跳过片头 %.1fs", intro);
        return;
    }

    if (outro > 0.5 && !gSkippedOutro && isfinite(dur) && dur > outro + 5.0 && (dur - cur) <= outro) {
        gSkippedOutro = YES;
        [p seekToTime:CMTimeMakeWithSeconds(MAX(0.0, dur - 0.2), 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
        JBLog(@"自动跳过片尾 %.1fs", outro);
    }
}

/// 闲置 6 秒把球淡下去，手指一碰立刻恢复，避免挡字幕
- (void)idleFadeTick {
    if (!self.win) return;

    CGFloat base = [JBPrefs doubleKey:kJBBallAlpha default:1.0];

    if (![JBPrefs boolKey:kJBIdleFade default:YES]) {
        if (self.faded) {
            self.faded = NO;
            self.win.alpha = base;
        }
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    if (self.lastTouch <= 0.0) self.lastTouch = now;
    if (now - self.lastTouch < 6.0) return;
    if (self.faded) return;

    self.faded = YES;
    CGFloat target = MAX(0.22, base * 0.35);
    [UIView animateWithDuration:0.45 animations:^{
        self.win.alpha = target;
    }];
}

- (void)sleepTimerTick {
    if (gSleepDeadline <= 0.0) return;
    if (CACurrentMediaTime() < gSleepDeadline) return;

    gSleepDeadline = 0.0;
    AVPlayer *p = JBFindPlayer();
    @try { [p pause]; } @catch (NSException *e) { (void)e; }
    if (gPipActive) JBStopPip();
    [self.ball flashText:@"定时到"];
    JBLog(@"定时关闭：已暂停播放并收起小窗");
}

- (void)setSleepTimer:(NSInteger)minutes {
    if (minutes <= 0) {
        gSleepDeadline = 0.0;
        [self.ball flashText:@"已取消"];
        JBLog(@"定时关闭：已取消");
        return;
    }
    gSleepDeadline = CACurrentMediaTime() + minutes * 60.0;
    [self.ball flashText:[NSString stringWithFormat:@"%ld分后", (long)minutes]];
    JBLog(@"定时关闭：%ld 分钟后暂停", (long)minutes);
}

- (void)onBallTouched {
    self.lastTouch = CACurrentMediaTime();
    if (!self.faded) return;
    self.faded = NO;
    [UIView animateWithDuration:0.18 animations:^{
        self.win.alpha = [JBPrefs doubleKey:kJBBallAlpha default:1.0];
    }];
}

- (void)tick {
    if (!self.ball) return;
    [self autoSkipTick];
    [self idleFadeTick];
    JBStatTick();
    [self sleepTimerTick];

    if (![JBPrefs boolKey:kJBShowRing default:YES]) {
        self.ball.progress = 0.0;
        return;
    }
    AVPlayer *p = JBFindPlayer();
    AVPlayerItem *item = p.currentItem;
    if (!item) {
        self.ball.progress = 0.0;
        return;
    }
    double dur = CMTimeGetSeconds(item.duration);
    double cur = CMTimeGetSeconds(p.currentTime);
    if (!isfinite(dur) || !isfinite(cur) || dur <= 0.0) {
        self.ball.progress = 0.0;
        return;
    }
    self.ball.progress = (CGFloat)(cur / dur);
}

- (void)failFeedback {
    [self.ball flashFail];
}

#pragma mark 生命周期

- (void)refresh {
    BOOL show = [JBPrefs boolKey:kJBEnabled default:YES] && [JBPrefs boolKey:kJBShowBall default:YES];

    if (!show) {
        [self teardown];
        return;
    }
    if (self.win) {
        self.win.alpha = [JBPrefs doubleKey:kJBBallAlpha default:1.0];
        self.faded = NO;
        self.lastTouch = CACurrentMediaTime();
        [self.ball applyIdleStyle];
        [self applyPositionAnimated:NO];
        [self setActive:gPipActive];
        return;
    }

    @try {
        UIWindow *w = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            if (scene.activationState != UISceneActivationStateForegroundActive) continue;
            w = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
            break;
        }
        if (!w) {
            w = [[UIWindow alloc] initWithFrame:[self screenBounds]];
        }
        w.windowLevel = UIWindowLevelAlert + 800;
        w.backgroundColor = [UIColor clearColor];
        w.hidden = NO;

        UIViewController *root = [[UIViewController alloc] init];
        root.view.backgroundColor = [UIColor clearColor];
        w.rootViewController = root;
        self.win = w;

        CGFloat size = [self ballSize];
        JBBallView *ball = [[JBBallView alloc] initWithFrame:CGRectMake(8.0, 8.0, size, size)];
        [w addSubview:ball];
        self.ball = ball;

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
        [ball addGestureRecognizer:pan];

        UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onDoubleTap:)];
        doubleTap.numberOfTapsRequired = 2;
        [ball addGestureRecognizer:doubleTap];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap:)];
        tap.numberOfTapsRequired = 1;
        [tap requireGestureRecognizerToFail:doubleTap];
        [ball addGestureRecognizer:tap];

        UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
        press.minimumPressDuration = 0.45;
        [ball addGestureRecognizer:press];

        self.win.alpha = [JBPrefs doubleKey:kJBBallAlpha default:1.0];
        [self applyPositionAnimated:NO];
        [self setActive:gPipActive];

        if (!self.timer) {
            self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                          target:self
                                                        selector:@selector(tick)
                                                        userInfo:nil
                                                         repeats:YES];
            self.timer.tolerance = 0.3;
        }

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onOrientation)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onActive)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onResignActive)
                                                     name:UIApplicationWillResignActiveNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onBallTouched)
                                                     name:@"JBBallTouched"
                                                   object:nil];

        self.lastTouch = CACurrentMediaTime();
        self.faded = NO;

        JBLog(@"悬浮球已创建 size=%.0f", size);
    } @catch (NSException *e) {
        JBLog(@"创建悬浮球异常：%@", e.reason);
    }
}

- (void)onOrientation {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self applyPositionAnimated:NO];
    });
}

- (void)onActive {
    [self refresh];
}

/// 退到后台自动开小窗（可选，默认关）
- (void)onResignActive {
    if ([JBPrefs boolKey:kJBQuietMode default:NO]) return;
    if (![JBPrefs boolKey:kJBAutoOnBackground default:NO]) return;
    if (gPipActive) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        JBLog(@"退到后台：尝试自动开小窗");
        JBStartPipRetry(2);
    });
}

- (void)setActive:(BOOL)active {
    if (!self.ball) return;
    self.ball.activeState = active;
}

- (void)teardown {
    if (!self.win) return;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (self.timer) {
        [self.timer invalidate];
        self.timer = nil;
    }
    self.win.hidden = YES;
    self.win = nil;
    self.ball = nil;
    JBLog(@"悬浮球已移除");
}

@end



#pragma mark - 纯净全屏：隐藏 App 自带控件（只留视频）

static NSMutableArray *gHiddenChrome = nil;      // 元素：@[@(原alpha), view]

static BOOL JBLayerHasPlayer(CALayer *l, NSInteger d) {
    if (!l || d > 30) return NO;
    if ([l isKindOfClass:[AVPlayerLayer class]]) return YES;
    for (CALayer *sub in l.sublayers) {
        if (JBLayerHasPlayer(sub, d + 1)) return YES;
    }
    return NO;
}

static void JBChromeWalk(UIView *parent, NSInteger depth) {
    if (!parent || depth > 30) return;
    for (UIView *sub in [parent.subviews copy]) {
        if (sub.alpha < 0.02 && ![gHiddenChrome containsObject:sub]) continue;
        if (JBLayerHasPlayer(sub.layer, 0)) {
            JBChromeWalk(sub, depth + 1);        // 视频所在分支保留，继续往下扒
            continue;
        }
        if (sub.hidden) continue;
        BOOL already = NO;
        for (NSArray *rec in gHiddenChrome) {
            if (rec.count == 2 && rec[1] == sub) { already = YES; break; }
        }
        if (!already) {
            [gHiddenChrome addObject:@[@(sub.alpha), sub]];
            sub.alpha = 0.0;
        }
    }
}

static BOOL JBChromeEnabled(void) {
    NSUserDefaults *d = [JBPrefs defaults];
    return [d objectForKey:@"JBHideAppUI"] ? [d boolForKey:@"JBHideAppUI"] : NO;
}

static void JBApplyAppChrome(BOOL hide) {
    if (hide) {
        if (!gHiddenChrome) gHiddenChrome = [NSMutableArray array];
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (w.windowLevel >= UIWindowLevelAlert + 600.0) continue;
            if (w.hidden || w.alpha < 0.02) continue;
            JBChromeWalk(w, 0);
        }
    } else {
        for (NSArray *rec in gHiddenChrome) {
            if (rec.count != 2) continue;
            UIView *v = rec[1];
            v.alpha = [rec[0] doubleValue];
        }
        [gHiddenChrome removeAllObjects];
        gHiddenChrome = nil;
    }
}

#pragma mark - 自建悬浮小窗（剧名 / 集数 / 可拖动进度条 / 自由改尺寸）

static void JBCollectLabelViews(UIView *v, NSInteger depth, NSMutableArray *out) {
    if (!v || depth > 26) return;
    if ([v isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)v;
        if (l.text.length > 0 && !l.hidden && l.alpha > 0.05) [out addObject:l];
    }
    for (UIView *s in v.subviews) JBCollectLabelViews(s, depth + 1, out);
}

static BOOL JBLooksLikeMeta(NSString *t) {
    NSArray *bad = @[@"集", @"作者声明", @"内容由", @"展开", @"全屏", @"选集", @"倍速", @"广告", @"赞助", @"红果小窗", @"确定"];
    for (NSString *b in bad) {
        if ([t containsString:b]) return YES;
    }
    return NO;
}

/// 剧名：挑字号最大、且不像副标题/集数的那条文字
static NSString *JBFindDramaTitle(void) {
    NSMutableArray *labels = [NSMutableArray array];
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.windowLevel >= UIWindowLevelAlert) continue;
        JBCollectLabelViews(w, 0, labels);
    }

    UILabel *best = nil;
    CGFloat bestScore = 0.0;
    for (UILabel *l in labels) {
        NSString *t = l.text;
        if (t.length < 3 || t.length > 26) continue;
        if (JBLooksLikeMeta(t)) continue;
        CGFloat score = l.font.pointSize;
        if ([t containsString:@"："] || [t containsString:@":"]) score += 6.0;
        if (score > bestScore) { bestScore = score; best = l; }
    }
    return best.text;
}

static AVPlayerLayer *JBFindPlayerLayerInLayer(CALayer *l, NSInteger depth) {
    if (!l || depth > 40) return nil;
    if ([l isKindOfClass:[AVPlayerLayer class]]) {
        AVPlayerLayer *pl = (AVPlayerLayer *)l;
        if (pl.player) return pl;
    }
    for (CALayer *s in l.sublayers) {
        AVPlayerLayer *r = JBFindPlayerLayerInLayer(s, depth + 1);
        if (r) return r;
    }
    return nil;
}

static AVPlayerLayer *JBFindAppPlayerLayer(void) {
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.windowLevel >= UIWindowLevelAlert + 600.0) continue;   // 只跳过我们自己的浮层
        AVPlayerLayer *p = JBFindPlayerLayerInLayer(w.layer, 0);
        if (p) return p;
    }
    return nil;
}

/// 能拿到的任一个播放器：hook 记录 > KVC/控制器链 > layer > 全窗口
static AVPlayer *JBFindAnyPlayer(void) {
    AVPlayer *lp = gLastPlayer;
    if (lp && lp.currentItem) return lp;
    AVPlayer *p = JBFindPlayer();
    if (p) return p;
    AVPlayerLayer *pl = JBFindAppPlayerLayer();
    if (pl.player) return pl.player;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.windowLevel >= UIWindowLevelAlert + 600.0) continue;
        AVPlayerLayer *x = JBFindPlayerLayerInLayer(w.layer, 0);
        if (x.player) return x.player;
    }
    return nil;
}

/// App 自己的画面先藏起来（同一个 player 会同时往两个 layer 出画面）
static void JBSetAppVideoHidden(CALayer *layer, BOOL hide, NSInteger depth) {
    if (!layer || depth > 16) return;
    if ([layer isKindOfClass:[AVPlayerLayer class]]) {
        layer.opacity = hide ? 0.0f : 1.0f;
    }
    for (CALayer *s in layer.sublayers) JBSetAppVideoHidden(s, hide, depth + 1);
}

static void JBHideAppVideo(BOOL hide) {
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.windowLevel >= UIWindowLevelAlert) continue;
        JBSetAppVideoHidden(w.layer, hide, 0);
    }
}


/// 小窗容器的根视图：只在小窗面板范围内接管触摸，其他地方放行给 App
@interface JBFloatRootView : UIView
@property (nonatomic, weak) UIView *panel;
@end

@implementation JBFloatRootView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.panel || self.panel.hidden || self.panel.alpha < 0.05) return nil;
    CGPoint p = [self.panel convertPoint:point fromView:self];
    if (![self.panel pointInside:p withEvent:event]) return nil;
    return [super hitTest:point withEvent:event];
}
@end

@interface JBFloatController : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIWindow *win;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) AVPlayerLayer *video;
@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *epLabel;
@property (nonatomic, strong) UIView *bottomBar;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UILabel *timeLabel;
@property (nonatomic, strong) UIView *handle;
@property (nonatomic, strong) UIButton *closeBtn;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, assign) BOOL visible;
@property (nonatomic, assign) BOOL dragging;
+ (instancetype)shared;
- (void)toggle;
- (BOOL)show;
- (void)hide;
- (void)applyVideoGravity;
- (void)applySizePreset:(NSInteger)preset;
- (void)tick;
@end

static __weak JBFloatController *gFloatCtrl = nil;

@implementation JBFloatController

+ (instancetype)shared {
    static JBFloatController *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[JBFloatController alloc] init];
        gFloatCtrl = inst;
    });
    return inst;
}

- (void)toggle {
    if (self.visible) [self hide]; else [self show];
}

- (NSString *)savedRect {
    return [JBPrefs stringKey:kJBWinRect default:@""];
}

- (CGRect)initialPanelFrame {
    CGRect sb = [UIScreen mainScreen].bounds;
    NSString *saved = [self savedRect];
    if (saved.length > 0) {
        NSArray *parts = [saved componentsSeparatedByString:@","];
        if (parts.count == 4) {
            CGFloat x = [parts[0] doubleValue] * sb.size.width;
            CGFloat y = [parts[1] doubleValue] * sb.size.height;
            CGFloat w = [parts[2] doubleValue] * sb.size.width;
            CGFloat h = [parts[3] doubleValue] * sb.size.height;
            if (w > 100 && h > 60) return CGRectMake(x, y, w, h);
        }
    }
    CGFloat w = sb.size.width * 0.62;
    CGFloat h = w * 9.0 / 16.0;
    return CGRectMake((sb.size.width - w) * 0.5, (sb.size.height - h) * 0.5 - 40.0, w, h);
}

- (void)savePanelFrame {
    CGRect sb = [UIScreen mainScreen].bounds;
    if (sb.size.width < 1.0 || sb.size.height < 1.0) return;
    CGRect f = self.panel.frame;
    NSString *s = [NSString stringWithFormat:@"%.4f,%.4f,%.4f,%.4f",
                   f.origin.x / sb.size.width, f.origin.y / sb.size.height,
                   f.size.width / sb.size.width, f.size.height / sb.size.height];
    NSUserDefaults *d = [JBPrefs defaults];
    [d setObject:s forKey:[NSString stringWithUTF8String:kJBWinRect]];
    [d synchronize];
    [JBPrefs invalidate];
}

- (void)buildIfNeeded {
    if (self.win) return;

    UIWindow *w = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        w = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
        break;
    }
    if (!w) w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    w.windowLevel = UIWindowLevelAlert + 700;
    w.backgroundColor = [UIColor clearColor];

    UIViewController *root = [[UIViewController alloc] init];
    root.view.backgroundColor = [UIColor clearColor];
    w.rootViewController = root;
    self.win = w;
    // 让 window 的根视图是能放行触摸的子类
    root.view = [[JBFloatRootView alloc] initWithFrame:w.bounds];
    root.view.backgroundColor = [UIColor clearColor];
    ((JBFloatRootView *)root.view).panel = nil;

    UIView *panel = [[UIView alloc] initWithFrame:[self initialPanelFrame]];
    panel.backgroundColor = [UIColor clearColor];
    panel.layer.cornerRadius = 12.0;
    panel.layer.masksToBounds = YES;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    [root.view addSubview:panel];
    self.panel = panel;
    if ([root.view isKindOfClass:[JBFloatRootView class]]) {
        ((JBFloatRootView *)root.view).panel = panel;
    }

    self.video = [AVPlayerLayer layer];
    self.video.videoGravity = AVLayerVideoGravityResizeAspect;
    self.video.frame = panel.bounds;
    [panel.layer addSublayer:self.video];

    // 顶部：剧名 + 集数
    UIView *top = [[UIView alloc] initWithFrame:CGRectZero];
    top.backgroundColor = [UIColor clearColor];          // 顶部栏全透明
    [panel addSubview:top];
    self.topBar = top;

    self.titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.titleLabel.textColor = [UIColor whiteColor];
    self.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.titleLabel.layer.shadowColor = [UIColor blackColor].CGColor;
    self.titleLabel.layer.shadowOpacity = 0.85;
    self.titleLabel.layer.shadowRadius = 2.0;
    self.titleLabel.layer.shadowOffset = CGSizeMake(0, 1);
    [top addSubview:self.titleLabel];

    UILabel *badge = [[UILabel alloc] initWithFrame:CGRectZero];
    badge.text = @"自建";
    badge.textColor = [UIColor whiteColor];
    badge.font = [UIFont systemFontOfSize:9.0 weight:UIFontWeightBold];
    badge.textAlignment = NSTextAlignmentCenter;
    badge.backgroundColor = [UIColor colorWithRed:1.00 green:0.26 blue:0.22 alpha:0.92];
    badge.layer.cornerRadius = 4.0;
    badge.layer.masksToBounds = YES;
    badge.tag = 9922;
    [top addSubview:badge];

    for (NSInteger i = 0; i < 2; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        NSString *sym = (i == 0) ? @"⏮" : @"⏭";
        [b setTitle:sym forState:UIControlStateNormal];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
        b.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.22];
        b.layer.cornerRadius = 10.0;
        b.tag = 9930 + i;
        [b addTarget:self action:(i == 0 ? @selector(prevTapped) : @selector(nextTapped))
   forControlEvents:UIControlEventTouchUpInside];
        [top addSubview:b];
    }

    self.epLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.epLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];
    self.epLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
    [top addSubview:self.epLabel];

    // 底部：进度条 + 时间
    UIView *bottom = [[UIView alloc] initWithFrame:CGRectZero];
    bottom.backgroundColor = [UIColor clearColor];       // 底部栏全透明
    [panel addSubview:bottom];
    self.bottomBar = bottom;

    self.slider = [[UISlider alloc] initWithFrame:CGRectZero];
    self.slider.minimumValue = 0.0;
    self.slider.maximumValue = 1.0;
    self.slider.minimumTrackTintColor = [UIColor colorWithRed:1.00 green:0.26 blue:0.22 alpha:1.0];
    self.slider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.28];
    [self.slider addTarget:self action:@selector(sliderDown) forControlEvents:UIControlEventTouchDown];
    [self.slider addTarget:self action:@selector(sliderChanged) forControlEvents:UIControlEventValueChanged];
    [self.slider addTarget:self action:@selector(sliderUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [bottom addSubview:self.slider];

    self.timeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.timeLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
    self.timeLabel.font = [UIFont monospacedDigitSystemFontOfSize:9.5 weight:UIFontWeightRegular];
    self.timeLabel.textAlignment = NSTextAlignmentRight;
    [bottom addSubview:self.timeLabel];

    // 关闭
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.9] forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
    close.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.42];
    close.layer.cornerRadius = 11.0;
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:close];
    self.closeBtn = close;

    // 右下角缩放手柄
    UIView *handle = [[UIView alloc] initWithFrame:CGRectZero];
    handle.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.30];
    handle.layer.cornerRadius = 9.0;
    handle.userInteractionEnabled = YES;
    [panel addSubview:handle];
    self.handle = handle;

    UILabel *grip = [[UILabel alloc] initWithFrame:CGRectZero];
    grip.text = @"⤡";
    grip.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
    grip.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    grip.textAlignment = NSTextAlignmentCenter;
    grip.tag = 9911;
    [handle addSubview:grip];

    UIPanGestureRecognizer *move = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onMove:)];
    move.delegate = self;
    [panel addGestureRecognizer:move];

    UIPanGestureRecognizer *resize = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onResize:)];
    [handle addGestureRecognizer:resize];

    [self layoutPanel];
}

- (void)layoutPanel {
    CGRect b = self.panel.bounds;
    CGFloat topH = 30.0;
    CGFloat botH = 40.0;
    CGFloat handleSide = 26.0;

    self.video.frame = b;
    self.topBar.frame = CGRectMake(0, 0, b.size.width, topH);
    self.bottomBar.frame = CGRectMake(0, b.size.height - botH, b.size.width, botH);

    CGFloat pad = 8.0;
    CGFloat titleW = MAX(40.0, b.size.width - pad * 2 - 56.0);
    UIButton *prevB = (UIButton *)[self.topBar viewWithTag:9930];
    UIButton *nextB = (UIButton *)[self.topBar viewWithTag:9931];
    CGFloat btn = 20.0;
    nextB.frame = CGRectMake(b.size.width - pad - btn, 5.0, btn, btn);
    prevB.frame = CGRectMake(b.size.width - pad - btn * 2.0 - 4.0, 5.0, btn, btn);

    UILabel *badge = (UILabel *)[self.topBar viewWithTag:9922];
    badge.hidden = YES;                                   // 角标收起来，不挡画面
    self.titleLabel.frame = CGRectMake(pad, 3.0, titleW, 15.0);
    self.epLabel.frame = CGRectMake(pad, 16.5, titleW, 12.0);

    self.slider.frame = CGRectMake(pad, 2.0, MAX(40.0, b.size.width - pad * 2 - 58.0), 24.0);
    self.timeLabel.frame = CGRectMake(b.size.width - pad - 54.0, 6.0, 54.0, 14.0);

    self.closeBtn.frame = CGRectMake(b.size.width - 30.0, 5.0, 22.0, 22.0);

    self.handle.frame = CGRectMake(b.size.width - handleSide - 2.0, b.size.height - handleSide - 2.0, handleSide, handleSide);
    [[self.handle viewWithTag:9911] setFrame:self.handle.bounds];
}

- (void)applySizePreset:(NSInteger)preset {
    CGRect sb = [UIScreen mainScreen].bounds;
    CGFloat ratio = (preset == 0) ? 0.45 : (preset == 1 ? 0.68 : 0.90);
    CGRect f = self.panel.frame;
    CGFloat aspect = (f.size.height > 1.0) ? (f.size.width / f.size.height) : (16.0 / 9.0);
    CGFloat w = sb.size.width * ratio;
    CGFloat h = w / aspect;
    CGPoint c = self.panel.center;
    self.panel.frame = CGRectMake(c.x - w * 0.5, c.y - h * 0.5, w, h);
    [self layoutPanel];
    [self savePanelFrame];
    JBLog(@"小窗尺寸：%@ %.0fx%.0f", preset == 0 ? @"小" : (preset == 1 ? @"中" : @"大"), w, h);
}

- (void)applyVideoGravity {
    NSUserDefaults *d = [JBPrefs defaults];
    BOOL fill = [d objectForKey:@"JBWinFill"] ? [d boolForKey:@"JBWinFill"] : NO;
    self.video.videoGravity = fill ? AVLayerVideoGravityResizeAspectFill : AVLayerVideoGravityResizeAspect;
}

/// 没保存过位置时，按视频真实比例算窗口，避免上下留黑边
- (void)fitPanelToVideo:(AVPlayer *)p {
    NSString *saved = [self savedRect];
    CGRect sb = [UIScreen mainScreen].bounds;
    if (saved.length > 0) {
        CGRect f = [self initialPanelFrame];
        self.panel.frame = f;
        return;
    }
    CGSize ps = CGSizeZero;
    AVPlayerItem *item = p.currentItem;
    if (item) ps = item.presentationSize;
    CGFloat aspect = (ps.width > 1.0 && ps.height > 1.0) ? (ps.width / ps.height) : (16.0 / 9.0);
    CGFloat w = sb.size.width * 0.72;
    CGFloat h = w / aspect;
    if (h > sb.size.height * 0.72) { h = sb.size.height * 0.72; w = h * aspect; }
    self.panel.frame = CGRectMake((sb.size.width - w) * 0.5, (sb.size.height - h) * 0.5 - 30.0, w, h);
    JBLog(@"自建小窗：按片源 %.2f 比例算窗口 %.0fx%.0f", aspect, w, h);
}

- (void)showAttempt:(NSInteger)left {
    [self buildIfNeeded];

    AVPlayer *player = JBFindAnyPlayer();
    if (!player) {
        if (left > 0) {
            JBLog(@"自建小窗：暂时没拿到播放器，%.1fs 后重试（剩 %ld）", 0.35, (long)left);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [self showAttempt:left - 1]; });
            return;
        }
        JBBallFlashText(@"没找到画面");
        JBLog(@"自建小窗：重试用尽仍没拿到播放器，回退系统画中画");
        JBStartPipRetry(2);
        return;
    }

    CGRect sb = [UIScreen mainScreen].bounds;
    self.win.frame = sb;
    if (self.win.rootViewController.view.frame.size.width < 1.0) {
        self.win.rootViewController.view.frame = sb;
    }
    self.video.player = player;
    [self applyVideoGravity];
    [self fitPanelToVideo:player];
    self.win.hidden = NO;
    [self.win makeKeyAndVisible];
    self.visible = YES;
    [self layoutPanel];
    JBHideAppVideo(YES);

    if (!self.timer) {
        self.timer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    }
    [self tick];
    JBLog(@"自建小窗：已打开 panel=%@ window=%@ 填充=%d", NSStringFromCGRect(self.panel.frame),
          NSStringFromCGRect(self.win.frame), (int)(self.video.videoGravity == AVLayerVideoGravityResizeAspectFill));
}

- (BOOL)show {
    [self showAttempt:3];        // 最多重试 3 次，期间播放器可能还没就绪
    return YES;
}

- (void)hide {
    if (!self.visible) return;
    self.visible = NO;
    self.win.hidden = YES;
    self.video.player = nil;
    [self.timer invalidate];
    self.timer = nil;
    JBHideAppVideo(NO);
    [self savePanelFrame];
    JBLog(@"自建小窗：已关闭");
}

- (void)closeTapped {
    [self hide];
}

- (void)prevTapped {
    BOOL ok = JBJumpEpisode(-1);
    JBBallFlashText(ok ? @"上一集" : @"没找到");
}

- (void)nextTapped {
    BOOL ok = JBJumpEpisode(1);
    JBBallFlashText(ok ? @"下一集" : @"没找到");
}

- (void)sliderDown { self.dragging = YES; }

- (void)sliderUp {
    self.dragging = NO;
    AVPlayer *p = self.video.player;
    if (!p) return;
    double t = self.slider.value;
    [p seekToTime:CMTimeMakeWithSeconds(t, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    JBLog(@"自建小窗：拖到 %.1fs", t);
}

- (void)sliderChanged {
    AVPlayer *p = self.video.player;
    if (!p) return;
    [p seekToTime:CMTimeMakeWithSeconds(self.slider.value, 600)
  toleranceBefore:CMTimeMakeWithSeconds(0.3, 600)
      toleranceAfter:CMTimeMakeWithSeconds(0.3, 600)];
}

- (void)onMove:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:nil];
    CGPoint c = CGPointMake(self.panel.center.x + t.x, self.panel.center.y + t.y);
    CGRect sb = [UIScreen mainScreen].bounds;
    CGFloat halfW = self.panel.bounds.size.width * 0.5;
    CGFloat halfH = self.panel.bounds.size.height * 0.5;
    c.x = MAX(halfW - 10.0, MIN(sb.size.width - halfW + 10.0, c.x));
    c.y = MAX(halfH + 20.0, MIN(sb.size.height - halfH - 10.0, c.y));
    self.panel.center = c;
    [g setTranslation:CGPointZero inView:nil];

    if (g.state == UIGestureRecognizerStateEnded) [self savePanelFrame];
}

- (void)onResize:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:nil];
    [g setTranslation:CGPointZero inView:nil];

    CGRect f = self.panel.frame;
    CGFloat w = MAX(150.0, MIN([UIScreen mainScreen].bounds.size.width - f.origin.x - 6.0, f.size.width + t.x));
    CGFloat h = MAX(90.0, MIN([UIScreen mainScreen].bounds.size.height - f.origin.y - 6.0, f.size.height + t.y));
    self.panel.frame = CGRectMake(f.origin.x, f.origin.y, w, h);
    [self layoutPanel];

    if (g.state == UIGestureRecognizerStateEnded) [self savePanelFrame];
}

- (NSString *)mmss:(double)sec {
    if (!isfinite(sec) || sec < 0) sec = 0;
    int total = (int)sec;
    return [NSString stringWithFormat:@"%d:%02d", total / 60, total % 60];
}

- (void)tick {
    if (!self.visible) return;
    AVPlayer *p = self.video.player;
    if (!p) {
        AVPlayerLayer *src = JBFindAppPlayerLayer();
        AVPlayer *np = src.player ?: JBFindPlayer();
        if (np) self.video.player = np;
        return;
    }

    AVPlayerItem *item = p.currentItem;
    double dur = item ? CMTimeGetSeconds(item.duration) : 0.0;
    double cur = CMTimeGetSeconds(p.currentTime);

    if (!self.dragging && isfinite(dur) && dur > 0.5) {
        self.slider.maximumValue = dur;
        self.slider.value = isfinite(cur) ? cur : 0.0;
    }
    self.timeLabel.text = [NSString stringWithFormat:@"%@ / %@", [self mmss:cur], [self mmss:dur]];

    static NSInteger tickCount = 0;
    tickCount++;
    if (tickCount % 4 == 0) {
        NSString *title = JBFindDramaTitle();
        self.titleLabel.text = title.length ? title : @"红果短剧";
        self.epLabel.text = JBFindEpisodeInfo() ?: @"";
    }
}

#pragma mark 手势代理：别抢进度条和按钮的触摸

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    UIView *v = touch.view;
    while (v) {
        if ([v isKindOfClass:[UIControl class]]) return NO;
        if (v == self.panel) break;
        v = v.superview;
    }
    return YES;
}

@end

static void JBToggleFloatFill(void) {
    NSUserDefaults *d = [JBPrefs defaults];
    BOOL now = [d objectForKey:@"JBWinFill"] ? [d boolForKey:@"JBWinFill"] : NO;
    [d setBool:!now forKey:@"JBWinFill"];
    [d synchronize];
    JBFloatController *c = [JBFloatController shared];
    [c applyVideoGravity];
    JBLog(@"小窗填充切换为 %@", !now ? @"铺满" : @"适应");
}

static void JBApplyFloatSize(NSInteger preset) {
    [[JBFloatController shared] applySizePreset:preset];
}

static void JBHideFloatWindow(void) {
    Class c = NSClassFromString(@"JBFloatController");
    id inst = [c performSelector:@selector(shared)];
    if (inst && [inst respondsToSelector:@selector(hide)]) {
        [inst performSelector:@selector(hide)];
    }
}

static BOOL JBToggleFloat(void) {
    JBFloatController *c = [JBFloatController shared];
    __block BOOL ok = YES;
    if ([NSThread isMainThread]) {
        if (c.visible) { [c hide]; ok = YES; }
        else { ok = [c show]; }
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            if (c.visible) { [c hide]; ok = YES; }
            else { ok = [c show]; }
        });
    }
    return ok;
}

#pragma mark - Hook：画中画状态

%hook AVPlayerLayer

- (void)setPlayer:(AVPlayer *)player {
    %orig;
    if (player) gLastPlayer = player;
}

%end

%hook AVPlayerViewController

- (void)setPlayer:(AVPlayer *)player {
    %orig;
    if (player) gLastPlayer = player;
}

%end

%hook AVPictureInPictureController

- (id)initWithContentSource:(id)contentSource {
    id r = %orig;
    JBRegisterPip(r);
    return r;
}

- (id)initWithPlayerLayer:(id)playerLayer {
    id r = %orig;
    JBRegisterPip(r);
    return r;
}



- (void)startPictureInPicture {
    gPipActive = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ JBRepositionPipWindow(@"出现后"); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.10 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ JBRepositionPipWindow(@"稳定后"); });
    JBLog(@"--- 小窗开始 ---");
    JBBallSetActive(YES);
    %orig;
    JBApplyWindowScale();

    JBStatCountPip();

    if ([JBPrefs boolKey:kJBRememberMute default:YES]) {
        BOOL lastMuted = [JBPrefs boolKey:kJBLastMuted default:NO];
        if (lastMuted) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                AVPlayer *p = JBFindPlayer();
                if (p) p.muted = YES;
                JBLog(@"恢复上次静音状态");
            });
        }
    }

    // 上次看到 1.5x，这次开窗直接续上
    if ([JBPrefs boolKey:kJBRememberRate default:YES]) {
        double last = [JBPrefs doubleKey:kJBLastRate default:1.0];
        if (last > 1.001) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                JBApplyRate(last);
                JBBallFlashText([NSString stringWithFormat:@"%.1fx", last]);
            });
        }
    }
}

- (void)stopPictureInPicture {
    %orig;
    gPipActive = NO;
    JBLog(@"--- 小窗结束 ---");
    JBBallSetActive(NO);
}

%end

#pragma mark - 启动

static void JBPrefsChangedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                   const void *object, CFDictionaryRef info) {
    [JBPrefs invalidate];
    JBLog(@"收到设置变更，重新加载偏好");
    dispatch_async(dispatch_get_main_queue(), ^{
        [[JBBallController shared] refresh];
    });
}

static void JBRegisterPrefsObserver(void) {
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                                    JBPrefsChangedCallback,
                                    (__bridge CFStringRef)[NSString stringWithUTF8String:kJBPrefsChanged],
                                    NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}

%ctor {
    @autoreleasepool {
        NSBundle *b = [NSBundle mainBundle];
        NSString *bid = b.bundleIdentifier ?: @"?";
        NSString *ver = b.infoDictionary[@"CFBundleShortVersionString"] ?: @"?";
        JBLogReset([NSString stringWithFormat:@"==== 红果小窗 0.2.0 注入 %@ (%@) ====", bid, ver]);

        JBInstallAspectHooks();
        JBRegisterPrefsObserver();

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [JBPrefs invalidate];
            NSDictionary *snap = [JBPrefs snapshot];
            JBLog(@"偏好诊断：%@", [JBPrefs diag]);
            JBLog(@"读到 %lu 个键：enabled=%@ showBall=%@ size=%.0f mode=%ld skipIn=%.0f quiet=%@",
                  (unsigned long)snap.count,
                  [JBPrefs boolKey:kJBEnabled default:YES] ? @"是" : @"否",
                  [JBPrefs boolKey:kJBShowBall default:YES] ? @"是" : @"否",
                  [JBPrefs doubleKey:kJBBallSize default:46.0],
                  (long)[JBPrefs intKey:kJBWindowMode default:0],
                  [JBPrefs doubleKey:kJBSkipIntro default:0.0],
                  [JBPrefs boolKey:kJBQuietMode default:NO] ? @"是" : @"否");
        });

        // 等 App 主窗口就绪再挂悬浮球
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [[JBBallController shared] refresh];
        });
    }
}