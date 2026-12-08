---
title: 跨会话图片缓存 - Plan
type: feat
date: 2026-12-08
topic: cross-session-image-cache
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-brainstorm
execution: code
---

# 跨会话图片缓存 - Plan

## Goal Capsule

- **Objective:** 同一批候选项被第二次唤醒时，图不再重新下载——用户看到的第一眼就是图，等待从秒级变成一帧。
- **Means:** 一条以缓存标识为身份的两级缓存：内存位图层管本次手感，磁盘层跨会话保留已编码的内容（KTD1、KTD5）。
- **Product authority:** 本计划覆盖内容的缓存与读取，加上 `keys` 入参与它引入的那一个拒绝原因。候选项分类、选择交互、既有回传字段、既有取消取值与生命周期语义都不在本轮范围内。
- **Execution:** `ce-work`，主链 U1 → U2 → U3 → U4 → U6；U5 可与 U4 并行。由执行者在本仓库完成并交付。
- **Stop conditions:** 若真机上同批再唤醒的磁盘命中率为零（标识对不上），停下实现、回到身份定义，不要靠继续加缓存逻辑掩盖。
- **Open blockers:** 无。一条地基假设（缓存标识的内容不变性）由调用方保证，见「依赖与假设」。

---

## Product Contract

### Summary

每次唤醒选择器时，先查内存；未命中再按缓存标识去磁盘找，找到就直接读盘出图，不再走网络。磁盘上存降采样后的编码图（非图片候选存原始载荷），总量 500MB，图片与载荷共用一条写入队列、按 FIFO 淘汰。`keys` 是新增的必填入参，也是缓存身份的唯一来源。

### Problem Frame

快捷指令那边是循环：取一批 → 看 → 选一个 → 回传 → 取下一批。同一批被看见的次数远多于被看完的次数——用户往往点开就觉得「这批不对」，退出重来，下一轮唤醒又把同样的几张从头下载一遍。

代价不只是流量。图片进入视野到出图之间有一段骨架屏，而骨架屏正好落在用户最想「一眼看完」的那一秒；视频这类非图片候选更贵，要整包下来才能出一帧缩略图，二十几 MB 换屏幕上的一张静帧。

现在的缓存是会话内的：内存里 90MB 的位图缓存按预算淘汰，会话一换就整体清空（`docs/plans/2026-12-06-1050-feat-ios-preview-picker-plan.md` 的 KTD10 把这条写成硬边界）。跨会话什么都不留，连下载时已经落在磁盘上的那份响应体也在分类完就删掉。

### Key Decisions

- **缓存身份只来自 `keys`，不留 URL 回退。** URL 带着一次性 token，拿它当身份等于让缓存永不命中。 (session-settled: user-directed — chosen over 内容 key 与 URL 的联合类型: token 会变，URL 作身份形同虚设) Governs R1, R2, R3.
- **内存层与磁盘层分工，且磁盘写入不依赖内存层生死。** 内存层决定本次滑动的手感，磁盘层决定下次唤醒的第一眼；两层共用同一个内容身份，命中磁盘即晋升内存。 Governs R4, R6, R7.
- **磁盘图片存降采样后的编码图，非图片存原始载荷。** 编码图比解码像素小十倍、比原始字节小两个数量级，且能把命中后的等待压到一帧。 (session-settled: user-directed — chosen over 只存原始字节与存解码像素: 前者首帧仍有骨架，后者磁盘占用大十倍) Governs R8, R10.
- **500MB 单一队列，FIFO 淘汰，不按类型分池，不做时间过期。** 图片与载荷写同一条队列、记同一本账；key 不变则内容不变，过期带不来正确性收益，容量交给写入顺序。 (session-settled: user-directed — chosen over 给非图片载荷单独子预算: 调用方按批写入、按批读取，分池会让某一批还留不留取决于另一类的写入量) Governs R11, R12, R13.
- **`keys` 必填，缺失或长度不齐整批拒绝。** 必填参数静默降级会让调用方错位永远不被发现；拒绝要带一条可区分的原因。 (session-settled: user-approved — 放弃「缺 keys 的候选项不参与缓存」这条静默降级) Governs R14, R15, R16.
- **占用与清理只在空态出现。** 空态就是屏幕上没有会话的那个界面（直接打开 App，或上一轮刚收尾）；正在挑图与退场期间都看不到清理入口。 (session-settled: user-directed — chosen over App 内设置页与系统设置页: 不值得为一个常量预算维护一整个页面) Governs R17, R18.
- **`keys` 只作缓存标识，`passthroughID` 仍是回传标识。** 两者都是并行数组，但一个只在本地用、一个随结果回传，不合并、不互相顶替。 Governs R3, R16.

### Requirements

**内容身份**

- R1. 每个候选项必须带一条 `keys`，缓存身份只由这条 `keys` 决定，与下载地址无关。
- R2. 缓存键包含目标像素：同一 `keys` 在不同显示尺寸下是两份互不覆盖的缓存；缓存身份本身只来自 `keys`（R1）。
- R3. `keys` 只用于缓存判定，不出现在回传结果里。

**两级缓存**

