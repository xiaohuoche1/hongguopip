#import "JBPrefs.h"

const char *kJBSuiteName = "com.jiboteng.hongguopip";

const char *kJBEnabled          = "JBEnabled";
const char *kJBShowBall         = "JBShowBall";
const char *kJBBallSize         = "JBBallSize";
const char *kJBBallAlpha        = "JBBallAlpha";
const char *kJBEdgeSide         = "JBEdgeSide";
const char *kJBBallY            = "JBBallY";

const char *kJBTapAction        = "JBTapAction";
const char *kJBAspect           = "JBAspect";
const char *kJBWindowScale      = "JBWindowScale";
const char *kJBAutoOnBackground = "JBAutoOnBackground";
const char *kJBDoubleTap        = "JBDoubleTap";
const char *kJBShowRing         = "JBShowRing";
const char *kJBLogEnabled       = "JBLogEnabled";

@implementation JBPrefs

+ (NSUserDefaults *)defaults {
    static NSUserDefaults *defs = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        defs = [[NSUserDefaults alloc] initWithSuiteName:[NSString stringWithUTF8String:kJBSuiteName]];
        if (!defs) defs = [NSUserDefaults standardUserDefaults];
    });
    return defs;
}

+ (BOOL)boolKey:(const char *)key default:(BOOL)def {
    if (!key) return def;
    NSString *k = [NSString stringWithUTF8String:key];
    id v = [[self defaults] objectForKey:k];
    return v ? [[self defaults] boolForKey:k] : def;
}

+ (NSInteger)intKey:(const char *)key default:(NSInteger)def {
    if (!key) return def;
    NSString *k = [NSString stringWithUTF8String:key];
    id v = [[self defaults] objectForKey:k];
    return v ? [[self defaults] integerForKey:k] : def;
}

+ (double)doubleKey:(const char *)key default:(double)def {
    if (!key) return def;
    NSString *k = [NSString stringWithUTF8String:key];
    id v = [[self defaults] objectForKey:k];
    return v ? [[self defaults] doubleForKey:k] : def;
}

@end