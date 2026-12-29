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
- 屏幕右侧有一个可拖动的 **ListenBrainz 液体玻璃圆形按钮**（v1.5.0）：优先使用系统 `UIGlassEffect`（iOS 26+），低版本以 `UIBlurEffect` + 高光/折光边框模拟液态玻璃；内部为官方紫/橙双色图标，右下角小圆点表示状态：灰=未配置、粉=已配置、红=最近请求失败；悬浮球可在设置中关闭。
- **SwiftUI 设置页（v1.4.0）**：入口改为 **三指长按约 0.8 秒**（Coda 前台任意位置），不再向 Coda 设置页导航栏插入按钮，避免与 Coda 原有左上角按钮冲突。设置页支持：
  - 粘贴 ListenBrainz User Token 并在线校验保存，显示当前登录用户名；
  - 开关自动上报、`playing_now`、调试日志、显示悬浮球；
  - 滑杆调整上报门槛百分比（1–100%）；
  - 查看当前播放/已听秒数/门槛/最近错误；
  - 查看、复制、清空最近 300 条调试日志（同时写入 `NSLog`，前缀 `[CodaLB]`）。
- **音乐库「更多」菜单入口（v1.6.0，免改 Coda 源码）**：通过运行时 hook `UIMenu` / `UIContextMenuConfiguration`，在 91vrvd/Coda 音乐库页右上角「…」更多菜单（我的收藏 / 播放排行 / 网易云播客 / 听歌报告）末尾追加「ListenBrainz 播放上报」，点击直接打开本插件设置页；原有的悬浮球与三指长按入口继续保留。
- **深浅色自适应（v1.5.1）**：SwiftUI 设置页、收听洞察统计页、图表与日志页以及液体玻璃悬浮球均改为动态配色，跟随系统浅色/深色外观自动切换（页面背景、卡片、文字、描边、图表网格、时间范围胶囊与状态提示都会在深色模式下同步适配）。
- **收听洞察（v1.5.0）**：在 ListenBrainz 设置页进入「收听数据 → 收听洞察」，支持 **本周 / 本月 / 今年 / 上周 / 上月 / 去年 / 全部** 七个 ListenBrainz 时间范围切换（默认本月，选择会记住）；切范围时立即展示该范围上次缓存，不自动联网。所有统计均基于 **ListenBrainz 全量收听记录**（分页拉取全部历史，不再只取最近 100 条）本地聚合，一次更新同时生成全部时间范围的缓存：
  - 收听时段环形图（早晨/下午/晚间/深夜）+ 2×2 图例 + 选中时段详情（次数、占比、全部累计）；
  - 收听人格标签卡与四轴雷达图；
  - 各范围对应的趋势卡：本周/上周按天、本月/上月按天（整月）、今年/去年按月、全部按年份；含本期/日均(月均/年均)/全部累计指标块、较上期变化、柱状图与 3 期均值折线；
  - 所选范围的最常听歌手排行、最常听歌曲排行、最近收听列表。
  - **默认只展示本地缓存数据**（按范围缓存在 `Library/Caches/CodaListenBrainz/stats-v2-<用户名>-<range>.json`），不会自动联网；点击统计页右上角刷新按钮才会重新分页拉取 ListenBrainz 全量记录并重算所有范围。若历史记录超过 10000 条会停止翻页并标注「部分记录」。

## 编译

GitHub Actions（`.github/workflows/build.yml`）使用 `macos-15` 编译 arm64 / 最低 iOS 16.0 的 dylib，产物 `CodaListenBrainz.dylib`：先用 `clang` 编译 Objective-C 管理器（`src/CodaListenBrainz.m`），再用 `swiftc -emit-library` 把 `src/CodaListenBrainzSwift.swift`（SwiftUI 设置页/日志/收听洞察）与 ObjC 目标文件链接为单个动态库，链接 UIKit / SwiftUI / Combine / Foundation / MediaPlayer / QuartzCore / CoreGraphics。Actions 只构建并上传 dylib，不打包 IPA；`inject/` 下的注入脚本仅作为可选工具保留。

## 下载

前往 [Releases](https://github.com/AKIRACW/CodaListenBrainzTweak/releases) 下载最新版 `CodaListenBrainz.dylib`（当前 v1.6.0）。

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
- 自签 IPA 更新 Coda 后需要重新注入；dylib 使用公开系统框架（UIKit / SwiftUI / Combine / Foundation / MediaPlayer / QuartzCore），不依赖 Coda 内部 Swift 符号，因此对 Coda 版本变化相对稳定（需要 iOS 16 及以上）。液体玻璃按钮在 iOS 26 及以上使用系统 `UIGlassEffect`，iOS 16–25 使用自定义模糊与高光模拟。