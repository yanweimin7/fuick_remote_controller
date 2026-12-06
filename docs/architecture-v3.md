# AnyLink 架构重新设计 v3

> 背景：现有 `lib/services/` 是一个"能跑但改不动"的结构 —— 依赖成环、上帝对象、协议散落、状态多重真相。  
> 本文档给出目标架构、关键接口、迁移路径。**不含具体实现代码**，只有设计约束。

---

## 1. 诊断：四个结构性问题

### *1.1* 依赖成环（3 个）

```
signaling_service.dart ──► webrtc_service.dart ──► control_service.dart
        ▲                                                  │
        └──────────────────────────────────────────────────┘
                        环 1：signaling ↔ control

capture/capture_coordinator.dart ──► screen_capture_service.dart
        ▲                                      │
        │                                      ▼
webrtc_service.dart ◄────────────────── control_service.dart
                        环 2：capture ↔ webrtc

webrtc_service.dart ──► ../widgets/rtc_video_view_wrapper.dart
                        环 3：服务层反向依赖 UI 层
```

环的直接后果：

- 任何一个类都没法单独测试（要起半套服务）；
- 改 `ControlService` 的构造函数会影响信令层；
- `WebRTCService` 里 import Widget，意味着"服务"这个抽象已经名不副实。

### 1.2 上帝对象

| 文件                       | 行数  | 实际承担                                  |
| ------------------------ | --- | ------------------------------------- |
| `webrtc_service.dart`    | 334 | 门面 + 采集编排 + 事件派发 + 数据路由 + 分片重组 + 状态广播 |
| `control_service.dart`   | 352 | 指令编解码 + 屏幕帧转发 + 坐标 + 事件转发 + 双端逻辑      |
| `signaling_service.dart` | 446 | MQTT 连接 + 会话管理 + 授权流程 + 忙碌锁 + 重连      |

`webrtc_service` 里 `_onDecoded()` 一段代码同时做：JSON 解析、分片重组、按 `isCaller` 分流到 `processCommand` / `processResponse`。四个关注点粘在一个方法里。

### 1.3 协议散落

DataChannel 上跑的是裸 JSON 字符串，`type` / `action` 常量硬编码在 6 个文件里：

```
'screen_info'  'screen_frame'  'stream_map'  '_chunk'
'click' 'swipe' 'longPress' 'key' 'text'
'webrtc_signal' 'offer' 'answer' 'candidate'
```

没有 schema、没有版本号、没有类型约束。改一个字段要全仓库搜字符串。

### 1.4 状态多重真相 + 事件命名混乱

会话状态分散在四处：

| 状态               | 所在                     |
| ---------------- | ---------------------- |
| `_busy`          | `SignalingService`     |
| `_isCaller`      | `PeerSession`          |
| `_activeSources` | `WebRTCService`        |
| `_isCapturing`   | `ScreenCaptureService` |

这些状态需要手动同步。现有代码里已经能看到补丁的痕迹：

```dart
// signaling_service.dart:47 —— 会话结束要手动释放 busy
WebRTCService().addSessionEndedListener(() { if (_busy) _resetSession(); });
// signaling_service.dart:119 —— broker 断线也要手动释放
client.onDisconnected = () { if (_busy) _resetSession(); };
```

两处漏一处，就是"被控端再也不弹授权框"——而这个 bug 的注释在代码里出现了三次。

事件名同样不统一：

| 现状                                             | 问题                           |
| ---------------------------------------------- | ---------------------------- |
| `connected` / `onClientConnected`              | 一个有 on 前缀一个没有，语义还相反（都是"连上了"） |
| `screen_info` / `screen_frame`                 | 下划线                          |
| `rtc_streams`                                  | 另一种下划线                       |
| `webrtc_local_signal` / `webrtc_remote_signal` | 内部信号泄漏到 UI 层                 |

共 13 个事件名，三种风格。

### 1.5 全局单例滥用

所有服务都是 `factory X() => _instance`，调用点直接 `WebRTCService().xxx()`。这使依赖关系完全隐式——从构造函数签名看不出谁依赖谁，只能靠 grep。

---

## 2. 设计目标

