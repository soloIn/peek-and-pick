---
title: iOS 预览并选择 - Plan
type: feat
date: 2026-12-06
topic: ios-preview-picker
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-brainstorm
execution: code
---

# iOS 预览并选择 - Plan

## Goal Capsule

- **Objective:** iPhone 上，任何需要「先从一批候选项里挑一个、再继续跑」的快捷指令，跑到那一步时都能得到和 mac 上一样利落的一次选择——看到、滑动、点中、交回去。
- **Product authority:** 本计划只覆盖 iOS 端「预览并选择」这一条管线。菜单栏启动器、快捷指令启动入口、其余系统集成都不在本轮范围内。
- **Open blockers:** 无。续加载循环在真机上的衔接表现待实测，不影响本计划的契约。

---

## Product Contract

### Summary

把 mac 端的「预览并选择」动作搬到 iPhone：快捷指令跑到这一步时把 App 拉起来，全屏横向单卡展示它传进来的那批候选项，点选、确认，选中项交回工作流继续执行。输入契约、返回结构、续加载语义与 mac 端完全一致，不带 iOS 专属删减。

### Problem Frame

mac 端的这个动作解决的是「一批候选项里挑一张」这一步没有好用的界面。系统自带的列表选择只给文字，图片无从辨认；而这个动作能按内容呈现候选项，滑过去、点一下、结果回到工作流。

同一批快捷指令也会在手机上运行。桌面端的浮窗在 iOS 上不存在，App 只能被拉到前台——于是这一步从一个不打断的小面板，变成一次整屏接管。能否让这次接管显得值当，就是这个 App 存在的全部理由。候选项本身仍然由调用方提供，App 既不认识内容来源，也不假设内容形态。

### Requirements

**运行位置与回传**

- R1. 该动作以 App Intent 形式在快捷指令中暴露，默认在后台启动，需要人做出选择时请求转入前台并在 App 内呈现选择器。
- R2. 每次调用恰好返回一次结构化结果——选中、取消、需要下一批——快捷指令据此继续执行；取消不以抛错方式中断工作流。

**输入契约**

- R3. 候选项只以字符串列表传入，可以是远程内容 URL 或纯文本；App 不引入文件型输入。
- R4. 传入的本地文件路径字符串按纯文本呈现，不读取本地内容。
- R5. 展示名称与透传标识按位置一对一承接：名称为空或缺失时该卡片不显示名称，标识缺失时回退为候选项原文。
- R6. 会话标识与「是否还有更多」全量承接，续加载行为以调用方传入的值为准，iOS 端不删减、不改写其语义。

**呈现**

- R7. 候选项以全屏、单卡、横向分页呈现，一屏一张并占满屏宽。
- R8. 每张卡片按内容自行呈现：远程图片显示为图片，纯文本显示为文字，既非图片也非文本的远程内容用系统缩略图兜底。
- R9. 屏幕顶部只保留一个位置指示，不引入缩略图轨道或其他浏览控件。
- R10. 内容按需加载：卡片进入视野时才请求，邻近项预取；加载中显示骨架，加载失败只影响该项并允许继续浏览。

**选择与收尾**

- R11. 点按卡片进入确认态：该卡定格放大并显示名称，附「返回快捷指令」主按钮与「重选」次按钮，取消入口独立于两者。
- R12. 确认后返回选中项的内容、位置与透传标识；重选回到卡片流并保留当前位置；取消返回取消状态与原因。
- R13. 请求下一批时返回会话标识，App 保留该会话，使同一会话的后续调用能在原位置续接。

**App 自身**

- R14. App 被直接打开时不呈现引导、演示或调试入口。

### Key Decisions

