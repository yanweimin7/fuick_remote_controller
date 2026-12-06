# AnyLink 远控改造完整方案

> 本文是**总纲**，供评审用。细节展开见 §9 的附录索引。
> 三份文档内容有重叠时，以本文为准。

---

## 0. 速览

### 0.1 已定决策（评审前提）

| # | 决策 | 依据 |
|---|---|---|
| D1 | **保留 MQTT 做信令**，不做完全去中心化 | 产品侧已确认可接受 |
| D2 | **manual（JPEG 图片）链路整体退役**，只保留视频流 | 产品侧明确要求 |
| D3 | **codec：H264 优先 + VP8/VP9 兜底** | 稳，但需配验证手段（§3.3） |
| D4 | **触控注入复用现有无障碍插件，不引第三方库、不 fork** | 见 §4.1，读完候选库源码后推翻初判 |
| D5 | 先做视频改造，再做架构重构 | 视频有技术不确定性，应先验证 |

### 0.2 工期

| 阶段 | 内容 | 工期 |
|---|---|---|
| P0 | 准备（环境、基线） | 0.5 天 |
| P1 | 视频通道改造 | 3–4 天 |
| P2 | 输入注入补齐 | 4–5 天 |
| P3 | 架构重构 S1–S5 | 5–7 天 |
| P4 | 联调与验收 | 3 天 |
| | **合计** | **15.5–19.5 天** |

### 0.3 三个最大风险

| 风险 | 说明 |
|---|---|
| H264 分辨率超 Level 上限 | 竖屏 1080×2400 宏块数 10200 > 8192，可能导致编码器拒绝（§3.4） |
| 无障碍注入的固有边界 | 游戏不能打字、银行类拒绝交互、外接屏控不了（§4.4） |
| S5 阶段动主流程 | `RemoteSession` 接管协调职责，是全流程风险最高的一步（§5.4） |

---

## 1. 现状：五个问题，按严重度排序

### 问题 1（致命）：默认模式下点击/滑动从未生效

`js_ui/src/pages/controller_control.tsx`

```ts
// 194-232 行：setScreenSize 的两条写入路径都被 isManual 包着
const unsubscribe = isManual ? ScreenCaptureService.onScreenFrame(...) : () => {};
const unsubscribeInfo = isManual ? ControlService.onScreenInfo(...) : () => {};

// 262 行守卫
if (localSize.width && ... && screenSize.width && screenSize.height) {
  ... // WebRTC 模式下永远进不来
}
```

WebRTC 是默认模式（`one_click_connect.tsx:55` `useState("screen")`），于是 `screenSize` 恒为 `{0,0}`，`sendClick` 一次都没被调用过。

**受控端一直在发 `screen_info`**（`control_service.dart:102-121`），主叫端 `processResponse` 也 emit 了——**只是没人订阅**。

### 问题 2（严重）：坐标链路有三重误差

| 误差源 | 位置 |
|---|---|
| `screen_info` 取 Flutter view `physicalSize`，分屏/折叠屏下是窗口尺寸 | `control_service.dart:104-107` |
| 采集分辨率 ≠ 屏幕分辨率（VirtualDisplay 封顶 1280×720） | `ScreenCapturePlugin.kt:312` |
| 客户端硬编码 `remoteX * 2` 兜底 | `controller_control.tsx:287,321` |

### 问题 3（严重）：注入层有会锁死的手势 bug

`RemoteControlAccessibilityService.performLongPress()`：

```kotlin
val stroke = GestureDescription.StrokeDescription(path, 0, duration, true)
//                                                                  ↑ willContinue
```

声明了 `willContinue = true` 但**从未 `continueStroke`**，系统侧该手势永久未完成 → 后续 `dispatchGesture` 被排队或丢弃 → 表现为"长按一次之后点什么都没反应"。

### 问题 4（中）：信令层把 SDP 广播给公网

```dart
// signaling_config.dart:29
defaultValue: 'test.mosquitto.org'
// signaling_service.dart:197
final topic = 'remote_control/signal/$deviceId/#';  // deviceId 是 6 位数字
```

