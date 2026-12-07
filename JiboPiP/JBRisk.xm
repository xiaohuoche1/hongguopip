// 拦截「您的访问被拒绝 / 操作过于频繁」风控弹窗
// 双保险：① 拦 presentViewController: ② 每秒扫窗口兜底（有些弹窗直接贴到 window 上）
#import <UIKit/UIKit.h>
#import "JBPrefs.h"

static BOOL JBRiskOn(void) { return [JBPrefs boolKey:"JBBlockRiskAlert" default:YES]; }

static BOOL JBStrHit(NSString *s) {
    if (s.length == 0 || s.length > 200) return NO;
    if ([s containsString:@"访问被拒绝"]) return YES;
    if ([s containsString:@"操作过于频繁"]) return YES;
    if ([s containsString:@"访问异常"]) return YES;
    if ([s containsString:@"请稍后再试"]) return YES;
    return NO;
}

static BOOL JBTreeHit(UIView *v, int depth) {
    if (!v || depth > 22) return NO;
    if ([v isKindOfClass:[UILabel class]] && JBStrHit(((UILabel *)v).text)) return YES;
    if ([v isKindOfClass:[UIButton class]] && JBStrHit([((UIButton *)v) titleForState:UIControlStateNormal])) return YES;
    if ([v isKindOfClass:[UITextView class]] && JBStrHit(((UITextView *)v).text)) return YES;
    for (UIView *s in v.subviews) {
        if (JBTreeHit(s, depth + 1)) return YES;
    }
    return NO;
}

static NSArray *JBAllWindows(void) {
    NSMutableArray *a = [NSMutableArray array];
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) [a addObject:w];
    }
    return a;
}

static BOOL JBRiskVC(UIViewController *vc) {
    if (!vc) return NO;
    if ([vc isKindOfClass:[UIAlertController class]]) {
        UIAlertController *ac = (UIAlertController *)vc;
        if (JBStrHit(ac.title) || JBStrHit(ac.message)) return YES;
        for (UIAlertAction *a in ac.actions) {
            if (JBStrHit(a.title) && JBStrHit(ac.message)) return YES;
        }
        return NO;
    }
    NSString *cn = NSStringFromClass([vc class]);
    if (cn.length > 60) return NO;
    if (![vc isViewLoaded]) return NO;          // 不主动触发 loadView，避免副作用
    return JBTreeHit(vc.view, 0);
}

/// 把命中的弹窗整块收掉：找到最外层卡片，置透明并从父视图移除
static void JBKillRiskView(UIView *label) {
    UIView *card = label;
    for (int i = 0; i < 6 && card.superview; i++) {
        if (card.bounds.size.width > 240.0 && card.bounds.size.height > 120.0) break;
        card = card.superview;
    }
    NSLog(@"[红果增强] 已清除风控弹窗（容器 %@）", NSStringFromClass([card class]));
    card.alpha = 0.0;
    [card removeFromSuperview];
}

static void JBScanRisk(void) {
    if (!JBRiskOn()) return;
    for (UIWindow *w in JBAllWindows()) {
        if (w.hidden || w.alpha < 0.01) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
        int guard = 0;
        while (stack.count && guard++ < 6000) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]]) {
                UILabel *l = (UILabel *)v;
                if (JBStrHit(l.text) && l.window) {
                    JBKillRiskView(l);
                    return;
                }
            }
            for (UIView *s in v.subviews) [stack addObject:s];
        }
    }
}

%hook UIViewController

- (void)presentViewController:(UIViewController *)vc animated:(BOOL)animated completion:(void (^)(void))completion {
    if (JBRiskOn() && JBRiskVC(vc)) {
        NSLog(@"[红果增强] 拦下风控弹窗 %@", NSStringFromClass([vc class]));
        if (completion) completion();
        return;
    }
    %orig(vc, animated, completion);
}

%end

%ctor {
    NSLog(@"[红果增强] 风控拦截模块加载 开关=%d", (int)JBRiskOn());
    static dispatch_source_t t;
    t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                              (uint64_t)(1.5 * NSEC_PER_SEC), (uint64_t)(0.4 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(t, ^{ JBScanRisk(); });
    dispatch_resume(t);
}
