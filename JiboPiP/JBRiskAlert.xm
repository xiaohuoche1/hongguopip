// 拦截红果「您的访问被拒绝 / 操作过于频繁」这类风控弹窗
// 开关：JBSkipRiskAlert（默认开）

#import <UIKit/UIKit.h>
#import "JBPrefs.h"

static dispatch_source_t gRiskTimer;
static NSArray<NSString *> *JBRiskKeywords(void) {
    static NSArray *k;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        k = @[@"访问被拒绝", @"操作过于频繁", @"稍后再试", @"请求过于频繁", @"访问异常"];
    });
    return k;
}

static BOOL JBRiskEnabled(void) {
    return [JBPrefs boolKey:"JBSkipRiskAlert" default:YES];
}

static BOOL JBRiskTextMatches(NSString *s) {
    if (s.length == 0) return NO;
    for (NSString *k in JBRiskKeywords()) {
        if ([s rangeOfString:k].location != NSNotFound) return YES;
    }
    return NO;
}

static BOOL JBRiskVCShouldBlock(UIViewController *vc) {
    if (!vc) return NO;
    if ([vc isKindOfClass:[UIAlertController class]]) {
        UIAlertController *a = (UIAlertController *)vc;
        if (JBRiskTextMatches(a.title) || JBRiskTextMatches(a.message)) return YES;
        for (UIAlertAction *act in a.actions) {
            if (JBRiskTextMatches(act.title)) return YES;
        }
        return NO;
    }
    NSString *cn = NSStringFromClass([vc class]);
    if ([cn containsString:@"Alert"] || [cn containsString:@"Toast"] || [cn containsString:@"HUD"] ||
        [cn containsString:@"Popup"] || [cn containsString:@"Dialog"]) {
        return JBRiskTextMatches(vc.title);
    }
    return NO;
}

/// 在视图树里找带关键词的 UILabel，再往上找到"弹窗容器"整块隐藏
static BOOL JBRiskHideInView(UIView *v, int depth) {
    if (!v || depth > 30) return NO;
    if ([v isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)v;
        if (JBRiskTextMatches(l.text)) {
            UIView *target = v;
            for (int i = 0; i < 4; i++) {
                UIView *up = target.superview;
                if (!up || [up isKindOfClass:[UIWindow class]]) break;
                target = up;
            }
            if (target.alpha != 0.0) {
                target.alpha = 0.0;
                NSLog(@"[JiboPiP] 已隐藏风控弹窗（%@）", NSStringFromClass([target class]));
            }
            return YES;
        }
    }
    for (UIView *s in [v.subviews copy]) {
        if (JBRiskHideInView(s, depth + 1)) return YES;
    }
    return NO;
}

static void JBRiskSweep(void) {
    if (!JBRiskEnabled()) return;
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (w.hidden) continue;
            UIViewController *p = w.rootViewController;
            int guard = 0;
            while (p.presentedViewController && guard++ < 6) {
                p = p.presentedViewController;
                if (JBRiskVCShouldBlock(p)) {
                    [p dismissViewControllerAnimated:NO completion:nil];
                    NSLog(@"[JiboPiP] 已关闭风控弹窗控制器 %@", NSStringFromClass([p class]));
                }
            }
            JBRiskHideInView(w, 0);
        }
    }
}

%hook UIViewController

- (void)presentViewController:(UIViewController *)vc animated:(BOOL)animated completion:(void (^)(void))completion {
    if (JBRiskEnabled() && JBRiskVCShouldBlock(vc)) {
        NSLog(@"[JiboPiP] 拦截风控弹窗 %@", NSStringFromClass([vc class]));
        if (completion) completion();
        return;
    }
    %orig;
}

%end

%ctor {
    dispatch_queue_t q = dispatch_get_main_queue();
    gRiskTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(gRiskTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                              (uint64_t)(1.2 * NSEC_PER_SEC), (uint64_t)(0.3 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(gRiskTimer, ^{ JBRiskSweep(); });
    dispatch_resume(gRiskTimer);
}