- R4. 内存层保持现状：90MB 位图预算、64 条上限、会话切换时全部清空。
- R5. 磁盘层跨会话保留内容；命中时该候选项不发起网络请求。
- R6. 查找顺序是内存 → 磁盘 → 网络；磁盘命中后该内容晋升进内存层。
- R7. 磁盘写入发生在取图完成时，不受内存层淘汰、会话切换与「结果已无人等待」影响。

```mermaid
flowchart TB
  A[候选项进入视野] --> B{内存层命中}
  B -->|是| C[直接出图]
  B -->|否| D{磁盘层命中}
  D -->|是| E[读盘并解码]
  E --> F[晋升内存层]
  F --> C
  D -->|否| G[网络取图]
  G --> H[出图]
  G --> I[按 keys 落盘]
  I --> J{超出 500MB}
  J -->|是| K[按写入顺序淘汰最早的]
  J -->|否| L[保留]
```

**落盘形态**

- R8. 图片落盘为降采样后的编码图；非图片候选项落盘为原始载荷；纯文本候选没有载荷，不产生条目。
- R9. 命中磁盘的条目要校验结构完整性与版本；损坏、截断或版本不符时删除该条并回退网络。
- R10. 磁盘条目带版本标识；降采样口径或编码格式变化时，旧版本整体失效。

**容量与淘汰**

- R11. 磁盘总量上限 500MB，图片与非图片载荷共用这一个上限与同一条写入顺序；超出时按写入顺序淘汰最早写入的条目。
- R12. 单条体积超过上限时该条不落盘，不为了写它而清空全部。
- R13. 磁盘条目不设时间过期。

**入参与拒绝**

- R14. `keys` 为必填入参，与候选项按位置一一对应。
- R15. `keys` 缺失或长度与候选项不等时整批拒绝，不呈现选择器。
- R16. 拒绝以取消交回，并携带一条与「无候选项」可区分的取消原因；拒绝之后，屏幕上不得留下一个再也交不出结果的会话。

**可见与清理**

- R17. 屏幕上没有会话时，界面显示当前磁盘占用，并提供清理动作。
- R18. 清理只作用于磁盘层，不改动内存层。

### Key Flows

- F1. 同批再唤醒（命中）
  - **Trigger:** 用户第二次（或第 N 次）唤醒同一批候选项。
  - **Steps:** 焦点项进入视野 → 内存层未命中 → 按 `keys` 与目标像素在磁盘命中 → 读盘解码 → 晋升内存层 → 出图。
  - **Outcome:** 全程不产生图片网络请求；预取的三张同样走这条路。
  - **Covered by:** R5, R6.
- F2. 首次唤醒（未命中）
  - **Trigger:** 这批内容第一次被看到，或磁盘已被清理。
  - **Steps:** 现有取图路径 → 分类（图片 / 非图片 / 文本）→ 出图 → 图片与非图片按 `keys` 落盘，文本跳过。
  - **Outcome:** 界面行为与今天一致，多出一次落盘。
  - **Covered by:** R7, R8.
- F3. 条目失效
  - **Trigger:** 磁盘条目损坏、被截断，或版本标识不符。
  - **Steps:** 删除该条 → 回退网络取图 → 重新落盘。
  - **Outcome:** 用户看到骨架后出图，不会看到错图。
  - **Covered by:** R9, R10.
- F4. 入参不合法
  - **Trigger:** `keys` 缺失，或长度与候选项不等。
  - **Steps:** 不请求前台、不呈现选择器，直接以取消交回，原因可区分；若这次续加载对应的会话正等人点，它仍归原来那次调用持有，不动；若它已经在等下一批，则收起，避免留下交不出结果的界面。
  - **Outcome:** 调用方立刻看到失败，而不是看到一批图却永远不命中缓存，也不会留下一个选完没回音的界面。
  - **Covered by:** R14, R15, R16.
- F5. 空态清理
  - **Trigger:** 屏幕上没有会话，用户点了清理。
  - **Steps:** 磁盘层清空 → 占用显示归零。
  - **Outcome:** 下一次唤醒按首次唤醒处理。
  - **Covered by:** R17, R18.

### Acceptance Examples

- AE1. **Covers R5, R6.** 同一批候选项第二次唤醒，飞行模式下仍然出图；顶栏位置指示与本次会话应有的数字一致。
- AE2. **Covers R8.** 首次下载一张 40MB 的原图后，磁盘上留下的是降采样后的编码图（明显小于原始字节）；同一批里的视频候选留下的是原始载荷，且它的缩略图仍能出来。
- AE3. **Covers R14, R15, R16.** 五个候选项只给四条 `keys`：不出现选择器，快捷指令拿到「取消」，原因不是「无候选项」。
- AE4. **Covers R11.** 连续写入超过 500MB 后，最早写入的条目已不存在，磁盘总量不超过上限；图片与载荷计入同一本账。
- AE5. **Covers R9.** 手工把磁盘上一个条目截断成半张，再唤醒同一批：该条被删除、重新下载，界面上不出现半张图或错图。
- AE6. **Covers R4.** 选中一张、结束会话、再唤醒同一批：内存层是空的（会话已换），但图仍然一帧到位，说明走的是磁盘。
- AE7. **Covers R15, R16.** 续加载的五条候选只给四条 `keys`，且该会话正在等下一批：快捷指令拿到「缓存标识无效」，屏幕上的选择器同时收起。
- AE8. **Covers R16.** 屏幕上有一张等人点的卡片，这时另一次调用带着不齐的 `keys` 进来被拒：新调用拿到取消，原来那张卡片不动，仍然可以选中并把结果交回原来那次调用。

