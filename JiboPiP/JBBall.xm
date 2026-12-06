// 红果悬浮球：点一下切系统画中画小窗（窗口播放）
// 开关：JBShowBall（默认开）、JBBallSize（默认 46）
// 只作用于 com.phoenix.video

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import "JBPrefs.h"

static dispatch_source_t gBallTimer;
static NSHashTable *gPipTable;

static NSString *JBLogPathBall(void) {
    static NSString *p;
    if (p) return p;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    p = docs ? [docs stringByAppendingPathComponent:@"JiboPiP.log"] : @"/tmp/JiboPiP.log";
    return p;
}

static void JBLogBall(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[JiboPiP] %@", m);
    @autoreleasepool {
        NSString *p = JBLogPathBall();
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

static NSArray *JBBallAllWindows(void) {
    NSMutableArray *arr = [NSMutableArray array];
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (!w.hidden) [arr addObject:w];
        }
    }
    if (arr.count == 0) {
        for (UIWindow *w in [UIApplication sharedApplication].windows) [arr addObject:w];
    }
    return arr;
}
static __weak AVPictureInPictureController *gLastPip;
static AVPictureInPictureController *gOwnPip;
static BOOL gPipActive;
static void JBBallFailFeedback(void);

#pragma mark - 基础

static BOOL JBBallIsHongguo(void) {
    static int cached = -1;
    if (cached < 0) {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        cached = [bid isEqualToString:@"com.phoenix.video"] ? 1 : 0;
    }
    return cached == 1;
}

static UIWindowScene *JBBallScene(void) {
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        if (s.activationState == UISceneActivationStateForegroundActive) return (UIWindowScene *)s;
    }
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) return (UIWindowScene *)s;
    }
    return nil;
}

static CALayer *JBBallFindPlayerLayer(CALayer *layer, int depth) {
    if (!layer || depth > 60) return nil;
    if ([layer isKindOfClass:[AVPlayerLayer class]]) return layer;
    for (CALayer *s in [layer.sublayers copy]) {
        CALayer *r = JBBallFindPlayerLayer(s, depth + 1);
        if (r) return r;
    }
    return nil;
}

#pragma mark - 画中画

static void JBBallRegisterPip(id c) {
    if (!c) return;
    if (!gPipTable) gPipTable = [NSHashTable weakObjectsHashTable];
    [gPipTable addObject:c];
    if ([c isKindOfClass:[AVPictureInPictureController class]]) {
        gLastPip = (AVPictureInPictureController *)c;
    }
}

static void JBBallPrepareAudioSession(void) {
    AVAudioSession *s = [AVAudioSession sharedInstance];
    NSError *err = nil;
    @try {
        [s setCategory:AVAudioSessionCategoryPlayback
                  mode:AVAudioSessionModeMoviePlayback
               options:AVAudioSessionCategoryOptionAllowBluetooth
                 error:&err];
    } @catch (NSException *e) { (void)e; }
    @try { [s setActive:YES error:&err]; } @catch (NSException *e) { (void)e; }
    if (err) JBLogBall(@"音频会话设置：%@", err.localizedDescription);
}

static AVPictureInPictureController *JBBallFindPipInVC(UIViewController *vc, NSInteger depth) {
    if (!vc || depth > 12) return nil;
    if ([vc isKindOfClass:[AVPlayerViewController class]]) {
        for (NSString *k in @[@"pipController", @"pictureInPictureController", @"_pipController"]) {
            @try {
                id v = [vc valueForKey:k];
                if ([v isKindOfClass:[AVPictureInPictureController class]]) {
                    JBBallRegisterPip(v);
                    return (AVPictureInPictureController *)v;
                }
            } @catch (NSException *e) { (void)e; }
        }
    }
    for (UIViewController *c in vc.childViewControllers) {
        AVPictureInPictureController *r = JBBallFindPipInVC(c, depth + 1);
        if (r) return r;
    }
    if (vc.presentedViewController) return JBBallFindPipInVC(vc.presentedViewController, depth + 1);
    return nil;
}

