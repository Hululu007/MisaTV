# 开发约定与实现记录

面向改代码的人。用户向的功能说明、下载与免责声明在根目录 [README](../README.md)。

## 架构一句话

`AppState : ChangeNotifier` + `InheritedNotifier` 管全部状态，`shared_preferences` 管全部持久化，
不引入状态管理框架、路由框架与数据库。页面全部是 `StatefulWidget` / `StatelessWidget`，
跨页面取状态一律 `AppScope.of(context)`。

跨平台能力统一拆成三件套：`foo.dart` 做条件导出
（`export 'foo_io.dart' if (dart.library.js_interop) 'foo_web.dart';`），
`foo_io.dart` 是桌面 / 移动实现，`foo_web.dart` 是 Web 桩。新增涉及 `dart:io` 的能力时照此办理。

## 请求链路

```text
AppState ──> SourceService ──> CmsSource        (type 0 / 1 / 4，MovieParser 解析 XML / JSON)
                          ├──> JsSpiderService   (type 3, .js → QuickJS isolate)
                          ├──> NodeCatVodService (.js.md5 → Node 子进程 + NDJSON)
                          ├──> PySpiderService   (type 3, .py → 桌面外置 / Android Chaquopy)
                          ├──> JarSpiderService  (type 3, jar → 桌面 JVM / Android DexClassLoader)
                          └──> KazumiSource      (type 5, 规则源)
```

播放链路：`SourceService.resolvePlay` → `play_result_parser` 归一化 → `AppState.preparePlay`
（判断是否需要中继）→ `LocalRelay` 生成 `http://127.0.0.1:<port>/play?...` → fvp 播放。

直播回看：`LiveChannel` 的 `catchupType` / `catchupSource` 由 `live_parser` 解析，
`services/live/catchup.dart` 负责生成 `append` / `shift` / `xc` / `flussonic` 回看地址；
节目单来自 `EpgService.loadProgramsFor`（只保留最近 7 天到未来 1 天），
回看走 `openRawPlayback` 的临时会话（不写观看历史、不参与自动换源）。

## TVBus（Go P2P 直播）

只在 Android 生效。直播源的 `lives[].core` 里通常带 `so` / `auth` / `resp` /
`name` / `pass` / `broker` / `domain` / `option`，频道地址以 `tvbus://` 开头。

```text
LivePlayerPage 发现 tvbus://
  → TvBusService 下载 core.so 到 <support>/tvbus/<md5>.so（校验 ELF64 + AArch64）
  → Kotlin TvBusPlugin 用 com.tvbus.engine.TVCore System.load 并启动
  → core.resp 非空时 auth 指向本机 /tvbus；否则用 core.auth
  → 引擎 onPrepared 返回本地 HLS → 交给 video_player/fvp
```

关键约束：

1. **没有“通用 Go 运行时 APK”**。`core.so` 是每个直播源自己的 Go 引擎，
   内容/协议都可能不同；FongMi/TV 也是按源下载 `.so`，主 APK 只带很薄的
   Java 包装（`TVCore` / `Listener`）。因此 `assets/jvm` 里的 `GoProxy` 影子
   类与这里无关，不要混用。
2. **JNI 名字不能改**。Go `.so` 按 `Java_com_tvbus_engine_TVCore_*` 查找
   类和方法；`proguard-rules.pro` 已 keep `com.tvbus.engine.**` 与 native
   方法。改包名/类名/方法签名都会 `UnsatisfiedLinkError`。
3. **只支持 arm64**。APK 本身只发 64 位；引擎不是 ELF64 + AArch64 时直接报错。
   下载后 Kotlin 侧 `Os.chmod 0444`，满足 Android 14 对动态加载文件只读的要求。
4. **引擎生命周期跟页面走**。直播页销毁 / 切走 tvbus 频道时 `stop()`，应用退出
   `shutdown()` 调 `quit()`。Go 引擎起的是本机 HLS 服务，进程内不可强杀；
   和 Python 一样，不要假设能像桌面外部进程那样回收。
5. **core.resp 可能含鉴权信息**。`/tvbus` 只监听 127.0.0.1，仍属于本机可访问
   路由；不要在外部播放器 URL 或日志里暴露它。
6. **core.pkg / core.sign 用局部 Hook**。`TvBusPlugin` 只把一个
   `ContextWrapper` 交给 `TVCore`，在它上面伪造 `getPackageManager()` /
   `getPackageName()`，且只在引擎 `init()` 期间生效；不要改成全局替换
   Application，否则会污染 Flutter 自己的包名查询。Hook 实现来自
   `app/libs/hook-release.aar`（FongMi/TV，GPL-3.0，约 5KB）。

## 本地中继

单例 `LocalRelay`，首选 `127.0.0.1:9978`，被占用时换临时端口（生成的中继地址都带真实端口）。

| 路由 | 作用 |
| --- | --- |
| `/play` | 注入 UA / Referer / Cookie，HLS 清单与分片递归改写，可选 m3u8 去广告 |
| `/file` `/pkg` | 中继应用数据目录内的本地文件（本地包源、字幕、封面） |
| `/img` | 图片兜底中继，补豆瓣要求的 `Referer` |
| `/bt/<infohash>/<index>` | 磁力 Range 取流 + piece 门控（512KB 一片） |
| `/ext/<token>/<index>` | 第三方播放器选集：按需解析后 302 到真实播放地址 |
| `/proxy` `/proxy/<port>` | 直播代理；壳内路由（如 `do=hmys`）原样转发给常驻取流 JVM |
| `/tvbus` | TVBus Go 引擎的配置：返回当前直播源的 `core.resp`（没有配置时为空串） |

两个必须遵守的约束：

1. **请求头与超长地址要换成短 token**（`hk=` / `p=`）。网盘直链 + Cookie + UA + Referer 全塞进 query
   会超过 FFmpeg 的 `MAX_URL_SIZE`（4096），外部 MPV 直接报「URL too long」；内置 fvp 走 Dart 能忍，
   所以只在外部播放器上暴露。
2. **加固壳播放必须让 JVM 常驻**（`SpiderHost --hold`）。壳返回的播放地址指向该 JVM 自己的
   `127.0.0.1:<port>`，一次性进程退出后地址立即失效。
3. **网盘 CDN 有跨度限速**：夸克 / UC / 百度直链发 `bytes=0-` 或超大跨度会被压到约 0.1 MB/s。
   `/play` 对这三类地址把 Range 夹到首段 8MB、续段 32MB；这是能起播的前提，不能删。
   如果直链能初始化但持续低速/缓冲（实测单连接只有 1~2 MB/s），播放页的
   `DriveSlowSwitchPolicy` 会在 8 秒宽限期后采样，连续 4 个样本中至少 3 个 buffering
   且 3 个低于 2.5 MB/s 时，切到壳内 `/chunk` 取流，并从当前进度续播。

## 独立播放器窗口

设置 → 播放 → 「内置播放器独立窗口」打开后，点播 / 直播不在主界面里压路由，而是用
`desktop_multi_window` 另起一个窗口播放，主界面保持原样可见。**沉浸观影模式下强制不生效**：
判定只看 `PlayerSettings.effectivePopOutPlayer`（`popOutPlayer && !immersiveMode`），
设置本身保留，退出沉浸后自动恢复。

| 环节 | 实现 |
| --- | --- |
| 判定 | `ui/open_player.dart` 的 `shouldUseStandalonePlayer`：Windows + `effectivePopOutPlayer`；窗口创建失败回落到内嵌播放器，不能点了没反应 |
| 传参 | `services/player/player_window_session.dart` 把详情 / 线路 / 选集 / 首播地址序列化成一个 JSON 文件，文件路径作为窗口 `arguments`（`misa-player:` 前缀） |
| 子窗口启动 | `main.dart` 先按 `multi_window <id> <arg>` 入口参数分流；`player_window_io.dart` 重建一套 AppState / 服务 / 中继（9978 被主窗口占用时换临时端口）后只渲染播放器页 |
| 原生 | `windows/runner/flutter_window.cpp` 在 `DesktopMultiWindowSetWindowCreatedCallback` 里给子引擎注册插件，缺这步子窗口里 fvp / window_manager 都不可用 |
| 回写 | 子窗口写 shared_preferences 后给主窗口发 `closed` / `search`；主窗口 `AppState.reloadUserDataFromStore` 先让 `PortablePrefsStore` 的缓存失效再重读，否则看到的还是旧进度 |

子窗口和主窗口一样是**无边框**的：播放器页自带顶栏（标题 + 返回 + 画面控制），那一行本来就是
拖拽区（`windowDragArea`），边缘缩放由 `windowFrame` 的 Flutter 边缘层接管，所以不要再给子窗口
挂系统标题栏（会白占一行高度，还多出一套和播放器顶栏重复的按钮）。全屏因此也走主窗口同一套
「`setTitleBarStyle(hidden)` + `setFullScreen` → 退出时 `setAsFrameless`」补丁。

### 竖版视频的窗口形态

独立窗口播放时，播放器页拿到视频分辨率后回调 `fitAppWindowToVideo`（`core/platform/window_service_io.dart`）：
竖版视频（高 > 宽）把窗口按视频比例压成竖版并居中，最小尺寸同步换成 `320 × (320/比例)`；
横版视频再把记住的原尺寸/位置还原。只有**视频分辨率变化**才动手，所以同一段视频里用户自己拖出来的尺寸不会被反复覆盖。
尺寸换算靠 `_workAreaSize()`：`screen_retriever` 的 `visibleSize` 与 `window_manager` 的尺寸接口是同一套逻辑像素，
不要再自己乘除 DPI（多除一次会让窗口缩成巴掌大）。小窗模式也按当前视频的横竖来摆。

### 冒烟测试独立窗口

`flutter build windows --release --dart-define=MISA_TEST_POPOUT=<视频地址或本地 file://>`：
启动 2 秒后自动弹一个独立播放器窗口，用来验证多窗口链路（子引擎插件注册、载荷解析、窗口形态）。
正式构建不带这个 define，`String.fromEnvironment` 取到空串，整段被摇掉，运行时零成本。

## 本地包（ZIP / 目录）的路径改写

