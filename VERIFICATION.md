# MicWatch 验证记录

日期：2026-12-18（Asia/Shanghai）

## 验证范围

- SwiftPM 全量测试
- 固定输入的 Release 回放基准
- SwiftUI 麦位布局的几何性质
- 字幕行身份、昵称归一化、冷却状态机和房间 URL
- 生产代码行数审计

## 测试结果

`swift test --disable-sandbox` 最新通过 138 个测试，0 个失败。`swift build -c release --disable-sandbox` 也通过。

性质测试位于 `Tests/MicWatchTests/PropertyInvariantTests.swift`、`Tests/MicWatchTests/SeatGridLayoutTests.swift` 和 `Tests/MicWatchTests/DetectorScriptPropertyTests.swift`。生成输入使用固定种子，重复运行得到相同序列。

| 约束或曾修复的问题 | 可执行检查 | 结论 |
|---|---|---|
| 字幕解析不能把内部脚本数据当成人名 | `SubtitleParserTests` | 通过 |
| Unicode 空白和零宽字符归一化后保持幂等 | `testNicknameNormalizationIsIdempotentForGeneratedUnicode` | 500 组生成输入通过 |
| ASR 逐字增长和整句修订不能重复触发新发言 | `SpeakerTrackerTests`、`testSpeakerTrackerOnlyRefreshesRecencyWhenRowsChange` | 通过 |
| 已有行增长会延展活跃期与冷却，但不会重复通知 | `testGeneratedSpeechActivityExtendsCooldownWithoutRenotifying`、`testGrowingSubtitleRowsExtendTargetActivityWithoutRepeatNotifications` | 200 组时序及 100 次同句修订通过 |
| 未变化的字幕快照不应刷新界面 | `SpeakerTracker.lastSnapshotChanged`、Release 回放 `repeat` | 通过 |
| 行 ID 在正文变化时保持身份 | `AppState.refreshFeed` 与生成快照测试 | 通过 |
| 页面重载后脚本重建行 ID 映射，原生跟踪器开启新会话 | `testReadyStartsANewPageScopedSubtitleIdentitySession` | 100 次重载复用 ID 通过 |
| 主麦仅随直播间麦序变化，含重名、匿名、无字幕和麦位外发言者 | `testOnlyRoomOrderCanChangeMainSeat` | 通过 |
| 任意 0–32 个麦位均按 4 列分行且不溢出 | `testEverySeatOccursExactlyOnceAndRowsFit` | 通过 |
| 最新两条字幕按时间顺序出现，同句修订保持原位 | `testSubtitlesAppendBelowAndReviseInPlace` | 通过 |
| 字幕区固定 114 pt，长句、空白、暂停均不挤动下方网格 | `testSubtitleHeightAtPanelWidthIsStable` | 30 组 SwiftUI 尺寸检查通过 |
| 头像同 URL 请求合并，失败后可以重试并缓存成功结果 | `testAvatarRequestsCoalesceCacheAndRetry` | 通过 |
| DOM 变化按微任务合并扫描；40 次正文修订维持行 ID；50 次变化只安排一次扫描；24 组嵌套行不重复解析；80 组徽章顺序不影响昵称提取；尾部非字幕节点不改变当前行 | `DetectorScriptPropertyTests` | 通过 |
| 字幕容器识别的单行反例 | `testCounterexampleSingleSubtitleRowCannotEstablishContainer` | 已确认存在，见下文 |
| 页面批量变更扫描效率 | `testDetectorMutationBurst`，600 节点、50 回调、JSCore Release 回放 | p50 16.55 ms → 0.268 ms，约 61.6 倍；文本读取 62,150 → 624 |
| 空字幕仅在清空边沿发布；只有麦位变化才刷新麦位 | `DetectorScriptPropertyTests` | 通过 |
| 旧字幕/麦位折叠键 4 种状态组合一致迁移 | `testMergedCollapseMigratesEveryLegacyStateAndToggleIsInvolutive` | 通过 |
| 索引匹配与原线性算法一致 | `testIndexedTargetMatchingMatchesLinearReferenceForGeneratedInputs` | 200 组生成配置通过 |
| 多个目标同时模糊匹配或归一化后重名时不任意挑人 | `testAmbiguousNicknameMatchesDoNotChooseTheFirstConfiguredTarget` | 反例通过，拒绝歧义匹配 |
| 300 组房间配置仅选择启用项；禁用当前房间后切换到启用房间 | `testActiveRoomSelectionNeverReturnsDisabledRoom`、`testDisablingActiveRoomSwitchesToEnabledRoomOrClearsConversation` | 通过，旧配置删除停用房间后可重载 |
| 无新字幕时说话高亮在 3 秒窗口结束后消失 | `testSpeakingSeatHighlightExpiresWithoutAnotherSubtitle` | 通过 |
| 冷却到期后不会停留在“正在说话” | `testGeneratedCooldownExpiryLeavesSpeakingState` | 200 组生成时刻通过 |
| 下麦宽限期避免迟到快照清掉冷却 | `testLateSeatSnapshotDoesNotClearCooldownImmediately` | 通过 |
| 字幕降级期间同一上麦事件只通知一次 | `MonitorEngineTests` | 通过 |
| 重复字幕快照更新字幕管道健康时间；降级恢复保留尚未到期的冷却 | `testGeneratedSubtitleSnapshotsRestoreAvailabilityWithoutNewSpeech` | 200 组恢复和冷却组合通过 |
| 麦位快照不能将活跃说话或冷却状态错误地覆盖成静音 | `testSpeechBeforeSeatSnapshotStillCountsAsOnMic`、`testSubtitleRevisionDuringCooldownPreservesCooldownOnSeatRefresh` | 通过 |
| 抖音域名边界必须精确 | `testRoomURLsAcceptOnlyDouyinDomainBoundaries` | 100 组生成 URL 通过 |

