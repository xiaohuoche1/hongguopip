#import "JBPPrefListController.h"
#import "JBPrefs.h"


/// 全局偏好文件路径（红果进程就是从这儿读）
static NSString *JBGlobalPrefsPath(void) {
    NSString *domain = [NSString stringWithUTF8String:kJBSuiteName];
    return [@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:[domain stringByAppendingString:@".plist"]];
}

/// 设置进程里 CFPreferences 写全局域可能被沙盒吞掉，这里再补一次直接落盘
static BOOL JBWriteGlobalPrefs(NSString *key, id value) {
    if (key.length == 0) return NO;
    @try {
        NSString *path = JBGlobalPrefsPath();
        NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!dict) dict = [NSMutableDictionary dictionary];
        if (value) dict[key] = value; else [dict removeObjectForKey:key];
        BOOL ok = [dict writeToFile:path atomically:YES];
        NSLog(@"[JiboPiP] 写全局偏好 %@ = %@ -> %@", key, value, ok ? @"成功" : @"失败");
        return ok;
    } @catch (NSException *e) {
        NSLog(@"[JiboPiP] 写全局偏好异常：%@", e.reason);
        return NO;
    }
}

/// 发通知只用 CoreFoundation，避免额外动态库依赖导致设置进程加载 bundle 失败
static void JBPostPrefsChanged(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)[NSString stringWithUTF8String:kJBPrefsChanged],
                                         NULL, NULL, true);
}

#import "JBPrefs.h"
#import <QuartzCore/QuartzCore.h>

#pragma mark - 顶部卡片

/// 设置页顶部卡片：图标 + 名称 + 版本 + 悬浮球实时预览
@interface JBHeaderView : UIView
@property (nonatomic, strong) CAGradientLayer *grad;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subLabel;
@property (nonatomic, strong) UILabel *verLabel;
@property (nonatomic, strong) UIView *ballView;
@property (nonatomic, strong) CAGradientLayer *ballGrad;
@property (nonatomic, strong) UILabel *ballText;
@property (nonatomic, strong) UILabel *metaLabel;
- (void)refresh;
@end

@implementation JBHeaderView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];

        _grad = [CAGradientLayer layer];
        _grad.startPoint = CGPointMake(0.0, 0.0);
        _grad.endPoint = CGPointMake(1.0, 1.0);
        _grad.colors = @[(id)[UIColor colorWithRed:1.00 green:0.18 blue:0.18 alpha:1.0].CGColor,
                         (id)[UIColor colorWithRed:1.00 green:0.45 blue:0.22 alpha:1.0].CGColor];
        _grad.cornerRadius = 22.0;
        [self.layer insertSublayer:_grad atIndex:0];

        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.16;
        self.layer.shadowRadius = 12.0;
        self.layer.shadowOffset = CGSizeMake(0, 5);

        _iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.layer.cornerRadius = 14.0;
        _iconView.clipsToBounds = YES;
        NSBundle *b = [NSBundle bundleForClass:[JBHeaderView class]];
        UIImage *icon = [UIImage imageNamed:@"Icon@3x.png" inBundle:b compatibleWithTraitCollection:nil];
        if (!icon) icon = [UIImage imageNamed:@"Icon@2x.png" inBundle:b compatibleWithTraitCollection:nil];
        if (!icon) icon = [UIImage imageNamed:@"Icon" inBundle:b compatibleWithTraitCollection:nil];
        _iconView.image = icon;
        [self addSubview:_iconView];

        _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _titleLabel.text = @"红果小窗";
        _titleLabel.textColor = [UIColor whiteColor];
        _titleLabel.font = [UIFont systemFontOfSize:23.0 weight:UIFontWeightBold];
        [self addSubview:_titleLabel];

        _subLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _subLabel.text = @"悬浮球 · 一键画中画 · 尺寸可调";
        _subLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.88];
        _subLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
        [self addSubview:_subLabel];

        _verLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _verLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.95];
        _verLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
        _verLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.20];
        _verLabel.textAlignment = NSTextAlignmentCenter;
        _verLabel.layer.cornerRadius = 9.0;
        _verLabel.clipsToBounds = YES;
        [self addSubview:_verLabel];

        // 悬浮球实时预览
        _ballView = [[UIView alloc] initWithFrame:CGRectZero];
        _ballView.backgroundColor = [UIColor clearColor];
        _ballView.layer.shadowColor = [UIColor blackColor].CGColor;
        _ballView.layer.shadowOpacity = 0.30;
        _ballView.layer.shadowRadius = 5.0;
        _ballView.layer.shadowOffset = CGSizeMake(0, 2);

        _ballGrad = [CAGradientLayer layer];
        _ballGrad.startPoint = CGPointMake(0.0, 0.0);
        _ballGrad.endPoint = CGPointMake(1.0, 1.0);
        [_ballView.layer insertSublayer:_ballGrad atIndex:0];

        _ballText = [[UILabel alloc] initWithFrame:CGRectZero];
        _ballText.text = @"红果";
        _ballText.textColor = [UIColor whiteColor];
        _ballText.textAlignment = NSTextAlignmentCenter;
        [_ballView addSubview:_ballText];
        [self addSubview:_ballView];

        _metaLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _metaLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
        _metaLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
        [self addSubview:_metaLabel];

        [self refresh];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    self.grad.frame = CGRectMake(0, 0, w, h);

    CGFloat pad = 18.0;
    self.iconView.frame = CGRectMake(pad, pad - 2.0, 54.0, 54.0);

    CGFloat textX = pad + 54.0 + 12.0;
    CGFloat ballSide = [self previewSide];
    CGFloat textW = MAX(60.0, w - textX - pad - ballSide - 14.0);

    self.titleLabel.frame = CGRectMake(textX, pad - 4.0, textW, 28.0);
    self.subLabel.frame = CGRectMake(textX, pad + 22.0, textW, 18.0);
    self.verLabel.frame = CGRectMake(textX, pad + 44.0, 62.0, 18.0);

    self.ballView.frame = CGRectMake(w - pad - ballSide, (h - ballSide) * 0.5 - 6.0, ballSide, ballSide);
    self.ballView.layer.cornerRadius = ballSide * 0.5;
    self.ballGrad.frame = self.ballView.bounds;
    self.ballGrad.cornerRadius = ballSide * 0.5;
    self.ballText.frame = self.ballView.bounds;
    self.ballText.font = [UIFont systemFontOfSize:ballSide * 0.30 weight:UIFontWeightHeavy];

    self.metaLabel.frame = CGRectMake(pad, h - 30.0, w - pad * 2.0, 16.0);
}