`LocalImportService.rewriteLocalPaths` 把订阅里指向包内的相对路径改成 `file://`，
兼容 `./x`、`clan://localhost/<包名>/x`、`assets://`、`pkg://`。

**`ext` 里的 `$` 是分隔符，不是路径字符**。TVBox 生态常见
`"ext": "./config/env.json$闪电"`：脚本自己按 `$` 切开，前半是配置地址、后半是这条
线路的名字（`wanpan.js` 里就是 `const [url, order] = ext.split('$')`）。
`_splitRef` 必须把 `$` 之后的部分当作 `suffix` 保留，否则整串会被当成文件路径
`env.json$闪电` 去找，必然不存在 → 原样退回相对路径 → 脚本请求 404 → 网盘线路全空。

配套的两点：

1. **JS 侧的 `req()` 要能读 `file://`**。脚本拿 ext 后是 `await request(url)`，
   最终走 `__net` → `_handleNet`；curl 不认这个 scheme，所以在 `_handleNet` 里
   先按 `_localFileOf()` 读本地文件（同样要剥掉 `?query` 与 `$suffix`）。
2. **`$` 只在后面确实还有内容时才算分隔符**，避免误伤结尾的单个 `$`。

## WebDAV / 坚果云订阅的凭据（地址内嵌账号密码）

订阅地址常写成 `https://用户名:密码@dav.jianguoyun.com/dav/tvbox/hu/tvbox.json`
（坚果云、Nextcloud、群晖都这么给）。**Dart 的 `HttpClient` 不会把 `Uri.userInfo`
自动转成请求头**，所以只要哪里漏了这一步，服务端就回 401。

实测同一个地址：不带凭据 HTTP 401，带凭据 HTTP 200（正文约 38KB，112 个站点）。

三个必须都带上凭据的入口，改代码时别只修一处：

| 入口 | 位置 | 说明 |
| --- | --- | --- |
| 订阅正文 | `AppHttp._getTextOnce` / `probeText` | 统一走 `AppHttp.authHeadersOf(uri)` |
| jar 下载（桌面） | `JarSpider._downloadJar` | 自建 `HttpClient`，手动 `set('Authorization', …)` |
| jar 下载（Android） | `jar_spider_android.dart` 的 `_download` | 同上 |

两个实现细节：

1. **用户名里的 `%40` 要解码回 `@`**。`Uri.userInfo` 拿到的是编码后的字符串，直接拼
   Basic 串会得到错误凭据。
2. **相对路径解析会继承 userinfo**。`ConfigParser.fixContentPath` 用
   `Uri.resolve` 把 `./custom_spider_cat.jar` 补全成订阅目录下的绝对地址，凭据会
   一起带过来——这正是 jar 下载能成功的前提，别在中间环节把 userinfo 剥掉。

`redactUrl` 本来就只保留 `scheme://host/path`，所以日志与错误提示不会泄露密码。

## 订阅代理规则（`rules[].hosts`）

TVBox 的代理规则：`rules[].hosts` 列出「要由应用代理出去」的域名（支持 `.*workers.dev`
这类正则，非法的正则退回普通包含匹配）。订阅加载时 `AppState._setConfig` 把规则登记到
`services/relay/proxy_rules.dart` 的 `ProxyRules.current`；`AppHttp` 命中后把地址改写成
本机中继 `/proxy?do=proxy&url=…`（额外请求头走 `h=`），由中继带着应用自己的代理设置去取。
中继没起来时规则自动失效，退化为直连。

覆盖范围：所有走 `AppHttp` 的请求（CMS、Dart 侧蜘蛛、封面、字幕接口…）。**不覆盖**
JVM 里的 jar 蜘蛛（自带 OkHttp）与 JS 蜘蛛的 curl 子进程——这两层吃的是系统代理
（`-Dhttp.proxyHost` / 环境变量），桌面端开着全局代理时行为一致。

## 自定义直播 UA（`LiveUaPolicy`）

设置 → 内容与订阅 → 直播源 → **自定义直播 UA**：一个全局默认 UA + 若干「按接口」的例外规则
（`lib/services/live/live_ua_policy.dart`，存 `kniephos.liveUaPolicy`）。规则匹配语义与
`ProxyRules` 一致：普通片段按地址包含匹配，带正则元字符的按正则匹配，非法正则退回包含匹配。
策略挂在静态 `LiveUaPolicy.current` 上（与 `ProxyRules.current` 同一套做法），因为
`LiveService` 与本机中继都要读，但都不持有 AppState。

**优先级（两条链路都要照此实现，不能各写一份）**：

| 环节 | 取 UA 的顺序 |
| --- | --- |
| 取直播单 `LiveService.load` | 命中的接口规则 > 订阅自带 `ua` / `header` > 内置 `hostDefaultUa` > 用户全局默认 > 探测缓存 > `okhttp/3.12.0` |
| 频道流 / 回看 | 命中的接口规则 > 直播单已带的 UA > 用户全局默认 |

三条不能退回的约束：

1. **全局默认 UA 不能盖过 `hostDefaultUa`**。命中的接口规则算「用户点名给这条接口」，
   可以盖；全局默认不算点名。给 `live.ottiptv.cc` 填一个全局 UA 如果把 `qqlive` 换掉，
   列表会直接指向广告流 —— 改动前不可能发生，测试 `live_ua_policy_test.dart` 守着这条。
2. **频道流要按实际取流地址再解一次**（`resolveLiveStreamUa`）。直播单地址与频道流地址
   常常不在同一个 host（CDN 线路），只信列表阶段的结果会漏掉规则命中。
3. **用户的全局默认 UA 不写进 `_hostUa` 探测缓存**。否则清掉设置后，本次会话里该 host
   还会继续用那个 UA。

覆盖范围：普通 TXT / M3U 直播源（列表 + 频道流 + 回看 + 壳经 `/proxy?do=live` 取的直播单）。
**不覆盖**直播蜘蛛（type=3 / 带 `api`）—— 那类源的 UA 由蜘蛛自己决定，应用不替它改。

## 本地直播源的导入语义（`_importLocalLive`）

本地导入 TXT / M3U 以前只有一条路：复制到应用数据目录，作为**一条独立线路**
塞进 `localLives`。多份文件就散成一堆脱离订阅的线路，没法归类。

现在与点播的本地 PY 源（`_importLocalPyFiles`）完全对齐，弹窗二选一：

| 选择 | 写入位置 | 结果 |
| --- | --- | --- |
| 并入已有直播订阅 | `addLivesToProfile` 改写该订阅的 `rawJson` | 成为该订阅里的一条新线路，同 `name+url` 就地合并 |
| 创建新订阅 | `importFromLocalText(jsonEncode({'lives': [...]}))` | 生成一个纯直播订阅，与导入 M3U / TXT 地址同一形态 |

两条必须知道的约束：

1. **并入的线路要按 `addedLiveKeys` 保活**（`mergeAddedLives`）。线上订阅刷新会用远端
   内容覆盖 `rawJson`，不带这层标记用户加的线路就没了。逻辑与点播侧的
   `addedSiteKeys` / `mergeAddedSites` 一一对应，单测在 `live_import_target_test.dart`。
2. **`lives` 与 `live` 两个字段名都要认**。有的订阅只写 `live`；`addLivesToProfile`、
   `_editRawLives`、`mergeAddedLives` 必须用同一套判断，否则会出现「加得进去但删不掉」的割裂。

`localLives` 那条老路径仍然保留（`addLocalLive`），用于不归属任何订阅的临时线路；
新建本地订阅的 `url` 为空，界面不给刷新按钮，`refreshProfile` 也会直接拒绝，
所以它天然不会走保活分支。

## 换台菜单定位（`_ChannelPickerSheet`）

换台菜单打开时要直接停在「当前正在看的那个台」，不能每次都从第一组第一台开始。
三件事必须一起做到，缺一条都会表现为「打开就从头开始」：

1. **默认分组 = 当前频道真正所在的分组**。`initialGroup` 只是打开播放器时用户在
   直播列表里停留的分组，用它会让菜单停在一个不含当前频道的组里。
   `_initialIndex` 先按频道找组，找不到才退回 `initialGroup`，最后才退回第 0 组。
2. **网格按行号粗定位，再精确居中**。频道是懒加载的，目标可能在视口外，所以要先用
   「列数 → 行号 → 偏移」估算 `jumpTo`，下一帧目标项建出来后再 `Scrollable.ensureVisible`
   居中；重试时会连粗定位一起重来（弹层入场期间控制器可能还没接上）。
3. **列数换算必须与 Flutter 一致**：`ceil(网格宽度 / (maxCrossAxisExtent + crossAxisSpacing))`。
   少加列间距会让列数偏大、行号偏小，于是定位跑到当前频道的上一档去
   （`lib/services/live/channel_grid.dart`，单测 `live_channel_grid_test.dart` 守着）。

另外两条容易踩的坑：

- **不要给「当前分组」那一行挂 `GlobalKey`**。用户点分组时它会换行，key 跟着迁移会冒重复
  key / 元素重挂。分组行高靠第一行实测（`_measureGroupExtent`）加算术定位就够准。
- **切换分组后网格不能保留上一个分组的滚动位置**。新分组里若没有当前频道就回到顶部，
  否则用户看到的是中间某一段，会以为点错了分组。

## 蜘蛛运行时

