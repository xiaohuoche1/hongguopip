# 红果小窗 / JiboPiP

红果短剧（`com.phoenix.video`）小窗增强插件：前台常驻「红果」悬浮球，点一下立刻开关系统画中画小窗。

- 版本：0.2.0-test
- 适配：iOS 15.0 – 17.3.1，rootless / roothide 双引擎
- 作者：季伯腾

## 这一版做了什么

| 能力 | 说明 |
| --- | --- |
| 悬浮球 | 红果前台出现 46pt 圆形球，红底白字「红果」，8pt 阴影留白 |
| 点击切换 | 一次点击 = `startPictureInPicture`，小窗进行中再点 = `stopPictureInPicture` |
| 拖动贴边 | 拖动后自动吸附左右边缘，纵向位置按比例记忆 |
| 尺寸可调 | 球径 36–76pt、不透明度 0.4–1.0 可调 |
| 小窗比例 | 跟随片源 / 横屏 16:9 / 竖屏 9:16 / 方形 1:1 |
| 小窗宽度 | 占屏比例 0.22–0.75，比例非「跟随片源」时下发 |
| 设置页 | 系统设置 → 红果小窗，含使用说明与恢复默认 |
| 诊断 | App 沙盒 `Documents/JiboPiP.log`，256KB 自动轮转 |

## 实现要点

1. **画中画控制器发现**：`%hook AVPictureInPictureController` 的两个 `init` 方法，把实例登记进 `NSHashTable`（弱引用），点击时优先取正在播的那个；兜底递归遍历 `AVPlayerViewController`。App 自己的播放器实例一个都不改，只借用它的开窗能力。
2. **开窗重试**：点下去时 `isPictureInPicturePossible` 常常还是 NO（播放器刚起播），所以按 350ms 间隔重试 4 次。
3. **比例下发**：运行时替换 `AVPlayerLayer.videoRect` 与 `AVSampleBufferDisplayLayer.videoRect` 的 IMP（方法不存在就跳过），仅在画中画进行中且比例非「跟随片源」时改写返回矩形；同时向 PiP 内容视图控制器下发 `preferredContentSize`。
4. **不影响 App**：所有 hook 用 `@try/@catch` 包住，任何异常只写日志；悬浮球是独立 `UIWindow`（`UIWindowLevelAlert + 800`），不插入业务视图树。

## 构建

走 GitHub Actions（macOS + Xcode 工具链），`.github/workflows/build.yml` 会出两个包：

```
红果小窗-0.2.0-test-无根.deb
红果小窗-0.2.0-test-隐根.deb
```

本地命令行（仅 macOS）：

```bash
make clean package THEOS_PACKAGE_SCHEME=rootless THEOS_PACKAGE_DEBUG=0 FINALPACKAGE=1
make clean package THEOS_PACKAGE_SCHEME=roothide  THEOS_PACKAGE_DEBUG=0 FINALPACKAGE=1
```

## 日志与排查

装好后重启红果，操作一次悬浮球，然后取：

```
<红果沙盒>/Documents/JiboPiP.log
```

重点看这几行：

- `登记画中画控制器 ...` —— 有没有拿到控制器；一条都没有说明 App 不是用 AVKit 的 PiP。
- `点击悬浮球：当前小窗 = ...` —— 点击链路是否到达。
- `isPictureInPicturePossible = NO，放弃` —— 播放器当前不可开窗。
- `下发小窗尺寸 ...` / `未取到小窗内容视图控制器` —— 尺寸请求是否落地。

## 已知限制

系统画中画窗口的最终尺寸与位置由 SpringBoard 侧的 PIP 服务托管，App 进程只能「请求」比例与初始尺寸，不能强制定死。要真正做到任意拖拽改尺寸，需要再出一个 SpringBoard 侧插件配合，作为下一步。