- (CGFloat)previewSide {
    // 预览球按设置值等比缩放，最大 78pt，肉眼可辨大小变化
    CGFloat s = [JBPrefs doubleKey:kJBBallSize default:46.0];
    if (s < 30.0) s = 46.0;
    CGFloat side = s * 1.15;   // 卡片里放大一点，便于对比
    return MAX(46.0, MIN(78.0, side));
}

- (void)refresh {
    NSInteger size = (NSInteger)[JBPrefs doubleKey:kJBBallSize default:46.0];
    NSInteger alpha = (NSInteger)lround([JBPrefs doubleKey:kJBBallAlpha default:1.0] * 100.0);
    NSInteger aspect = [JBPrefs intKey:kJBAspect default:0];
    NSString *aspectName = @[@"跟随片源", @"横屏 16:9", @"竖屏 9:16", @"方形 1:1"][MAX(0, MIN(3, aspect))];

    BOOL on = [JBPrefs boolKey:kJBEnabled default:YES] && [JBPrefs boolKey:kJBShowBall default:YES];

    self.verLabel.text = @" v0.6.2 ";
    self.metaLabel.text = [NSString stringWithFormat:@"球径 %ldpt · 不透明度 %ld%% · %@%@",
                           (long)size, (long)alpha, aspectName, on ? @"" : @" · 已关闭"];

    NSString *ballText = [JBPrefs stringKey:kJBBallText default:@"红果"];
    self.ballText.text = ballText.length > 3 ? [ballText substringToIndex:3] : ballText;

    NSInteger theme = [JBPrefs intKey:kJBTheme default:0];

    if (on) {
        if (theme == 1) {
            self.ballGrad.colors = @[(id)[UIColor colorWithWhite:0.13 alpha:1.0].CGColor,
                                     (id)[UIColor colorWithWhite:0.24 alpha:1.0].CGColor];
            self.ballText.textColor = [UIColor whiteColor];
        } else if (theme == 2) {
            self.ballGrad.colors = @[(id)[UIColor colorWithWhite:1.00 alpha:1.0].CGColor,
                                     (id)[UIColor colorWithWhite:0.92 alpha:1.0].CGColor];
            self.ballText.textColor = [UIColor colorWithWhite:0.12 alpha:1.0];
        } else {
            self.ballGrad.colors = @[(id)[UIColor colorWithRed:1.00 green:0.23 blue:0.19 alpha:1.0].CGColor,
                                     (id)[UIColor colorWithRed:1.00 green:0.42 blue:0.27 alpha:1.0].CGColor];
            self.ballText.textColor = [UIColor whiteColor];
        }
        self.ballView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.55].CGColor;
        self.ballView.layer.borderWidth = 1.5;
        self.ballView.alpha = [JBPrefs doubleKey:kJBBallAlpha default:1.0];
    } else {
        self.ballGrad.colors = @[(id)[UIColor colorWithWhite:0.55 alpha:1.0].CGColor,
                                 (id)[UIColor colorWithWhite:0.72 alpha:1.0].CGColor];
        self.ballView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
        self.ballView.layer.borderWidth = 1.0;
        self.ballView.alpha = 0.75;
    }
    [self setNeedsLayout];
}