static AVPictureInPictureController *JBBallFindPip(void) {
    if (gOwnPip) return gOwnPip;
    if (gPipTable) {
        for (AVPictureInPictureController *c in gPipTable.allObjects) {
            if ([c isPictureInPictureActive]) return c;
        }
    }
    if (gLastPip) return gLastPip;

    for (UIWindow *w in JBBallAllWindows()) {
        AVPictureInPictureController *r = JBBallFindPipInVC(w.rootViewController, 0);
        if (r) return r;
    }

    // 没有现成的就自己造一个（红果自定义播放器里也能用）
    AVPlayerLayer *layer = nil;
    CGFloat bestArea = 0;
    for (UIWindow *w in JBBallAllWindows()) {
        CALayer *pl = JBBallFindPlayerLayer(w.layer, 0);
        if (![pl isKindOfClass:[AVPlayerLayer class]]) continue;
        AVPlayerLayer *l = (AVPlayerLayer *)pl;
        if (!l.player) continue;
        CGRect r = l.bounds;
        CGFloat area = r.size.width * r.size.height;
        if (area > bestArea) { bestArea = area; layer = l; }
    }
    if (!layer) {
        JBLogBall(@"没找到 AVPlayerLayer，无法新建画中画控制器");
        return nil;
    }
    gOwnPip = [[AVPictureInPictureController alloc] initWithPlayerLayer:layer];
    if (!gOwnPip) return nil;
    @try { gOwnPip.canStartPictureInPictureAutomaticallyFromInline = YES; } @catch (NSException *e) { (void)e; }
    return gOwnPip;
}

static void JBBallStartPipRetry(NSInteger left) {
    JBBallPrepareAudioSession();
    AVPictureInPictureController *c = JBBallFindPip();
    if (!c) {
        JBLogBall(@"没找到画中画控制器");
        JBBallFailFeedback();
        return;
    }
    if ([c isPictureInPictureActive]) return;
    if ([c isPictureInPicturePossible]) {
        @try { [c startPictureInPicture]; } @catch (NSException *e) { NSLog(@"[红果小窗] 开窗异常 %@", e.reason); }
        return;
    }
    if (left <= 0) {
        JBLogBall(@"当前不可开小窗（isPictureInPicturePossible = NO）");
        JBBallFailFeedback();
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ JBBallStartPipRetry(left - 1); });
}

static void JBBallTogglePip(void) {
    JBBallPrepareAudioSession();
    AVPictureInPictureController *c = JBBallFindPip();
    BOOL running = c ? [c isPictureInPictureActive] : gPipActive;
    if (running) {
        if (c) { @try { [c stopPictureInPicture]; } @catch (NSException *e) { (void)e; } }
        gPipActive = NO;
        return;
    }
    gPipActive = YES;
    JBBallStartPipRetry(3);
}

#pragma mark - 球

@interface JBBallWindow : UIWindow
@property (nonatomic, weak) UIView *ballView;
@end

@implementation JBBallWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *ball = self.ballView;
    if (!ball || ball.hidden || ball.alpha < 0.02) return nil;
    CGPoint p = [ball convertPoint:point fromView:self];
    if ([ball pointInside:p withEvent:event]) {
        return [super hitTest:point withEvent:event];
    }
    return nil;
}
@end

@interface JBBallView : UIView
@property (nonatomic, strong) CAGradientLayer *grad;
@property (nonatomic, strong) CAShapeLayer *tri;
@property (nonatomic, assign) BOOL active;
@end

@implementation JBBallView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.32;
        self.layer.shadowRadius = 6.0;
        self.layer.shadowOffset = CGSizeMake(0, 2);

        _grad = [CAGradientLayer layer];
        _grad.startPoint = CGPointMake(0, 0);
        _grad.endPoint = CGPointMake(1, 1);
        [self.layer addSublayer:_grad];

        _tri = [CAShapeLayer layer];
        _tri.fillColor = [UIColor whiteColor].CGColor;
        [self.layer addSublayer:_tri];
        [self applyStyle];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat side = MIN(self.bounds.size.width, self.bounds.size.height);
    CGFloat r = side * 0.5;
    self.layer.cornerRadius = r;
    self.grad.frame = self.bounds;
    self.grad.cornerRadius = r;

    // 白色播放三角，略偏右保持视觉居中
    CGFloat w = side * 0.30;
    CGFloat h = side * 0.36;
    CGFloat cx = side * 0.52;
    CGFloat cy = side * 0.5;
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(cx - w * 0.5, cy - h * 0.5)];
    [p addLineToPoint:CGPointMake(cx - w * 0.5, cy + h * 0.5)];
    [p addLineToPoint:CGPointMake(cx + w * 0.5, cy)];
    [p closePath];
    self.tri.path = p.CGPath;
}