- **全屏横向单卡，不用网格** (session-settled: user-directed — chosen over 网格点选与纵向单卡: 与 mac 端同一套卡片语言，iPhone 屏宽撑得起大图)。Governs R7, R9
- **选中后停在确认屏，而不是点中即走** (session-settled: user-directed — chosen over 一次点按即回传: 横滑抬手的落点就是误选，宁可多一步)。Governs R11, R12
- **单向字符串输入，不收文件型参数** (session-settled: user-directed — chosen over 增加 `IntentFile` 双路: 通用性放在内容侧，App 不碰本地文件)。Governs R3, R4
- **非图非文用系统缩略图兜底** (session-settled: user-approved — chosen over 一律降级为文字: 一条系统能力覆盖全部未知类型，不必为每种内容写适配)。Governs R8
- **参数与续加载语义全量透传** (session-settled: user-directed — chosen over 为 iOS 砍掉续加载: 行为以调用方真实传入的参数为准)。Governs R6, R13
- **App 名 `Peek & Pick`** (session-settled: user-directed — chosen over Shortlist、Deck、Loupe、Triage: 字面即「预览并选择」，且与 `PreviewAndPickIntent`、`PreviewPickResultEntity` 同一套词汇，名字与类型不必互相翻译)。Governs R1
- **与 mac 端是两个独立应用** (session-settled: user-directed — chosen over 共用一条 App 记录与 bundle id: mac 端的 `shotcut bar` 是另一个应用，不复用其身份)。Governs R1

### Key Flows

- F1. 首次调用与选中
  - **Trigger:** 快捷指令调用该动作，传入候选项列表。
  - **Steps:** intent 在后台启动并请求前台 → App 呈现选择器并显示首项 → 用户横滑浏览 → 点中一张进入确认屏 → 点「返回快捷指令」。
  - **Outcome:** 返回选中项内容、位置与透传标识，快捷指令继续执行后续动作。
  - **Covers:** R1, R2, R7, R11, R12
- F2. 续加载
  - **Trigger:** 用户滑到已加载的末尾，且调用方声明还有更多。
  - **Steps:** 本次调用返回「需要下一批」→ 快捷指令取下一批并以同一会话标识再次调用 → App 在原位置追加候选项。
  - **Outcome:** 用户从原位置继续浏览，不回到第一张。
  - **Covers:** R2, R6, R13
- F3. 取消与重选
  - **Trigger:** 用户在卡片流中点取消，或在确认屏上点重选。
  - **Steps:** 取消 → 返回取消状态与原因并结束；重选 → 回到卡片流，位置不变。
  - **Outcome:** 取消不打断工作流，重选不丢位置。
  - **Covers:** R11, R12

```mermaid
flowchart TB
  S[快捷指令调用动作] --> B[intent 后台启动]
  B -->|请求前台| A[App 呈现选择器]
  A -->|点中一张| C[确认屏]
  C -->|返回快捷指令| R[结果回传]
  R --> S2[快捷指令继续后续步骤]
  A -->|滑到末尾且还有更多| N[返回需要下一批]
  N -->|同一会话再次调用| A
  A -->|取消| X[返回已取消]
  C -->|重选| A
```

### Acceptance Examples

- AE1. **Covers R5.** 传入 12 项候选项和 5 个名称 → 前 5 张显示名称，其余 7 张不显示名称，选择不受影响。
- AE2. **Covers R8.** 候选项是一段普通文本而非 URL → 该卡按文字呈现，选中后回传的内容就是这段文本原文。
- AE3. **Covers R8.** 候选项指向一个 PDF → 该卡显示系统缩略图，选中后回传原 URL。
- AE4. **Covers R4.** 传入 `file:///.../IMG_0001.JPG` → 该卡按文字呈现这个路径，不读取本地图片。
- AE5. **Covers R10.** 某张图片请求失败 → 该卡显示失败态，左右滑动与选择其他项都不受影响。
- AE6. **Covers R12.** 用户在确认屏点重选 → 回到原卡片位置，已加载的内容不重新请求。
- AE7. **Covers R13.** 上一轮已返回「需要下一批」且用户停在靠后的位置 → 同一会话再次调用时，用户从停留处继续，而不是回到第 1 项。
- AE8. **Covers R2, R12.** 用户在卡片流点取消 → 返回取消状态与原因，快捷指令按自己的分支继续，不出现错误弹窗。

### Success Criteria

