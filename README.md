# CodaListenBrainzTweak

给 iPhone 版 [Coda](https://github.com/91vrvd/Coda) 用的 **ListenBrainz 播放上报动态库（dylib）**。把 `CodaListenBrainz.dylib` 注入自签 IPA 即可使用，不需要越狱，也不依赖 Coda 的 JS 插件系统；注入方式与 [meizijiu-18/CodaTweak](https://github.com/meizijiu-18/CodaTweak) 相同。

v2.0.0 起项目为 **纯 Swift 实现**：自动上报播放记录、SwiftUI 设置页、可拖拽的旋转唱片悬浮球，以及按 ListenBrainz 统计页风格重做的「收听洞察」页面；v2.0.1 完成正确性、数据安全、性能与构建验证优化；v2.1.0 将悬浮球改为可切换黑胶唱片/磨砂玻璃材质的旋转唱片；v2.1.2 修复播放时唱片旋转、将尺寸调回 64pt、参考半透明光泽唱片重绘纹理，并为缺失封面补充 ListenBrainz 元数据/封面查询及专辑名+歌手文字占位；v2.1.3 做了一轮正确性与工程修复：账号数据隔离、上报与待重试队列可靠性、调试日志开关、统计分页与封面缓存，并加强构建/注入脚本的校验；v2.2.0 将收听数据拆为对应 ListenBrainz 网页 Dashboard 的 Listens / Stats / Taste / Playlists / Created for You 五页，Listens 支持 Love/Hate 标记，并优化悬浮黑胶唱片质感；v2.2.1 修复 Taste 元数据、悬浮球封面重试与拖动手势；v2.2.2 优化封面获取速度与准确率（在线源并行竞速、尺寸分档、映射缓存、release-group 兜底、iTunes 专辑校验、列表并发限制、切歌封面交叉淡化）；v2.2.3 全面适配深色模式（设置页图标瓷砖、图表色板、热力图、悬浮球磨砂玻璃与外观切换实时跟随）；v2.2.4 歌单详情页新增分享（文字一键复制 / 带封面的长图分享）；v2.2.5 悬浮球改造成旋转的唱片（70pt，黑胶 / 封面主色透明玻璃两种盘面，7 秒/圈）；v2.2.6 盘面改用程序生成的沟槽纹理图片（无烘焙高光，高光仍由代码固定光源绘制）；v2.2.7 专辑封面占比放大到 60%、高光改为对准圆心向外发散的扇形、去掉中心镂空圆点；v2.2.8 唱片尺寸缩小到 60pt 并去掉右下角状态圆点；v2.2.9 修复 rate=0 / NowPlaying 进度长时间不刷新时确认迟到导致漏报（进度推进判定 + 迟到补计，seek 不误计），调试日志新增导出为 .txt 保存到「文件」；v2.3.0 悬浮唱片新增拖动快捷控制：拖动时显示上一曲 / 下一曲 / 播放暂停三个玻璃按钮，拖到按钮上松开触发（运行时解析 Coda PlayerService 符号并校验，解析不到只记日志不触发），设置页可关闭；v2.3.1 快捷按钮改用 iOS 26 液态玻璃（旧系统回退毛玻璃）、缩小到 38pt、图标换 ⏪⏯⏩ 双三角风格，拖动唱片超过约 150pt 时按钮自动隐藏、拖回重新出现；v2.3.2 进入 Coda 正在播放页时唱片从屏幕边缘滑出隐藏、退出滑回（读取 PlayerService.showNowPlaying，解析不到不隐藏），设置页账号区改用 ListenBrainz 官方图标、「收听数据」分区改名 ListenBrainz 且五入口标题只保留英文（中文简介保留），打开插件设置页不再隐藏唱片（仅关闭悬浮球显示开关才隐藏）；v2.3.3 代码复盘第一批+第二批修复：唱片旋转与上报确认解耦（前台切歌立即转、显式暂停立即停、快捷播放/暂停乐观更新、状态翻转记日志）、暂停后拖进度不再误补计已听时长、Stats 分页游标与 Listens 末页判定修正、同账号轮换 Token 不再清空离线队列、Love/Hate 连点串行化、歌单长图离主线程渲染、封面下载与取消检查、数值钳制防崩溃、Keychain 更新优先、日志加日期与落盘节流、剪贴板仅本地、构建固定 Xcode 16 并启用 verify --strict。

## 功能特性

### 播放上报

- 通过 `MPNowPlayingInfoCenter` 监听 Coda 当前播放的所有音源（网易云、QQ、汽水等均可），无需按平台适配。
- 开始真实播放时发送 `playing_now`（可关闭）。
- 达到门槛 `min(曲长 × 百分比, 240 秒)` 时提交一条 `single` 收听记录，默认门槛 50%，可在设置页用滑杆调整为 1–100%。
- 兼容锁屏歌词改写 `MPMediaItemPropertyTitle` 的情况：缓存切歌时的真歌名/歌手/专辑，歌词行变化不会误判切歌。
- 防冷启动残留：前台冷启动时只有看到 `elapsedPlaybackTime` 真正前进后才认为开始播放。
- 后台播放支持：应用在后台时若 NowPlaying 的 `rate > 0`，即使进度暂未推进也判定为正在播放；已听时长按墙钟累计，后台切歌、暂停、清空都能正确提交。
- 离线或可重试失败（网络错误、408、429、5xx）的单条记录进入待重试队列（最多 80 条），联网、重启、回到前台或登录成功时自动重试；重试失败采用 60 秒→最长 600 秒指数退避，4xx 永久拒绝的记录会丢弃并继续后续记录，不再阻塞队列。
- 切换 ListenBrainz 账号或清除 Token 时自动清空原账号的待重试队列。

### 入口与悬浮球

- **旋转唱片悬浮球**：60pt 唱片盘面占满控件，中心圆形唱片标（约盘面直径 60%）显示当前曲目封面并随盘面一起旋转（优先 Coda 本机缓存，缺图时通过 ListenBrainz 元数据查询/Cover Art Archive 补全，再回退 iTunes 搜索）；无封面时显示默认音符唱片标签。播放时持续旋转，暂停或停止时停在当前角度，从后台/设置页恢复后会自动续转。
- **盘面材质可切换**（设置页 → 悬浮球 → 外圈材质）：**黑胶唱片**（近黑盘面、密集细沟槽、轨道分隔环、固定光源斜向光泽带）或 **透明玻璃唱片**（半透明彩胶盘面，tint 取当前封面主色并在切歌时平滑过渡，能透出下层界面，细沟槽与边缘透光）。播放时 7 秒/圈匀速旋转，暂停停转保持角度，减少动态效果时不旋转。
- 支持自由拖动、松手吸边和位置记忆，可在设置页关闭。
- **拖动快捷控制**（默认开，设置页 → 悬浮球可关）：拖动唱片时在起始位置周围淡入三个 38pt 圆形液态玻璃按钮（iOS 26+ 系统 Liquid Glass，旧系统回退毛玻璃）——上方下一曲 ⏩、下方上一曲 ⏪、朝向屏幕内侧播放/暂停 ⏯（靠左缘时镜像）。把唱片拖离起始位置超过约 150pt 时按钮自动淡出（拖回约 130pt 内重新出现），此时松开按普通落位吸边。把唱片拖到按钮上（按钮高亮放大 + 触感）松开即触发对应动作，唱片动画回到原位；未拖到按钮上松开照常吸边并记忆位置。控制通过运行时解析主程序符号表中的 `CodaCore.PlayerService` 实现（段校验 + 单例类型元数据校验，Swift self-in-x20 跳板调用），无硬编码地址回退：解析/校验失败时按钮照常显示、松开只在调试日志提示不可用，不会误触发或崩溃。
- **三指长按**：在 Coda 前台任意位置三指长按约 0.8 秒打开 ListenBrainz 设置页。悬浮球关闭时也能用这个方式进入。
- 不再向 Coda 设置页导航栏或音乐库「更多」菜单注入入口，避免与 Coda 原生按钮冲突（v1.6.0 的菜单 hook 实测无效，已在 v2.0.0 移除）。

### SwiftUI 设置页

- 粘贴 ListenBrainz User Token 并在线校验保存，显示当前登录用户名；Token 优先保存在系统 Keychain，失败时回退 UserDefaults，可一键「清除 Token / 退出账号」。
- 开关自动上报、`playing_now`、调试日志、显示悬浮球。
- 悬浮球盘面材质在「黑胶唱片 / 透明玻璃」之间切换。
- 滑杆调整上报门槛百分比，拖动中只更新预览，松手才提交并记录日志。
- 查看当前播放、已听秒数、门槛与最近错误；状态区独立刷新，不再每秒重绘整个设置页。
- 查看、复制、清空最近 300 条调试日志（同时写入 `NSLog`，前缀 `[CodaLB]`）。
- 全部页面跟随系统浅色/深色外观。

### 收听数据（Dashboard 五页）

入口：设置页 →「收听数据」，拆为对应 ListenBrainz 网页 Dashboard 的五页：

- **收听记录 Listens**：正在播放 + 最近收听列表（分页加载），每首可标记 **Love / Hate**（再次点击取消）；进入时回显已有标记，乐观更新、失败回滚。标记走官方 feedback API（`recording_mbid` 或 `recording_msid` 均可；两者都没有时先用 metadata lookup 解析 MBID，解析不到会明确提示）。需要 Token 才能标记。
- **收听洞察 Stats**：原统计页（见下）。
- **品味 Taste**：Loved / Hated 分段列表（只展示）。
- **歌单 Playlists**：我的歌单列表与曲目详情（只展示；带 Token 时含私有歌单）。详情页右上角可分享歌单：文字版（序号/歌名/歌手/专辑，一键复制）或带封面缩略图的品牌深色长图（保存到相册——需宿主声明相册权限——或系统分享；超过 80 首的歌单长图展示前 80 首，文字版包含全部）。
- **为你制作 Created for You**：ListenBrainz 生成的歌单（如 Weekly Exploration）列表与曲目详情（只展示）。

未配置账号时各页显示空状态；切换/退出账号后旧账号数据不会串入新页面。

### 收听洞察（ListenBrainz 统计）

入口：设置页 →「收听数据 → 收听洞察 Stats」。支持 **本周 / 本月 / 今年 / 上周 / 上月 / 去年 / 全部** 七个时间范围（对应 ListenBrainz 的 `this_week`、`this_month`、`this_year`、`last_week`、`last_month`、`last_year`、`all_time`），默认本月。本周/上周按 ListenBrainz 规则以周一为周起点；月度、周度图表使用半开区间，不再多画一天空桶。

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

- **时区口径**：本周/本月/今年等范围边界、Listening Activity 的日期分桶与 Daily Activity 的星期 × 小时分桶，均按**设备当前时区**计算。
- **默认只展示本地缓存**，不自动联网；点击统计页右上角刷新按钮才会重新分页拉取 ListenBrainz 全量记录（最多 100 页 × 1000 条，安全上限 10 万条；超过时页面与缓存会显示截断提示），并在后台线程解析 JSON、重算所有范围。
- 统计接口遇到 401/403 时会自动回退匿名请求重试；最近收听列表也会使用本地缓存或在线封面。
- 各范围统计缓存在 `Library/Caches/CodaListenBrainz/stats-v2-<用户名>-<range>.json`，并自动兼容读取 v1.6.0 旧缓存做展示。
- 封面优先读取 Coda 本机缓存：`Application Support/.../playback-history.json`、`ListeningLog/*.json` 中的专辑封面 URL，再按 Coda ImageCache 的 MD5 文件名规则到 `Library/Caches/<bundle>/images/` 取图；Coda 中没有时先按已有 `release_mbid` 取 Cover Art Archive，缺 MBID 时通过 ListenBrainz `/1/metadata/lookup/` 按歌手/曲目/专辑解析 `release_mbid` 再取封面，仍失败才回退 iTunes Search。Album Collage 等拼贴位仍无封面时显示专辑名和歌手文字。图片缓存到插件自己的 `Library/Caches/CodaListenBrainz/artwork/`（相同请求合并、失败负缓存 10 分钟、自动清理 30 天前或超过 400 个的旧文件，本地封面索引支持刷新）。

## 下载

前往 [Releases](https://github.com/AKIRACW/CodaListenBrainzTweak/releases/latest) 下载最新版 `CodaListenBrainz.dylib`（当前 v2.2.4，arm64，最低 iOS 16.0）。

v2.2.4 的 `CodaListenBrainz.dylib` 大小为 2,804,520 字节，SHA-256 为 `de904ec20168cef42764fecabf86b37b1cdd5f3b6416b6e0bd4be7013edd24e4`（Release 页面同时附 `CodaListenBrainz.dylib.sha256` 校验文件）。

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

- `src/CodaListenBrainzManager.swift`：运行时管理器、NowPlaying hook、后台播放统计、ListenBrainz API 与重试队列、旋转黑胶/透明玻璃唱片悬浮球、三指长按；
- `src/CodaListenBrainzSwift.swift`：SwiftUI 设置页、日志页与收听洞察统计页；
- `src/CodaLBInit.s`：纯 Swift 无法直接声明 Mach-O 构造器，由这段汇编把 `_CodaLBInit` 指针写入 `__DATA,__mod_init_func`，新链接器会归并到 `__TEXT,__init_offsets`，dylib 加载时自动启动；
- `scripts/verify_dylib.py`：构建后解析 Mach-O，自动校验 `__TEXT,__init_offsets`（或 `__DATA,__mod_init_func`）确实指向 `_CodaLBInit`，并生成 SHA-256；
- 链接框架：UIKit、SwiftUI、Foundation、MediaPlayer、QuartzCore、CoreGraphics、CryptoKit、Security。

Actions 只构建并上传 `CodaListenBrainz.dylib` 与 `.sha256` 校验文件，不打包 IPA；`inject/` 下的注入脚本仅作为可选工具保留。仅修改 `README.md`、`dist/**` 或 `.gitignore` 不会触发构建。

本地改代码后推送到 `main` 即可触发构建，也可在 Actions 页面手动 `workflow_dispatch`。

## 目录结构

```text
CodaListenBrainzTweak/
├─ src/
│  ├─ CodaListenBrainzManager.swift   # 管理器 / NowPlaying / 悬浮球 / 三指长按
│  ├─ CodaListenBrainzSwift.swift     # SwiftUI 设置页 / 日志 / 收听洞察
│  └─ CodaLBInit.s                    # Mach-O 加载入口 stub
├─ inject/inject_lb.py                # 可选的 IPA 注入脚本（依赖 lief）
├─ scripts/verify_dylib.py            # 校验 dylib 构造入口并生成 SHA-256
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
- 需要 iOS 16 及以上；透明玻璃唱片为自定义半透明 tint 盘面绘制（封面主色采样），不依赖毛玻璃模糊。
- Token 优先保存在系统 Keychain，失败时回退 Coda 的 `NSUserDefaults`，仅本机使用；设置页可一键清除 Token 与旧账号待重试队列。
- 自签 IPA 更新 Coda 后需要重新注入；dylib 只链接公开系统框架、不依赖 Coda 内部 Swift 符号，对 Coda 版本变化相对稳定；收听洞察读取 Coda 本机封面缓存失败时会自动回退到在线封面源。
- 悬浮球位置会被记住，可拖到屏幕边缘自动吸附。

## 版本记录

| 版本 | 主要变化 |
| --- | --- |
| v2.3.3 | 复盘修复版（测试版，未发 Release）：旋转判定与上报确认解耦、rate 跳变立即生效、快捷控制乐观更新+主动采样、seek/恢复假阳性收紧、动画冻结自检、状态翻转日志；锚点补计防误报（明确暂停后拖进度不补计，rate 恒 0 陈旧跳变补计保留）；Stats 分页 max_ts 游标修正与条目 id 唯一化、Listens 末页用原始条数判定；同账号轮换 Token 不清离线队列；advanceToNext 符号候选唯一性校验；Love/Hate 连点串行化；歌单长图离主线程渲染；封面 View 取消检查与下载去逐字节拼接；网络数值钳制、热力图重复键防护；Keychain SecItemUpdate 优先并检查结果；Token 校验失败保留输入；日志加日期、落盘节流、导出文件名加秒，复制改仅本地剪贴板；verify_dylib --strict、workflow 固定 Xcode 16 + py_compile + artifact 名带 commit |
| v2.3.2 | 进入 Coda「正在播放」页唱片向最近边缘滑出隐藏、退出滑回原位（前台 tick 读取 PlayerService.showNowPlaying getter，符号/实例校验失败降级为不隐藏并记日志，拖动中进入会收起快捷按钮，不改位置记忆）；设置页账号区改用 ListenBrainz 官方图标（listenbrainz.org favicon，120px 量化内嵌约 0.9KB，白瓷砖深浅色可读，官方标识仅用于标识服务）；「收听数据」分区标题改 ListenBrainz，五入口标题去掉中文只留英文、中文简介保留；打开插件设置页不再隐藏唱片，仅关闭「显示悬浮球」开关才隐藏（与正在播放隐藏叠加正确） |
| v2.3.1 | 拖动快捷按钮改用 iOS 26 系统液态玻璃（UIGlassEffect 运行时动态创建，旧系统回退 systemMaterial 毛玻璃）、尺寸 46→38pt（命中半径保持手感）、图标换 ⏪⏯⏩ 双三角风格；拖动唱片距起始位置超过 150pt 时按钮淡出隐藏、拖回 130pt 内重新淡入（滞回防闪烁），隐藏时松开照常吸边 |
| v2.3.0 | 悬浮唱片拖动快捷控制：拖动时显示上一曲/下一曲/播放暂停三按钮，拖上松开触发并回原位，未命中照常吸边；运行时解析 Coda PlayerService 符号（段+元数据校验，无硬编码回退，失败只记日志）；设置页新增「拖动快捷控制」开关（默认开） |
| v2.2.9 | 修复 rate=0 且 NowPlaying 进度长时间冻结时开始判定迟到、已听少计导致漏报：进度推进即判定播放，迟到确认按首次检测墙钟对账补计（seek 跳过不计），补计达门槛立即提交；调试日志新增导出按钮，生成带版本/时间头的 .txt 经系统分享保存到「文件」 |
| v2.2.8 | 悬浮唱片尺寸 70→60pt（内部比例不变，拖动吸边/位置记忆按新尺寸 clamp）；去掉唱片右下角状态圆点（状态仍可在设置页查看，未填 Token 时唱片仍半透明提示） |
| v2.2.7 | 专辑封面唱片标占比 44%→60%（纹理中心挖空同步放大至半径 58.5%，封面压住接缝）；高光改为代码绘制的圆心发散扇形（两片对角扇形尖端对准圆心向外发散，右上强左下弱，固定光源不随盘转），替换旧椭圆 gloss/sheen；去掉中心镂空圆点，封面完整显示 |
| v2.2.6 | 盘面纹理图片化：黑胶与透明玻璃盘面改用程序生成的沟槽纹理（420×420 PNG 内嵌 dylib，细密同心沟槽/轨道分隔环/微噪点，中心挖空垫封面标；纹理为本项目程序生成、无第三方素材）；纹理不带方向性高光，高光继续由代码固定光源光泽层绘制（盘转、高光不转）；透明玻璃纹理为白色可染色（沟槽在 alpha 通道），仍按封面主色 tint、切歌平滑过渡、近灰/无封面回退品牌橙；纹理解码失败时回退代码绘制盘面 |
| v2.2.5 | 悬浮球改造成旋转的唱片：尺寸 64→70pt，盘面占满控件、中心圆形封面唱片标（约 44%）随盘旋转；黑胶盘面细沟槽/轨道分隔环/固定光源光泽；原磨砂玻璃升级为透明玻璃彩胶，盘面 tint 取封面主色（饱和度加权色相采样并钳制）切歌平滑过渡、半透明透出下层界面；转速 7 秒/圈，暂停保持角度、恢复续转，减少动态效果不旋转；状态点移至盘面右下外沿 |
| v2.2.4 | 歌单分享：歌单详情页（Playlists / Created for You 共用）右上角新增分享按钮；文字分享预览「序号. 歌名 - 歌手 - 专辑」逐行文本（标题含歌单名与曲目数，缺歌手/专辑时省略该段）并一键复制到剪贴板；图片分享生成深蓝品牌长图（歌单名、曲目数/日期/作者、每行序号+封面+歌名/歌手/专辑、底部署名），封面经现有封面链预加载、失败占位不阻塞，预览可缩放，可系统分享，宿主声明相册权限时可直接保存到相册（未声明则不显示保存按钮、只走系统分享，避免无权限声明请求导致宿主崩溃）；长图上限 80 首并注明，文字分享始终包含全部曲目 |
| v2.2.3 | 深色模式全面适配：设置页收听数据入口与账号标志瓷砖改深色表面+品牌橙图标（修复深色下白瓷砖刺眼、白图标不可见，标志深色变体提亮）；Stats 图表色板（柱状/堆叠面积/环形/徽章）深色提亮、选中胶囊与更新按钮改深紫底保白字对比度、热力图低值格深色提高不透明度下限、橙色横幅深色加强、封面占位加动态描边、空账号页补语义背景；悬浮球磨砂玻璃环纹/高光按外观适配（浅色改深色描边），自定义绘制视图与 CGColor 描边在系统外观切换时重绘/重解析；设置页 sheet 背景改语义色、无强制外观，已打开页面实时跟随深浅切换 |
| v2.2.2 | 封面优化：在线封面链改为 ListenBrainz/Cover Art Archive 与 iTunes 并行竞速（先到者胜、取消另一路，负缓存仅在双路失败时写入）；悬浮球取小图（CAA front-250 / iTunes 300×300）、数据页面保持高清，缓存键区分尺寸档位；metadata lookup 结果持久化缓存（上限 2000 条/180 天）跳过重复查询；lookup 带 release 元数据，CAA 增加 release-group 兜底；iTunes 结果增加专辑名相似度校验防同歌手串图；列表封面并发限制为 4 且悬浮球请求优先；本机封面索引启动预热；切歌保留上一首封面交叉淡化（约 0.25s，超时或重试耗尽切回默认唱片标，尊重减少动态效果） |
| v2.2.1 | 真机反馈修复：Taste 请求补 `metadata=true` 并批量解析缺失元数据（歌名/歌手/专辑/封面不再显示 Recording MBID 占位）；悬浮球封面优先使用 NowPlaying artwork、失败退避重试且不被负缓存毒化、回前台/关设置页补查；修复悬浮球能点击不能拖动（pan shouldBegin 距离门导致识别器整触失败、装饰子视图拦截触摸），拖动与点击按距离区分，tick 看门狗自愈手势/窗口层级 |
| v2.2.0 | 收听数据拆为 Dashboard 五页（Listens / Stats / Taste / Playlists / Created for You）；Listens 支持 Love/Hate 标记（feedback API，mbid/msid 均可、无标识时 metadata lookup 解析）；Taste/歌单/为你制作只读展示；悬浮黑胶质感优化（更细密沟槽、固定光源斜向高光、边缘透光、投影加强，磨砂玻璃同步提升） |
| v2.1.3 | 正确性与工程修复：账号隔离（统计缓存、待重试队列等按账号隔离，切换/退出账号不串数据）；上报正确性与待重试队列可靠性修复；调试日志开关真正控制日志记录；收听洞察统计分页与封面缓存修复，统计时间口径统一按设备时区；构建校验加强（`verify_dylib.py` 增加 CPU 类型、最低 iOS 版本、install name、链接库与符号定义校验，`inject_lb.py` 原子输出并校验架构/最低版本、保留符号链接与权限，workflow 固定 action SHA 并收紧权限） |
| v2.1.2 | 修复播放时唱片不旋转（改用 `UIView.transform` 并补回被系统/窗口隐藏丢弃的动画）；悬浮球调回 64pt；参考半透明光泽唱片重绘黑胶/磨砂玻璃纹理与高光；收听洞察封面缺失时通过 ListenBrainz metadata lookup + Cover Art Archive 补全，仍无封面时在 Album Collage 显示专辑名与歌手 |
| v2.1.1 | 修复通过下滑手势关闭 ListenBrainz 设置页后悬浮球不重新显示的问题：强引用设置页控制器、监听自适应弹窗下滑关闭回调并增强关闭状态检测 |
| v2.1.0 | 悬浮球改为可旋转唱片：黑胶/磨砂玻璃两种外圈材质、中间显示当前专辑封面、播放时旋转暂停时停止；尺寸加大到 76pt，保留拖拽吸边与状态点；设置页新增外圈材质切换 |
| v2.0.1 | 正确性/数据安全：自然周（周一起始）、图表区间修正、全量分页至 10 万条并提示截断、4xx 永久失败不阻塞重试队列、重试指数退避、Keychain 存 Token、清除 Token/退出账号、401/403 匿名回退、切换账号清队列；性能/体验：后台线程解析与聚合、封面请求合并与缓存清理、本地封面前台刷新、最近收听封面、设置页状态区独立刷新与滑杆松手提交；工程：Mach-O 构造入口自动校验、SHA-256 产物、workflow 路径忽略与废弃 API 清理 |
| v2.0.0 | 纯 Swift 重写（移除 Objective-C 与菜单注入）；按 ListenBrainz 统计页重做收听洞察，支持 7 个时间范围、本地缓存优先、歌手/专辑图片；兼容 v1.6.0 旧缓存；悬浮球加大到 64pt 并支持拖拽吸边 |
| v1.6.0 | 尝试运行时 hook 音乐库「更多」菜单（实测菜单项未出现，v2.0.0 已移除） |
| v1.5.1 | 设置页、收听洞察、日志页与悬浮球适配系统深浅色 |
| v1.5.0 | 液体玻璃悬浮球；收听洞察支持 7 个时间范围与全量分页拉取 |
| v1.4.0 | 设置页改用 SwiftUI；入口改为三指长按；新增收听洞察（默认缓存、手动刷新） |
| v1.3.0 | 悬浮球改为 ListenBrainz 图标 |
| v1.2.0 | 设置页入口与悬浮球开关 |
| v1.1.0 | 后台播放支持 |
| v1.0.0 | 首个版本：前台播放上报 |