### Success Criteria

- 同一批第二次唤醒，飞行模式下仍然出图；网络调试器看不到这批 URL 的请求。
- 磁盘占用稳定在 500MB 以内，清理后归零。
- 非图片候选项在同批再唤醒时不再整包重下。

### Scope Boundaries

- 不跨会话还原界面：上一批的失败态、滚动位置、已经渲染好的缩略图都不恢复；命中载荷后仍按现有流程重新出缩略图，这次只省下载与解码。
- 预算不可调：500MB 是常量，不做设置页，也不接系统设置。
- 不动既有回传字段与配位规则：`passthroughID`、`titles`、会话标识的语义与按位对应都不改；续加载只多出一条拒绝路径。
- 取消原因集合：既有八个取值的语义不动，新增 `.invalidCacheKeys`（文案「缓存标识无效」，归「调用未成立」族），并同步映射与文案（R16）。
- 不做时间过期，不按类型分层淘汰。
- 失败态不写盘：失败不产生缓存条目。

### Dependencies / Assumptions

- `keys` 的内容不变性由调用方保证：同一 `keys` 永远指向同一份内容，内容换了就换 `keys`。这条不成立时，磁盘命中会给出旧图；反过来，调用方每轮都换新 `keys` 时表现为「永远不命中」，而不是报错。
- 目标像素来自渲染尺寸（`PeekPick/UI/PickerView.swift:149-153`，默认 1024）。横竖屏切换或卡片宽度变化会让同一批内容落到另一份缓存键上，占用翻倍、命中率下降；这里不把像素量化，接受这份漂移。
- 现存快捷指令必须补上 `keys` 才能继续工作，这是一次破坏性变更。
- 磁盘位置落在系统可回收的缓存目录：不进备份，存储吃紧时可能被系统清掉，清理后按首次唤醒处理。
- 磁盘目录不可读时缓存层退化为无缓存：取图与卡片行为不变；空态只显示一行「缓存不可用」，不给清理按钮。

### Sources / Research

- `PeekPickCore/Sources/PeekPickCore/ImageFetching.swift` — 内存层（`ImageCache`、`ImageCacheKey`、90MB/64 条）、管线（命中、去重、`epoch` 守卫、`clearCache`）、预算常量（128MB / 24MB / 并发 5）。
- `PeekPick/UI/ImageLoader.swift` — 会话专用 `URLSession`（`diskCapacity: 0` 及其理由）、响应体落盘到 `peekpick-bodies` 后删除、`reset` 清内存。
- `PeekPick/Intents/PeekPickChooseIntent.swift` — 现有六个入参，以及 `makeRequest()` 装不出 `PickOutcome` 这个形状。
- `PeekPick/Session/SessionStore.swift` — `install` / `installFresh` 的立即返回通道、转后台即收口、`settledNote` 的生命周期。
- `PeekPickCore/Sources/PeekPickCore/PreviewCandidate.swift` — `titles` / `passthroughIDs` 的按位置对齐，以及 `CandidateBatch.build` 刻意容忍长度不齐。
- `docs/solutions/logic-errors/background-exit-settled-as-system-cancelled.md` — 取消原因必须「有人产生」，且要分清「会话收口」与「调用未成立」两族。
- `CONCEPTS.md` 的「缓存标识」 — 本计划所有 `keys` 的说法都以该词条为准。

---

## Planning Contract

### Key Technical Decisions

- KTD1. 缓存键是「缓存标识 + 目标像素」，URL 不再参与命中判定。
  `ImageCacheKey` 改成 `(identity: String, targetPixel: Int)`；`ImagePipeline.image(for:identity:targetPixel:)` 单独接收下载地址，`cachedImage` 的第一个参数从 URL 换成标识，`inFlight`、`waiters` 也按这个键去重。后果有两条：同标识不同地址只下一次；同地址不同标识各下一次（今天会被错误合并）。Governs R1, R2, R5.
- KTD2. 磁盘层是核心里的一个 actor，条目自带头，落盘原子写，任何失败都退化为 miss。
  `DiskImageCache` 放在 `PeekPickCore`（不碰 SwiftUI / UIKit / AppIntents，见 `PeekPickCore/Package.swift:4-5`）。条目 = 魔数 + 版本 + 类型 + 目标像素 + MIME + 体长 + 体。写入用 `Data.write(to:options:.atomic)`：Foundation 自己写临时文件再原子替换，进程在写盘中途被挂起时，条目要么是旧的完整版、要么不存在，不会出现半条可命中的文件；重写会换掉文件本身，创建时间随之更新。目录只认 `<摘要>.bin`，启动枚举时把其余文件（包括上次留下的临时文件）删掉。读失败按 miss 处理并删条目，写失败按未落盘处理，都不上抛。Governs R7, R8, R9.
