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
- 屏幕右侧有一个可拖动的 **ListenBrainz 液体玻璃圆形按钮**（v2.0.0 加大到 64pt 并支持自由拖动、松手吸边与位置记忆）：优先使用系统 `UIGlassEffect`（iOS 26+），低版本以 `UIBlurEffect` + 高光/折光边框模拟液态玻璃；内部为官方紫/橙双色图标，右下角小圆点表示状态：灰=未配置、粉=已配置、红=最近请求失败；悬浮球可在设置中关闭。
- **SwiftUI 设置页（v1.4.0）**：入口改为 **三指长按约 0.8 秒**（Coda 前台任意位置），不再向 Coda 设置页导航栏插入按钮，避免与 Coda 原有左上角按钮冲突。设置页支持：
  - 粘贴 ListenBrainz User Token 并在线校验保存，显示当前登录用户名；
  - 开关自动上报、`playing_now`、调试日志、显示悬浮球；
  - 滑杆调整上报门槛百分比（1–100%）；
  - 查看当前播放/已听秒数/门槛/最近错误；
  - 查看、复制、清空最近 300 条调试日志（同时写入 `NSLog`，前缀 `[CodaLB]`）。
- **纯 Swift 重写（v2.0.0）**：管理、NowPlaying 监听、后台播放统计、ListenBrainz API、待重试队列、悬浮球、三指长按与 SwiftUI 页面全部改为 Swift 实现，dylib 不再包含 Objective-C 源码；Swift 无法直接声明 Mach-O 构造器，因此用极小的 `src/CodaLBInit.s` 把 `_CodaLBInit` 指针放进 `__DATA,__mod_init_func`，dylib 加载时自动启动。
- **不再注入 Coda 菜单（v2.0.0）**：v1.6.0 尝试过运行时 hook 音乐库「更多」菜单，但实测菜单项未出现，v2.0.0 已移除该 hook；入口保持为 **三指长按 0.8 秒**与 **悬浮球**。
- **深浅色自适应（v1.5.1）**：SwiftUI 设置页、收听洞察统计页、图表与日志页以及液体玻璃悬浮球均改为动态配色，跟随系统浅色/深色外观自动切换。
- **收听洞察（v2.0.0，按 ListenBrainz 统计页重做）**：在 ListenBrainz 设置页进入「收听数据 → 收听洞察」，支持 **本周 / 本月 / 今年 / 上周 / 上月 / 去年 / 全部** 七个时间范围，默认本月；切换范围立即展示该范围上次缓存，不自动联网。页面使用 SwiftUI 重新实现以下卡片，并跟随系统深浅色：
  - **Listening Activity**：所选范围柱状图 + 总收听/日均（月均/年均）统计；
  - **Album Collage**：3 列专辑封面拼贴；
  - **Top Artists / Top Albums / Top Tracks**：排行列表，歌手、专辑与歌曲均带图片（可展开全部 Top 10）；
  - **Daily Activity**：7×24 星期×小时热力图；
  - **Artist Activity**：Top 歌手柱状图；
  - **Music By Decade**：发行年代柱状图（记录含发行年份时展示）；
  - **Artist Evolution**：Top 5 歌手堆叠面积趋势图；
  - **Genre Activity**：流派环形图（记录含流派标签时展示）；
  - **Recent Listens**：最近收听列表。
  - **图片策略**：刷新时优先读取 Coda 本机缓存（`Application Support/.../playback-history.json`、`ListeningLog/*.json` 中的专辑封面 URL，再去 `Library/Caches/<bundle>/images/` 按 Coda ImageCache 的 MD5 文件读取）；Coda 中没有的封面优先使用 ListenBrainz 的 `release_mbid`（Cover Art Archive），并按需从 iTunes Search 补全歌手/专辑封面，缓存到插件自己的 `Library/Caches/CodaListenBrainz/artwork/`，再次进入可离线展示。
  - **默认只展示本地缓存数据**（按范围缓存在 `Library/Caches/CodaListenBrainz/stats-v2-<用户名>-<range>.json`，并会自动读取 v1.6.0 旧缓存字段做兼容展示），不会自动联网；点击统计页右上角刷新按钮才会重新分页拉取 ListenBrainz 全量记录（最多 30 页×1000 条）并重算所有范围。

## 编译

GitHub Actions（`.github/workflows/build.yml`）使用 `macos-15-intel` 编译 arm64 / 最低 iOS 16.0 的 dylib，产物 `CodaListenBrainz.dylib`：纯 Swift 源码 `src/CodaListenBrainzManager.swift`（运行时管理器/NowPlaying hook/液体玻璃悬浮球/三指长按）与 `src/CodaListenBrainzSwift.swift`（SwiftUI 设置页/日志/收听洞察）由 `swiftc -emit-library` 一次性编译链接，`src/CodaLBInit.s` 把加载入口指针写入 `__DATA,__mod_init_func`（新链接器会归并到 `__TEXT,__init_offsets`，无 Objective-C 代码）；链接 UIKit / SwiftUI / Foundation / MediaPlayer / QuartzCore / CoreGraphics / CryptoKit。Actions 只构建并上传 dylib，不打包 IPA；`inject/` 下的注入脚本仅作为可选工具保留。

## 下载

前往 [Releases](https://github.com/AKIRACW/CodaListenBrainzTweak/releases) 下载最新版 `CodaListenBrainz.dylib`（当前 v2.0.0）。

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