| 类型 | 实现要点 |
| --- | --- |
| `.js` | QuickJS 在独立 isolate 执行，`req()` 由 curl 子进程提供同步语义；脚本落盘缓存 6 小时，断网回退旧缓存。超时**不能**用 `Isolate.immediate` 强杀（会把原生 runtime 拆掉，之后 native 代码访问已释放内存 → `quickjs_c_bridge.dll` 里 c0000409 闪退），要用 `beforeNextEvent` 等当前原生调用回到事件循环后再终止 |
| `.js.md5` 猫源 | 在订阅入口填写可信的 CatVodOpen / CatPaw 地址。按原始脚本字节核对摘要，通过后启动 Node。Dart 通过标准输入输出发送 NDJSON，宿主在本机回环端口读取 `/config`（404 或 405 时尝试 `/full-config`），再调用各站点的 `/spider/` 接口。桌面端可使用随包或本机安装的 Node，普通 Android 使用 APK 内的 ARM64 Node，TV 版不包含该运行时。摘要仅用于检查文件一致性，无法证明来源可信 |
| `.py` | Windows / macOS 发布包内置 Python 3.11 与 requests/lxml 等依赖。Android 通过 Chaquopy 内置 CPython，64 位用 3.12，32 位电视用 3.11。各平台共用 `assets/python_runner/runner.py`。 |
| `jar` / DEX | 桌面：随包 JRE 17 + dex2jar，若含 `classes.dex` 先转换，再反射调用 `stubs.jar` 里的 `SpiderRunner`；Android：ART / DexClassLoader，不需要 JRE。dex2jar 对 R8「去掉构造器」的 `NEW` 误译由 `DexJarRepair` 修正 |
| 加固壳 | Windows / macOS：首次用 unidbg ARM 桥解包，缓存到 `jvm_cache/payloads/<jar>/`；之后用 shell-shim（纯 Java 影子 `DexNative`）加载缓存，不再启动模拟器 |

### Android 的 Python 运行时（Chaquopy）

Android 10（API 29）起，targetSdk ≥ 29 的应用不能 `exec()` 应用数据目录里的文件
（Termux 为此长期停在 targetSdk 28），所以 Windows 的「复制内置 python.exe 再
`Process.run`」在 Android 上必然失败。Android 端改为 Chaquopy：

- CPython 与 pip 依赖在构建期打进 APK（`android/app/build.gradle.kts` 的
  `chaquopy` 块），运行时不下载；
- `PythonHostPlugin.kt` 通过 MethodChannel `com.kniephos.kniephos/python` 在应用进程内
  调用 `runner.py` 的 `inproc_*` 入口，信封格式与桌面进程版一致；
- `PyRuntime` 在 Android 上只负责把 `runner.py` / `base/spider.py` 落到
  应用私有目录 `python/android`，`installed()` 恒为 true；
- 默认构建只保留 64 位 ABI，使用 Python 3.12。TV 单独指定 `android-arm` 时只保留
  `armeabi-v7a`，使用 Python 3.11，并禁用全功能变体。两种构建均要求 Android 7.0（API 24）及以上。
- 构建机 Python 主次版本须与目标一致。TV 工作流分开构建，校验 APK 内各原生库的 ABI 和 ELF 头。

进程内模式的两个限制，改代码时不要假设桌面端那套隔离仍然存在：

1. Python 段错误会带崩整个 App（桌面端是独立进程，最多失败一次调用）；
2. 调用超时只能让 Dart 侧先返回，Python 线程本身没有安全的强杀手段。
   `_PyHost` 在 Android 上的实现只是让 Python 丢弃实例并尽量调 `destroy()`。

jar 系蜘蛛**不读 `ext` 里的网盘凭据**，必须由应用主动落盘到固定位置（`.quarkcookie`、prefs 种子、Pizazz、`Cloud-drive.txt`、`TVBox/*.txt`），缺一个就会显示「还没有配置夸克 Cookie」。

## 网盘 / 站点凭据（`driveAccounts`）

五家凭据统一存在 `kniephos.driveAccounts`，`AppState._syncDriveTokens` 把 Cookie 注入
`driveTokens`（provider 名即蜘蛛 `ext` 键名），`SpiderEnv.sync` 再落盘成各蜘蛛家族期望的文件：

| provider | 登录方式 | 落盘通道 | 缺凭据的后果 |
| --- | --- | --- | --- |
| `quark` / `uc` / `baidu` | 网页扫码（WebView2） | 四条通道全写 | 蜘蛛报「还没有配置 XX Cookie」，取不到流 |
| `115` | 手动粘贴 `UID` / `CID` / `SEID` | `.115cookie`、`Wex_115_cookie` 种子、`TVBox/115.txt` | `api.115.com` 判登录失败，播放地址为空 |
| `bili` | 手动粘贴 `SESSDATA` | 仅 `TVBox/bili_cookie.txt`（订阅里 `cookie` 就指向这个中继地址） | **仍可播 360P / 480P**，只是没有高清 / 大会员画质 |

三条容易踩的约束：

1. **`bili` 是可选增强**（`AppState.isOptionalDriveProvider`）。它不能弹登录窗、不能拦播放、
   不能因为 `guest` 标记就被 `_syncDriveTokens` 丢掉 —— 没 Cookie 也能取到低画质 `durl`，
   B 站 CDN 只要求 Referer（中继的 `/play` 已经补了 `https://www.bilibili.com/`）。
2. **`TVBox/*.txt` 解绑时写空文件**，不能删：中继对缺失文件回 404 + 正文「文件不存在」，
   蜘蛛不校验状态码，会把那段中文当 Cookie 拼进请求头，比空 Cookie 更糟。
3. **`115` 与 `quark` / `uc` / `baidu` 一样是硬门槛**：确认访客态后要从 `driveTokens` 里过滤掉，
   否则蜘蛛拿半个会话去取流只回空数据。

## 网盘免登录直链（游客态，默认关）

功能页「网盘免登录直链」开关（`PlayerSettings.driveGuestLinks`，默认关）。开启后，
没绑夸克 / UC 账号、或账号链路解链失败时，改用**游客态**取链：全程不带任何 Cookie，
只读分享、不转存、不写用户网盘。实现：`lib/services/drive/quark_guest.dart` /
`uc_guest.dart`（公共件 `drive_guest.dart`），接线在 `JarSpiderService.resolveGuestDrivePlay`、
中继 `do=pan` 与「推送网盘分享链接」。

| 环节 | 夸克 | UC |
| --- | --- | --- |
| token / detail | `drive-pc.quark.cn`（`pr=ucpro&fr=pc`，浏览器 UA） | `pc-api.uc.cn`（`pr=UCBrowser&fr=pc`，UC 客户端 UA） |
| 直链 | `drive.quark.cn` 的 `share/sharepage/rich_text/preview`（`fr=h5`，Referer/Origin `vt.quark.cn`，`x-clouddrive-st: null`）；失败回退三组 `video/preview` | `file/download?pr=UCBrowser&fr=wechat`（字段 `fids_token`）；失败回退 `fr=pc` 与 `fid_token_list` |
| 播放头 | 游客 UA，**不带 Cookie、不带 Referer** | UC 客户端 UA + `Referer: https://drive.uc.cn/`，**不带 Cookie** |

不能退回的约束：

1. **播放请求头绝不能带账号 Cookie**。中继靠 `playUrl(guest: true)` 打的 `ng=1`
   标记跳过 provider Cookie 注入与播放期 Cookie 会话；`PlayResult.guest` 一路传到
   `AppState.preparePlay`。漏掉任何一环，CDN 直接 403。
2. **游客直链只做兜底**。已绑账号时夸克仍优先走蜘蛛多线程 `/chunk` 代理；
   只有「没绑账号」或「账号解链失败」才试游客。
3. **失败要进会话级负缓存**（`_guestDriveDead`）：游客接口无 SLA，同一份分享参数
   失败一次后再打只会再失败一次。
4. **游客直链限速更狠**（单连接可能只有 100KB/s 级），中继 Range 夹取仍按 host 生效；
   大文件缓冲严重属预期，不是 bug。
5. 游客接口无保障（可能改签名、失效、限频），所以默认关闭、不做自动回退。
   单测：`test/drive_guest_test.dart`（假传输层覆盖 token/detail/直链/回退/护栏）。

## 底部导航与「功能」页

常规外壳（`AppShell`）与沉浸外壳（`ImmersiveShell`，TV 版也走它）共用同一组
底部 / 顶部 Tab，**两处必须同步改**：

```
首页 / 搜索 / 直播 / 追片 / 功能 / 设置
```

| Tab | 说明 |
| --- | --- |
| 追片 | 由原来的「历史」与「收藏」两个 Tab 合并而成，页内用 `LibraryTab` 分两页（见下） |
| 功能 | 一次设置、长期生效、**状态需要一眼看到**的开关。目前是：一起看（Syncplay）、接收设备流转、内容过滤 |

### 为什么要有「功能」页

设置页收纳的是**配置**（订阅、外观、网盘、快捷键），入口深、默认折叠；而内容过滤、
一起看这类功能是日常会用到、且「到底开没开」必须一眼确认的。放进设置第三层折叠里
既不好找，也无法确认状态。所以单独一页，卡片式平铺。

新增同类功能直接往 `FeaturesPage` 的 `ListView` 里加 `_FeatureCard` 即可。

### 追片（历史 + 收藏）

两者本来就是同一件事的两面（看过的 / 想看的），拆成两个 Tab 只是让底部横条多一格。
合并后：

- `lib/ui/widgets/library_tabs.dart` 的 `LibraryTab` 枚举统一两个分页的顺序与文案，
  **两套外壳不要各写一份下标映射**，否则迟早失调；
- 常规版 `LibraryPage` 用自绘分段条 `LibrarySegmentedTabs`（带数量）；
- 沉浸 / TV 版 `ImmersiveLibraryPage` 用可聚焦胶囊，遥控器方向键 + 确定键切页；
- 四个原页面（常规 / 沉浸的 history 与 favorites）都有 `embedded` 参数：作为分页
  嵌入时**不再画自己的大标题**，也**不再加自己的 gutter / contentTop** —— 外层已经
  加过一次，重复会把窄屏内容挤出边界（实测 390px 宽溢出 8~9px）；
- 窄屏（< 720）标题与胶囊分两行，胶囊区可横向滚动；宽屏同一行且胶囊区用
  `Expanded` 兜底，窗口被拖窄也不会溢出。

### 一起看（Syncplay）

