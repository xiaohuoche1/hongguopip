#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 偏好 suite（设置面板与注入 App 的 dylib 共用一套 NSUserDefaults）
extern const char *kJBSuiteName;

/// 总开关（bool）
extern const char *kJBEnabled;
/// 是否显示悬浮球（bool）
extern const char *kJBShowBall;
/// 悬浮球直径（double，pt，36 – 76）
extern const char *kJBBallSize;
/// 悬浮球不透明度（double，0.4 – 1.0）
extern const char *kJBBallAlpha;
/// 悬浮球贴边（int：0 = 靠左，1 = 靠右）
extern const char *kJBEdgeSide;
/// 悬浮球纵向位置比例（double，0 – 1）
extern const char *kJBBallY;

/// 点击悬浮球的动作（int：0 = 开 / 关切换，1 = 只开小窗，2 = 只关小窗）
extern const char *kJBTapAction;
/// 小窗比例（int：0 = 跟随片源，1 = 横屏 16:9，2 = 竖屏 9:16，3 = 方形 1:1）
extern const char *kJBAspect;
/// 小窗宽度占屏幕比例（double，0.22 – 0.75）
extern const char *kJBWindowScale;
/// 退到后台自动开小窗（bool）
extern const char *kJBAutoOnBackground;
/// 双击悬浮球的动作（int：0 = 循环倍速，1 = 静音切换，2 = 关闭双击）
extern const char *kJBDoubleTap;
/// 球外圈显示播放进度（bool）
extern const char *kJBShowRing;
/// 写诊断日志（bool）
extern const char *kJBLogEnabled;

@interface JBPrefs : NSObject

+ (NSUserDefaults *)defaults;
+ (BOOL)boolKey:(const char *)key default:(BOOL)def;
+ (NSInteger)intKey:(const char *)key default:(NSInteger)def;
+ (double)doubleKey:(const char *)key default:(double)def;

@end

NS_ASSUME_NONNULL_END