任何人 `subscribe remote_control/signal/#` 即可获得全网 SDP 与 deviceId，也能向任意设备投递 offer。

### 问题 5（中）：代码结构改不动

| 类型 | 具体 |
|---|---|
| 依赖成环 | `signaling ↔ control`、`capture → screen_capture → control → webrtc → capture`、`webrtc_service → widgets`（服务反向依赖 UI） |
| 上帝对象 | `webrtc_service` 334 行干 5 件事；`control_service` 352 行干 4 件事 |
| 协议散落 | 13 个事件名三种风格（`connected` / `onClientConnected` 语义还相反），消息字符串硬编码在 6 个文件 |
| 状态四重真相 | `_busy` / `_isCaller` / `_activeSources` / `_isCapturing`，靠手动同步，已有三处"释放 busy"补丁 |

---

## 2. 目标与非目标

### 2.1 目标

| # | 目标 | 可测判据 |
|---|---|---|
| G1 | 点击准确可用 | 误差 < 半个图标；连续点 20 次无丢失 |
| G2 | 视频走硬件编解码 | 720p30 受控端 CPU < 10%；stats 里 codec 为 H264 |
| G3 | 手势能力完整 | 支持 tap / swipe / longPress / drag / pinch / key / text |
| G4 | 代码结构可维护 | `dart analyze` 无环；domain 层不依赖平台；有单测 |
| G5 | 信令不明文裸奔 | 抓包看不到明文 topic 与 SDP |

### 2.2 非目标

| 不做 | 原因 |
|---|---|
| iOS 作受控端 | 无公开系统级触摸注入 API |
| 跨公网纯无中心 | NAT 物理限制，必须 TURN 或带外 |
| 音频传输 / 文件传输 | 本期不涉及 |
| 自研视频通道（MediaCodec + 私有协议） | 需自行实现 NACK/FEC/拥塞控制，3–5 周，收益不匹配 |
| 实时双指缩放（跟随手指） | `continueStroke` 不支持中途加手指（附录 A.10.4） |

---

## 3. 改造一：视频通道

### 3.1 目标形态

```
受控端                                          控制端
MediaProjection
  └─ getDisplayMedia → MediaStream
       └─ H264 硬编 (MediaCodec)  ──RTP──►  硬解 (MediaCodec) → RTCVideoView
```

一条链路，无分叉。JPEG / base64 / DataChannel 分片全部删除。

### 3.2 改动清单

| 文件 | 动作 |
|---|---|
| `lib/services/config/rtc_config.dart` | 新增 codec 与分辨率策略配置；`iceServers` 移除 Google STUN（局域网用 host candidate） |
| `lib/services/peer/codec_policy.dart` | **新增**：H264 优先的 `setCodecPreferences` |
| `lib/services/peer/peer_session.dart` | `createOffer` / `createAnswer` 之前调用 codec policy |
| `lib/services/peer/encoder_tuner.dart` | 下采样倍数改为按宏块约束计算（§3.4） |
| `lib/services/control_service.dart` | 删 `sendScreenFrame`、`processResponse` 的 `screen_frame` 分支 |
| `lib/services/screen_capture_service.dart` | 瘦身为只保留 `startForegroundService` / `stopForegroundService` |
| `lib/services/webrtc_service.dart` | 删屏幕帧相关逻辑 |
| `js_ui/src/services/screen_capture_service.ts` | **删除** |
| `js_ui/src/pages/controller_control.tsx` | 删 `MANUAL_MODES` / `isManual` / `screenImage` / `onScreenFrame`；`screen_info` 订阅改为无条件 |
| `js_ui/src/pages/one_click_connect.tsx` | `SOURCE_OPTIONS` 移除"兼容"；删 controlee 端启动 JPEG 采集的分支 |
| `android/.../ScreenCapturePlugin.kt` | **保留**（Android 14+ 的 MediaProjection 前台服务在它里面），仅不再启动 JPEG 循环 |