| 目标     | 判据                                                  |
| ------ | --------------------------------------------------- |
| 依赖单向无环 | `dart analyze` 无环；domain 层不 import `flutter_webrtc` |
| 单一协调者  | 只有一个类知道"会话现在处于什么阶段"                                 |
| 协议集中   | 消息类型在一处定义，编解码在一处实现                                  |
| 可单测    | `domain/` 下的代码能纯 Dart 跑，不需要设备                       |
| 角色对称   | Controller / Controlee 共用一套流程，差异用策略表达               |

---

## 3. 目标分层

```
┌──────────────────────────────────────────────────────────────┐
│ main.dart                                 组合根（唯一装配点）│
└──────────────────────────────────────────────────────────────┘
        │
┌───────▼────────┐   ┌──────────────┐   ┌──────────────┐
│   ui/          │   │   app/       │   │  platform/   │
│  视频渲染       │──►│  会话编排     │◄──│  采集/注入    │
│  JS 桥接        │   │  状态机       │   │  前台服务     │
└────────────────┘   └──────┬───────┘   └──────────────┘
                            │
              ┌─────────────┴─────────────┐
              ▼                           ▼
     ┌────────────────┐          ┌────────────────┐
     │  transport/    │          │  domain/       │
     │  信令 / 媒体    │─────────►│  协议 / 几何    │
     └────────────────┘          └────────────────┘
```

依赖方向：**只有向下，没有回头**。

```
ui ──► app ──► domain
         ├────► transport ──► domain
         └────► platform  ──► domain
```

`domain` 是最底层，不依赖任何东西（纯 Dart）。  
`transport` / `platform` 依赖 `domain` 的接口，不依赖 `app`。  
`app` 是唯一同时知道 transport 和 platform 的层。

### 3.1 目录结构

```
lib/
├── main.dart                        组合根：new 所有实现并注入
│
├── domain/                          ★ 纯 Dart，零 Flutter 依赖，可单测
│   ├── protocol/
│   │   ├── peer_message.dart        sealed class 消息族
│   │   ├── message_codec.dart       编解码 + 分片重组
│   │   └── input_command.dart       tap / swipe / drag / pinch / key / text
│   ├── geometry/
│   │   ├── screen_metrics.dart      宽高 + 旋转 + 像素密度
│   │   └── touch_mapper.dart        触点 → 归一化坐标（纯函数）
│   └── session/
│       ├── session_state.dart       idle / signaling / negotiating / active / closed
│       └── capture_mode.dart        screen / camera / both（不再有 manual）
│
├── transport/
│   ├── signaling/
│   │   ├── signaling_transport.dart    接口：connect / send / onSignal / close
│   │   └── mqtt_signaling.dart         MQTT 实现（唯一知道 topic 的地方）
│   └── media/
│       ├── peer_connection.dart        PC 封装（现 PeerSession 收敛）
│       ├── control_channel.dart        DataChannel + 分片 + 消息编解码
│       └── codec_policy.dart           H264 优先 / 硬件保证
│
├── platform/
│   ├── capture/
│   │   ├── screen_source.dart          getDisplayMedia
│   │   ├── camera_source.dart
│   │   └── capture_controller.dart     统一入口（合并现有两套采集）
│   ├── inject/
│   │   ├── input_injector.dart         接口（接收归一化坐标）
│   │   └── android_input_injector.dart 无障碍注入 + 手势队列
│   └── foreground_service.dart         MediaProjection 前台服务
│
├── app/
│   ├── remote_session.dart          ★ 唯一协调者 + 状态机
│   ├── session_role.dart            Controller / Controlee 策略
│   └── app_event.dart               对外事件（统一命名）
│
├── infra/
│   ├── event_bus.dart
│   └── logger.dart
│
└── ui/
    ├── video_view.dart              RTCVideoView + renderer 池
    └── bridge/
        ├── session_bridge.dart      FuickJS BaseFuickService
        └── control_bridge.dart      FuickJS BaseFuickService
```

---

## 4. 三个关键设计决策

### 4.1 会话状态机取代四个散落的状态标志

```dart
enum SessionState {
  idle,           // 未连接
  signaling,      // 信令已连，等待发起/接收
  negotiating,    // SDP 交换中
  awaitingConsent,// 已收 offer，等被控端用户点"允许"
  active,         // DataChannel 就绪
  closed,
}
```

**关键收益**：原来的 `_busy` 变成 `state != idle` 的派生值。

```dart
bool get isBusy => state != SessionState.idle && state != SessionState.closed;
```

