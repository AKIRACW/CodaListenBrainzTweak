# CodaListenBrainzTweak

给 iPhone 版 [Coda](https://github.com/91vrvd/Coda) 用的 **ListenBrainz 播放上报动态库（dylib）**。把 `CodaListenBrainz.dylib` 注入自签 IPA 即可使用，不需要越狱，也不依赖 Coda 的 JS 插件系统；注入方式与 [meizijiu-18/CodaTweak](https://github.com/meizijiu-18/CodaTweak) 相同。

v2.0.0 起项目为 **纯 Swift 实现**：自动上报播放记录、SwiftUI 设置页、可拖拽的液体玻璃悬浮球，以及按 ListenBrainz 统计页风格重做的「收听洞察」页面。

## 功能特性

### 播放上报

- 通过 `MPNowPlayingInfoCenter` 监听 Coda 当前播放的所有音源（网易云、QQ、汽水等均可），无需按平台适配。
- 开始真实播放时发送 `playing_now`（可关闭）。
- 达到门槛 `min(曲长 × 百分比, 240 秒)` 时提交一条 `single` 收听记录，默认门槛 50%，可在设置页用滑杆调整为 1–100%。
- 兼容锁屏歌词改写 `MPMediaItemPropertyTitle` 的情况：缓存切歌时的真歌名/歌手/专辑，歌词行变化不会误判切歌。
- 防冷启动残留：前台冷启动时只有看到 `elapsedPlaybackTime` 真正前进后才认为开始播放。
- 后台播放支持：应用在后台时若 NowPlaying 的 `rate > 0`，即使进度暂未推进也判定为正在播放；已听时长按墙钟累计，后台切歌、暂停、清空都能正确提交。
- 离线或请求失败的单条记录进入待重试队列（最多 80 条），联网、重启、回到前台或登录成功时自动重试。

### 入口与悬浮球

- **液体玻璃悬浮球**：64pt 圆形按钮，内部为 ListenBrainz 官方紫/橙双色图标。优先使用系统 `UIGlassEffect`（iOS 26+），低版本用 `UIBlurEffect` + 高光/折光边框模拟；支持自由拖动、松手吸边和位置记忆，可在设置页关闭。
- 悬浮球右下角状态点：灰 = 未配置 Token，粉 = 已配置，红 = 最近一次请求失败。
- **三指长按**：在 Coda 前台任意位置三指长按约 0.8 秒打开 ListenBrainz 设置页。悬浮球关闭时也能用这个方式进入。
- 不再向 Coda 设置页导航栏或音乐库「更多」菜单注入入口，避免与 Coda 原生按钮冲突（v1.6.0 的菜单 hook 实测无效，已在 v2.0.0 移除）。

### SwiftUI 设置页

- 粘贴 ListenBrainz User Token 并在线校验保存，显示当前登录用户名。
- 开关自动上报、`playing_now`、调试日志、显示悬浮球。
- 滑杆调整上报门槛百分比。
- 查看当前播放、已听秒数、门槛与最近错误。
- 查看、复制、清空最近 300 条调试日志（同时写入 `NSLog`，前缀 `[CodaLB]`）。
- 全部页面跟随系统浅色/深色外观。

### 收听洞察（ListenBrainz 统计）

入口：设置页 →「收听数据 → 收听洞察」。支持 **本周 / 本月 / 今年 / 上周 / 上月 / 去年 / 全部** 七个时间范围（对应 ListenBrainz 的 `this_week`、`this_month`、`this_year`、`last_week`、`last_month`、`last_year`、`all_time`），默认本月。

页面卡片：

- **Listening Activity**：所选范围柱状图 + 总收听 / 日均（月均、年均）统计；
- **Album Collage**：3 列专辑封面拼贴；
- **Top Artists / Top Albums / Top Tracks**：排行列表，歌手、专辑、歌曲均带图片，可展开完整 Top 10；
- **Daily Activity**：7×24（星期 × 小时）热力图；
- **Artist Activity**：Top 歌手柱状图；
- **Music By Decade**：发行年代柱状图（记录含发行年份时展示）；
- **Artist Evolution**：Top 5 歌手堆叠面积趋势图；
- **Genre Activity**：流派环形图（记录含流派标签时展示）；
- **Recent Listens**：最近收听列表。

数据与图片策略：

- **默认只展示本地缓存**，不自动联网；点击统计页右上角刷新按钮才会重新分页拉取 ListenBrainz 全量记录（最多 30 页 × 1000 条）并重算所有范围。
- 各范围统计缓存在 `Library/Caches/CodaListenBrainz/stats-v2-<用户名>-<range>.json`，并自动兼容读取 v1.6.0 旧缓存做展示。
- 封面优先读取 Coda 本机缓存：`Application Support/.../playback-history.json`、`ListeningLog/*.json` 中的专辑封面 URL，再按 Coda ImageCache 的 MD5 文件名规则到 `Library/Caches/<bundle>/images/` 取图；Coda 中没有的优先用 ListenBrainz 的 `release_mbid`（Cover Art Archive），缺图时按需从 iTunes Search 补全，缓存到插件自己的 `Library/Caches/CodaListenBrainz/artwork/`。

## 下载

前往 [Releases](https://github.com/AKIRACW/CodaListenBrainzTweak/releases/latest) 下载最新版 `CodaListenBrainz.dylib`（当前 v2.0.0，arm64，最低 iOS 16.0）。

v2.0.0 校验信息：

- SHA-256：`3AC0DA60D404251069A8201D08BB3D717490027DE403A91D2BAFFFC9DD14E1E1`
- 大小：1,556,960 字节

## 注入与自签

### 方式 A：签名工具直接注入 dylib

把 `CodaListenBrainz.dylib` 放进 Coda IPA 的 `Payload/CodaIOS.app/Frameworks/`，并给主程序 `CodaIOS` 增加 `LC_LOAD_DYLIB`：`@executable_path/Frameworks/CodaListenBrainz.dylib`，然后按常规自签（SideStore / AltStore / 全能签等）。如果签名工具支持“注入 dylib”，直接选这个 dylib 即可。

### 方式 B：用脚本组装未签名 IPA

在 Linux / macOS 上：

```bash
pip install lief
python3 inject/inject_lb.py 官方Coda.ipa 输出.ipa CodaListenBrainz.dylib
```

如果还要保留 CodaTweak 的底栏/小组件，可同时注入第二个 dylib：

```bash
python3 inject/inject_lb.py 官方Coda.ipa 输出.ipa CodaListenBrainz.dylib \
  --extra-dylib /path/to/CodaTweak.dylib \
  --settings-bundle /path/to/CodaTweak/Settings.bundle
```

然后用 SideStore / AltStore / 全能签等重签安装。不要同时注入旧版同名 dylib。

## 使用

1. 打开 Coda，点击右侧的 **ListenBrainz 悬浮球**；如果关闭了悬浮球，在 Coda 前台任意位置 **三指长按约 0.8 秒**进入设置页。
2. 粘贴 ListenBrainz User Token（`listenbrainz.org/settings` 的 User token 一栏），点「校验并保存 Token」。
3. 播放任意平台的歌曲：
   - 日志出现 `检测到曲目` → `▶ 开始播放`，随后出现 `playing_now 成功`；
   - 达到门槛后出现 `达到上报门槛` → `single 成功`。
4. 遇到问题时在「播放状态 → 调试日志」中复制日志，日志会带时间、请求失败 HTTP 状态和返回片段。
5. 查看统计：设置页 →「收听数据 → 收听洞察」，默认显示上次缓存；需要最新数据时点右上角刷新按钮。

## 编译

GitHub Actions（`.github/workflows/build.yml`）在 `macos-15-intel` 运行器上交叉编译 arm64 / 最低 iOS 16.0 的 `CodaListenBrainz.dylib`：

- `src/CodaListenBrainzManager.swift`：运行时管理器、NowPlaying hook、后台播放统计、ListenBrainz API 与重试队列、液体玻璃悬浮球、三指长按；
- `src/CodaListenBrainzSwift.swift`：SwiftUI 设置页、日志页与收听洞察统计页；
- `src/CodaLBInit.s`：纯 Swift 无法直接声明 Mach-O 构造器，由这段汇编把 `_CodaLBInit` 指针写入 `__DATA,__mod_init_func`，新链接器会归并到 `__TEXT,__init_offsets`，dylib 加载时自动启动；
- 链接框架：UIKit、SwiftUI、Foundation、MediaPlayer、QuartzCore、CoreGraphics、CryptoKit。

Actions 只构建并上传 `CodaListenBrainz.dylib`，不打包 IPA；`inject/` 下的注入脚本仅作为可选工具保留。

本地改代码后推送到 `main` 即可触发构建，也可在 Actions 页面手动 `workflow_dispatch`。

## 目录结构

```text
CodaListenBrainzTweak/
├─ src/
│  ├─ CodaListenBrainzManager.swift   # 管理器 / NowPlaying / 悬浮球 / 三指长按
│  ├─ CodaListenBrainzSwift.swift     # SwiftUI 设置页 / 日志 / 收听洞察
│  └─ CodaLBInit.s                    # Mach-O 加载入口 stub
├─ inject/inject_lb.py                # 可选的 IPA 注入脚本（依赖 lief）
├─ .github/workflows/build.yml        # GitHub Actions 构建 dylib
├─ dist/CodaListenBrainz.dylib        # 本地构建产物（不随仓库分发）
└─ README.md
```

## 调试日志

面板日志和 `NSLog`（Console.app 中过滤 `[CodaLB]`）会记录：

- 插件加载、Token 校验成功/失败；
- 检测到的曲目（含前台/后台、rate、进度）、开始/结束播放、已听秒数；
- 标题被歌词行改写时保留的真歌名；
- `playing_now` / `single` 成功或失败、待重试队列变化。

## 兼容性与注意事项

- 仅对可执行文件名为 `CodaIOS` 的 Coda 生效（与 CodaTweak 相同的判断；改包名不影响）。
- 需要 iOS 16 及以上；液体玻璃按钮在 iOS 26 及以上使用系统 `UIGlassEffect`，iOS 16–25 使用自定义模糊与高光模拟。
- Token 保存在 Coda 的 `NSUserDefaults` 中，仅本机使用。
- 自签 IPA 更新 Coda 后需要重新注入；dylib 只链接公开系统框架、不依赖 Coda 内部 Swift 符号，对 Coda 版本变化相对稳定；收听洞察读取 Coda 本机封面缓存失败时会自动回退到在线封面源。
- 悬浮球位置会被记住，可拖到屏幕边缘自动吸附。

## 版本记录

| 版本 | 主要变化 |
| --- | --- |
| v2.0.0 | 纯 Swift 重写（移除 Objective-C 与菜单注入）；按 ListenBrainz 统计页重做收听洞察，支持 7 个时间范围、本地缓存优先、歌手/专辑图片；兼容 v1.6.0 旧缓存；悬浮球加大到 64pt 并支持拖拽吸边 |
| v1.6.0 | 尝试运行时 hook 音乐库「更多」菜单（实测菜单项未出现，v2.0.0 已移除） |
| v1.5.1 | 设置页、收听洞察、日志页与悬浮球适配系统深浅色 |
| v1.5.0 | 液体玻璃悬浮球；收听洞察支持 7 个时间范围与全量分页拉取 |
| v1.4.0 | 设置页改用 SwiftUI；入口改为三指长按；新增收听洞察（默认缓存、手动刷新） |
| v1.3.0 | 悬浮球改为 ListenBrainz 图标 |
| v1.2.0 | 设置页入口与悬浮球开关 |
| v1.1.0 | 后台播放支持 |
| v1.0.0 | 首个版本：前台播放上报 |