> 注意：删 manual 时**必须**同时让 `screen_info` 订阅无条件生效，否则问题 1 会从"点不动"变成"永远点不动"。

### 3.3 codec 强制与验证

```dart
// 协商前把 H264 提到列表首位，其余保留作兜底
final caps = await getRtpSenderCapabilities('video');
final ordered = [ ...h264, ...others ];
await transceiver.setCodecPreferences(ordered);
```

**兜底是静默的** —— 回落 VP8 时代码照跑、画面照出，但已是软编。所以必须配验证：

| 手段 | 做法 | 可靠性 |
|---|---|---|
| stats | `getStats()` 的 `codecId` → `RTCCodecStats.mimeType` 应为 `video/H264` | 中 |
| logcat | 出现 `c2.*.avc.encoder` / `OMX.*.video.encoder.avc` | 高 |
| CPU | 720p30 受控端 CPU 占用个位数 | **最高**（软编会 30%+ 且发热） |

建链后固定输出一行：`[codec] negotiated=video/H264 encoder=c2.qti.avc.encoder`

### 3.4 分辨率：必须处理，否则编码器可能拒绝

`CapturePreset.screen` 的 `maxHeight` 是 720，但 `scaleResolutionDownBy` 只在 `maxHeight > 1080` 时生效 —— **720 档位下压根不下采样**。而 `getDisplayMedia` 忽略 constraints，直接给真实分辨率。

H264 Level 4.1 上限 8192 宏块：

| 分辨率 | 宏块 | 结论 |
|---|---|---|
| 1080×1920 | 8160 | ✅ 勉强 |
| 1080×2340 | 9996 | ❌ |
| 1080×2400 | 10200 | ❌ 超 25% |

**默认方案**：整数倍下采样 + 宏块约束

```
ratio = 1
while (macroblocks(screenW / ratio, screenH / ratio) > 8192) ratio++
```

结果：

| 屏幕 | ratio | 编码分辨率 | 宏块 |
|---|---|---|---|
| 1080×2400 | 2 | 540×1200 | 2550 |
| 1080×1920 | 1 | 1080×1920 | 8160 |
| 720×1600 | 1 | 720×1600 | 4500 |

为什么只取整数倍：`encoder_tuner.dart` 注释记录过实测——非整数下采样叠加降帧率会导致 MediaProjection 停帧（`captured 8 / 60s`，接收端全黑）。

**代价**：1080×2400 的机器编码成 540×1200，控制端看会比原始略糊。**这是本期唯一需要产品侧确认的观感取舍。**

### 3.5 验收标准

| 项 | 标准 |
|---|---|
| 建连 | 1080×2400 设备可建立连接，无 SDP 协商失败 |
| 画质 | 540×1200@30fps，文字可辨认 |
| 硬解 | logcat 有硬编器日志；stats codec 为 H264 |
| CPU | 受控端 720p30 编码时 < 10% |
| 延迟 | 端到端 < 150ms（局域网） |
| 稳定性 | 连续 30 分钟无停帧、无黑屏 |

---

## 4. 改造二：输入注入

### 4.1 不引库的结论（推翻初判）

初判建议 fork `X-SLAYER/flutter_accessibility_service`（MIT，45 stars）。读完源码后**推翻**，三个理由：

| 理由 | 说明 |
|---|---|
| 候选库的手势层比现有实现**更弱** | 它的 `GestureStroke` 无 `willContinue` 参数，连现有的 longPress 都做不了；而且 `dispatchGesture` await 到手势结束才返回，撑不住 60 次/秒的 MOVE |
| 通道部分我们**已经有了** | 现有 `AccessibilityControlPlugin` 已实现 5 个注入方法 + MethodChannel + service 注册 |
| 缺的恰好是库不提供的 | 拖拽会话、串行队列、坐标归一化——所有候选库（Vove7、flutter_accessibility_service）都不覆盖 |

所以"不要造轮子"的落点是：**命令层复用现有实现（本来就是轮子），只补 3 个缺失方法；会话层约 200 行，无可复用来源。**

### 4.2 能力现状与缺口