不再需要"会话结束要记得释放 busy""断线要记得释放 busy"这类补丁——状态机自己保证只有一个真相。这一类 bug（被控端永不弹框）从此不可能发生。

状态转移集中在一处：

```
idle ──connect──► signaling ──recvOffer──► awaitingConsent
                     │                          │
                  sendOffer                 accept │ reject
                     ▼                          ▼      ▼
                negotiating ──dcOpen──► active    closed
                     │                      │
                  failed                    │
                     ▼                      ▼
                  closed ◄──────────────  closed
```

### 4.2 归一化坐标下沉到 platform 层

现在坐标系是三个层都在算：受控端发 `width/height`、控制端 JS 算 `contain` 缩放、受控端再把像素交给 `dispatchGesture`。任何一层出错都表现为"点不准"，且没法定位。

新设计把边界划死：

```dart
// domain/geometry/touch_mapper.dart —— 纯函数，可单测
class TouchMapper {
  static NormalizedPoint map({
    required Offset localTouch,
    required Size viewport,
    required ScreenMetrics remote,
  });
}
```

```dart
// platform/inject/input_injector.dart —— 只认归一化坐标
abstract interface class InputInjector {
  ScreenMetrics get metrics;              // 自己取真实屏幕尺寸，不靠上层传

  Future<bool> tap(NormalizedPoint p);
  Future<bool> swipe(NormalizedPoint from, NormalizedPoint to, Duration d);
  Future<bool> dragStart(NormalizedPoint p);
  Future<bool> dragMove(NormalizedPoint p);
  Future<bool> dragEnd(NormalizedPoint p);
  Future<bool> pinch(NormalizedPoint center, double ratio, Duration d);
  Future<bool> key(RemoteKey k);
  Future<bool> text(String value);
}
```

约束：

- JS 层只传原始触点和 viewport，不碰像素；
- `RemoteSession` 只转发 `NormalizedPoint`；
- 像素还原只发生在 `AndroidInputInjector` 内部。

**收益**：`touch_mapper` 用纯 Dart 单测覆盖各种宽高比 / 旋转 / letterbox，不需要真机。这是目前最难测也最容易出错的逻辑。

### 4.3 角色对称：策略代替分支

现在 `isCaller` 分支散落在 5 个文件（`peer_session` / `webrtc_service` / `control_service` / `signaling_service` / JS）。

新设计用策略对象收口：

```dart
abstract interface class SessionRole {
  /// 本端是否发起 offer
  bool get initiatesOffer;

  /// 建链前需要做什么（控制端预留 transceiver / 被控端挂载采集）
  Future<void> onPrepare(RemoteSession ctx);

  /// 收到对端消息如何处理
  Future<void> onMessage(RemoteSession ctx, PeerMessage msg);
}
```

- `ControllerRole`：预留 recvonly、发 offer、把 `ControlMessage` 发出去、处理 `Ack` / `ScreenInfo`
- `ControleeRole`：挂采集、回 answer、把收到的 `ControlMessage` 交给 `InputInjector`

`RemoteSession` 里不再出现 `if (isCaller)`，只有 `role.onMessage(...)`。

---

## 5. 协议集中化

### 5.1 消息定义

```dart
sealed class PeerMessage {
  const PeerMessage();
}

final class HelloMessage extends PeerMessage {
  final int protocolVersion;
  final Set<Capability> capabilities;
}

final class ControlMessage extends PeerMessage {
  final int seq;
  final InputCommand command;
}

final class AckMessage extends PeerMessage {
  final int seq;
  final bool ok;
  final String? error;
}

final class ScreenInfoMessage extends PeerMessage {
  final ScreenMetrics metrics;
}

final class StreamMapMessage extends PeerMessage {
  final Map<String, String> trackToStream;
}
```

`sealed class` 的好处：`switch` 时编译器强制穷尽，新增消息类型会直接编译报错——不会再出现"发了但没人处理"（正是当前 `screen_info` 的处境）。

### 5.2 编码集中

```dart
class MessageCodec {
  Uint8List encode(PeerMessage msg);          // 二进制，非 JSON
  Stream<PeerMessage> decode(Stream<Uint8List> raw);  // 内含分片重组
}
```