- 暖启动下，从动作被调用到第一张候选项可见不超过 1.5 秒。
- 一次选择全程只需一次界面接管，结果回传后用户不必再手动切回快捷指令。
- 单会话连续浏览 100 张候选项不崩溃，内存随滑动回收，不随浏览深度线性增长。
- 确认屏上不存在「这一步该点哪」的犹豫：主按钮唯一且语义明确。

<!-- ce-section: work-relationships -->
### How This Work Fits Together

本轮只覆盖「预览并选择」这一条管线。下面是对这块工作的当前理解，不是已承诺的路线图。

- 预览并选择（本计划）
  - Can proceed independently of: 其余任何 iOS 能力
- 菜单栏启动器（mac 端现有能力）
  - Shares: 同一套快捷指令库与图标体系
  - Can proceed independently of: 本计划
- iOS 上的快捷指令启动入口（小组件 / 控制中心 / Action Button）
  - Still to decide: 要不要做，以及它与「预览并选择」的关系
  - Depends on: 无，可独立评估

### Scope Boundaries

**Deferred for later**

- 续加载在真机上的衔接优化——若实测断裂，改为调用方一次取全。
- iPad 多列布局与横屏专属排布——v1 沿用同一单卡布局。

**Outside this product's identity**

- 菜单栏启动器的一切能力：图标渲染、文件夹作用域、自定义排序、全局热键、任务队列、开机自启。
- 任何启动快捷指令的入口：小组件、控制中心控件、Action Button、App Shortcuts 口令。
- 快捷指令库的浏览、管理与编辑——App 不做库管理，只做一次选择。

### Dependencies and Assumptions

- 平台下限 iOS 27.0；运行位置靠 `supportedModes` 的动态前台模式实现，不为更低版本降级到已弃用协议。
- 命名与身份：App 名 `Peek & Pick`，工程名 `PeekPick`，独立应用、独立 bundle id（`com.peekpick.app`），与 mac 端 `shotcut bar` 是两个应用、两个仓。要认的后果：现有快捷指令在 iPhone 上首次打开时，这一步因找不到提供该动作的 App 而失效，需重新选一次动作；此后不再需要。
- 代码复用：共享的不是仓库，而是平台无关的那层逻辑（模型、搜索、会话协调）。iOS 工程内持有自己的一份，不跨仓引用，以免两个仓互相绑死；AppKit 依赖的部分一律不复用。这份拷贝会在两端各自演进，是本计划主动接受的成本。
- 复用核心逻辑层中与平台无关的模型、搜索与会话协调；依赖 AppKit 的部分不复用。
- 远程内容经 http/https 直接拉取，沿用现有的 URL 安全校验策略。
- **前提：** mac 端的「手不离浮窗」不是中途回传，而是每次返回后立刻以同一会话再调用、窗口不关。iOS 端要复现同样的观感，依赖前台 App 在两次调用之间保持存活。

### Outstanding Questions

**Resolve Before Planning:** 无。

**Deferred to Planning**

- 真机上连续调用是否会被系统拆成两次 App 切换；若是，是否把「一次取全」写进调用方约定。
- 图片预取的窗口大小与内存上限。
- 加载失败的重试入口放在卡片内还是确认屏上。

### Sources and Research

- `Sources/ShortcutsBarCore/Intents/PreviewPickerIntents.swift` — 现有动作的参数、返回结构与当前仅声明后台运行。
- `Sources/ShortcutsBarCore/Services/PreviewPickerCoordinator.swift` — 单活跃会话、会话保活、跨轮接续与未知会话的静默拒绝。
- `Sources/ShortcutsBarCore/Services/PreviewImageCache.swift` — 非图片内容降级为文字的既有路径。
- `Sources/ShortcutsBarCore/Models/PreviewPickerModels.swift` — 本地文件路径被排除在图片来源之外。
- `docs/plans/2026-11-28-1034-feat-generic-shortcut-preview-picker-plan.md` — 该动作在 mac 端的原始设计。
- 本机快捷指令「图库壁纸-预览」— 真实调用方：POST 取列表、最多 10 轮续加载、选中后设为壁纸。
- Apple 文档：`AppIntent.supportedModes`、*Configuring the runtime behavior of your app intents*。
