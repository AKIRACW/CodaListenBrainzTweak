# CodaListenBrainzTweak

给官方 iOS 版 Coda 用的 **ListenBrainz 播放上报 dylib**，注入方式与 [meizijiu-18/CodaTweak](https://github.com/meizijiu-18/CodaTweak) 相同：自签 IPA 时注入 `CodaListenBrainz.dylib`，不需要越狱，也不依赖 Coda 的 JS 插件系统。

## 功能

- 通过 `MPNowPlayingInfoCenter` 监听 Coda 当前播放的所有音源（网易云、QQ、汽水等都可以），无需按平台做衍生插件。
- 开始真实播放时发送 `playing_now`（可关）。
- 达到门槛 `min(曲长 × 百分比, 240 秒)` 时提交一条 `single` 收听记录；默认门槛 50%。
- 处理锁屏歌词改写 `MPMediaItemPropertyTitle` 的情况：缓存切歌时的真歌名/歌手/专辑，歌词行变化不误判切歌。
- 防冷启动残留：前台冷启动时只有看到 `elapsedPlaybackTime` 真正前进后才认为开始播放，避免把上次残留的 NowPlaying 信息误报。
- 后台播放支持（v1.1.0）：应用在后台时若 NowPlaying 的播放速率 `rate > 0`，即使 `elapsedPlaybackTime` 暂未推进也判定为开始播放；已听时长改按墙钟时间累计，并在切歌/暂停/清空时补记上次回调到当前的时间，后台自动切歌也能正常提交 `playing_now` 和 `single`。
- 离线失败的单条记录进入待重试队列（最多 80 条），联网/重启/回到前台/登录成功时自动重试。
- 屏幕右侧有一个可拖动的 **ListenBrainz 图标**悬浮球（白底圆形，内为官方紫/橙双色标记，右下角小圆点表示状态：灰=未配置、粉=已配置、红=最近请求失败）；悬浮球可在设置中关闭。
- **SwiftUI 设置页（v1.4.0）**：入口改为 **三指长按约 0.8 秒**（Coda 前台任意位置），不再向 Coda 设置页导航栏插入按钮，避免与 Coda 原有左上角按钮冲突。设置页支持：
  - 粘贴 ListenBrainz User Token 并在线校验保存，显示当前登录用户名；
  - 开关自动上报、`playing_now`、调试日志、显示悬浮球；
  - 滑杆调整上报门槛百分比（1–100%）；
  - 查看当前播放/已听秒数/门槛/最近错误；
  - 查看、复制、清空最近 300 条调试日志（同时写入 `NSLog`，前缀 `[CodaLB]`）。
- **收听洞察（v1.4.0）**：在 ListenBrainz 设置页进入「收听数据 → 收听洞察」，按参考图风格展示：
  - 收听时段环形图（早晨/下午/晚间/深夜）+ 2×2 图例 + 选中时段详情（次数、占比、累计时长、最常听歌手）；
  - 收听人格标签卡与四轴雷达图；
  - 年度趋势卡（近 7 天、日均、累计指标块 + 最近 14 天每日次数柱状图与 3 日均值折线）；
  - 最常听歌手排行、最常听歌曲排行、最近收听列表。
  - **默认只展示本地缓存数据**（`Library/Caches/CodaListenBrainz/stats-<用户名>.json`），不会自动联网；点击统计页右上角刷新按钮才会向 ListenBrainz 拉取最新数据。ListenBrainz 官方统计接口返回 204/404 时（该用户统计尚未计算），自动改用最近 100 条收听记录在本地估算并标注来源。

## 编译

GitHub Actions（`.github/workflows/build.yml`）使用 `macos-15` 编译 arm64 / 最低 iOS 16.0 的 dylib，产物 `CodaListenBrainz.dylib`：先用 `clang` 编译 Objective-C 管理器（`src/CodaListenBrainz.m`），再用 `swiftc -emit-library` 把 `src/CodaListenBrainzSwift.swift`（SwiftUI 设置页/日志/收听洞察）与 ObjC 目标文件链接为单个动态库，链接 UIKit / SwiftUI / Combine / Foundation / MediaPlayer / QuartzCore / CoreGraphics。Actions 只构建并上传 dylib，不打包 IPA；`inject/` 下的注入脚本仅作为可选工具保留。

## 下载

前往 [Releases](https://github.com/AKIRACW/CodaListenBrainzTweak/releases) 下载最新版 `CodaListenBrainz.dylib`（当前 v1.4.0）。

## 注入与自签

### 方式 A：签名工具直接注入 dylib

把 `CodaListenBrainz.dylib` 放进 Coda IPA 的 `Payload/CodaIOS.app/Frameworks/`，并给主程序 `CodaIOS` 增加 `LC_LOAD_DYLIB`：`@executable_path/Frameworks/CodaListenBrainz.dylib`，然后按常规自签（SideStore/AltStore/全能签等）。如果签名工具支持“注入 dylib”，直接选这个 dylib 即可。

### 方式 B：用脚本组装未签名 IPA

在 Linux/macOS 上：

```bash
pip install lief
python3 inject/inject_lb.py 官方Coda.ipa 输出.ipa CodaListenBrainz.dylib
```

如果你还要保留 CodaTweak 的底栏/小组件，可同时注入第二个 dylib：

```bash
python3 inject/inject_lb.py 官方Coda.ipa 输出.ipa CodaListenBrainz.dylib \
  --extra-dylib /path/to/CodaTweak.dylib \
  --settings-bundle /path/to/CodaTweak/Settings.bundle
```

然后用 SideStore/AltStore/全能签等重签安装。不要同时装旧版同名 dylib。

## 使用

1. 打开 Coda，点击右侧悬浮的 **ListenBrainz 图标**小圆球；如果关闭了悬浮球，在 Coda 前台任意位置 **三指长按约 0.8 秒**进入设置页。
2. 粘贴 ListenBrainz User Token（`listenbrainz.org/settings` 的 User token 一栏），点「校验并保存 Token」。
3. 播放任意平台的歌曲：
   - 日志出现 `检测到曲目` → `▶ 开始播放`，随后 `playing_now 成功`；
   - 达到门槛后出现 `达到上报门槛` → `single 成功`。
4. 遇到问题时在「播放状态 → 调试日志」中复制日志，日志里会带时间、请求失败 HTTP 状态和返回片段。
5. 看收听统计：设置页 →「收听数据 → 收听洞察」，默认显示上次缓存的统计；需要最新数据时点右上角刷新按钮。

## 调试日志说明

面板日志和 `NSLog`（Console.app 里过滤 `[CodaLB]`）会记录：

- 插件加载、Token 校验成功/失败；
- 检测到的曲目（含前台/后台、rate、进度）、开始/结束播放、已听秒数；
- 标题被歌词行改写时保留的真歌名；
- `playing_now`/`single` 成功或失败、待重试队列变化。

## 注意事项

- 仅对可执行文件名为 `CodaIOS` 的 Coda 生效（与 CodaTweak 相同的判断；改包名不影响）。
- 悬浮球位置会记住，可拖到角落。
- Token 保存在 Coda 的 `NSUserDefaults` 中，仅本机使用。
- 自签 IPA 更新 Coda 后需要重新注入；dylib 使用公开系统框架（UIKit / SwiftUI / Combine / Foundation / MediaPlayer），不依赖 Coda 内部 Swift 符号，因此对 Coda 版本变化相对稳定（需要 iOS 16 及以上）。