| 动作 | API | 现状 |
|---|---|---|
| 点击 | `dispatchGesture` 单 stroke | ✅ |
| 滑动 | 单 stroke 直线 | ✅ |
| 长按 | 单 stroke + duration | ⚠️ 有 bug（§1 问题 3） |
| 返回/主页/多任务 | `performGlobalAction` | ✅ |
| 文字输入 | `ACTION_SET_TEXT` | ✅ |
| **拖拽** | `willContinue` + `continueStroke` | ❌ 缺 |
| **双指缩放** | 多 stroke 同 `startTime` | ❌ 缺 |
| **屏幕度量** | `WindowManager.currentWindowMetrics` | ❌ 缺（坐标只能靠猜） |
| **注入队列** | 串行化 | ❌ 缺（并发会被丢弃） |

### 4.3 改动清单

| 文件 | 动作 |
|---|---|
| `RemoteControlAccessibilityService.kt` | 修 longPress 的 `willContinue`；新增 `DragSession`（continueStroke 状态机）、`pinch` |
| `AccessibilityControlPlugin.kt` | 新增 `injectDragStart/Move/End`、`injectPinch`、`getScreenMetrics`；注入迁到后台 `HandlerThread`；加串行队列 |
| `lib/services/control_service.dart` | 新增 `sendDragStart/Move/End`、`sendPinch`；坐标改归一化 |
| `lib/services/control/gesture_queue.dart` | **新增**：队列与合并策略 |
| `js_ui/src/pages/controller_control.tsx` | `PointerListener` 加 `onPointerMove`；双指手势识别 |

### 4.4 固有边界（需写进产品说明）

| 边界 | 原因 |
|---|---|
| 游戏/自绘界面**能点不能打字** | `ACTION_SET_TEXT` 依赖无障碍树，SurfaceView 无节点 |
| 银行/支付类拒绝交互 | 应用主动检测无障碍服务 |
| 外接显示器控不了 | `dispatchGesture` 无 `displayId` 参数 |
| 单次手势最长 60s | `getMaxGestureDuration()` |
| 拖拽中途不能加手指 | `continueStroke` 要求 stroke 数量完全一致 |
| `FLAG_SECURE` 画面黑但能操作 | 只挡截图不挡注入（安全键盘场景靠这个） |

### 4.5 关键实现约束

| 约束 | 后果 | 对策 |
|---|---|---|
| 拖拽期间并发 `dispatchGesture` | 当前会话被 cancel | 加锁，DRAGGING 态拒绝 tap |
| 网络断收不到 dragEnd | 触摸点永久按住，屏幕像死机 | 3 秒无 MOVE 自动收尾 |
| 手势 API 必须在非主线程 | 主线程调用会掉帧 | 后台 `HandlerThread` |
| 队列无上限 | 延迟累积雪崩 | 上限 8 条；tap 满了丢最旧；MOVE 只留最后一帧 |
| `dispatchGesture` 只返回 bool | 用户只看到"点了没反应" | 错误码归一化：`NOT_ENABLED` / `NO_ACCESS` / `BUSY` / `REJECTED` / `TIMEOUT` |

### 4.6 无障碍检测修正

现有 `isAccessibilityEnabled()` 判 `instance != null`，三种场景会误判：

| 场景 | instance | 实际 | 结果 |
|---|---|---|---|
| 服务崩溃 | null | 配置仍启用，系统会重绑 | 误报未启用 |
| App 刚启动未绑定 | null | 即将可用 | 误报未启用 |
| 用户真关了 | null | 已关闭 | 正确 |

用户跑去设置看到明明开着，App 却说没开 —— 体验事故。改为查 `AccessibilityManager.getEnabledAccessibilityServiceList()`，并把 `isEnabled`（系统里启用）与 `isReady`（此刻可注入）拆成两个语义。

### 4.7 验收标准