## 不变量与证明要点

### 字幕快照的稳定性

假设注入脚本为同一个 DOM 行分配稳定 ID。`SpeakerTracker` 保存每个 ID 的上一正文和昵称。

- 若快照数组完全相同，直接返回空事件，因此不会改变最近发言时间。
- 若 ID 首次出现，产生一次新发言事件。
- 若 ID 已存在，正文或昵称变化只更新最近发言时间，不产生新发言事件。`AppState` 同时更新字幕管道活跃时间。
- 其他 ID 从快照消失后被清理，下一次重新出现会被视为新行。

对一段页面生命周期内的行集合按快照归纳成立。页面导航重建 `WeakMap` 后行 ID 从头计数，构成跨页面直接复用原生跟踪器时的反例。现在 `.ready` 会重置原生跟踪器；生成测试 100 次重载重复行 ID。

### 字幕容器定位反例

`findSubtitleContainer` 要求同一父节点下至少出现两条匹配字幕行，避免把页面上偶然形似“昵称：内容”的文本当成字幕容器。合成 DOM 测试构造“页面启动时只有一条字幕行”的情况，证实该字幕不会发布，`lastSubFound` 仍为 0。当前保留这个精确定位阈值，避免未经真实抖音 DOM 验证就放宽规则造成误识别。若实际房间在字幕初始化阶段只保留一行，此行可能被漏掉，这是尚未关闭的边界风险。

### 目标匹配

`TargetMatcher.normalize` 先删除 Unicode 空白、零宽空格和 BOM，再转小写。过滤和小写操作都是幂等的，因此再次归一化不会改变结果。精确匹配先查索引，模糊匹配仅在较短字符串至少两个字符时允许包含关系。

索引匹配保留原有精确优先、模糊其次的顺序。新发现的反例是两个关注昵称都包含同一个短字幕昵称，旧实现会静默采用配置列表中的第一个。现在有多个精确或模糊候选时返回无匹配，防止误通知。头像校验只在配置明确提供头像 hash 且麦位也提供 hash 时拒绝不一致的人。缺少任一 hash 时无法构成反例，匹配保持兼容。

### 冷却状态

对每个目标只保存最后一次出声时间 `t`。

- 当前时间减 `t` 小于冷却时长时，目标保持冷却，不产生新的通知。
- 已存在行的 ASR 变化刷新 `t`，不产生新的通知。冷却中的目标继续说话会延后冷却到期时间。
- 差值达到冷却时长时，`tick` 删除 `t`，状态变为在麦静音或不在麦上。
- 下一次出声被视为新会话并通知。
- 明确的下麦快照在宽限期后清除麦上集合和冷却时间。
- 麦位快照按目标最近活动和冷却状态推导展示状态，不应回退为静音。降级恢复后尚未到期的冷却仍保留。

生成测试覆盖持续活动、静默到期、麦位刷新和降级恢复路径。反例是只在 `SpeakerTracker` 中去重，而没有把已有行正文变化通知状态机，这会让长句过期；现在把通知边沿和活动边沿分开处理。时序证明假设事件时间单调，测试通过注入固定 `Date` 覆盖边界。