**跨网同步，不需要内网穿透。** 走 [Syncplay 协议](https://syncplay.pl/about/protocol/)：
房主与观众连同一个公共服务器、进同一个房间即可。作者不承担服务器成本，
用户也不用装额外软件；代价是依赖社区免费服务器的可用性（没有 SLA）。

为什么放弃局域网实现：

- 局域网只能在同网段用，跨网要穿透，而穿透要么加二进制（cloudflared）、
  要么自建中继（作者能看到用户在看什么，与「无遥测」冲突）；
- 自建的 2 秒轮询没有延迟补偿，容差只能给到 4~8 秒，跨网会更糟。

边界：

| 位置 | 负责 |
| --- | --- |
| `services/party/syncplay_client.dart` | 协议子集：`Hello` / `State` / `Set`，STARTTLS，RTT 与前向延迟 |
| `services/party/watch_party.dart` | 房间生命周期（建房 / 加入 / 退出）、把远端状态翻译成 UI 可用的事件 |
| `ui/widgets/watch_party_panel.dart`（功能页） | 建房、加入、展示房间与对方进度、退出 |
| `ui/pages/player/party_part.dart`（播放器） | **只做跟随**：上报本地进度、收到别人状态时校正 |

几条不能退回的约束：

1. **房间会分发本集播放地址**（`PartyMedia`），观众没有订阅也能直接看。
   没有它这个功能等于废掉：房里没装同样源的人根本没法跟房主看同一部。
   两个必须知道的点：
   - **网盘源照发，不要拦。** 取链要 Cookie，但拿到的是 CDN 签名直链，
     签名在 URL 自己身上，播放阶段通常不再校验账号 Cookie。真正失效的是
     **时效**（几十分钟到几小时）与会话刷新 —— 那是「可能过期」不是
     「一定播不了」。拦掉会把能用的场景一起砍掉；正确做法是发出去 +
     提示「打不开就让房主重新播放一次」。
   - **必须剔除 Cookie / Authorization**（`PartyMedia.sanitizeHeaders`）。
     房间在公网上，把房主登录凭据发出去等于泄露账号。
2. **官方端点强制 STARTTLS。** `syncplay.pl:8995-8999` 在
   `officialSyncPlayEndpoints` 白名单里，只有它们强制加密；自建服务器由用户决定。
   新增官方端点必须同时加进白名单，否则会明文连接。
3. **房间名是唯一凭证。** Syncplay 房间**没有密码**，知道名字就能进。所以用
   `generateRoomName()` 生成 `MisaTV-XXXXXX` 随机码，不要改回可猜的名字
   （`movie` / `test` 这类会让陌生人误入）。
4. **位置上要外推。** 服务端给的是「发送时刻的位置 + 时间戳」，收到时已经过去了
   一个前向延迟，不补会让观众一直比房主慢半拍。`SyncplayClient` 里未暂停时会
   `position + _forwardDelay`，播放器侧因此可以只留 1.5 秒容差（显式操作 400ms），
   而不是旧实现的 4 / 8 秒。
5. **自己的状态要按 `setBy` 过滤掉**，否则服务端广播回来的自己的状态会和自己打架。
6. **关掉播放器不解散房间**：房间生命周期归功能页，`PlayerPage.dispose` 只解绑监听。
7. **地址借道 `Set.file.name`，长度不可控。** Syncplay 协议没有 URL 字段
   （`Chat` 有上限，`State` / `Set` 没有承载任意数据的空间），唯一会被服务器
   原样转发给全房间的自由字符串是 `Set.file.name`，所以把 `PartyMedia`
   base64url 编码进去（`MISAURL1:` 前缀）。超过 `maxEncodedLength`（900）
   就放弃自动分发并提示房主手动发，绝不截断。**这是有意借道，不是协议用法**，
   服务端若限制该字段长度需改用带外传递。
8. **必须由服务层保活上报 `State`。** 实测官方服务器约 13 秒收不到 `State`
   就会把客户端移出房间（TCP 连接还在，房间里已经没有我们了），表现正是
   「进房后很快自动退出」。播放器在播时每 1.5 秒自己上报；没在播（房主只
   建房、观众等房主）时由 `WatchPartyService` 的 2 秒定时器补上，且**不带
   doSeek**，免得把别人拽走。收到服务器下发的「自己 left」事件要直接退出并
   给出原因，不能留一个看起来还在、其实已经死了的房间。

局域网一侧的清理：`PartyRoom` 与 `LanServer` 的 `/party` 端点已删除，
`/ping` 的 `party` 字段固定为 `false`。不要为了「兼容旧版本」把它加回来 ——
那等于留了第二个一起看实现，两边都会腐化。

### 接收设备流转

与播放器里的「流转」方向相反：那个是**推送**（要有正在播的那一集，所以在播放器里），
这里是**接收**（只需要一个局域网端点）。在「功能」页显式开关，默认关闭。

```
FlowReceiver（启动时全局安装，走 appNavigatorKey）
  ← LanServer 的 /flow 端点（常驻）
  ← LanDiscovery 被动应答 probe（只应答，不广播）
```

两个坑：

1. **`LanDiscovery.listenOnly()` 不能顺手起 probeNow 定时器**。那样会把「被动就绪」
   变成应用一启动就每 5 秒往 255.255.255.255 常驻广播，与「本机点流转前不会有任何
   外发流量」直接矛盾。
2. **`stopLanSyncServer()` 必须一并 `lanDiscovery.close()`**。只停 HTTP 不停 UDP 时，
   本机会继续应答别人的 probe 并报出一个已关闭的端口，推送方连过来必然超时。

## 设置页折叠规范

设置页里的**每个父分类都必须可折叠**：一律用 `_Section(collapsible: true, initiallyExpanded: false, summary: ...)`
（这两个参数默认值已是「可折叠 + 默认收起」），标题栏 `trailing` 放数量或当前值，`summary` 放收起时的一行摘要。

新增父分类时照此办理，不要留常驻展开的区块：设置页是长列表，任何一块展开都会把其他分类挤出屏幕。
没有合适摘要时至少保留 `trailing` 的计数 / 状态。**唯一例外是「关于」**（`collapsible: false`）。

四个分页与分页下的父分类（新增设置项请放进最贴近的那一类，别再往大类里追加）：

| 分页 | 父分类 |
| --- | --- |
| 内容与订阅 | 订阅配置 / 站点 / Kazumi 规则 / 直播源 / 导入诊断 |
| 播放与外观 | 外观 / 界面与首页 / 播放行为 / 缓冲与缓存 / 画面与播放器 / 下载与网盘 / 网络 / 字幕与弹幕 / 运行时组件 / 性能 |
| 网盘与数据 | 网盘账户 / WebDAV / 数据（备份、清理、运行日志） |
| 安全与关于 | 隐私与快捷键（老板键） / 关于 |

> 内容过滤**不在设置页**：它是「一次设置、长期生效、状态要一眼可见」的功能，
> 已移到独立的「功能」页（见下面「功能页」一节）。

### 检查更新

启动后 `UpdateGate` 会请求 GitHub 的 `/releases/latest`，只有远端版本高于
`kAppVersion`（`lib/core/app_version.dart`，与 `pubspec.yaml` 的 `version` 保持一致，
有测试守护）才弹窗，三个按钮分别是【下载】（按当前平台精确挑选 Release 资产：安卓全功能版
选 `MisaTV-1.6.0-android-arm64.apk`，TV 按进程架构选 `TV-arm64.apk` 或 `TV32-armeabi-v7a.apk`，Windows 选
`MisaTV-1.6.0-windows-x64.zip`，macOS 选 `MisaTV-1.6.0-macos-arm64.zip`；Linux 仅选择明确标注
Linux 的资产。没有匹配资产就打开发布页，绝不回退下载其他平台的包）、【网盘下载】
（123 云盘固定地址）、【稍后提醒】（什么都不持久化，所以下次启动还会再弹）。安卓下载完成后
按钮变为【安装更新】，通过 `FileProvider` 调起系统安装器；首次安装未知来源应用时会先打开
系统授权页。
仓库没有 release 时会退回 release 列表、再退回 tag，且只认版本形状的 tag（`v0.9.1`）。

要真正触发提示：在 GitHub 上发布一个 tag 高于当前版本的 release（例如 `v0.9.1`）
并填好更新说明即可。调试弹窗可以用
`flutter build windows --release --dart-define=MISA_UPDATE_REPO=microsoft/vscode`
把检查指向别的仓库，不传时用本仓库（常量会被 tree-shake）。

## 窗口行为与平台边界

- Windows 使用自绘无边框标题栏，提供最小化、最大化/还原和关闭；详情页与播放器的最小化按钮只在 Windows 常规模式显示，全屏播放器不显示。
- macOS 保留系统标题栏，不绘制 Flutter 的最小化/最大化/关闭按钮；窗口关闭仍由 `window_manager` 拦截并走统一退出清理。
- 沉浸观影使用独占全屏，退出时还原窗口尺寸与位置；TV 根页面返回只回首页或提示，不伪装成桌面退出。
- 播放器睡眠定时只在 Android 全功能版显示，Windows、macOS 与 TV 均无入口。

## Windows 渲染与内存

Windows 使用 Flutter 3.50.3。旧版在新路由中创建进度条时可能将孤立节点提交给无障碍树，
随后 Windows 查询指针下的控件时可能在 `HitTestSync` 中崩溃。
相关记录见 [Flutter #190357](https://github.com/flutter/flutter/issues/190357)
和 [Flutter #192180](https://github.com/flutter/flutter/issues/192180)。
本地构建前确认 `flutter --version`，并用 `flutter test test/player_windows_semantics_test.dart`
检查进度条出现、显隐、拖动和退场时的语义更新。保留读屏器和键盘所需的控件语义。

Windows 构建使用仓库锁定的 `nativeapi` 0.6 系列。若切换过旧版 SDK 并重新解析过依赖，
请用 Flutter 3.50.3 执行 `flutter pub upgrade hotkey_manager tray_manager nativeapi nativeapi_flutter cnativeapi`，
避免旧版依赖调用 Dart 3.14 已移除的 `Isolate.create`。

`windows/runner/main.cpp` 关闭了 Impeller（`flutter::ImpellerSwitch::Disabled`，回退 Skia）。
Flutter 3.47 在 Windows 默认走 Impeller OpenGLESSDF 后端，本项目的圆角、渐变与光晕界面在该后端下
会保留大量整窗尺寸的离屏缓冲，空载提交内存实测 600MB 以上（峰值约 1.4GB）；回退 Skia 后同一界面
空载约 140MB、详情页约 150MB、播放（含 JVM 取流）约 240MB。

图片解码同时收敛：`imageCache` 上限 48MB / 220 张（`main.dart`），海报 `cacheWidth: 320`、
详情背景 960、收藏与直播台标 200 / 128。首页背景只用一层对角渐变，用 `CustomPainter`
（`AppBackdropPainter`）画在内容之下的同一绘制层，不用溢出视口的 `Stack`。

## TV 精简版（MISA_TV）

同一套 Flutter 工程有全功能版和 TV 版两个变体。TV 版按架构单独构建。

| 变体 | 命令 | applicationId | 界面 |
| --- | --- | --- | --- |
| 全功能 | `flutter build apk --release --flavor full --target-platform android-arm64` | `com.kniephos.kniephos` | 沉浸 + 常规 |
| TV 精简 | `flutter build apk --release --flavor tv --target lib/main_tv.dart --target-platform android-arm64 --dart-define=MISA_TV=true` | `com.kniephos.kniephos.tv` | **只有沉浸** |
| TV 兼容 | `flutter build apk --release --flavor tv --target lib/main_tv.dart --target-platform android-arm --dart-define=MISA_TV=true` | `com.kniephos.kniephos.tv` | 沉浸，禁用 ARM64 TVBus |

全功能版和 TV 版可并存。两种 TV 架构共用包名和签名。TV 工作流从 pubspec 读取版本，
1.7.0 仅保留原 ARM64 资产，后续版本增加 TV32。发布草稿已有某个架构时只补缺少的包。

### TV 首次安装排查

TV 工作流会检查 APK 内原生库、Android 9 签名、ZIP 对齐和最终清单。用
`aapt2 dump badging "$apk" | python3 tool/tv_apk.py badging` 可复查清单。
这些检查不能代替真机安装。请先在电视的「设置 → 应用」里查看 MisaTV 是否存在。
部分 Android TV 桌面只显示有 `LEANBACK_LAUNCHER` 入口的应用。

电视已连接并授权 ADB 时，先核对系统报告的 API、ABI 和包状态，无需 root。

```sh
adb shell getprop ro.build.version.sdk
adb shell getprop ro.product.cpu.abilist
adb shell pm path com.kniephos.kniephos.tv
```

Android 9 对应 API 28。TV32 要求 API ≥ 24 且 ABI 列表包含 `armeabi-v7a`。
若返回 `package:…`，说明已安装，继续检查桌面入口和启动情况。若没有安装，
在 APK 所在目录执行 `adb install "实际文件名.apk"`，保留 `Failure [...]` 完整一行。
反馈时附上电视型号和包名即可，无须上传完整设备日志或设备序列号。

### 用 `--dart-define` 而不是 productFlavors 的原因

Dart 侧能直接 `if (kMisaTv)` 把整块 UI 摇掉（tree-shaking 生效）。只改 Gradle
flavor 的话，不用的页面仍会被 AOT 编译进去，省不到体积，还要维护两套 main。

开关常量在 `lib/core/app_variant.dart`：

```dart
const bool kMisaTv = bool.fromEnvironment('MISA_TV');
```

### TV 版砍掉了什么

| 内容 | 做法 | 理由 |
| --- | --- | --- |
| 常规 UI 页面（`lib/ui/pages/`） | `AppShell` 强制走 `ImmersiveShell` | 电视只用遥控器，鼠标界面没意义 |
| 常规详情页 | 换 `lib/ui/tv_detail_page.dart`（海报 + 简介 + 选集 + 播放） | `DetailPage` 两千多行，含剧照墙 / 演职员 / 影评，都要额外请求 |
| 一起看 | 入口在「功能」页，走 Syncplay 公网服务器（不在局域网内建服务） | 跨网同步不需要穿透；TV 版同样可用 |
| 外部播放器管理 | 同上（TV 上没有 PotPlayer / MPV 可调起） | — |
| Node 猫源运行时 | 不 stage `src/full/jniLibs`，`NodeHostPlugin` 在 TV 包直接报不可用 | TV  flavor 不包含 Node `.so` 与授权文件 |
| `assets/jvm/**` | Gradle `resources.excludes`（**安卓全平台都不需要**） | 安卓走 ART / DexClassLoader，`JvmRuntime.jarSpiderReady()` 对 Android 直接返回 true |
| `assets/aria2/**` | 同上 | Windows 的 aria2c.exe，安卓用内置 BT 实现 |
| 多余字体 | CI 构建前删除 4 个字重 | TV 远看分辨不出字重，省约 32 MB |

### TV 版**保留**的功能

沉浸观影界面、Python 蜘蛛（Chaquopy，minSdk 仍是 24）、JS 蜘蛛（QuickJS）、
jar / DEX 蜘蛛（安卓原生 DexClassLoader，**不需要 JRE**）、直播、网盘、
WebDAV、弹幕、设备流转。

### 构建

```bash
# 本地
flutter build apk --release --flavor tv --target lib/main_tv.dart \
  --target-platform android-arm64 --dart-define=MISA_TV=true

# CI
.github/workflows/build-android-tv.yml（手动触发或发布 release 时自动出包）
```

CI 里依次做：裁字体 → 构建 → 校验签名（必须是正式 keystore）→ **断言 APK 里
没有 `assets/jvm` / `assets/aria2`**（裁剪生效）→ 打印体积 → 上传。

签名 secret 与全功能版共用同一套（`ANDROID_KEYSTORE_BASE64` 等 4 个）。

## 安卓视频输出：SurfaceView（不要回退纹理）

点播（`player_page.dart`）与直播（`live_player_page.dart`）在安卓上都用
`VideoViewType.platformView` 创建控制器，视频由 **SurfaceView** 输出；
fvp 与官方 ExoPlayer 实现都支持这个 viewType。

原因：默认的纹理模式（`textureView`）要把每一帧经 ImageReader 拷进 Flutter 的
GPU 管线，与 UI 合成不同步 —— 帧率被 UI 渲染拖低，画面还会撕裂。SurfaceView 有
独立显示层，由 SurfaceFlinger 按屏幕刷新直接合成，帧率与显示同步、不撕裂。

两条不能退回的约束：

1. **不要为了「兼容」改回纹理**。fvp 侧要求 SurfaceView 走混合合成
   （`initExpensiveAndroidView`），位置与层级它已经处理好了；改回纹理等于把
   掉帧与撕裂一起带回来。
2. **视频外面不要长期套变换层**。全屏过渡的 `Transform.scale` 只在动画进行中
   （`_fsAnim.value < 1`）才包，静止时 scale 恒为 1.0 直接透传 —— 平台视图被
   套变换会多一层 mutator。

## Android APK 体积

1.2.0 的 arm64 发布包约 97 MB，主要构成（压缩后）：

| 内容 | 大小 | 备注 |
| --- | ---: | --- |
| `lib/arm64-v8a/*` | ~42 MB | `libapp` / `libflutter` / `libffmpeg` / `libmdk` 等 |
| `lib/armeabi-v7a/*` + `lib/x86_64/*` | ~25 MB | **不应出现**：Flutter 默认 abiFilters 把插件自带的多 ABI `.so` 一起打进来 |
| `assets/fonts` | ~26 MB | 5 个 MiSans 字重，每个压缩后约 5.2 MB |

两条约束，改动前先看：

1. **每个发布包只带一个 ABI**。`android/app/build.gradle.kts` 按 Flutter 的
   `target-platform` 清空并重设 `ndk.abiFilters`。全功能版和 TV 标准版用
   `arm64-v8a`，TV 兼容版用 `armeabi-v7a`。新增原生插件后如果体积突然变大，
   先检查它是否又带进了别的 ABI。
2. **MiSans 只随包 400 / 500 / 700 三个字重**。Demibold / Heavy 文件仍在
   `assets/fonts/`，但不在 `pubspec.yaml` 的 fonts 列表里；需要时再加回去，
   每个字重约 +5.2 MB（压缩后）。600 / 800 的样式由 Flutter 匹配到最近字重。

Windows 专用的 `assets/jvm/`、`assets/aria2/aria2c.exe`、
`assets/python_runner/windows-ca.pem` 在 Android 上没有读取者；本地构建若把
`aria2c.exe` 放进了 assets，会额外占约 5.4 MB。发布 CI 不包含这些文件。

### 参考 FongMi/TV 的运行时模块

FongMi/TV 的主 APK 用 `splits.abi` 只出 arm64 / armv7，并通过
`AbiApkPackaging` 把 `libmpv` / `libplayer` / `libnode` /
`libquickjs-wrapper` 等从主包排除；Python、Node.js、QuickJS、Thunder、mpv
各自打成独立运行时 APK（`com.fongmi.runtime.*`），主 APK 从 catalog 下载、
安装后用 `DexClassLoader` + `System.load` 加载。它的 Python 运行时 APK
arm64 约 39 MB，按需下载；`tvbus` 的 Go `.so` 也是播放时按配置 URL 下载，
AAR 里只有 Java 包装。

如果以后要再把 Python 或 fvp/mpv 这类大运行时移出主包，照这个方向做：
主 APK 只保留 Java/接口与下载/安装器，运行时 APK 用同签名、独立
versionCode，并校验 ABI、SHA-256 与签名。

## 支持库与更新下载线路

GitHub 资产统一走 `https://gh-proxy.com/`（`ghProxyUrl` / `ghProxyCandidates`），
直连只作最后兜底；非 GitHub 镜像（华为云 / 清华 / PyPI / Maven）保持原样。
覆盖 MPV 整合包、沉浸标题字体、GitHub API 更新检查与更新包下载。
Windows 发布包的 JRE / dex2jar / Maven 宿主库 / Python 依赖 / Node / unidbg 均由
`tool/prepare_windows_runtimes.ps1` 在构建期放入 `runtime/`。安装目录可写时应用
直连 `runtime/`（shims / runner / 依赖也写在那里），准备完成后清理 userdata 旧副本；
安装目录只读时回落复制到 userdata。两条路都不测速、不联网；下载逻辑仅保留给损坏包
或旧版本安装。macOS 的
`tool/prepare_macos_runtimes.sh` 已实现，但发布 CI 尚未执行，详见下节。

### Windows 蜘蛛兼容层发布

Windows 打包前运行 `tool/prepare_windows_runtimes.ps1`，脚本会调用
`tool/build_windows_jvm_shims.ps1`，每次从当前 `assets/jvm/src/` 用 Java 17
重新生成 `assets/jvm/` 下的四个兼容层 JAR（即使运行时已经缓存）。

| JAR | 要更新的类 |
|---|---|
| `spider-host.jar` | 蜘蛛宿主、播放请求处理和 Windows 凭据桥 |
| `stubs.jar` | Android UI stub、桌面布局兼容类型和 `UiBridge` / `ViewTree`。保留仓库仅以类文件提供的其他 stub |
| `prefs-shim.jar` | `SharedPreferences` 及其内部类。此 JAR 在 classpath 中优先于 `stubs.jar` |
| `shell-shim.jar` | `DexNative` 及其内部类 |

布局兼容签名已在 Android stub 源码中提供，编译时一并生成。打包时保留
`stubs.jar` 原有的 `SharedPreferences` 类和内部类。

脚本随后把四个 JAR 从 `assets/jvm/` 同步到 `runtime/shims/`，再执行 Flutter 构建。
发布包须把这一份 `runtime/` 复制到 `MisaTV.exe` 旁。CI 在 ZIP 上传之前调用
`tool/verify_windows_jvm_shims.ps1 -Zip <发布包.zip>`，核对 ZIP 中 `runtime/shims/`
和 `data/flutter_assets/assets/jvm/` 两处的四个 JAR 与新生成的资产的 SHA-256。
验证旧安装时，也要检查 exe 旁实际加载的 `runtime/shims/` 与新 JAR 内容一致。

Windows JAR 线路匹配夸克、夸父或 UC「优汐智」，且当前窗口已注册扫码入口时，
宿主允许蜘蛛保留自己的授权判断。其他线路继续按上游的登录闸门与普通取流超时执行。

Yaozhi MPV：设置项初始化时静默请求 latest release，只有已安装且远端数字版本更高
时才显示「更新」按钮；不弹窗、不强制、不在启动时提醒。更新先下载/解压到
`mpv-yaozhi.new`，全部成功后才替换旧目录，失败保留旧版本。

## macOS arm64 运行时支持（发布 CI 尚未接入）

macOS 的运行时加载层和准备脚本已经接入，但 `.github/workflows/build-macos.yml` 当前仍只执行 Flutter 构建与压缩，**不会**准备或复制 `runtime/`。因此正式 macOS 包目前不保证 JRE、Python、Node.js、dex2jar、unidbg 与 aria2 随包，文档和发布说明不能宣称已内置。

已实现的准备目标：

| 组件 | macOS 产物 | 目标位置 |
| --- | --- | --- |
| JRE 17 | Temurin 17.0.21.1 aarch64 JRE，保留 `legal/` | `Contents/Resources/runtime/jre` |
| dex2jar | 平台无关的 `dex-tools-v2.4.jar` 与依赖 jar | `Contents/Resources/runtime/d2j` |
| JVM 宿主库 | 9 个 Maven jar | `Contents/Resources/runtime/libs` |
| Python 3.11 | python-build-standalone 3.11.18 arm64 + 16 个依赖 | `Contents/Resources/runtime/python` |
| Node.js 22 | 官方 darwin-arm64 `bin/node` 与 `LICENSE` | `Contents/Resources/runtime/node` |
| unidbg | 18 个 Maven jar；native 库确认包含 `natives/osx_arm64` | `Contents/Resources/runtime/unidbg` |
| aria2 | arm64 `aria2c` 与所需动态库、许可 | `Contents/Resources/runtime/aria2` |

已实现约束：

1. `tool/prepare_macos_runtimes.sh` 只在 Darwin + arm64 上运行，归档下载校验 SHA-256；Maven jar 校验镜像提供的 `.sha1`。
2. `BundledRuntime` 在 macOS 同时查找 `<exe>/runtime` 与 `<app>/Contents/Resources/runtime`，复制时保留 Unix 可执行位。
3. QuickJS 的同步 HTTP 在 Windows 用 `curl.exe`，macOS 用系统 `/usr/bin/curl`。
4. Release 与 DebugProfile entitlements 已开启 `allow-jit` 与 `disable-library-validation`。

发布 CI 仍需补齐：

1. 在 arm64 runner 执行准备脚本，并把 `runtime/` 复制进 `.app`。
2. 删除 Flutter 资源里的 `assets/aria2`（Windows exe）、`assets/node_runtime`（Android Node 授权）和 `assets/python_runner/windows-ca.pem`；`assets/jvm` 的 shim jar 保留。
3. 对所有随包 Mach-O 断言 arm64，冒烟执行 `java -version`、Python import、`node --version`、`aria2c --version`，并确认 aria2 不再引用 `/opt/homebrew`。
4. 修改嵌套二进制后重新 ad-hoc 签名并执行 `codesign --verify --deep --strict`；当前仓库没有 Developer ID / 公证 secret，不冒充已公证包。

## Windows 发布包的 VC++ 运行库

`windows/runner/CMakeLists.txt` 在构建后把 `msvcp140.dll` / `vcruntime140.dll` /
`vcruntime140_1.dll` 复制到 exe 同目录。来源优先取编译器对应的
`VC/Redist/MSVC/<版本>/x64/Microsoft.VC*.CRT`，缺失时回退到工具集自带的
`bin/Hostx64/x64`；不要从 JRE 目录取旧版 `msvcp140.dll`。

Flutter 与各插件 DLL 都以 `/MD` 链接。用户机没装 vc_redist 时，缺这三个 DLL 会在
窗口创建前直接闪退；Windows 优先从 exe 目录加载，所以随包放一份即可，不需要管理员安装。
CI 的打包步骤会断言这三个文件存在，缺失直接失败。

## Windows 关窗退出

关窗分两步：Dart 侧 `window_manager` 拦下关闭消息（`setPreventClose(true)`），先跑
`registerAppShutdown` 注册的收尾（结束常驻取流 JVM），再发 `WM_QUIT`；runner 退出消息循环后
**先销毁窗口**（让 `WM_DESTROY` 在视图还挂着时释放引擎），然后 `TerminateProcess` 直接结束进程。

这两处顺序不能省：窗口晚于 `FlutterViewController` 成员销毁，退出会在 `flutter_windows.dll` 里踩空；
不跳过静态析构 / `DllMain` 卸载，WebView2（`coremessaging.dll`）会 fail-fast。任何一次崩溃都会被
Windows 错误报告留下进程快照克隆，表现为任务管理器里一堆 0 线程的 `MisaTV.exe`，既关不掉也锁住 `build` 目录。

## 便携数据目录：原子写与迁移安全

`lib/core/platform/portable_app_data_io.dart`。「重启后 userdata 全部消失」这个
故障由三个缺陷叠加造成，改动时不要退回任何一条：

1. **写入必须原子**（`PortablePrefsStore._save`）。先写 `shared_preferences.json.tmp`
   再 rename 覆盖。直接 `writeAsString` 覆盖时，进程若在写一半被强杀（关窗最终
   走 `TerminateProcess`，见 runner），文件会被截断成 0 字节，下次启动读到空内容
   → 订阅 / 收藏 / 历史 / 登录态全部"消失"。
2. **读不到主文件时从 `.tmp` 恢复**（`_load`）。进程在 rename 前被杀会留下完整的
   `.tmp`，里面才是最新数据；恢复成功后立刻落成正式文件。注意：主文件**正常**时
   绝不能读 `.tmp`，那可能是上一次的陈旧内容。
3. **迁移不删已有数据的目录**（`_moveInto`）。旧实现里 `to.listSync().isEmpty`
   就 `to.delete(recursive: true)` 再 rename —— 只要迁移中途任一步失败（跨盘、
   杀软锁文件、进程被杀），用户看到的就是整个 userdata 消失。现在只允许 rename
   到**不存在**的目标，已存在则走逐文件合并复制。

## 退出清理不能卡死

「卡死闪退」的根因是退出链路上有**无超时的等待**。日志停在
`[app] 开始退出清理` 之后没有任何输出，就是清理没走完进程就被终止了。

三条约束：

- `SpiderHost.killNow()` / `JarServeHost.killNow()` 里 `StreamSubscription.cancel()`
  **必须带超时**：JVM 被 kill 后管道仍可能挂着未读完的数据，无超时的 cancel 会
  永远等下去。
- `main.dart` 的 `appShutdown` 每一步都独立 `timeout(3s)`，任何一步卡住都不能
  拖住整个退出。
- `registerAppShutdown` 用 `finally` 保证日志一定落盘，并额外写一行
  `退出清理完成`——有这一行才说明退出流程真的走通了，排查时直接看它。

## 数据存储

全部 `shared_preferences`，键前缀 `kniephos.`（键名集中在 `lib/services/local_store.dart`）：

| 键 | 内容 |
| --- | --- |
| `kniephos.profiles` / `activeProfile` / `activeSite` | 订阅档案与当前站点 |
| `kniephos.activeLive` / `activeLiveProfile` / `localLives` | 当前直播源、直播订阅档案、本地导入的 TXT / M3U |
| `kniephos.themeMode` / `accentIndex` / `navBarSize` / `homeColumns` / `homeBrowseMode` | 外观与首页布局 |
| `kniephos.favorites` / `history` / `searchHistory` / `skipSegments` | 收藏、历史、搜索历史、跳过片头片尾 |
| `kniephos.historyTombstones` | 历史墓碑（见「历史墓碑」一节） |
| `kniephos.sourceSpeed` | 源搜索耗时档案（见「搜索耗时档案」一节） |
| `kniephos.playerSettings` / `danmakuSettings` / `contentFilter` | 播放、弹幕、内容过滤设置（键名不变；内容过滤的入口在「功能」页） |
| `kniephos.driveAccounts` / `xunleiAccount` / `davServers` / `proxy` | 网盘 Cookie（DPAPI 加密）、迅雷、WebDAV 与代理 |
| `kniephos.assrtToken` | assrt 字幕 token（DPAPI 加密） |
| `kniephos.customSubtitleApis` / `liveUaPolicy` / `movieQuotes` / `eulaAccepted` / `windowSize` | 字幕 API、自定义直播 UA、台词缓存、协议标记、窗口尺寸 |

网盘 Cookie、迅雷 Token、WebDAV 密码、代理认证与 assrt token 统一经
`lib/core/platform/credential_vault.dart` 加密后落盘：Windows 走 DPAPI
（`dpapi1:` 前缀，绑定当前 Windows 用户），其他平台 / DPAPI 不可用时退化为
`plain1:` + base64。旧版本明文数据可直接读取，下一次保存自动转为密文。
**DPAPI 密文不能跨电脑 / 跨用户解密**：换机后表现为「未登录」，重新登录即可；
备份导出文件仍是明文，导入后重新加密。

数据目录默认**软件安装目录下的 `userdata`**（`lib/core/platform/portable_app_data_io.dart`，
绿色版可直接搬走），不可写时回落 `%APPDATA%\com.kniephos\MisaTV`。Windows 版自带一个
`shared_preferences` 文件存储实现（`PortablePrefsStore`），因为官方实现固定读 `PathProviderWindows()`，
不跟随 `PathProviderPlatform.instance`。

## 历史墓碑（同步不复活）

观看历史除了正文，还维护一份墓碑（`lib/services/sync/history_sync.dart`）：

- `removeHistory` 写 `<16 位零填充毫秒>|<eventId>` 形式的删除版本；
- `clearHistory` 写全局清空版本，版本早于它的历史一律不再接受；
- 备份导出 / 导入都带上墓碑，导入时与本地墓碑取并集再过滤正文。

没有这层，两个真实问题会冒出来：删除的条目被另一份较旧快照带回来；清空之后再
导入旧备份，历史又满了。多窗口（独立播放器窗口）与未来的局域网同步都要经过
`AppState.mergeExternalHistory`，**不要绕开它直接写 `history`**。

版本号是零填充的字符串，所以字典序 == 时间序；同一毫秒由 eventId 的字典序破平，
各端结果一致。合并前一律按版本升序应用，因此「旧数据后到」与「先到」结果相同。

## 蜘蛛调试口（默认关闭）

`--dart-define=MISA_SPIDER_DEBUG=true` 构建时，中继会挂上 `/debug/spider`：

```text
POST   /debug/spider/session                     → {session}
POST   /debug/spider?session=<id>  {method,args,timeout}
GET    /debug/spider?session=<id>                → 快照
POST   /debug/spider/cancel?session=<id>
DELETE /debug/spider?session=<id>
```

`method` 只接受 `home / category / detail / search / live / play` 白名单；会话
15 分钟空闲过期、最多 8 个；超时由独立 deadline 终结，旧代际的结果会被丢弃。

安全约束（这个口能执行任意蜘蛛脚本，**不要为了图方便默认打开**）：

1. 默认关闭，关闭时一律 403；关闭开关会让已有会话立即失效。
2. 跨站请求会被拒绝，但注意 **HTTPS 页面发往 `127.0.0.1` 的跨站请求拦不住**
   （目标被当作 potentially trustworthy origin，浏览器不发 `Origin` 也不走混合
   内容检查）。真正的边界是「默认关闭 + 只在本机使用」，不能只靠同源校验。
3. 不落盘任何脚本内容，进程退出即失效。

`requests` 只记录走 `AppHttp` 的请求（CMS 与 Dart 侧 JS / PY）；jar 蜘蛛走 JVM 内的
OkHttp、JS 蜘蛛的 `req()` 走 curl 子进程，这两条路径看不到。

## JAR 源启动预热

`lib/services/jar_spider/warmup_plan.dart` + `JarSpiderService.warmUpSite`。

JAR 源的**首次**调用要复制随包 JRE、做 jar→dex 转换、起 JVM、蜘蛛 `init()` 解挑战，
几十秒起步。用户点搜索才开始，第一批结果注定慢——这是「第一次搜索特别慢」的
主因，耗时档案（见上节）也救不了，因为那时还没有档案。

启动 3 秒后（避开窗口创建 / 配置解析 / 封面加载）串行预热最多 3 个源：

- **只预热 JAR 源**：`.js` / `.py` 走别的运行时，预热没有收益；
- **只预热参与搜索的源**：用户关掉的源不该占启动开销；
- **按实测耗时升序**：先预热快的，收益最直接；
- **串行**：同时拉多只 JVM 会互相抢 CPU 与磁盘，反而更慢；
- **`runtimeReady == false` 时整段跳过**：不静默复制或下载几十 MB 运行时。

`warmUpSite` 的三个契约：绝不抛错（失败让真正搜索时重试）、不写健康度（不代表
用户可见的失败）、按 `key+jar+api` 幂等（同一源只预热一次，失败会解绑以便重试）。

## 蜘蛛失败归因

`lib/services/jar_spider/spider_failure.dart`。

原来所有蜘蛛失败都收敛成 `SourceException(message)`，界面上是一段英文或堆栈，
用户分不清该做什么。现在按文本归到六类并给出下一步：

| 类别 | 典型原因 | 提示方向 |
| --- | --- | --- |
| `runtimeMissing` | 随包 JRE / Python / 加固壳支持不可用或损坏 | 重新安装应用恢复随包组件 |
| `runtimeInstalling` | 正在复制 / 准备随包运行时 | 等完成即可 |
| `sourceBroken` | HTTP 4xx/5xx、脚本语法错、蜘蛛抛错 | 换源 |
| `network` | 超时、连接失败、证书 | 检查网络与代理 |
| `needsExt` | 站点缺 ext | 补 ext |
| `unknown` | 无法归因 | 对该源单独体检 |

判定**只看文本、不改控制流**：归因失败退回 `unknown`，绝不因为判定不准改变原有
错误处理。完整原文仍写入日志。判定顺序有意义——「下载运行时超时」会同时命中
运行时与网络两组关键词，必须先判运行时，否则用户会去查网络。

## 沉浸模式的大屏操作（D-pad / 焦点）

`lib/ui/immersive/focus_memory.dart` + `ImmersiveCard.focusNode`。

沉浸观影是给大屏 / TV 用的，但原来整套布局只有 `MouseRegion` + `GestureDetector`，
**没有键盘焦点**，遥控器和方向键完全用不了。现在的做法：

- `ImmersiveCard` 接受 `focusNode` / `onFocus`；不传时仍是纯鼠标卡片
  （沉浸模式里大部分卡片不需要遥控器导航）；
- 卡片被聚焦时复用鼠标悬停的高亮（`_active = _hover || _focused`），
  鼠标与遥控器手感一致；
- `FocusMemory` 记住「上次聚焦的卡片」，从详情页返回时恢复位置，
  而不是跳回第一张。

三个容易踩错的点：

1. **列表刷新要同步 key 集合**（`_syncFocusKeys`）。加载更多 / 换源后卡片数量变化，
   已消失卡片的 `FocusNode` 必须 `dispose`，否则焦点落到一个已移除的节点上，
   方向键会失灵。
2. **恢复焦点要等一帧**。卡片要先进入 widget 树，`requestFocus` 才有效；
   在 `setState` 里直接调用会静默失败。
3. **`restoreTarget` 可能返回 null**，这表示「不要抢焦点」。硬塞焦点到某个
   可能已失效的节点，比不设置更糟。

方向键在货架间的移动交给 Flutter 的焦点树遍历（按几何顺序），而不是自己算网格：
沉浸首页是「横向滚动货架 × 多个分架」的混合布局，手算网格在换行处会跳错。
`GridNavigator` 只用于列数固定的纯网格场景（如分类页），并且明确「行首按左不换行」，
避免遥控器上「按一下左键跳到上一行末尾」这种困惑手感。

## 睡眠定时器（仅 Android 全功能版）

`lib/services/player/sleep_timer.dart` + `lib/ui/widgets/sleep_timer_sheet.dart`。

播放器只在 Android 全功能版显示睡眠定时入口；Windows、macOS 与 TV 版均不显示。
两种模式：

| 模式 | 用途 |
| --- | --- |
| 固定时长（15 分 ~ 2 小时） | 睡前「再看 30 分钟」 |
| 播完当前视频 | 不想被打断，也不想自动连播 |

几个实现要点：

1. **内核不持有播放器**。`SleepTimer` 只在到期时回调 `onExpire`，暂停动作由播放器
   执行；这样它可以被单测，也不会在播放器销毁后留下悬挂引用。
2. **生命周期跟着这一集走**。定时器放在 `_PlayerPageState` 而不是全局 `AppState`：
   关掉播放器就 `dispose()`，避免退出后还在后台倒计时。
3. **`handleVideoEnded()` 必须排在自动连播之前**。否则「播完当前视频后暂停」会被
   自动连播抢走——那正是用户明确不想发生的事。
4. **`checkExpired()` 用于补上休眠期间的到期**。真实 `Timer` 在系统休眠时不走，
   唤醒后可能已远超截止时间；窗口重新获得焦点时调一次即可立即暂停。

## 搜索结果：不做相关性过滤

**不要加「按关键词相关性丢弃结果」的逻辑。** 这一条踩过两次坑，代价都是
「很多源根本搜不到东西」：

1. 第一次用 `searchTitleScore == 0` 过滤 —— 它是**排序**评分器，为排序准确
   刻意严厉（别名 / 译名 / 简写一律 0 分）。实测搜「火影忍者」时 49 个源返回了
   条目、界面却是空。
2. 第二次改成「宽松判定」（短标签丢弃 + 字符重合度）—— 仍然误杀太多。任何
   基于字符串的相关性判定都无法区分「译名」与「噪音」：`NARUTO` 与「火影忍者」
   在字符串层面毫无关系，`ULTRAMAN` 与「奥特曼」同理。

**现行策略**：所有源返回的条目全部保留，相关度只用于**排序**
（`snapshot()` 里按 `searchTitleScore` 降序，让完全命中的排前面）。
用户看到的永远是「源站返回了什么」，而不是「软件替你猜了什么」。

真正会被丢弃的只有两类**用户显式表达**的意图：

| 过滤 | 触发条件 |
| --- | --- |
| 结构化语法 | 用户在搜索框写了 `year:` / `type:` / `area:` / `-排除词` |
| 内容过滤 | 用户在「功能」页开启的 R18 屏蔽 |

如果以后确实需要「相关性过滤」，正确做法是**做成默认关闭的开关**，让用户自己
决定承担误杀风险，而不是替用户决定。

## 加固壳 payload 缓存（`payloads/<key>/index.json`）

一个 jar key（订阅声明的 md5，否则 jar URL 的 md5）下通常缓存**多个聚合包**，
每只壳只装在其中一个里。实测 D 盘的数据：

```
payloads/c3bb107b/
  index.json:  { "*": "b66f….r2.jar",
                 "…WexNewHuYaGuard": "80dbe….r2.jar", …共 30 个 Wex 壳 }
  b66f….r2.jar  ←  589 个 class，**一个 Wex 都没有**
  80dbe….r2.jar ← 1340 个 class，30 个 Wex 壳都在这里
```

**`*` 绝不能无条件当候选**。它只是「历史上某个壳用过的包」，往往不含当前壳的类。
踩过的坑：无条件塞进候选会占掉一个候选位并可能被优先试跑，表现为
「以前能用的壳突然 ClassNotFound / 原生解密失败」，而且会**存进 index**
变成持久故障 —— 这正是「每修好一个壳，别的壳就坏了」的来源。

三条规则（`payload_selection.dart` 的 `judgePayloadEntry`，有单测）：

| 记录 | 规则 |
| --- | --- |
| `index[className]` 精确记录 | 文件存在即收（它代表本类验证成功过，不被启发式否掉） |
| `index['*']` 默认记录 | **必须**含目标类才收，否则跳过并记日志 |
| 目标类未知（预热） | 只能放行 |

另外 `_dropStaleIndexEntries` 会在读取索引时校验每条精确记录，**包中不含目标类的
记录直接删除并落盘**。有了它，被旧版本污染过的用户不必手动清缓存 ——
下次调用会自动纠正。

## 搜索并发与延迟（性能关键）

`SearchService` 里两组 worker，**都按源数量放开**：

| 池 | 并发 | 说明 |
| --- | --- | --- |
| CMS | 16 | 只是一次 HTTP GET，瓶颈在源站不在本地 |
| 蜘蛛 | 源数量（上限 32） | JS / PY / JAR 混合池 |

**核心判断：蜘蛛源慢是在等源站响应（网络 I/O），不是吃本地 CPU。**
限并发只会让慢源排队，总耗时按 `ceil(N/并发)` 成倍拉长。实测 24 个源、每源
400ms 时：并发 6 需要 1600ms，并发 24 只需 443ms。

真正需要限流的是「每个 JAR 源起几只 JVM」，那一层由
`JarSpiderService._servePoolMax = 3` 独立兜住，多出的请求会自动排队；
JS / PY 也各有自己的执行器池。**不要把这两个层次混为一谈**——早期把它们
当成同一个限制，结果蜘蛛池被卡在 3，整轮搜索被拉长数倍。

另外两条容易踩的坑：

1. **不要给蜘蛛池加「延迟启动」**。曾经有 `_spiderStartDelay = 1200ms`，
   理由是「JVM 冷启动抢 CPU」。但那是早期 3 worker 时代的权衡；现在 CMS 16 worker、
   蜘蛛不设限，这 1.2 秒只是让整轮搜索无条件晚 1.2 秒，用户感受就是「点了没反应」。
2. **蜘蛛超时用 `(timeout + 15).clamp(20, 45)`**。以前是 `timeout + 35`（默认 50s），
   一个卡死源能把整轮搜索拖到 50 秒以上。实测日志里最慢一次 32.5s，45s 上限足够。

### 搜索轮次预算与 JAR 排队

常规和沉浸搜索按批次处理所有可搜索且未被屏蔽、未处于失败冷却期的站点。
手动搜索没有整轮时间上限，单源超时从派发时开始计算。已返回的结果分批显示，
用户可随时停止并保留当前结果。连续多次搜索为空不会导致手动搜索跳过该站点。
播放器自动换源默认保留 35 秒整轮预算，调用方也可显式指定 `SearchService.roundBudget`。

CMS 池最多并发 16 个请求，蜘蛛池最多 32 个。桌面端使用同一 JAR 的站点按常驻
JVM 池容量排队，其他 JAR 可独立派发。查看日志中的「搜索结束」可核对已处理站点、
命中、空结果、跳过、失败和实际条目数。已处理站点包含跳过的站点。

取消不能只靠 UI 的布尔位：

- 每个搜索调用通过 `runZoned` 在 Zone 里带一个轮次号（`search_round.dart`）；
- `JarSpiderService` 在起进程 / 发 RPC 前比对当前轮次，过期直接抛
  `SearchCancelledException`，不启动新的 JVM；日志层也不把它记成源站失败；
- 搜索 JAR 调用的单次等待上限按 45 秒收口（`_effectiveTimeout`），避免一个
  native/加固壳调用把 serve host 占住 120 秒以上；
- 一次性 JVM 有全局 4 只的闸门（`_oneShotMax`），失效源回退一次性进程时不再
  同时起几十只 JVM。

打开详情 / 播放时，UI 会调用 `SearchService.cancelActiveRound()`：结束本轮搜索，
并杀掉仍被搜索占用的 serve host（播放 pin 住的 host 不动），把 JVM 让给交互操作。
否则用户点开结果后，详情 / 取链仍排在上百个搜索源后面，表现为「播放加载慢」。

取消只影响搜索 Zone 内的调用：首页、详情、播放仍使用原来的长超时。

## 结构化搜索语法

搜索框支持在关键词后追加过滤条件（`lib/services/matching/search_query.dart`）：

```text
流浪地球 year:2019 type:电影 -解说
剧集 year:2020-2024 area:大陆
```

| 写法 | 含义 |
| --- | --- |
| `year:2024` / `year:2020-2024` / `year:2020..` | 精确年份 / 区间 / 半开区间（`..` `~` `至` `到` 等价） |
| `type:电影` / `type:电影,电视剧` | 类型包含，多个之间是「或」 |
| `area:大陆` | 地区包含 |
| `-解说` | 排除含该词的结果 |

中英文冒号与字段名（`年份` / `类型` / `地区`）都认，大小写不敏感。

三个必须知道的约束：

1. **条件不能下推给源站**。CMS 接口只有 `ac` / `wd` / `t` / `pg` / `f`，蜘蛛源同理，
   所以 `year` / `type` / `area` 是「取回之后就地过滤」。不要指望它减少请求量。
2. **缺失元数据一律放行**。很多源不带年份与类型，严格口径会让用户以为「这个片搜不到」。
   只有明确不匹配的条目才被淘汰。
3. **没有 `site:`**。单源搜索用搜索框的 `@源名`（UI 层收窄 scope，见 `_pinnedSiteKey`）。
   再做一套 `site:` 会出现两个语义不同、互相打架的入口。

`SearchProgress.filterSummary` 是给界面回显的一行摘要（如 `2019 · 电影 · 排除 -解说`），
空串表示没有过滤条件。解析器对**未识别的 `xxx:`** 一律原样留在关键词里，所以搜
`复仇者联盟：终局之战` 或 `http://…` 不会被误吃。

## 本机中继的跨站访问控制

`lib/services/relay/relay_origin.dart` 按请求头分级放行，接入点在 `_handle`：

| 请求形态 | 结果 |
| --- | --- |
| 无 `Origin`（fvp / 外部播放器 / 壳内 JVM） | 放行 |
| `Origin` 与 `Host` 同源 | 放行 |
| 跨站 + `/file` `/pkg` `/proxy` `/ext` 等敏感路由 | 403，且**不回写 CORS 头** |
| 跨站 + `/play` `/img` `/bt/` 媒体路由 | 放行，逐条回显来源而非 `*` |

`/file` 与 `/pkg` 能读应用数据目录（网盘 Cookie 落盘文件在其中），`/proxy` 能借中继
凭据代取任意地址，这两类不能靠 `Access-Control-Allow-Origin: *` 暴露给网页。
注意 **`/proxy?do=ck` 必须继续回 `ok`**：那是加固壳探测宿主代理的握手，破坏它会让
壳拿到端口 `-1` 并导致播放失败（有测试守护）。

## 测试

`flutter test` 覆盖纯逻辑层：配置解析（字段默认值、多仓合并、宽容 JSON、`py_` 过滤）、影片解析
（XML / JSON、多线路、选集、筛选）、直播解析、XMLTV 时间与匹配、直播导出、自定义直播 UA（规则匹配 / 优先级 / 设置页行为）、播放器画面比例与外部播放器探测、
备份格式（原生 / 旧版 Win-Box / `user-config.json`）、合并导出、本地直播源、本地中继（含 WebDAV 鉴权与
`/bt` Range 取流）、m3u8 去广告、VIP 解析、字幕与弹幕（屏蔽词、屏占、排轨）、豆瓣元数据与封面补全、
WebDAV（PROPFIND 解析）、磁力（magnet 解析 / 选片 / piece 位序）、
内容过滤（关键词归一 / 多字段匹配 / 密码摘要）、影视台词、本地包路径改写、网盘 Cookie 四通道落盘、
「追片」分页与「功能」页（卡片状态、窄屏不溢出）、Syncplay 端点解析与房间名生成、设备发现的被动就绪语义。

不覆盖：真实源站网络、真实 QuickJS / Python / JVM / unidbg / TVBus / fvp 解码的端到端调用，以及跨平台视觉黄金图。仓库已有 widget 测试（沉浸 / TV、设置页等），Android 另有 JVM 单元测试覆盖广告文本匹配、存储权限声明和网盘登录闸门。

## 已知边界

- 音频源码直通（SPDIF / HDMI 比特流）与超分辨率未实现：libmdk 没有对应接口，不做假开关。
- PUSH 源不支持。
- Web 版仅用于界面预览，播放能力受浏览器编解码与跨域策略限制。
- Linux 没有 Flutter runner 或发布工作流；更新器只匹配明确标注 Linux 的资产。
- macOS 当前只交付 arm64，并由 CI ad-hoc 签名；没有 Developer ID 公证，首次打开可能需要在“隐私与安全性”中允许运行。
- 端口 9978 被占用时会换端口；壳内生成的地址若硬编码 9978 / `-1`，`SpiderHost` 会统一改写成本 JVM 实际端口。
