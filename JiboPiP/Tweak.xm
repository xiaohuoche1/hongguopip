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
static BOOL gHooksInstalled  = NO;    // 比例钩子是否已挂

static NSHashTable *gPipTable = nil;  // 弱引用登记所有 AVPictureInPictureController
static __weak AVPictureInPictureController *gLastPip = nil;

static void JBBallSetActive(BOOL active);
static void JBTogglePip(void);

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
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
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
    JBStartPipRetry(4);         // 切换 / 只开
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

#pragma mark - 悬浮球视图

@interface JBBallView : UIView
@property (nonatomic, strong) CAGradientLayer *grad;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, assign) BOOL activeState;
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
        [self.layer insertSublayer:_grad atIndex:0];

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
}

- (void)applyIdleStyle {
    self.grad.colors = @[(id)[UIColor colorWithRed:1.00 green:0.23 blue:0.19 alpha:1.0].CGColor,
                         (id)[UIColor colorWithRed:1.00 green:0.42 blue:0.27 alpha:1.0].CGColor];
    self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    self.layer.borderWidth = 1.0;
}

- (void)setActiveState:(BOOL)activeState {
    _activeState = activeState;
    if (activeState) {
        // 小窗进行中：深红 + 亮白描边，状态一眼可辨
        self.grad.colors = @[(id)[UIColor colorWithRed:0.72 green:0.05 blue:0.09 alpha:1.0].CGColor,
                             (id)[UIColor colorWithRed:0.94 green:0.20 blue:0.22 alpha:1.0].CGColor];
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.95].CGColor;
        self.layer.borderWidth = 2.0;
    } else {
        [self applyIdleStyle];
    }
}

@end

#pragma mark - 悬浮球控制器

@interface JBBallController : NSObject
@property (nonatomic, strong) UIWindow *win;
@property (nonatomic, strong) JBBallView *ball;
+ (instancetype)shared;
- (void)refresh;
- (void)setActive:(BOOL)active;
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

#pragma mark 尺寸与位置

- (CGRect)screenBounds {
    UIScreen *s = self.win.windowScene.screen ?: [UIScreen mainScreen];
    return s ? s.bounds : [UIScreen mainScreen].bounds;
}

- (CGFloat)ballSize {
    CGFloat size = [JBPrefs doubleKey:kJBBallSize default:46.0];
    if (size < 30.0) size = 46.0;
    if (size > 96.0) size = 96.0;
    return size;
}

/// 窗口比球大 8pt（给阴影留空间）
- (CGRect)windowRectForSize:(CGFloat)size side:(NSInteger)side ratio:(CGFloat)ratio {
    CGRect sb = [self screenBounds];
    CGFloat margin = 8.0;
    CGFloat win = size + 16.0;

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

    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        CGRect sb = [self screenBounds];
        NSInteger side = (self.win.center.x < sb.size.width * 0.5) ? 0 : 1;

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

    JBTogglePip();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self setActive:gPipActive];
    });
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
        [self applyPositionAnimated:NO];
        [self setActive:gPipActive];
        return;
    }

    @try {
        UIWindow *w = nil;
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                if (scene.activationState != UISceneActivationStateForegroundActive) continue;
                w = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
                break;
            }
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
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap:)];
        [ball addGestureRecognizer:tap];

        self.win.alpha = [JBPrefs doubleKey:kJBBallAlpha default:1.0];
        [self applyPositionAnimated:NO];
        [self setActive:gPipActive];

        // 旋转 / 尺寸变化后重新贴边
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onOrientation)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onActive)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];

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

- (void)setActive:(BOOL)active {
    if (!self.ball) return;
    self.ball.activeState = active;
}

- (void)teardown {
    if (!self.win) return;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    self.win.hidden = YES;
    self.win = nil;
    self.ball = nil;
    JBLog(@"悬浮球已移除");
}

@end

#pragma mark - Hook：画中画状态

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
    JBLog(@"--- 小窗开始 ---");
    JBBallSetActive(YES);
    %orig;
    JBApplyWindowScale();
}

- (void)stopPictureInPicture {
    %orig;
    gPipActive = NO;
    JBLog(@"--- 小窗结束 ---");
    JBBallSetActive(NO);
}

%end

#pragma mark - 启动

%ctor {
    @autoreleasepool {
        NSBundle *b = [NSBundle mainBundle];
        NSString *bid = b.bundleIdentifier ?: @"?";
        NSString *ver = b.infoDictionary[@"CFBundleShortVersionString"] ?: @"?";
        JBLogReset([NSString stringWithFormat:@"==== 红果小窗 0.2.0 注入 %@ (%@) ====", bid, ver]);

        JBInstallAspectHooks();

        // 等 App 主窗口就绪再挂悬浮球
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [[JBBallController shared] refresh];
        });
    }
}