@end

#pragma mark - 设置控制器

@interface JBPPrefListController ()
@property (nonatomic, strong) JBHeaderView *jbHeader;
@end

@implementation JBPPrefListController

- (id)specifiers {
    if (_specifiers == nil) {
        _specifiers = [[self loadSpecifiersFromPlistName:@"Root" target:self] mutableCopy];
    }
    return _specifiers;
}

/// PSListController 的表格属性叫 table；tableView 在这里是未实现的 selector，直接发过去会崩。
- (UITableView *)jbTable {
    @try {
        id t = [self valueForKey:@"table"];
        if ([t isKindOfClass:[UITableView class]]) return (UITableView *)t;
    } @catch (NSException *e) {
        (void)e;
    }
    for (UIView *v in self.view.subviews) {
        if ([v isKindOfClass:[UITableView class]]) return (UITableView *)v;
    }
    return nil;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    @try {
        UITableView *t = [self jbTable];
        t.separatorColor = [UIColor colorWithWhite:0.85 alpha:1.0];
        [self installHeader];
    } @catch (NSException *e) {
        NSLog(@"[JiboPiP] 设置页初始化异常：%@", e.reason);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    @try {
        [self reloadSpecifiers];
        [self installHeader];
        [self.jbHeader refresh];
    } @catch (NSException *e) {
        NSLog(@"[JiboPiP] 设置页刷新异常：%@", e.reason);
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutHeader];
}

- (void)installHeader {
    if (self.jbHeader) return;
    UITableView *t = [self jbTable];
    if (!t) return;
    CGFloat w = t.bounds.size.width;
    if (w < 1.0) w = 375.0;
    JBHeaderView *h = [[JBHeaderView alloc] initWithFrame:CGRectMake(0, 0, w, 172.0)];
    self.jbHeader = h;
    t.tableHeaderView = h;
}

- (void)layoutHeader {
    JBHeaderView *h = self.jbHeader;
    if (!h) return;
    UITableView *t = [self jbTable];
    if (!t) return;
    CGFloat w = t.bounds.size.width;
    if (w < 1.0) return;
    CGRect f = h.frame;
    if (fabs(f.size.width - w) < 0.5) return;
    f.size.width = w;
    h.frame = f;
    t.tableHeaderView = h;   // 宽度变化后重新挂载才会重排
    [h refresh];
}

/// 任意开关 / 滑杆变化后：同步写一份到全局域（红果进程才读得到），再通知它重新加载
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    @try {
        NSString *key = [specifier propertyForKey:@"key"];
        if (key.length > 0) {
            CFStringRef domain = (__bridge CFStringRef)[NSString stringWithUTF8String:kJBSuiteName];
            CFPreferencesSetValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value,
                                  domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost);
            CFPreferencesAppSynchronize(domain);
            JBWriteGlobalPrefs(key, value);
            JBPostPrefsChanged();
        }
        [JBPrefs invalidate];
        [self.jbHeader refresh];
    } @catch (NSException *e) {
        (void)e;
    }
}