| 项 | 标准 |
|---|---|
| 点击精度 | 1080×2400 与 720×1600 两种设备上，误差 < 半个图标 |
| 长按 | 长按后立即点击仍生效（回归 §1 问题 3） |
| 拖拽 | 地图可拖动、列表可排序，跟手无明显延迟 |
| 缩放 | 图片可双指放大缩小 |
| 连续点击 | 快速连点 20 次，全部生效且不积压 |
| 断线保护 | 拖拽中断开网络，3 秒后触摸点自动释放 |
| 文本 | 微信/浏览器输入框可输入；游戏内失败有明确提示 |

---

## 5. 改造三：架构重构

### 5.1 目标分层

```
ui → app → domain
       ├→ transport → domain
       └→ platform  → domain
```

`domain/` 是纯 Dart，零 Flutter 依赖 —— 协议、坐标换算、状态机都放这里，可脱离设备单测。

### 5.2 目录结构

```
lib/
├── main.dart                    组合根：唯一装配点
├── domain/                      ★ 纯 Dart，可单测
│   ├── protocol/                peer_message / message_codec / input_command
│   ├── geometry/                screen_metrics / touch_mapper
│   └── session/                 session_state / capture_mode
├── transport/
│   ├── signaling/               signaling_transport(接口) / mqtt_signaling
│   └── media/                   peer_connection / control_channel / codec_policy
├── platform/
│   ├── capture/                 screen_source / camera_source / capture_controller
│   ├── inject/                  input_injector(接口) / android_input_injector
│   └── foreground_service.dart
├── app/                         remote_session / session_role / app_event
├── infra/                       event_bus / logger
└── ui/                          video_view / bridge(FuickJS 适配)
```

### 5.3 三个关键设计

**① 状态机取代四个散落标志**

```dart
enum SessionState { idle, signaling, negotiating, awaitingConsent, active, closed }
bool get isBusy => state != SessionState.idle && state != SessionState.closed;
```

`_busy` 变成派生值，"忘记释放 busy 导致被控端永不弹框"这一类 bug 在结构上不可能发生。

**② 坐标下沉到 platform 层**

上层只传 `NormalizedPoint`（0..1 定点），像素还原只发生在 `AndroidInputInjector` 内部。这样"点击偏移"只可能出现在 `TouchMapper` 一处，而它是纯函数，可单测穷举各种宽高比 / 旋转 / letterbox。

**③ 角色策略代替 isCaller 分支**

`ControllerRole` / `ControleeRole` 两个策略对象，`RemoteSession` 里不再出现 `if (isCaller)`（现在散落在 5 个文件）。

### 5.4 迁移步骤（每步可编译）

| 步 | 内容 | 断开 | 风险 |
|---|---|---|---|
| S1 | 建 `domain/`（纯新增，不接线） | — | 无 |
| S2 | `PeerSession` → `peer_connection`；抽出 `control_channel` 承接分片 | 环 2 | 中 |
| S3 | 拆 `ControlService` → `input_command` + `android_input_injector` + `control_bridge` | 环 1 | 中 |
| S4 | 拆 `WebRTCService` → 采集 / 事件 / codec policy | 环 3 | 中 |
| S5 | `RemoteSession` 接管协调，`SignalingService` 降级为纯 transport，删 `_busy` | — | **高** |

**S5 是全流程最高风险点**。建议拆成两小步：先让 `RemoteSession` 并行接管"能读不能写"（只观察不控制），验证状态机判断正确后再切换控制权。

每步完成后**删掉旧文件**，不留双份。双份是"改不动"的根源之一。

### 5.5 验收标准

| 项 | 标准 |
|---|---|
| 依赖 | `dart analyze` 通过；`services/` 下无相互 import 环；无 `import '../widgets/...'` |
| 可测 | `domain/` 下有单测，`flutter test` 可在无设备环境跑通 |
| 事件 | 事件名统一为 `<领域>.<动作>`，共 ≤ 10 个 |
| 行为 | 重构前后功能等价，无回归 |

---

## 6. 实施计划

### 6.1 阶段与依赖

```
P0 准备 ──► P1 视频 ──► P2 注入 ──► P3 架构 ──► P4 联调
              │           │
              └─ 验证硬编 ─┘
```