- 分片逻辑从 `WebRTCService._chunkCache` 搬到这里，DataChannel 之外不再有分片代码；
- 用二进制帧而非 JSON：`tap` 从 ~50 字节降到 6 字节，且省掉每秒上百次 JSON 解析；
- 协议带 `protocolVersion`，为将来兼容留口子。

### 5.3 事件统一命名

| 现在                                             | 改后                                                       |
| ---------------------------------------------- | -------------------------------------------------------- |
| `connected` / `onClientConnected`              | `session.active`                                         |
| （无）                                            | `session.stateChanged`                                   |
| `control_request` / `control_rejected`         | `session.permissionRequest` / `session.permissionDenied` |
| `rtc_streams`                                  | `peer.remoteStreamsChanged`                              |
| `screen_info`                                  | `peer.screenMetricsChanged`                              |
| `screen_frame`                                 | **删除**（走视频流）                                             |
| `webrtc_local_signal` / `webrtc_remote_signal` | **删除**（内部实现细节，不再暴露）                                      |
| `command_response`                             | `control.acknowledged`                                   |

规则：`<领域>.<动作>`，全小驼峰，不使用 `on` 前缀。

---

## 6. 迁移路径

分 5 步，**每步结束都能编译通过**，避免长时间处于"改一半不能用"的状态。


| 步 | 内容 | 产出 | 风险 |
|---|---|---|---|
| **S1** | 建 `domain/`：协议、几何、状态枚举 + 单测 | 纯新文件，不接线 | 无（不动现有代码） |
| **S2** | `PeerSession` → `transport/media/peer_connection.dart`；抽出 `control_channel.dart` 承接分片 | 环 2 断开 | 中（DataChannel 是主链路） |
| **S3** | 拆 `ControlService`：`input_command`(domain) + `android_input_injector`(platform) + `control_bridge`(ui) | 环 1 断开 | 中（注入是核心功能） |
| **S4** | 拆 `WebRTCService`：采集→`platform/capture`，事件→`app/app_event`，codec→`codec_policy` | 环 3 断开 | 中 |
| **S5** | `RemoteSession` 接管协调职责，`SignalingService` 降级为纯 transport，删 `_busy` | 状态机上线 | 高（动主流程） |

每步完成后**删掉旧文件**，不留双份实现。双份是"改不动"的根源之一。

### 6.1 与视频改造的先后顺序

建议 **先做视频改造（H264 + 硬解 + 删 manual），再做重构**。

理由：
- 视频改造有真实的不确定性（codec 协商是否成功、硬解是否生效、分辨率是否超 Level），这是**技术风险**，应该先验证；
- 重构是纯结构调整，不含不确定性，晚做不影响；
- 若先重构再改视频，一旦视频方案走不通，重构白做一轮。

顺序：

```
① 视频改造（3–4 天）→ 验证硬编硬解 → ② S1–S5 重构（5–7 天）
```

---

## 7. 可测试性收益

重构最实际的回报不是"代码好看"，而是这些逻辑终于能测：

| 逻辑 | 现在 | 重构后 |
|---|---|---|
| 坐标映射（letterbox / 旋转 / 各种宽高比） | 只能在真机上肉眼看用户点得准不准 | `touch_mapper_test.dart` 纯函数断言 |
| 消息分片与重组 | 混在 `WebRTCService`，要起 PC | `message_codec_test.dart` |
| 状态机转移（含异常路径） | 靠手工复现"卡在 busy" | `session_state_test.dart` |
| 手势编码 | 硬编码字符串 | `input_command_test.dart` |

---

## 8. 不作为（明确排除）

- **不引入状态管理框架**（Riverpod / Bloc）。这套逻辑是单会话、事件驱动，手写状态机足够，引框架反而增加一层要理解的抽象。
- **不改成多会话**。当前产品形态是"一对一远控"，`RemoteSession` 单例语义不变。
- **不动 FuickJS 的 `BaseFuickService` 注册机制**。`ui/bridge/` 保留单例注册，但只做参数翻译和事件转发，不含业务。
- **不重写 native 层**。Kotlin 侧插件结构合理，只需按新接口补 `dragStart/Move/End`、`pinch`、`getScreenMetrics`。

---

# 附录 A：输入注入层设计

> 对应 §3 的 `platform/inject/`，是 §4.2「坐标下沉」的落地展开，也是当前功能缺口最大的部分。

## A.1 技术选型：为什么只能用无障碍

Android 上注入触摸有五条路，能用于产品的只有一条：