- (void)applyStyle {
    UIColor *a = self.active ? [UIColor colorWithRed:0.55 green:0.05 blue:0.09 alpha:1.0]
                             : [UIColor colorWithRed:1.00 green:0.23 blue:0.19 alpha:1.0];
    UIColor *b = self.active ? [UIColor colorWithRed:0.80 green:0.15 blue:0.18 alpha:1.0]
                             : [UIColor colorWithRed:1.00 green:0.42 blue:0.27 alpha:1.0];
    self.grad.colors = @[(id)a.CGColor, (id)b.CGColor];
    self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:self.active ? 0.9 : 0.35].CGColor;
    self.layer.borderWidth = self.active ? 2.0 : 1.0;
}

- (void)setActive:(BOOL)active {
    _active = active;
    [self applyStyle];
}
@end

#pragma mark - 控制器

@interface JBBallController : NSObject
@property (nonatomic, strong) JBBallWindow *win;
@property (nonatomic, strong) JBBallView *ball;
@property (nonatomic, assign) CGPoint center;
@property (nonatomic, assign) BOOL showed;
+ (instancetype)shared;
- (void)sync;
- (void)failFeedback;
@end

static __weak JBBallController *gBallCtrl;

@implementation JBBallController

+ (instancetype)shared {
    static JBBallController *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[JBBallController alloc] init];
        gBallCtrl = inst;
    });
    return inst;
}

- (CGFloat)size {
    CGFloat s = [JBPrefs doubleKey:"JBBallSize" default:46.0];
    if (s < 32.0) s = 46.0;
    if (s > 90.0) s = 90.0;
    return s;
}

- (void)buildIfNeeded {
    UIWindowScene *scene = JBBallScene();
    if (!scene) return;
    if (self.win && self.win.windowScene != scene) {
        self.win.hidden = YES;
        self.win = nil;
        self.ball = nil;
    }
    if (self.win) return;

    JBBallWindow *w = [[JBBallWindow alloc] initWithWindowScene:scene];
    w.frame = scene.coordinateSpace.bounds;
    w.windowLevel = UIWindowLevelAlert + 5.0;
    w.backgroundColor = [UIColor clearColor];
    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor clearColor];
    w.rootViewController = vc;

    CGFloat s = [self size];
    JBBallView *ball = [[JBBallView alloc] initWithFrame:CGRectMake(0, 0, s, s)];
    ball.userInteractionEnabled = YES;
    [vc.view addSubview:ball];
    w.ballView = ball;
    self.ball = ball;

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap)];
    [ball addGestureRecognizer:tap];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [ball addGestureRecognizer:pan];

    self.win = w;
    w.hidden = NO;
    [self restorePosition];
}

- (CGRect)screenRect {
    UIScreen *s = self.win.windowScene.screen ?: [UIScreen mainScreen];
    return s ? s.bounds : [UIScreen mainScreen].bounds;
}

- (void)restorePosition {
    CGRect sb = [self screenRect];
    CGFloat s = self.size;
    CGFloat nx = [JBPrefs doubleKey:"JBFreeX" default:-1.0];
    CGFloat ny = [JBPrefs doubleKey:"JBFreeY" default:-1.0];
    CGFloat cx = (nx >= 0.0 && nx <= 1.0) ? nx * sb.size.width : sb.size.width - s * 0.5 - 8.0;
    CGFloat cy = (ny >= 0.0 && ny <= 1.0) ? ny * sb.size.height : sb.size.height * 0.60;
    [self moveTo:CGPointMake(cx, cy) animated:NO];
}

- (void)moveTo:(CGPoint)c animated:(BOOL)animated {
    CGRect sb = [self screenRect];
    CGFloat s = self.size;
    CGFloat half = s * 0.5;
    c.x = MAX(half + 4.0, MIN(sb.size.width - half - 4.0, c.x));
    c.y = MAX(60.0 + half, MIN(sb.size.height - half - 34.0, c.y));
    self.center = c;
    void (^blk)(void) = ^{
        self.ball.center = c;
    };
    if (animated) {
        [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:blk completion:nil];
    } else {
        blk();
    }
}

