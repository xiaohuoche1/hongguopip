#import "JBPPrefListController.h"
#import "JBPrefs.h"

@implementation JBPPrefListController

- (id)specifiers {
    if (_specifiers == nil) {
        _specifiers = [[self loadSpecifiersFromPlistName:@"Root" target:self] mutableCopy];
    }
    return _specifiers;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
}

- (void)resetDefaults:(PSSpecifier *)spec {
    NSUserDefaults *defs = [JBPrefs defaults];
    NSDictionary *dict = [defs persistentDomainForName:[NSString stringWithUTF8String:kJBSuiteName]];
    for (NSString *key in dict.allKeys) {
        [defs removeObjectForKey:key];
    }
    [defs synchronize];
    [self reloadSpecifiers];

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
                     "5. 小窗比例想固定成横条，在「小窗比例」里选 16:9。\n\n"
                     "日志位置：红果沙盒 Documents/JiboPiP.log，反馈问题时连同机型与系统版本一起发出。";
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"使用说明"
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end