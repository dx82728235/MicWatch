# MicWatch

macOS 菜单栏应用。监听抖音语音聊天室，**当指定的人上麦并开始出声时**发送通知。

视觉规范见 [DESIGN-UI.md](DESIGN-UI.md)。
版本更新见 [CHANGELOG.md](CHANGELOG.md)。当前版本为 **1.2.1**，支持 Intel Mac（x86_64）和 macOS 13 及以上版本。

---

## 它做什么

- 常驻菜单栏，屏幕上**不出现任何窗口**
- 匿名打开抖音语音房（无需登录、无需 cookie）
- 读房间自带的 ASR 字幕，识别**谁正在说话**
- 目标人物开口 → 立刻通知（点击可跳转到房间）
- 「麦上的人」按直播间顺序显示麦位。主麦右侧是实时字幕，发言者在原位高亮。
- **静音**关闭直播间声音。**免打扰时段**默认从每小时 58 分持续到次小时 01 分结束，期间暂停通知和自动取消静音，保留手动控制。
- 可在面板底部开启**关注的人开口时自动取消静音**（默认关闭）。直播间静音时，关注的人首次开口会恢复声音，发言结束后继续播放。每人独立计时，连续 2 分钟没有字幕活动后，再次开口才能重新触发。中途下麦不清零。
- 支持多个直播间与多个关注对象，面板内直接增删改
- 三个模块都能折叠，折叠状态会被记住；字幕与麦位位于同一区块
- 字幕不可用时**降级**为「只报上麦」，并在通知里明确标注「未确认出声」，绝不假装检测到声音

## 快速开始

**装到本机（推荐）**

```bash
./build-app.sh install   # 编译 → 打包 → 装进 /Applications → 自动启动
```

**做成安装包（DMG）**

```bash
./build-app.sh dmg       # 生成 build/MicWatch.dmg
```

双击 DMG → 把 `MicWatch` 拖进「应用程序」→ 即可运行。

**只跑不装**

```bash
./build-app.sh           # 编译并打包到 build/MicWatch.app
open build/MicWatch.app
```

> 首次打开若被 Gatekeeper 拦（提示「无法验证开发者」）：
> 右键点 App → 选「打开」→ 再点「打开」。
> 这是 ad-hoc 签名的正常表现，正式分发需 Apple Developer 证书 + 公证。

### App 图标

App 图标由 `Tools/make-appicon.swift` 用 CoreGraphics **矢量绘制**（麦克风 + 声波弧），
每次打包自动重新生成并用 `iconutil` 合成 `.icns`（16 → 1024 全尺寸）。

```bash
swiftc -O Tools/make-appicon.swift -o /tmp/make-appicon
/tmp/make-appicon ./AppIcon.iconset     # 生成 PNG 图标集
iconutil -c icns ./AppIcon.iconset -o AppIcon.icns
```

改图形只需改那一个 Swift 文件，不用手动处理二进制资源。

### 网络路径

- 头像下载使用 `URLSession.shared`，直播页面由 WKWebView 加载。本应用不覆盖系统代理设置。
- 性能回放只使用本地固定输入，不发起网络请求。

### 平台要求

| 项目 | 要求 |
|---|---|
| 架构 | **Intel x86_64**（原生，无 Rosetta 依赖） |
| 系统 | macOS 13.0+ |
| 最低 macOS 硬件 | 2018 年后的 MacBook Pro / iMac 等 |

点菜单栏图标打开面板：

| 区域 | 作用 |
|---|---|
| 麦上的人 | 左上是直播间第一麦位，右侧由上到下显示最近两条字幕。新句在下方，悬停可读全文。其余麦位每排四个，发言时在原位显示红色描边。 |
| 我的关注 | 你盯的人及其状态（正在说话 / 冷却中 / 不在麦上），可改名与删除 |
| 事件 | 历史触发记录 |
| 底部按钮 | 直播间管理 · 刷新 · 静音（关声音）· 退出 |

## 配置

配置在 `~/Library/Application Support/MicWatch/config.json`，面板内的增删改会直接写回：

```json
{
  "activeRoomId": "594307165114",
  "allowDegradedMode": true,
  "autoUnmuteEnabled": false,
  "cooldownSeconds": 120,
  "collapsedSections": [],
  "muted": false,
  "quietPeriodEnabled": true,
  "quietPeriodStartMinute": 58,
  "quietPeriodEndMinute": 1,
  "rooms": [
    {
      "enabled": true,
      "roomId": "594307165114",
      "targets": [
        { "avatarHash": null, "douyinId": null, "nickname": "珑· 例外🖇️", "note": null }
      ],
      "title": "珑音阁"
    }
  ],
  "version": 2
}
```

| 字段 | 说明 |
|---|---|
| `roomId` | 抖音房间号，即 `live.douyin.com/` 后面的数字 |
| `targets[].nickname` | 目标昵称，**照抄麦位上的显示文字**（含 emoji） |
| `cooldownSeconds` | 冷却时长。目标持续不出声满此时长后解除冷却；下麦立即清零 |
| `allowDegradedMode` | 字幕不可用时是否降级为「只报上麦」 |
| `muted` | 静音。**关闭直播间播放的声音**，不影响通知与检测 |
| `autoUnmuteEnabled` | 关注的人开口时自动恢复直播间声音。默认关闭，独立于通知冷却，免打扰期间暂停 |
| `quietPeriodEnabled` | 默认开启。免打扰期间继续监测字幕并计时，结束时不会补发通知或自动恢复声音 |
| `quietPeriodStartMinute` / `quietPeriodEndMinute` | 免打扰起止分钟，包含首尾两分钟。默认覆盖 58、59、00、01 分 |
| `collapsedSections` | 各模块的折叠状态，取值 `subtitles` / `seats` / `targets` / `events` |