- (void)resetDefaults:(PSSpecifier *)spec {
    NSUserDefaults *defs = [JBPrefs defaults];
    NSDictionary *dict = [defs persistentDomainForName:[NSString stringWithUTF8String:kJBSuiteName]];
    for (NSString *key in dict.allKeys) {
        [defs removeObjectForKey:key];
    }
    [defs synchronize];

    // 全局域也清一遍，否则红果进程里还是旧设置
    @try {
        CFStringRef domain = (__bridge CFStringRef)[NSString stringWithUTF8String:kJBSuiteName];
        CFArrayRef keys = CFPreferencesCopyKeyList(domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost);
        if (keys) {
            for (NSString *k in (__bridge NSArray *)keys) {
                CFPreferencesSetValue((__bridge CFStringRef)k, NULL, domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost);
                JBWriteGlobalPrefs(k, nil);
            }
            CFRelease(keys);
        }
        CFPreferencesAppSynchronize(domain);
    } @catch (NSException *e) {
        (void)e;
    }
    JBPostPrefsChanged();
    [JBPrefs invalidate];

    [self reloadSpecifiers];
    [self.jbHeader refresh];

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"已恢复默认"
                                                                message:@"设置已重置，重新打开红果生效。"
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)showGuide {
    NSString *msg = @"1. 打开红果任意剧集，播放后屏幕边缘会出现「红果」小球。\n"
                     "2. 点一下小球 = 立刻开小窗；再点一下 = 收回全屏。\n"
                     "3. 小球可以拖动，松手自动贴边，位置会记住。\n"
                     "4. 小窗开出来以后，双指捏合可以直接缩放窗口大小（系统自带）。\n"
                     @"5. 小窗比例想固定成横条，在「小窗比例」里选 16:9。\n\n"
                     "日志位置：红果沙盒 Documents/JiboPiP.log，反馈问题时连同机型与系统版本一起发出。";
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"使用说明"
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

#pragma mark - 赞助 / 交流群

/// 弹出赞助面板：半透明蒙层 + 圆角卡片 + 收款码
- (void)showSponsor {
    UIViewController *vc = [[UIViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];

    UIControl *backdrop = [[UIControl alloc] initWithFrame:vc.view.bounds];
    backdrop.backgroundColor = [UIColor clearColor];
    [backdrop addTarget:self action:@selector(closeSponsorPanel)
       forControlEvents:UIControlEventTouchUpInside];
    [vc.view addSubview:backdrop];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor secondarySystemBackgroundColor];
    card.layer.cornerRadius = 16.0;
    card.layer.masksToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [vc.view addSubview:card];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"赞助一下（喝杯饮料）";
    title.font = [UIFont boldSystemFontOfSize:17];
    title.textAlignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:title];

    UIImageView *qr = [[UIImageView alloc] initWithImage:
        [UIImage imageNamed:@"SponsorQR.png"
                  inBundle:[NSBundle bundleForClass:[self class]]
             compatibleWithTraitCollection:nil]];
    qr.contentMode = UIViewContentModeScaleAspectFit;
    qr.layer.cornerRadius = 8.0;
    qr.layer.masksToBounds = YES;
    qr.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:qr];

    UILabel *hint = [[UILabel alloc] init];
    hint.text = @"微信扫一扫上面的二维码即可赞助，也可以截图后从相册选图付款";
    hint.font = [UIFont systemFontOfSize:13];
    hint.textColor = [UIColor secondaryLabelColor];
    hint.textAlignment = NSTextAlignmentCenter;
    hint.numberOfLines = 0;
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:hint];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:15];
    [close addTarget:self action:@selector(closeSponsorPanel)
    forControlEvents:UIControlEventTouchUpInside];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:close];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:vc.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:vc.view.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:300.0],

        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:16.0],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],

        [qr.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12.0],
        [qr.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [qr.widthAnchor constraintEqualToConstant:200.0],
        [qr.heightAnchor constraintEqualToConstant:272.0],

        [hint.topAnchor constraintEqualToAnchor:qr.bottomAnchor constant:10.0],
        [hint.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20.0],
        [hint.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20.0],

        [close.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:6.0],
        [close.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [close.heightAnchor constraintEqualToConstant:40.0],
        [close.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10.0],
    ]];

    [self presentViewController:vc animated:YES completion:nil];
}

- (void)closeSponsorPanel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

/// 加入 QQ 群：优先群名片深链，失败退回网页
- (void)joinQQGroup {
    NSURL *qq = [NSURL URLWithString:@"mqqapi://card/show_pslcard?src_type=internal"
                                     @"&version=1&uin=934601686&card_type=group&source=qrcode"];
    if (qq) {
        [[UIApplication sharedApplication] openURL:qq options:@{} completionHandler:^(BOOL ok) {
            if (!ok) {
                NSURL *web = [NSURL URLWithString:@"https://qun.qq.com/"];
                if (web) [[UIApplication sharedApplication] openURL:web options:@{} completionHandler:nil];
            }
        }];
    }
}

@end