- KTD3. 文件名是标识与像素的摘要，FIFO 顺序取文件创建时间。
  文件名 `<SHA-256(identity, targetPixel)>.bin`。摘要必须用密码学哈希：`Hasher` 按进程随机加盐，重启后同一标识会落到不同文件，缓存永远不命中。FIFO 不另存索引文件——创建时间就是写入顺序，重写会替换文件、自然排到队尾；启动后第一次使用时枚举一次目录，把（摘要、字节数、创建时间）读进内存，此后占用与淘汰都不扫盘。只有空态出现与 App 回到前台时允许再枚举一次（`rescan()`），用来对齐被系统清掉的那部分。Governs R11, R12, R13, R17.
- KTD4. 图片编码成 JPEG（不透明）或 PNG（带 alpha），口径变了就换目录版本。
  `CGImageDestination` 输出，JPEG 质量 0.8；`CGImage.alphaInfo` 属于 `.first` / `.last` / `.premultiplied*` 时走 PNG。回读用 `ImageDownsampler.downsample(data:maxPixel:)`，与网络路径同一杆秤。版本号同时写在目录名（`v1`）与条目头；目录的起停归 `DiskImageCache`（新目录上线、旧版本目录整棵删除、不做迁移），编码器只提供格式与该常量的值。Governs R8, R10.
- KTD5. 查找顺序是内存 → 磁盘 → 网络；落盘不受会话切换影响，晋升内存受 `epoch` 约束。
  磁盘读盘解码是异步的，回来时可能已经换轮，所以写入内存前比对 `epoch == startEpoch`——与网络结果同一条守卫（`PeekPickCore/Sources/PeekPickCore/ImageFetching.swift:437`）。落盘发生在结果返回之后、`Task.isCancelled` 检查之前，且不看 `epoch`：结果已经产生的，哪怕没人再等也留下；传输被真正掐断时没有结果，本来也不会写。Governs R5, R6, R7.
- KTD6. `keys` 的校验落在 `SessionStore.install`，与「无候选项」共用同一条立即返回的通道。
  `BatchRequest` 新增无默认值的 `cacheKeys`——不给默认值，编译器会把所有构造点一次列全；`PreviewCandidate.cacheIdentity` 按位置装配，校验不能放进 `CandidateBatch.build`，它现在刻意容忍长度不齐。`install` 在候选非空且数量不等时返回 `.immediate(.cancelled(.invalidCacheKeys))`，且不动任何会话：屏幕上若有等用户点的会话，它仍归原来那次调用持有（AE8）；只有当这次续加载指向的会话已经在等下一批（没有挂起句柄）时，才把它收起，避免留下一个交不出结果的卡片。新取值归「调用未成立」族，排在 `emptyInitialBatch` 之后，四处映射与两张文案表同步。Governs R14, R15, R16.
- KTD7. 占用与清理只在「屏幕上没有会话」时可达，占用平时读内存账、进空态时重扫一次。
  `RootView` 仅在 `store.presented == nil` 时把 `onClearCache` 传下去——退场那 230ms 里 `presented` 仍在，按钮不可点。清理只调磁盘层 `clear()`，不动 `ImageLoader.states` 与内存缓存。占用文案抽成纯函数，照 `PickerLayout` 的做法让数字可测。Governs R17, R18.
  Rationale: 把清理挂到会话收口或转后台最省事，但那会每轮清掉刚攒下的缓存（`PeekPick/Session/SessionStore.swift:374-389` 的转后台路径）。

### High-Level Technical Design

```mermaid
flowchart TB
  I[PeekPickChooseIntent] --> S[SessionStore]
  S --> V[PickerView]
  V --> L[ImageLoader]
  L --> P[ImagePipeline]
  L --> T[ThumbnailGenerator]
  P --> M[(ImageCache 90MB)]
  P --> D[(DiskImageCache 500MB)]
  P --> F[URLSessionImageFetcher]
  L --> D
  P --> E[ImageEncoder]
```

```mermaid
sequenceDiagram
  participant L as ImageLoader
  participant P as ImagePipeline
  participant M as 内存层
  participant D as 磁盘层
  participant N as 网络
  L->>P: image(for:identity:targetPixel:)
  P->>M: 查位图
  alt 内存命中
    M-->>P: 位图
  else 未命中
    P->>D: 读条目并校验头
    alt 磁盘命中
      D-->>P: 编码字节
      P->>P: 解码
      P->>M: 写入（epoch 未变）
    else 未命中
      P->>N: 取图（按身份去重）
      N-->>P: 结果
      P->>D: 落盘（不看 epoch）
      P->>M: 写入（epoch 未变）
    end
  end
  P-->>L: 结局
```

守卫各自约束什么，实现时不要互换：

- 写内存：受 `epoch` 约束。磁盘读与网络结果都可能跨过会话切换点，迟到的位图不许穿进下一轮（KTD5）。
- 写磁盘：不受 `epoch`、不受取消约束（结果已到达时）。磁盘存的是编码字节，不是位图，跨会话保留不违反 KTD10（R7）。
- 删坏条目：不受任何守卫约束；删失败也算 miss。