| 方式 | 免 root | 授权成本 | 单次延迟 | 产品可用 |
|---|---|---|---|---|
| **AccessibilityService.dispatchGesture** | ✅ | 用户手动开一次 | 10–30ms | ✅ 唯一现实选择 |
| `adb shell input tap` | ✅ 但要连电脑 | 每次开机重连 | 100–300ms | ❌ 仅调试 |
| Shizuku + shell | ✅ | 装 Shizuku 并授权 | 100–200ms | ⚠️ 辅助 |
| root + `sendevent` | ❌ | root | 5–20ms | ❌ |
| `InputManager.injectInputEvent` | ❌ | 需 system 签名 | <10ms | ❌ 系统应用专属 |

`input tap` 慢在每次都要 fork 一个 `app_process` 起 shell，连续手势完全不可用。

**必须同时记住**：无障碍负责"控"，MediaProjection 负责"看"，两者独立授权、互不替代。录屏拿不到注入权，无障碍也看不到画面。

## A.2 能力矩阵

| 动作 | API | 现有 | 待补 |
|---|---|---|---|
| 点击 | `GestureDescription` 单 stroke | ✅ | 时长可调 |
| 滑动 | 单 stroke 直线 | ✅ | 贝塞尔路径更接近人手 |
| 长按 | 单 stroke + duration | ⚠️ **有 bug** | 见 A.5 |
| 拖拽 | `willContinue` + `continueStroke` 序列 | ❌ | 见 A.5 |
| 双指缩放 | 多 stroke 同 `startTime` | ❌ | 见 A.6 |
| 返回/主页/多任务 | `performGlobalAction` | ✅ | — |
| 文字输入 | `ACTION_SET_TEXT` | ✅ | 见 A.3 |

### A.3 能力边界（必须写进产品说明）

| 边界 | 原因 | 表现 |
|---|---|---|
| 游戏/自绘界面**能点不能打字** | `ACTION_SET_TEXT` 依赖无障碍树，SurfaceView 无节点 | 输入框点开了但打不进字 |
| 银行/支付类 App 拒绝交互 | 应用主动检测无障碍服务 | 点了没反应 |
| 外接显示器控不了 | `dispatchGesture` 无 `displayId` 参数，只作用于默认显示 | 副屏画面正常但操作无效 |
| 系统锁屏密码无法输入 | 安全策略 | — |
| 单次手势最长 60s | `GestureDescription.getMaxGestureDuration()` | 超时必须分段 |

**关键区分**：`FLAG_SECURE` 影响的是**截图**（画面变黑），**不影响注入**——仍然点得动，只是看不见。远程操作安全键盘场景时要靠这个特性。

## A.4 授权与检测

### 无法代码开启

`WRITE_SECURE_SETTINGS` 是系统签名权限，第三方 App 拿不到。只能跳转引导：

```kotlin
Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
```

### 现有检测方式有缺陷

```kotlin
// 现状：RemoteControlAccessibilityService.instance != null
```

这个判据不可靠。三种误判：

| 场景 | `instance` | 实际 | 结果 |
|---|---|---|---|
| 服务崩溃 | null | 配置仍启用（系统会重绑） | 误报未启用 |
| App 刚启动、服务未绑定 | null | 即将可用 | 误报未启用 |
| 用户在设置里关掉 | null | 已关闭 | 判断正确 |

用户去设置里看到明明是开的，App 却说没开——这是体验事故。

正确做法查系统配置：

```kotlin
val am = getSystemService(AccessibilityManager::class.java)
val enabled = am.getEnabledAccessibilityServiceList(
    AccessibilityServiceInfo.FEEDBACK_ALL_MASK
).any {
    it.resolveInfo.serviceInfo.packageName == context.packageName
}
```

`instance != null` 只用于判断"现在能不能立即注入"，与"是否已启用"是两个问题，不要混用。

### 授权时机

现在流程是"连上之后才校验无障碍"，用户点了半天没反应才知道没开。应改为**发起连接前预检**，未开启时直接引导跳转，不进建链流程。

## A.5 手势会话：拖拽

### 现有长按的 bug

```kotlin
// 现状（错误）
val stroke = GestureDescription.StrokeDescription(path, 0, duration.toLong(), true)
//                                                                      ↑ willContinue
```