## 工作原理

```
隐藏 WKWebView  ──►  注入检测脚本  ──►  定位字幕容器
（屏幕上零像素）                        │
                                        ▼
                        读取容器里的**完整字幕行**
                        （= 直播间当前显示的内容）
                                        │
                          行 ID 追踪（DOM 节点身份）
                        判定「谁开始说新的一句」
                                        │
                              昵称匹配 + 头像校验
                                        │
                              冷却状态机（2 分钟）
                                        │
                          ┌─────────────┴─────────────┐
                          ▼                           ▼
                    系统通知                    自绘浮层（兜底）
```

### 为什么用字幕而不是别的信号

实测排除了所有其他方案：

| 方案 | 结论 |
|---|---|
| 麦圈光圈 / 头像动效 | ❌ 100s / 542 帧采样，animationName、boxShadow、border、transform、伪元素**全部零变化** |
| WebRTC `getStats()` 逐人音量 | ❌ 网页版无 PeerConnection，音频走 blob 混音流 |
| WebSocket 协议层 | ❌ 网页版走 HTTP 轮询 `webcast/im/fetch/`；且 protobuf 内无任何 speak / volume / speaker 字段 |
| 抖音开放平台麦位接口 | ❌ 需创意投稿评审，周期以周计；且只能告诉你麦克风开了 |
| **ASR 字幕** | ✅ 匿名可读、逐人精确、延迟 < 1s |

### 为什么读「容器里的完整行」而不是「DOM 增量」

抖音 ASR 的字幕行为实测为：

1. 同一句话在 DOM 里逐字追加（"的人来如梦" → "的人来如梦。" → …）
2. 句末 ASR 会做一次**修订**，把整句换成带标点的最终版，且**修订版不是旧版前缀**
3. 容器里同时保留多行，最后一行是正在增长的

早期实现靠「监听新增节点 + 前缀收敛去重」，有两个致命问题：
面板显示的永远是**半截字**（与直播间不一致），以及修订版被误判成新发言
（实测 100 秒产生 31 条「独立发言」，实际只有 4 句）。

现在直接读容器里的完整行 —— 那就是直播间所见。

## 关于通知

macOS 的 `UNUserNotificationCenter` **要求 App 有开发者签名**才能授权。
ad-hoc 签名的 App 调用 `requestAuthorization` 会直接返回 `UNErrorDomain Code=1`。

因此本 App 有两条通道：

- **系统通知**（首选）：可自定义横幅样式、支持专注模式与免打扰
- **自绘浮层**（自动降级）：`.nonactivatingPanel` + `.statusBar` 层级，零权限依赖，点击仍可跳转房间

面板顶部会显示当前用的是哪条通道。若要启用系统通知，用开发者证书重新签名即可自动切换。

## 项目结构

```
Sources/MicWatch/
├── App/           应用入口与全局状态
├── Core/
│   ├── Config/    配置模型、持久化、校验（含向后兼容解码）
│   ├── Detection/ 字幕解析、行级发言追踪、注入脚本
│   ├── Matching/  昵称与头像匹配
│   ├── Monitoring/ WKWebView 监测器（含看门狗）、冷却状态机
│   ├── Notification/ 通知双通道
│   └── Support/   日志、错误类型
└── UI/            菜单栏图标、面板、麦位网格、折叠区块、直播间管理
Tests/MicWatchTests/  单元测试与确定性生成测试
```

## 开发

```bash
swift build --disable-sandbox     # 编译
swift test --disable-sandbox      # 跑测试
./build-app.sh                    # 打包 .app
./build-app.sh install            # 打包 + 装进 /Applications + 启动
./build-app.sh dmg                # 打包 + 生成 DMG
./build-app.sh release            # 打包 + 安装 + DMG
```

> `--disable-sandbox` 是必需的：SwiftPM 的 sandbox 在受限环境下会报
> `sandbox_apply: Operation not permitted`。

日志在 `~/Library/Application Support/MicWatch/micwatch.log`。
**日志不记录昵称与字幕内容**，只记录事件类型与计数。

## 已知限制

- 字幕模式由**主播**控制。主播切成「主咖字幕」后，App 降级为只报上麦。
- 房间轮换频繁时，需要定期更新关注对象。面板里可以点选当前麦上的人。
- 抖音麦位元素里有两个 `span`：昵称 + 性别/等级徽章占位 `**`。
  **只有 1 号麦位的昵称 span 排在第一位**，所以不能取第一个 span，
  要取「文本最长且不是纯星号」的那个。
- 抖音对部分麦位显示 `**` 脱敏占位符。这类麦位保留原位（头像弱化），
  以保证房间头的「N 人麦上」与直播间一致。
- 隐藏的 WKWebView 会外放直播间音频（`video.muted=false, volume=0.6`），
  「静音」按钮会把页面媒体元素静音；检测走服务端 ASR 字幕，不受影响。
- 抖音 ASR 引擎会把内部数据泄漏到字幕容器 DOM，已在解析层过滤。
- 网络出口遵循系统网络配置，应用不覆盖系统代理设置。
- 首个发言的延迟取决于抖音 ASR 的出字速度，通常 1–2 秒。
- 隐藏 WebView 的内容进程可能被 WebKit 在内存压力下终止；
  已实现 `webViewWebContentProcessDidTerminate` 处理与 45 秒心跳看门狗自动重载。