### Assumptions and Constraints

- iOS 27、Swift 6 严格并发；核心层禁用 SwiftUI / UIKit / AppIntents，因此磁盘层与编码器都在 `PeekPickCore`，日志也不在核心层新增 `os` 依赖。
- App target 用文件系统同步组（`PeekPick.xcodeproj/project.pbxproj:37-52`），新文件放进目录即入 target；`PeekPickCore` 用 SwiftPM 默认路径，亦不必改 `Package.swift`。
- 全仓没有 `UserDefaults` / `@AppStorage`；500MB 写成 `DiskCacheBudget.standardBytes = 500 * 1024 * 1024`，照 `ImageCacheBudget` 的做法由单测钉数值。
- 本仓库进程树里 `sandbox-exec` 一律被拒（`sandbox_apply: Operation not permitted`），编译器给宏插件起的 `swift-plugin-server` 因此无法启动；App target 一律走 `scripts/app.sh`（`build` / `test`），它用 `-plugin-path` 换成进程内加载宏库。真机清单仍按 `docs/plans/2026-12-06-1050-feat-ios-preview-picker-plan.md` 的同一约定处理。
- 磁盘层由 `RootView` 装配并注入 `ImageLoader`；测试默认不注入（`disk: nil`），既有用例保持不落盘、互不共享目录。

### Sequencing

U1 先改身份；U2 建磁盘层并定下目录版本；U3 依赖 U2 的版本常量与目录约定，只做编码；U4 把三者接进管线。U5 只依赖 U1 的候选字段，可与 U4 并行。U6 依赖 U4 注入的那个磁盘层实例，必须排在 U4 之后，不能与它并行。

## Implementation Units

### U1. 让缓存身份贯通核心与加载器

- **Goal:** 缓存键与在飞去重只认缓存标识，URL 退回为下载地址。
- **Requirements:** R1, R2, R5, R6.
- **Files:** `PeekPickCore/Sources/PeekPickCore/ImageFetching.swift`、`PeekPickCore/Sources/PeekPickCore/PreviewCandidate.swift`、`PeekPick/UI/ImageLoader.swift`、`PeekPickCore/Tests/PeekPickCoreTests/ImagePipelineTests.swift`、`PeekPickCore/Tests/PeekPickCoreTests/CandidateTests.swift`、`PeekPickTests/ImageLoaderTests.swift`、`PeekPickTests/RootStateTests.swift`。
- **Approach:** `ImageCacheKey` 换成 `(identity, targetPixel)`；`image(for:identity:targetPixel:)` 与 `cachedImage(for:targetPixel:)` 同步改签名。`PreviewCandidate` 加 `cacheIdentity: String?`，`rebased(to:)` 一并带上；`ImageLoader.start` 在拿到 URL 后再确认身份，没有身份就记一条日志并留在 `.idle`（正常路径不可达，`install` 已拒绝）。两个 App 测试文件里的候选工厂（`makeCandidates` 一类）要补上标识，否则那 18 处 `load` 会全部停在 `.idle`。
- **Execution note:** 先改既有断言，再改实现——去重、不同像素、预取的用例会一起变红，这是同一件事的连带修改。
- **Test Scenarios:**
  - 同缓存标识、不同下载地址：只发一次请求，两次拿到同一张位图。
  - 同下载地址、不同缓存标识：各发一次请求，内容不互相顶替。
  - 同一标识在不同 `targetPixel` 下是两份缓存，互不覆盖。
  - `rebased(to:)` 之后缓存标识不丢。
  - 没有缓存标识的候选不进管线、不产生请求。
  - `ImageLoaderTests` 与 `RootStateTests` 的候选带上标识后，原有的状态机与重置用例仍绿。
- **Verification:** `swift test --package-path PeekPickCore --disable-sandbox`；两个 App 测试文件在能跑 `xcodebuild` 的机器上复跑。

### U2. 建磁盘层：存取、占用、FIFO

- **Goal:** 一个可按身份存取字节的跨会话仓库，500MB 单池 FIFO，任何失败都不影响取图。
- **Requirements:** R5, R7, R9, R10, R11, R12, R13, R17.
- **Files:** 新增 `PeekPickCore/Sources/PeekPickCore/DiskImageCache.swift`、新增 `PeekPickCore/Tests/PeekPickCoreTests/DiskImageCacheTests.swift`。
- **Approach:** `public actor DiskImageCache`，`init(directory: URL = 默认 Caches 路径, budget: Int = standardBytes)`。对外只有 `entry(for:)`、`put(bytes:kind:mime:targetPixel:for:)`、`usage() -> Int?`、`rescan() -> Int?`、`clear()`：`usage` 读内存账，`rescan` 重新枚举目录（空态与回前台时用），两者在目录不可读时都返回 nil。条目头按 KTD2 编解码，读时校验魔数、版本、体长与实际文件大小；不一致就删文件并返回 nil。写入按 KTD3 命名、用 `Data.write(to:options:.atomic)`，随后更新内存账并按创建时间从最早开始淘汰，直到总量不超上限；待写条目自身超限时不写（R12）。目录版本也由它起停：新版本目录上线，其它版本目录整棵删除。启动枚举时只认 `<摘要>.bin`，其余残留文件删掉。目录建不出或不可读时，`entry` 一律 miss、`put` 按未落盘处理，都不上抛。
- **Test Scenarios:**
  - 新实例从同一目录读回上一个实例写入的条目（跨会话）。
  - 连续写入超预算：最早写入的条目被删，总量不超过上限。
  - 同一标识重写：只剩一条，占用不重复计入，位置移到队尾。
  - 截断文件与版本不符：读取返回 nil，文件被删除。
  - 单条超过上限：不落盘，已有条目一条都不少。
  - 目录不可写：写入不抛错，读取一律 miss，`usage()` 返回 nil。
  - 版本升一级：旧目录整棵被删，新目录为空、不命中旧条目。
  - 启动时目录里有非 `<摘要>.bin` 的残留文件：被清掉，且不计入占用。
  - 外部清空目录后 `rescan()` 返回 0，`usage()` 与目录里各文件字节之和一致，`clear()` 之后归零。