- (void)savePosition {
    CGRect sb = [self screenRect];
    if (sb.size.width <= 0 || sb.size.height <= 0) return;
    NSUserDefaults *d = [JBPrefs defaults];
    [d setDouble:(self.center.x / sb.size.width) forKey:@"JBFreeX"];
    [d setDouble:(self.center.y / sb.size.height) forKey:@"JBFreeY"];
    [d synchronize];
}

- (void)failFeedback {
    CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
    shake.values = @[@0.0, @-7.0, @7.0, @-4.0, @4.0, @0.0];
    shake.duration = 0.36;
    [self.ball.layer addAnimation:shake forKey:@"jb.shake"];
}

- (void)onTap {
    JBLogBall(@"点击悬浮球");
    JBBallTogglePip();
    self.ball.active = gPipActive;
    // 0.8s 后按真实状态校正
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        AVPictureInPictureController *c = JBBallFindPip();
        if (c) self.ball.active = [c isPictureInPictureActive];
    });
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.win];
    [g setTranslation:CGPointZero inView:self.win];
    CGPoint c = CGPointMake(self.center.x + t.x, self.center.y + t.y);
    [self moveTo:c animated:NO];

    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        CGRect sb = [self screenRect];
        CGFloat half = self.size * 0.5;
        CGFloat x = (self.center.x < sb.size.width * 0.5) ? (half + 8.0) : (sb.size.width - half - 8.0);
        [self moveTo:CGPointMake(x, self.center.y) animated:YES];
        [self savePosition];
    }
}

/// 每秒对齐设置：开关、尺寸、可见性
- (void)sync {
    if (!JBBallIsHongguo()) return;
    [JBPrefs invalidate];
    BOOL on = [JBPrefs boolKey:"JBShowBall" default:YES];
    if (!on) {
        if (self.win) {
            self.win.hidden = YES;
        }
        self.showed = NO;
        return;
    }
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;

    [self buildIfNeeded];
    if (!self.win) return;
    if (self.win.hidden) {
        self.win.hidden = NO;
        [self restorePosition];
    }
    CGFloat s = [self size];
    if (fabs(self.ball.bounds.size.width - s) > 0.5) {
        self.ball.bounds = CGRectMake(0, 0, s, s);
        [self.ball setNeedsLayout];
        [self moveTo:self.center animated:NO];
    }
    if (!self.showed) {
        self.showed = YES;
        self.ball.active = gPipActive;
    }
}

@end

static void JBBallFailFeedback(void) {
    JBBallController *c = gBallCtrl;
    if (!c) return;
    dispatch_async(dispatch_get_main_queue(), ^{ [c failFeedback]; });
}

static void JBBallSync(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[JBBallController shared] sync];
    });
}

%hook AVPictureInPictureController

- (id)initWithPlayerLayer:(id)playerLayer {
    id r = %orig;
    JBBallRegisterPip(r);
    return r;
}

- (id)initWithContentSource:(id)contentSource {
    id r = %orig;
    JBBallRegisterPip(r);
    return r;
}

- (void)startPictureInPicture {
    %orig;
    gPipActive = YES;
    JBBallController *c = gBallCtrl;
    if (c) dispatch_async(dispatch_get_main_queue(), ^{ c.ball.active = YES; });
}

- (void)stopPictureInPicture {
    %orig;
    gPipActive = NO;
    JBBallController *c = gBallCtrl;
    if (c) dispatch_async(dispatch_get_main_queue(), ^{ c.ball.active = NO; });
}

%end

%ctor {
    if (!JBBallIsHongguo()) return;
    dispatch_queue_t q = dispatch_get_main_queue();
    gBallTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(gBallTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                              (uint64_t)(1.0 * NSEC_PER_SEC), (uint64_t)(0.3 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(gBallTimer, ^{
        JBBallSync();
    });
    dispatch_resume(gBallTimer);
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *n) {
        (void)n;
        JBBallSync();
    }];
    JBLogBall(@"=== 悬浮球已加载 ===");
}