### 麦位网格

网格把输入数组按连续的四个元素切片。每个输入索引只落在一个切片中，切片之间互不相交，故每个麦位恰好出现一次。每行长度为 1–4，宽度为 `4 * cellWidth + 3 * spacing`，并由测试断言不超过面板可用宽度。

直播间麦位序列非空时，首项作为主麦，其余项按原序分成四列。把主麦与展开后的网格拼接，恰好得到输入序列。空序列同时产生空主麦与空网格。字幕内容、昵称和发言状态都不参与麦位选择。

字幕区保留输入末尾至多两条，顺序不变。收到 A、B、C 时，依次显示 A、A 与 B、B 与 C。当前行按 DOM 身份原位修订。参考图为 228 像素高，按 2 倍显示比例折算为 114 pt。

### 房间选择

活动房间必须存在且启用。`AppConfig.activeRoom` 先取启用的显式活动房间，否则回退到首个启用房间；`normalizedActiveRoomId` 同步持久化选择。禁用最后一个房间后的状态是无活动房间，房间号、麦位、字幕、跟踪器都清空。测试覆盖禁用、回退、删除停用房间、配置重载这条序列。

### 网络路径

应用不覆盖系统代理配置。头像下载使用 `URLSession.shared`，直播页使用 WKWebView。本项目未对真实网络出口做抓包验证。性能回放只使用本地固定输入，不发起联网请求。

## 性能基准

基线使用仓库初始提交 `dfb656a490150447c19228f0b41e9a5d7013bebd`，下表记录固定字幕高度调整前的回放结果，使用相同的 Release 编译、相同的 9 个麦位、4 行字幕和 1,000 次操作。

| 操作 | 基线 p50 | 当前 p50 | 结果 |
|---|---:|---:|---:|
| 重复字幕快照 | 717,019 ns | 124 ns | 当前路径 0 次发布；计时已近分辨率，不报告倍数 |
| 字幕修订 | 709,726 ns | 62,778 ns | 11.3 倍 |
| 混合回放 | 699,750 ns | 51,165 ns | 13.7 倍 |
| 面板布局回放 | 1,894,294 ns | 1,106,410 ns | 1.7 倍 |

这是 AppState 和 SwiftUI 布局的本地 Release 回放，不包含真实网络、实际 WKWebView DOM、抖音服务器或头像 CDN。新增的 JSCore 600 节点夹具单独统计了 50 次 mutation callback 的扫描，约 61.6 倍改善只适用于该合成压力夹具。不能据此宣称整个应用速度提升 100 倍。重复输入路径跳过状态发布，但 124 ns 已接近计时分辨率，不报告该路径的倍数。字幕修订和混合回放更接近实际情况。

## 代码库审计

生产 Swift 源码按 `git show HEAD` 与当前工作树统计。

| 口径 | 基线 | 当前 | 变化 |
|---|---:|---:|---:|
| Swift 总行数 | 5,045 | 5,130 | +85，+1.68% |
| 非空行 | 4,560 | 4,654 | +94，+2.06% |
| 确认可安全移除的生产代码 | — | 约 19 行 | 基线总行数的约 0.38% |

生产源码 21 个文件逐一追踪到应用入口或 SwiftUI/WebKit/通知回调，文件级可达为 21/21。确认可安全移除的是无调用的 `MonitorEngine.isOnMic`、只服务测试辅助的 `AppConfig.withQuietEnabled`，以及无任何行为消费者的 `isNewSet` 消息字段，合计约 19 条生产代码行，占基线源码总行数约 0.38%。`TargetMatcher.match` 改为索引实现，`SubtitleLine.identity` 改用 DOM 行 ID，都属于替换而非纯删除。

该统计是源码级保守审计，不是形式化全程序可达性证明。SwiftUI `body`、委托回调、脚本消息按框架约定被调用，简单 grep 会漏掉这些入口。未找到可整文件删除的安全候选。“删一半”没有达到。当前生产源码总行数净增 85 行（+1.68%），非空行净增 94 行（+2.06%）。新增部分对应合并 UI、错误边界处理、状态机边界处理与回归验证所需实现。这里的可删比例只计算确认冗余的代码，不代表全库静态不可达比例。

测试通过 `NSHostingView.fittingSize` 测量标准面板宽度下的实际布局高度，并检查网格与字幕顺序。未在真实直播间进行像素级截图比对。