- **Verification:** `swift test --package-path PeekPickCore --disable-sandbox`。

### U3. 编码与回读口径

- **Goal:** 把降采样后的位图变成磁盘上的小文件，命中时能解回同一尺寸与透明度。
- **Requirements:** R8, R10.
- **Files:** 新增 `PeekPickCore/Sources/PeekPickCore/ImageEncoding.swift`、新增 `PeekPickCore/Tests/PeekPickCoreTests/ImageEncodingTests.swift`。
- **Approach:** `ImageEncoder.encode(_:quality:)` 按 `alphaInfo` 选容器，JPEG 质量 0.8，返回 `Data?`；编码失败返回 nil，由调用方按未落盘处理。格式版本是什么、目录怎么起停由 U2 的磁盘层拥有，编码器只引用同一个常量，避免两处各写一个数。
- **Test Scenarios:**
  - 不透明图编码后是 JPEG，回读尺寸与位图一致。
  - 带 alpha 的图编码后是 PNG，回读仍有 alpha 通道。
  - 编码体明显小于 `bytesPerRow × height`（一张 1160px 竖图应落在几百 KB）。
  - 无法解码的字节返回 nil，不崩。
  - 同一张位图编两次，产出的字节一致（同一编码器、同一质量）。
- **Verification:** `swift test --package-path PeekPickCore --disable-sandbox`。

### U4. 把三段查找接进管线

- **Goal:** 命中磁盘不联网；网络结果一定落盘，且不因会话切换被吞掉。
- **Requirements:** R5, R6, R7, R8, R9.
- **Files:** `PeekPickCore/Sources/PeekPickCore/ImageFetching.swift`、`PeekPick/UI/ImageLoader.swift`、`PeekPick/RootView.swift`、`PeekPickCore/Tests/PeekPickCoreTests/ImagePipelineTests.swift`。
- **Approach:** `ImagePipeline.init` 加 `disk: DiskImageCache?`（默认 nil，既有测试不受影响）。`image(for:identity:targetPixel:)` 依次查内存、磁盘、网络；磁盘图片条目解码后按 `epoch` 守卫晋升内存，载荷条目直接返回 `.nonImage`。未命中时在 `fetchWithRetry` 返回后、取消检查前落盘：图片先编码，载荷原样写。`RootView` 构造 `ImageLoader` 时注入生产磁盘层——这就是 U6 读占用与清理的同一个实例，不许另建。
- **Execution note:** 先补管线新场景，再改既有断言；磁盘条目用临时目录与真实 `DiskImageCache`，不另造替身。
- **Test Scenarios:**
  - 预置磁盘条目后取图：请求计数为 0，图的尺寸与预置时一致。
  - 磁盘命中途中 `clearCache()`：返回图，但不进内存（随后 `cachedImage` 为 nil）。
  - 网络取到后落盘；`clearCache()` 之后再取：命中磁盘、请求计数不增。
  - 取图尚未返回时 `clearCache()`：结果落盘、不进内存（用 `GatedFetcher` 定住时序）。
  - 条目截断：删除该条，回退网络，界面不出半张图。
  - 非图片载荷命中磁盘：返回 `.nonImage`，请求计数为 0。
  - `disk: nil` 时全部既有用例照旧通过。
- **Verification:** `swift test --package-path PeekPickCore --disable-sandbox`；App 侧接线由 U5/U6 的宿主测试覆盖。

### U5. 意图加 `keys`，不合法则整批拒绝