`willContinue = true` 声明"这个手势没结束，后面会续"，但代码里**从未调用 `continueStroke`**。系统侧该手势永久处于未完成状态：

- 占用手势槽位不释放；
- 后续 `dispatchGesture` 被排队、合并或直接 cancel；
- 表现为"长按一次之后点什么都没反应"。

修法：普通长按根本不需要 `willContinue`：

```kotlin
val stroke = GestureDescription.StrokeDescription(path, 0, duration.toLong())
```

### 拖拽的正确实现

`continueStroke` 有个硬约束：**必须在当前 stroke 结束前调用**，否则抛 `IllegalStateException`。所以不能靠定时器轮询，必须由 `onCompleted` 回调驱动。

```kotlin
private var activeStroke: GestureDescription.StrokeDescription? = null
private var pendingPath: Path? = null
private var strokeInFlight = false
private var lastPoint: PointF? = null
private var endRequested = false

fun onMove(x: Float, y: Float) {
    val last = lastPoint ?: return
    pendingPath = Path().apply { moveTo(last.x, last.y); lineTo(x, y) }
    lastPoint = PointF(x, y)
    if (!strokeInFlight) flush()
}

private fun flush() {
    val path = pendingPath ?: return
    pendingPath = null

    val prev = activeStroke ?: return
    // 若已请求结束，最后一段用 willContinue = false 收尾
    val willContinue = !endRequested
    val next = prev.continueStroke(path, 0, SEGMENT_MS, willContinue)
    activeStroke = next
    strokeInFlight = true

    val accepted = dispatchGesture(
        GestureDescription.Builder().addStroke(next).build(),
        object : GestureResultCallback() {
            override fun onCompleted(g: GestureDescription?) {
                strokeInFlight = false
                when {
                    pendingPath != null -> flush()        // 还有新坐标，接着续
                    endRequested -> reset()               // 收尾完成
                }
            }
            override fun onCancelled(g: GestureDescription?) {
                // 被系统打断（来电、切前台等），必须重置，否则触摸点卡住
                reset()
            }
        },
        null,
    )

    if (!accepted) reset()
}
```

关键约束：

| 约束 | 说明 |
|---|---|
| 单段时长 `SEGMENT_MS` | 建议 16ms（一帧），太短增加调度开销，太长手感发黏 |
| 拖拽期间禁止其他手势 | 任何并发 `dispatchGesture` 都会 cancel 当前会话，必须加锁 |
| 超时保护 | 3 秒无新 `onMove` 自动收尾。网络断了不保护，触摸点会**永久按住**，屏幕看起来卡死 |
| 60s 上限 | 长拖拽要主动分段重置会话 |

### 双指缩放

```kotlin
fun pinch(cx: Float, cy: Float, startSpan: Float, endSpan: Float, duration: Long) {
    val a = Path().apply { moveTo(cx, cy - startSpan / 2); lineTo(cx, cy - endSpan / 2) }
    val b = Path().apply { moveTo(cx, cy + startSpan / 2); lineTo(cx, cy + endSpan / 2) }
    // 两个 stroke 必须同一 startTime，才会被识别为双指
    dispatchGesture(
        GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(a, 0, duration))
            .addStroke(GestureDescription.StrokeDescription(b, 0, duration))
            .build(),
        null, null,
    )
}
```

并发 stroke 上限由 `GestureDescription.getMaxStrokeCount()` 给出（当前为 10），双指远够用。

**但 pinch 只能一次性 dispatch，不能实时跟随。** 原因见 A.10 引用的 `continueStroke` 限制：新手势必须包含上一手势的**全部** stroke 且数量完全一致，因此无法在拖拽中途"再加一根手指"。想实现"按住拖动时突然双指"这种交互，`dispatchGesture` 做不到。

## A.6 串行队列与限流

`dispatchGesture` 不允许并发，撞上就丢。所有注入必须过一条单线程队列。

```dart
class GestureQueue {
  static const int capacity = 8;

  /// tap：队列满时丢最旧（保新不保旧，否则延迟累积到不可用）
  /// drag 会话：整体不可拆，但 MOVE 可合并 —— 只保留最后一帧坐标
  Future<InjectionResult> submit(InputCommand cmd);
}
```

