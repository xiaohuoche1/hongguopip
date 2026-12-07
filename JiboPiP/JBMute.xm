// 默认静音：进播放页先静音，需要时手动点音量按钮
#import <Foundation/Foundation.h>
#import "JBPrefs.h"

@interface SSShortVideoSettingsManager : NSObject
- (BOOL)defaultMuteUserValue;
- (BOOL)landingMuteSwitchOn;
@end
@interface FQVShortVideoListConfig : NSObject
- (BOOL)isMuted;
@end
@interface SSShortVideoOpenParams : NSObject
- (BOOL)isMuted;
@end
@interface FQVShortVideoDefaultMuteRuntimeManager : NSObject

@end

static BOOL JBMuteOn(void) { return [JBPrefs boolKey:"JBDefaultMute" default:NO]; }

%hook SSShortVideoSettingsManager
- (BOOL)defaultMuteUserValue {
    if (JBMuteOn()) return YES;
    return %orig;
}
- (BOOL)landingMuteSwitchOn {
    if (JBMuteOn()) return YES;
    return %orig;
}
%end

%hook FQVShortVideoListConfig
- (BOOL)isMuted {
    if (JBMuteOn()) return YES;
    return %orig;
}
%end

%hook SSShortVideoOpenParams
- (BOOL)isMuted {
    if (JBMuteOn()) return YES;
    return %orig;
}
%end

%ctor {
    NSLog(@"[红果增强] 静音模块加载 默认静音=%d 类存在=%d/%d/%d",
          (int)JBMuteOn(), objc_getClass("SSShortVideoSettingsManager") != NULL,
          objc_getClass("FQVShortVideoListConfig") != NULL,
          objc_getClass("SSShortVideoOpenParams") != NULL);
}