- **Goal:** `keys` 成为必填入参；数量不齐时调用方拿到一条可区分的原因，界面不呈现或不悬空。
- **Requirements:** R14, R15, R16.
- **Files:** `PeekPick/Intents/PeekPickChooseIntent.swift`、`PeekPickCore/Sources/PeekPickCore/PickOutcome.swift`、`PeekPick/Intents/ChooseResultEntity.swift`、`PeekPick/Session/SessionStore.swift`、`PeekPickCore/Sources/PeekPickCore/PreviewCandidate.swift`、`PeekPick/PeekPickApp.swift`、`PeekPickTests/IntentContractTests.swift`、`PeekPickTests/SessionStoreTests.swift`、`PeekPickTests/ConfirmStateTests.swift`、`PeekPickTests/RootStateTests.swift`、`PeekPickTests/PickerStateTests.swift`。
- **Approach:** 新参数 `keys: [String]`，标题「缓存标识」，并放进 `parameterSummary` 的主行（列表绑定一旦不在主行，重开动作时会显示成空白）。`makeRequest()` 把 `keys` 同时交给 `CandidateBatch.build` 与 `BatchRequest`。`BatchRequest` 的 `cacheKeys` 不做默认值：仓库里还有七处四处构造 `BatchRequest` 的测试站点，靠编译器一次列全，不要用 `= []` 把失败藏到运行时。`install` 在候选非空且数量不等时返回 `.immediate(.cancelled(.invalidCacheKeys))`；照 KTD6，只有「这次续加载指向的会话已经在等下一批」才收起它，有挂起句柄的会话归原调用、不动。新 case 依次加进 `PickCancelReason`、`CancelReasonValue` 的 case、展示字典、`init(_:)` 与 `displayText`，文案「缓存标识无效」。三处调试种子与上述测试站点一并补上 `keys`。
- **Test Scenarios:**
  - 五条候选、四条标识：不呈现选择器，结果是 `.cancelled(.invalidCacheKeys)`。
  - 三条候选、零条标识：同上，且与 `.emptyInitialBatch` 可区分。
  - 数量一致：请求按位装配，每个候选的 `cacheIdentity` 与对应标识相同。
  - 空批次、零标识：仍是 `.emptyInitialBatch`（既有语义不变）。
  - 续加载数量不齐且原会话在等下一批：拿到同一原因，该会话收起。
  - 屏幕上已有等人点的会话，另一次调用带着不齐的标识进来：新调用拿到取消，原会话仍在、仍可选中并交回原调用（AE8）。
  - 选中结果里不出现缓存标识（R3）。
  - 既有两条契约用例（每个原因都能映射、两张文案表逐 case 一致）随新 case 扩展后仍绿。
- **Verification:** `xcodebuild test -project PeekPick.xcodeproj -scheme PeekPick -destination 'platform=iOS Simulator'`；环境不允许时，按 U1 的同一套宿主测试在可跑的机器上补，并在交付说明里注明未跑。改了 `cacheKeys` 之后，`ConfirmStateTests`、`RootStateTests`、`PickerStateTests`、`SessionStoreTests` 必须一起复跑。

### U6. 空态显示占用并可清理

- **Goal:** 屏幕上没有会话时，能看到当前占用并清空。
- **Requirements:** R17, R18.
- **Files:** `PeekPick/UI/EmptyStateView.swift`、`PeekPick/RootView.swift`、`PeekPick/UI/ImageLoader.swift`、`PeekPick/UI/CacheUsageText.swift`（新增）、`PeekPickTests/PickerStateTests.swift`。
- **Approach:** `ImageLoader` 增加 `@Published private(set) var diskUsage: DiskUsageState`，三态是 `.loading` / `.available(bytes: Int)` / `.unavailable`——不能用一个 `Int?`，它在冷启动首帧、读盘失败、测试不注入磁盘层三种情况下都是 nil，含义不同。`refreshDiskUsage()` 在空态出现与 App 回到前台时各调一次，走磁盘层的 `rescan()` 而不是读缓存账——系统可能在后台把目录清掉；`clearDiskCache()` 在清空后再刷新一次。`RootView` 只在 `store.presented == nil` 时把状态与清理闭包传下去，退场那 230ms 里不传。
- **Approach (continued):** `EmptyStateView` 按三态渲染：`.loading` 不占位（首帧不闪错误）；`.unavailable` 只显示「缓存不可用」、不给按钮；`.available(0)` 显示数字并禁用按钮（不隐藏，避免布局跳动）；`.available(>0)` 显示数字与「清理缓存」。位置：`idle()` 里排在「打开快捷指令」之后，`settled()` 里排在「或上滑离开」之后，权重都最低，不抢收尾态的主按钮。清理不做二次确认——内容都能重新下载、按钮文案明确，而这个 App 的整个界面哲学是能少一步就少一步；点击后按钮禁用并显示「正在清理…」，完成后回到 `.available(0)`。迟到写入会让数字重新非零，按实际刷新，不再清第二次。
- **Approach (continued):** 无障碍：占用行给「已用 X，共 500 MB」的朗读标签，按钮标题「清理缓存」并给一句提示；Dynamic Type 下这一行改为纵向排列，按钮命中区不小于 44pt。文案由 `CacheUsageText` 生成并单独可测，形如「缓存 12.3 MB / 500 MB」。
- **Test Scenarios:**
  - `CacheUsageText` 三档：0、KB 级、MB 级，数字与单位正确；朗读形不是逐字念「M B 斜杠」。
  - `.loading` 不出错误文案；`.unavailable` 只有一行字、没有按钮。
  - `.available(0)` 按钮禁用；`.available(>0)` 可点。
  - 清理中按钮禁用并显示「正在清理…」；完成后归零，`ImageLoader.states` 与内存缓存不变。
  - 清理后若有迟到写入，占用按实际显示非零，不自动再清。
  - 无会话时可见；`presented` 非空时不传闭包（退场期间不可点）。