| 规则 | 原因 |
|---|---|
| 上限 8 条 | 超过这个数说明网络或注入已经跟不上，再排队只会让延迟雪崩 |
| `tap` 满则丢最旧 | 用户连点 5 下，最关心的是最后一下落在哪 |
| `dragMove` 合并 | 拖拽产生 60 次/秒的坐标，注入端处理不过来时只需最新值 |
| `dragStart/End` 不可丢 | 丢了就是手势悬挂或触摸点卡死 |
| 队列深度上报 | 控制端 UI 可显示"网络拥塞"，比无反馈地变慢好 |

## A.7 错误码

`dispatchGesture` 只返回 bool，信息量不够。注入层要把失败原因归一化成错误码回传控制端，否则用户只会看到"点了没反应"。

| code | 触发条件 | UI 提示 |
|---|---|---|
| `NOT_ENABLED` | 无障碍未启用 | 引导跳设置页 |
| `NO_ACCESS` | 服务在但当前 App 拒绝交互 | "该应用限制远程操作" |
| `BUSY` | 队列满 / 拖拽会话进行中 | 静默丢弃 tap，不打扰用户 |
| `REJECTED` | `dispatchGesture` 返回 false | 通常被其他手势占用，重试一次 |
| `TIMEOUT` | 手势超时自动收尾 | 无提示，自动恢复 |

## A.8 坐标系约定

`dispatchGesture` 接收**屏幕绝对像素**，原点为当前显示左上角，旋转后宽高互换。

因此：

- `ScreenMetrics` 必须带 `rotation`，旋转时主动重发 `ScreenInfoMessage`；
- `InputInjector` 自己取屏幕尺寸（`WindowManager.currentWindowMetrics.bounds`），不接受上层传入；
- 上层只传 `NormalizedPoint`（0..1 定点，u16 量化），像素还原只发生在注入层内部。

这条边界一旦守住，"点击偏移"就只可能出现在 `TouchMapper` 一处，而它是纯函数，可以单测穷举。

## A.9 Dart 侧接口

```dart
abstract interface class InputInjector {
  /// 自己取，不依赖上层
  Future<ScreenMetrics> currentMetrics();

  Future<InjectionResult> tap(NormalizedPoint p);
  Future<InjectionResult> swipe(NormalizedPoint from, NormalizedPoint to, Duration d);

  Future<InjectionResult> dragStart(NormalizedPoint p);
  Future<InjectionResult> dragMove(NormalizedPoint p);
  Future<InjectionResult> dragEnd(NormalizedPoint p);

  Future<InjectionResult> pinch(NormalizedPoint center, double ratio, Duration d);
  Future<InjectionResult> key(RemoteKey k);
  Future<InjectionResult> text(String value);

  /// 是否可立即注入（≠ 是否已启用）
  Future<bool> isReady();

  /// 是否已在系统设置中启用
  Future<bool> isEnabled();
}
```

`isReady` 与 `isEnabled` 分离，对应 A.4 里那三类误判。

未来若做 iOS 只读模式，提供一个全部返回 `NOT_SUPPORTED` 的 `NoopInputInjector` 即可，`RemoteSession` 无感知。

## A.10 现成方案评估（"不要造轮子"的结论）

### A.10.1 候选清单