P1 与 P2 相互独立，可并行；但都要在 P3 之前完成，避免重构期间同时改功能。

### 6.2 每周里程碑

| 周 | 产出 | 可演示 |
|---|---|---|
| W1 | P1 完成 | 1080×2400 设备上视频建连、硬编验证通过 |
| W2 | P2 完成 | 拖拽地图、双指缩放、长按后仍可点 |
| W3 | P3 S1–S3 | 依赖环 1、2 断开，domain 单测通过 |
| W4 | P3 S4–S5 + P4 | 全功能回归通过，无环 |

### 6.3 需要先做的准备（P0）

- 两台真机：一台 1080×2400（问题最多）、一台低分辨率作对照
- 抓包环境（验证 §2.1 G5）
- 基线录屏：记录改造前的帧率 / 延迟 / CPU，用于对比

---

## 7. 风险登记册

| # | 风险 | 概率 | 影响 | 对策 |
|---|---|---|---|---|
| R1 | H264 分辨率超 Level 导致协商失败 | 高 | 高 | §3.4 宏块约束下采样 |
| R2 | 硬编回落软编且无感知 | 中 | 中 | §3.3 三重验证 + 日志固定输出 codec |
| R3 | 部分 ROM 限制无障碍手势（MIUI/EMUI） | 中 | 高 | 启动时自检 + 明确引导；`dispatchGesture` 返回 false 时回错误码 |
| R4 | 拖拽断网导致触摸点卡死 | 中 | 高 | 3 秒超时自动收尾 |
| R5 | S5 重构引入功能性回归 | 中 | 高 | 拆两小步；保留旧链路开关可回滚 |
| R6 | 公共 MQTT broker 不稳定 | 高 | 中 | 本次不解决，但需在发布前换自建（见 §8） |
| R7 | Android 后台被杀导致服务断开 | 中 | 中 | 前台服务 + 电池优化白名单引导 |
| R8 | 采集失败时用户只看到黑屏 | 中 | 中 | 采集失败直接报错断开，不留空壳连接 |

---

## 8. 待决策项

| # | 事项 | 建议默认 | 影响 |
|---|---|---|---|
| Q1 | 分辨率降采样 | 整数倍 + 宏块约束（§3.4） | 观感：1080×2400 编码为 540×1200，略糊 |
| Q2 | MQTT broker | 发布前换自建（TLS + 鉴权 + ACL）；本期可继续用公共的做开发 | 安全（问题 4） |
| Q3 | 跨公网 TURN | 本期不做；若目标用户常在蜂窝网络下使用则必须补 | 蜂窝用户可能连不上 |
| Q4 | 手势优先级 | 先拖拽（地图/列表刚需），缩放次之 | 排期 |
| Q5 | topic 加固（配对密钥派生） | 本期不做，与 Q2 一起评估 | 安全 |

> Q2 与 Q5 是同一个问题的两个层次：换 broker 解决"谁能连上来"，topic 派生解决"连上来能看见什么"。开发期可都不做，**发布前至少要解决 Q2**。

---

## 9. 附录索引

| 文档 | 内容 | 何时看 |
|---|---|---|
| `docs/architecture-v3.md` §1–§6 | 架构诊断细节、协议定义、迁移路径展开 | 做 P3 时 |
| `docs/architecture-v3.md` 附录 A | 注入层详解：能力矩阵、`continueStroke` 实现、队列、错误码、现成方案评估 | 做 P2 时 |
| `docs/P2P-remote-control-plan.md` | 信令与坐标链路的历史分析（含 MQTT topic 加固方案） | 做 Q2/Q5 时 |

---

## 10. 评审重点

如果时间有限，建议重点看这四处：

1. **§3.4 分辨率** —— 唯一影响观感的取舍，需要产品侧拍板（Q1）
2. **§4.1 不引库的结论** —— 与"不要造轮子"的直觉相反，理由需要认可
3. **§5.4 S5** —— 最高风险步骤，是否同意拆成两小步
4. **§8 Q2** —— 发布前换 broker 是否在本次范围内