- **Verification:** `xcodebuild test`（同上）；真机清单补一条：直接打开 App 看到占用，清理后数字归零，再唤醒同一批仍有图（走网络）。

## Verification Contract

| 层面 | 手段 | 覆盖 |
|---|---|---|
| 核心逻辑 | `swift test --package-path PeekPickCore --disable-sandbox` | U1 的身份与去重；U2 的存取、淘汰、损坏恢复、版本目录；U3 的编码口径；U4 的三段查找与落盘时序 |
| 意图与会话 | `scripts/app.sh test`（即带 `-plugin-path` 的 `xcodebuild test`） | U5 的整批拒绝、原因映射、参数装配；U6 的文案与可见性 |
| 返回契约 | iOS 27 意图测试框架（UI 测试包，按 bundle id 寻址） | 新取消原因在快捷指令侧的取值与文案 |
| 平台行为 | 真机手动清单（下表） | 跨会话命中、系统清理后的退化、500MB 边界 |
| 构建环境受限时 | 一个临时 macOS 台架包：不依赖 SwiftUI 的 App 源文件与同名测试一起 `swift test` | U5、U6 里与界面无关的部分；渲染与手势仍需真机 |

App target 必须经 `scripts/app.sh`（`build` / `test`）构建，裸跑 `xcodebuild` 会在每个 `@State` 上报错。真实原因是编译器给宏插件分配进程时会用 `sandbox-exec` 包住 `swift-plugin-server`，而本机进程树里 `sandbox_apply` 一律返回 EPERM（连裸的 `sandbox-exec` 都 exit 71），服务端起不来、前端收到空响应，于是报成 `produced malformed response`——**不是插件坏了**。脚本加 `-plugin-path` 让编译器在自己进程里加载同一批宏库，命令行里能看到 `-load-resolved-plugin` 取代了 `-external-plugin-path`。核心层不受影响：`swift test` 走工具链自带的进程内插件，本来就不过沙箱。U1 与 U5 改的是 App 侧用例的构造方式（候选要带标识、`BatchRequest` 要带 `cacheKeys`），五个受影响的文件已经在这条路上复跑过：`ImageLoaderTests`、`RootStateTests`、`ConfirmStateTests`、`PickerStateTests`、`SessionStoreTests`。

**真机清单（每次改动缓存链路后重跑）**

| 编号 | 场景 | 通过的样子 |
|---|---|---|
| a | 同一批唤醒两次，第二次开飞行模式 | 一帧出图，位置指示正确，无错误态 |
| b | 选中一张后结束，再唤醒同一批 | 内存已清，图仍一帧到位（走磁盘） |
| c | 直接打开 App | 看到占用数字与清理按钮；清理后归零；占用为 0 时按钮是禁用而非消失 |
| d | 五条候选给四条标识 | 不出现选择器，快捷指令报「缓存标识无效」 |
| e | 写入超过 500MB | 占用不超过上限，最早的批次开始重下 |
| f | 手工截断一个条目文件 | 该条被删，重下，界面不出半张图 |
| g | 系统清理 Caches 后唤醒 | 按首次唤醒处理，不崩；空态占用按实际刷新 |

## Definition of Done

- R1–R18 全部为真：身份只来自 `keys`、磁盘命中不联网、500MB 单池 FIFO、`keys` 不合法整批拒绝、空态可看可清。
- `swift test --package-path PeekPickCore --disable-sandbox` 全绿；`scripts/app.sh test` 在模拟器上全绿。
- 真机清单 a–g 至少各跑通一次，命中与淘汰的观察结果记在交付说明里。
- 单测钉住三个常量：90MB 内存预算不变、500MB 磁盘上限、64 条内存条目上限。
- 没有调试残留：不用的子预算、临时计数、实验分支与临时目录都在合并前删掉；测试写的临时目录用 `defer` 清掉。
- 每个 U 的 Verification 各自通过；U4 的时序用例必须包含「跨过 `clearCache` 仍落盘、但不进内存」这一条。
- 回传结果里不出现缓存标识（R3）有一条显式用例，不靠「实体恰好没有这个字段」默认成立。

**每单元完成判据**

| 单元 | 完成信号 |
|---|---|
| U1 | 两个方向的键错位（同标识不同地址、同地址不同标识）都有用例钉住；两个 App 测试文件的候选工厂已补标识 |
| U2 | 跨实例读取、超限淘汰、损坏恢复、不可写退化、版本目录切换、残留文件清理六类用例绿 |
| U3 | JPEG / PNG / 回读尺寸 / 无法解码四类用例绿 |
| U4 | 三段查找的顺序与两种守卫方向都有用例；`disk: nil` 时既有全绿 |
| U5 | 拒绝路径全仓只有一个非测试产生点，且能 `grep` 到；七处 `BatchRequest` 构造点全部编译可见；AE8 有对应用例 |
| U6 | 三态渲染、清理中禁用、0 时禁用、迟到写入按实际显示都有用例；退场期间不可点 |