| 项目 | 形态 | 覆盖 | 许可证 | 可用性 |
|---|---|---|---|---|
| [Vove7/Android-Accessibility-Api](https://github.com/Vove7/Android-Accessibility-Api) | Kotlin 库 | `click` / `longClick` / `swipe` / `gesture(points)` / 多指 `gestures` / `setScreenSize` 相对坐标 | 开源 | 需自行桥接 MethodChannel |
| [X-SLAYER/flutter_accessibility_service](https://github.com/X-SLAYER/flutter_accessibility_service) | **Flutter 插件** | 权限检测 / 事件流 / 节点操作 / overlay / `dispatchGesture`（1.2.0 起） | MIT | 可直接依赖或 fork |
| [SpaceDesk](https://github.com/0xrushi/Open-SpaceWalker-Desk) | 完整 App | 屏幕共享 + 触摸注入，H.264 + UDP + mDNS + `continueStroke` 分段 | 未标注 | 架构参考，不可抄代码 |
| AutoAction / RealHandsFree | 完整 App | 自动化脚本 / 手势识别控制 | 各异 | 仅参考 |

### A.10.2 关键区分：命令层有库，会话层没有

| 层次 | 内容 | 有现成库吗 |
|---|---|---|
| 命令层 | tap / swipe / longClick / pinch 的 `GestureDescription` 构造 | ✅ 有 |
| **会话层** | 拖拽 `continueStroke` 状态机、`onCompleted` 驱动、超时收尾 | ❌ 无 |
| **调度层** | 串行队列、MOVE 合并、队列满丢最旧 | ❌ 无 |
| **适配层** | 坐标归一化、旋转、异步坐标乱序 | ❌ 无 |

原因是定位差异：这些库面向**自动化脚本** —— 调用同步、低频、由本地脚本驱动。远程控制是**异步、高频、坐标来自网络且可能断线乱序**。"手指按住拖三秒、中途网络抖一下、最后收到一个迟到坐标"这种场景，没有通用库会替你处理。

### A.10.3 flutter_accessibility_service 源码评估

**许可证 MIT**，fork 合法。但它的手势 API 有三个硬缺陷：

```dart
GestureStroke(
  path: List<GesturePoint>,   // ← 缺陷 1
  startTime: int,
  duration: int,              // ← 缺陷 2
)
// 没有 willContinue 参数       ← 缺陷 3
```

| 缺陷 | 后果 |
|---|---|
| **无 `willContinue`** | 无法做实时拖拽。每段手势都是独立的按下-抬起，"拖"会变成"连续点" |
| **`dispatchGesture` 返回 `Future<bool>` 且 await 完成** | 每个手势阻塞到结束（tap 100ms）。远程控制需要 60 次/秒的 MOVE，这个模型撑不住 |
| **path 是 `List<GesturePoint>` 而非 Android `Path`** | 只能线性插值，做不了贝塞尔曲线，滑动手感生硬 |

**维护状况**（截至 2026-11）：

| 指标 | 值 |
|---|---|
| Stars | 45 |
| 日下载 | 18 |
| 年提交 | 12 次 |
| 活跃周 | 52 周中只有 2 周 |
| 最长静默 | 42 周 |

**结论：fork 做地基，但手势层必须重写。**

可复用的部分（这些自己搭约 300–400 行）：

- MethodChannel 双向通道 + EventChannel 事件流
- 无障碍服务注册与生命周期
- `isAccessibilityPermissionEnabled` / `requestAccessibilityPermission`（跳设置页并等待结果）
- `res/xml/accessibilityservice.xml` 配置模板（已含 `canPerformGestures="true"`）
- Android 14 适配

必须自己写的部分：

- `continueStroke` 拖拽会话（A.5）
- 非阻塞 dispatch + `GestureResultCallback` 驱动
- 串行队列与 MOVE 合并（A.6）
- 错误码归一化（A.7）

### A.10.4 两个补充约束

**① 手势 API 必须在非主线程调用**

Vove7 库文档明确要求"代码必须执行于非主线程"。而 MethodChannel 回调默认跑在 main thread，直接 `dispatchGesture` 会引起轻微掉帧。注入层需要一个后台 `HandlerThread`。

**② `continueStroke` 的三条硬性条件**

来自 [TouchInjector 的实测分析](https://github.com/emanuele-f/TouchInjector/blob/master/docs/inject_touch_events.md)（官方文档未写明）：

1. 上一手势必须至少有一个 stroke 设置了 `willContinue`；
2. 新手势必须包含上一手势的**全部** stroke，不多不少；
3. 每条路径必须从上一段路径的终点开始。

第 2 条直接封死了"中途加手指"，因此 pinch 只能一次性执行。违反任一条会触发 `onCancelled` 而不是报错 —— 表现为"手势莫名中断"，很难排查。

### A.10.5 最终选型

```
fork X-SLAYER/flutter_accessibility_service（MIT）
    ├─ 保留：通道 / 权限 / service 配置 / 生命周期
    └─ 重写：手势层 → 替换为 A.5 的会话状态机 + A.6 的队列
```

不引 Vove7 的原因：它需要自己搭 MethodChannel 桥接，工作量与自建 plugin 相当，而会话层它同样不提供。

不引 SpaceDesk 的原因：它不是库；且未标注许可证，只能参考设计不能抄代码。但它验证了两件重要的事 —— 归一化坐标传递方向正确，以及 `continueStroke` 分段（它用 90ms）确实能做出可用的拖拽手感。

**风险提示**：fork 之后要自己维护。上游 42 周没有提交，不要指望它跟进 Android 新版本的行为变更。
