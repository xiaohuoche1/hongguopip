#import "JBPrefs.h"
#import <pthread.h>

const char *kJBSuiteName = "com.jiboteng.hongguopip";
const char *kJBPrefsChanged = "com.jiboteng.hongguopip/reload";

const char *kJBEnabled          = "JBEnabled";
const char *kJBShowBall         = "JBShowBall";
const char *kJBBallSize         = "JBBallSize";
const char *kJBBallAlpha        = "JBBallAlpha";
const char *kJBEdgeSide         = "JBEdgeSide";
const char *kJBBallY            = "JBBallY";
const char *kJBSnapEdge         = "JBSnapEdge";
const char *kJBFreeX            = "JBFreeX";
const char *kJBFreeY            = "JBFreeY";

const char *kJBTapAction        = "JBTapAction";
const char *kJBAspect           = "JBAspect";
const char *kJBWindowScale      = "JBWindowScale";
const char *kJBAutoOnBackground = "JBAutoOnBackground";
const char *kJBDoubleTap        = "JBDoubleTap";
const char *kJBShowRing         = "JBShowRing";
const char *kJBLogEnabled       = "JBLogEnabled";

const char *kJBQuietMode        = "JBQuietMode";
const char *kJBWindowMode       = "JBWindowMode";
const char *kJBWinRect          = "JBWinRect";

const char *kJBTheme            = "JBTheme";
const char *kJBBallText         = "JBBallText";
const char *kJBIdleFade         = "JBIdleFade";

const char *kJBRememberMute     = "JBRememberMute";
const char *kJBLastMuted        = "JBLastMuted";
const char *kJBRememberRate     = "JBRememberRate";
const char *kJBLastRate         = "JBLastRate";
const char *kJBSkipIntro        = "JBSkipIntro";
const char *kJBSkipOutro        = "JBSkipOutro";

static NSDictionary *gSnapshot = nil;
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;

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

/// 直接读 .plist 兜底（沙盒里 CFPreferences 可能被重定向到 App 自己的容器）
static void JBMergePlist(NSMutableDictionary *dst, NSString *path) {
    if (path.length == 0) return;
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![d isKindOfClass:[NSDictionary class]]) return;
    for (NSString *k in d) {
        if (!dst[k]) dst[k] = d[k];
    }
}

+ (NSDictionary *)snapshot {
    pthread_mutex_lock(&gLock);
    if (gSnapshot) {
        NSDictionary *r = gSnapshot;
        pthread_mutex_unlock(&gLock);
        return r;
    }
    pthread_mutex_unlock(&gLock);

    NSString *domain = [NSString stringWithUTF8String:kJBSuiteName];
    NSMutableDictionary *m = [NSMutableDictionary dictionary];

    // 1) CFPreferences 全局域：设置 App 写的就是这一份
    @try {
        CFStringRef d = (__bridge CFStringRef)domain;
        CFArrayRef keys = CFPreferencesCopyKeyList(d, kCFPreferencesAnyUser, kCFPreferencesAnyHost);
        if (keys) {
            CFDictionaryRef dict = CFPreferencesCopyMultiple(keys, d, kCFPreferencesAnyUser, kCFPreferencesAnyHost);
            if (dict) {
                [m addEntriesFromDictionary:(__bridge NSDictionary *)dict];
                CFRelease(dict);
            }
            CFRelease(keys);
        }
    } @catch (NSException *e) {
        (void)e;
    }

    // 2) plist 直读：路径按越狱形态都给一遍
    JBMergePlist(m, [@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:[domain stringByAppendingString:@".plist"]]);
    JBMergePlist(m, [@"/private/var/mobile/Library/Preferences" stringByAppendingPathComponent:[domain stringByAppendingString:@".plist"]]);
    JBMergePlist(m, [@"/var/jb/var/mobile/Library/Preferences" stringByAppendingPathComponent:[domain stringByAppendingString:@".plist"]]);

    // 3) 本进程 suite 兜底（App 自己写进去的本地状态在这里）
    @try {
        NSDictionary *suite = [[[NSUserDefaults alloc] initWithSuiteName:domain] dictionaryRepresentation];
        if ([suite isKindOfClass:[NSDictionary class]]) {
            for (NSString *k in suite) {
                if (!m[k]) m[k] = suite[k];
            }
        }
    } @catch (NSException *e) {
        (void)e;
    }

    pthread_mutex_lock(&gLock);
    gSnapshot = [m copy];
    NSDictionary *result = gSnapshot;
    pthread_mutex_unlock(&gLock);
    return result;
}

+ (void)invalidate {
    pthread_mutex_lock(&gLock);
    gSnapshot = nil;
    pthread_mutex_unlock(&gLock);
}

+ (BOOL)boolKey:(const char *)key default:(BOOL)def {
    if (!key) return def;
    id v = [self snapshot][[NSString stringWithUTF8String:key]];
    if (!v) return def;
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    if ([v isKindOfClass:[NSString class]]) return [(NSString *)v boolValue];
    return def;
}

+ (NSInteger)intKey:(const char *)key default:(NSInteger)def {
    if (!key) return def;
    id v = [self snapshot][[NSString stringWithUTF8String:key]];
    if (!v) return def;
    if ([v respondsToSelector:@selector(integerValue)]) return [v integerValue];
    return def;
}

+ (double)doubleKey:(const char *)key default:(double)def {
    if (!key) return def;
    id v = [self snapshot][[NSString stringWithUTF8String:key]];
    if (!v) return def;
    if ([v respondsToSelector:@selector(doubleValue)]) return [v doubleValue];
    return def;
}

+ (NSString *)stringKey:(const char *)key default:(NSString *)def {
    if (!key) return def;
    id v = [self snapshot][[NSString stringWithUTF8String:key]];
    if (![v isKindOfClass:[NSString class]] || [(NSString *)v length] == 0) return def;
    return (NSString *)v;
}

@end