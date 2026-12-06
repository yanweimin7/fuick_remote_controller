# AnyLink 改造技术方案 v2：保留 MQTT 信令，补齐远控能力

> 前提变更：v1 以「完全去中心化」为目标，主张拆掉 MQTT。**该前提已放弃** —— MQTT 作为信令层保留。
> 本文档因此重新排序：不再讨论「怎么去 MQTT」，而是讨论「MQTT 留下的情况下，怎么让点击、滑动真正可用」。
>
> 适用范围：受控端 Android（iOS 受控不可行，见 §7.3）。

---

## 0. 结论先行

| 判断 | 内容 |
|---|---|
| MQTT 可以保留 | 但**必须换掉公共测试 broker**，并给 topic 加配对密钥派生，否则等于把 SDP 广播给全网 |
| MQTT 不解决的事 | ① 点击精度 ② 手势能力 ③ 身份稳定 ④ 跨网 NAT（仍然要 STUN/TURN） |
| **最紧急的问题** | 默认 WebRTC 模式下 `screenSize` 恒为 0，**点击/滑动代码从未被执行** |
| 改造性质 | 增量改造，不推翻现有分层（`SignalingService` / `WebRTCService` / `PeerSession` 结构保留） |
| 工期 | 补齐「能点、点得准、能拖能缩」约 6–8 天；信令加固 3 天；其余可排后 |

一句话：**MQTT 不是瓶颈，坐标链路和注入层才是。**

---

## 1. 现状不是「缺功能」，是「功能断了」

### 1.1 点击为什么点不动

`js_ui/src/pages/controller_control.tsx`：

```ts
// 194-223 行：帧订阅只在 manual 模式建立
const unsubscribe = isManual ? ScreenCaptureService.onScreenFrame(...) : () => {};
//                        ↑ 内部 setScreenSize / setOriginalScreenSize

// 225-232 行：screen_info 订阅同样只在 manual
const unsubscribeInfo = isManual ? ControlService.onScreenInfo((info) => {
  setScreenSize({ width: info.width, height: info.height });
}) : () => {};

// 262 行：守卫
if (localSize.width && localSize.height && screenSize.width && screenSize.height) {
  ...  // ← WebRTC 模式下永远进不来
}
```

WebRTC 是默认模式（`one_click_connect.tsx:55` `useState("screen")`）。所以：

| 模式 | 画面 | 点击/滑动 |
|---|---|---|
| WebRTC（默认） | ✅ 有 | ❌ **完全失效**，`screenSize` 恒 0 |
| Manual | ✅ 有 | ⚠️ 可用，但依赖 `* 2` 硬编码兜底 |

受控端其实一直在发数据 —— `control_service.dart:102-121` 在 DataChannel open 时发出：

```dart
{'type': 'screen_info', 'width': ..., 'height': ..., 'pixelRatio': ...}
```

主叫端 `processResponse`（`control_service.dart:295`）也正确 emit 了 `screen_info` 事件。**只是没人订阅。** 差的就是一个 `isManual` 判断。

### 1.2 修完之后还有三个精度问题

即使把订阅放开，坐标仍然不准，因为：

| 问题 | 位置 | 后果 |
|---|---|---|
| `screen_info` 的 width/height 取自 `PlatformDispatcher.instance.views.first.physicalSize` | `control_service.dart:104-107` | 分屏 / 折叠屏 / 后台态下是**窗口**尺寸，不是屏幕尺寸 |
| 采集分辨率 ≠ 屏幕分辨率 | `ScreenCapturePlugin.kt:312` `captureWidth = screenWidth * scale`（封顶 1280×720） | 1080×2400 的机器，画面是 720×1600，两者差 1.5× |
| 控制端 `* 2` 兜底 | `controller_control.tsx:287,321` | 把 2x 像素比写死，遇到 3x 屏（多数旗舰）就偏一半 |

第三条是双重错误：既假设了像素比，又忽略了 `contain` 缩放已经算过一次。

---

## 2. 坐标链路：一次改对，后面不再返工

### 2.1 原则

**控制端只发 0..1 归一化坐标，受控端用自己的真实屏幕尺寸还原。**

理由：
- 控制端不需要知道对方分辨率，也不需要知道采集分辨率；
- 旋转、分辨率变化、采集档位切换都不用重新协商；
- `u16` 定点（0..65535）精度足够（4K 屏也有 0.06px 分辨率），比 double 省一半字节。

### 2.2 受控端上报

DataChannel open 时发一次，**旋转/尺寸变化时重发**：

```dart
// control_service.dart
Map<String, dynamic> _buildScreenInfo() {
  return {
    'type': 'screen_info',
    'screenW': bounds.width(),     // 见 §2.4 原生取法
    'screenH': bounds.height(),
    'rotation': rotation,          // 0/90/180/270
    'captureW': _captureWidth,     // 仅用于日志与排障，映射时用不到
    'captureH': _captureHeight,
  };
}
```

### 2.3 控制端换算（一份公式，两处共用）

```ts
// 输入：localPos（本地触点）、localSize（画面容器尺寸）、screen（受控端屏幕宽高）
function toNormalized(localX: number, localY: number) {
  const aspect = screen.screenW / screen.screenH;
  // contain 适配
  let renderW = localSize.width;
  let renderH = localSize.width / aspect;
  if (renderH > localSize.height) {
    renderH = localSize.height;
    renderW = localSize.height * aspect;
  }
  const offsetX = (localSize.width - renderW) / 2;
  const offsetY = (localSize.height - renderH) / 2;

  const u = (localX - offsetX) / renderW;  // 0..1
  const v = (localY - offsetY) / renderH;  // 0..1
  return { u, v };  // 越界要 clamp，别让边界外的触摸打出屏幕
}
```

受控端还原：

```dart
final x = u.clamp(0, 1) * screenW;
final y = v.clamp(0, 1) * screenH;
await service.performClick(x, y);
```

这样 `originalScreenSize`、`* 2`、双重缩放三处逻辑可以整体删掉。

### 2.4 屏幕尺寸的正确取法（原生侧）

```kotlin
// API 30+
val wm = context.getSystemService(WindowManager::class.java)
val bounds = wm.currentWindowMetrics.bounds          // 含系统栏，全屏物理像素
val rotation = context.display?.rotation ?: Surface.ROTATION_0
```

- 不要用 `DisplayMetrics.getRealMetrics()`（已废弃）；
- 不要用 Flutter 的 `physicalSize`（是 Flutter view 的窗口，不是屏幕）；
- 折叠屏 / 分屏下 `bounds` 才是真实可交互区域，与 `dispatchGesture` 坐标系一致。

### 2.5 旋转

`AccessibilityService` 里监听 `Configuration` 变化（`onConfigurationChanged`），旋转后主动推一帧新的 `screen_info`。控制端收到后重算 aspect，不需要重连。

---

## 3. 手势能力：从「能点」到「好用」

### 3.1 先修一个会让整个注入层失效的 bug

`RemoteControlAccessibilityService.performLongPress()`：

```kotlin
// 现状（错误）
val stroke = GestureDescription.StrokeDescription(path, 0, duration.toLong(), true)
//                                                                      ↑ willContinue
```

`willContinue = true` 表示"这个手势还没结束，后续会用 `continueStroke` 续上"。但代码里**从未调用 continueStroke**，系统侧该手势永久处于未完成状态。后果：

- 该 stroke 占用手势槽位不释放；
- 后续 `dispatchGesture` 可能排队、被合并、或直接 cancel；
- 表现为"长按之后点什么都没反应，要退出重进"。

正确写法：

```kotlin
// 普通长按：不需要 willContinue
val stroke = GestureDescription.StrokeDescription(path, 0, duration.toLong())
```

`willContinue` 只在**拖拽**场景用，且必须有配套的收尾（见 §3.3）。

### 3.2 能力矩阵

| 动作 | 实现 | 现状 | 工作量 |
|---|---|---|---|
| 点击 | 单点 stroke，时长 50ms | ✅ 有 | 修坐标即可 |
| 滑动 | 单 stroke 直线 | ✅ 有 | 加贝塞尔 + 速度曲线 |
| 长按 | 单 stroke，duration 可配 | ⚠️ 有 bug | 0.5 天 |
| 拖拽 | `willContinue` + `continueStroke` 序列 | ❌ 无 | 2 天 |
| 双指缩放 | 两 stroke 同 `startTime`，路径反向 | ❌ 无 | 1.5 天 |
| 滚动惯性 | 短滑动 + `FLAG_INERTIA` | ❌ 无 | 0.5 天 |
| 文本 | `ACTION_SET_TEXT` | ✅ 有 | 兜底提示 |

拖拽是刚需（地图、列表排序、进度条），缩放次之（看图、网页）。三键（back/home/recent）已有 `performGlobalAction`，不用动。

### 3.3 拖拽：有状态的手势会话

拖拽不能靠"一个大 swipe"糊弄 —— 路径要跟随手指实时更新。必须做成会话：

```
控制端                          受控端
  DOWN  → CTRL_DRAG_START(x,y)
           ← ACK
  MOVE  → CTRL_DRAG_MOVE(x,y)  ×N   (16ms 节流)
           ← ACK
  UP    → CTRL_DRAG_END(x,y)
           ← ACK
```

受控端：

```kotlin
private var activeStroke: GestureDescription.StrokeDescription? = null

fun dragStart(x: Float, y: Float): Boolean {
  val path = Path().apply { moveTo(x, y) }
  val s = GestureDescription.StrokeDescription(path, 0, 0, true) // willContinue
  activeStroke = s
  return dispatchGesture(GestureDescription.Builder().addStroke(s).build(), null, null)
}

fun dragMove(x: Float, y: Float) {
  val prev = activeStroke ?: return
  val path = Path().apply { moveTo(lastX, lastY); lineTo(x, y) }
  val next = prev.continueStroke(path, 0, 0, true)
  activeStroke = next
  dispatchGesture(GestureDescription.Builder().addStroke(next).build(), null, null)
}

fun dragEnd(x: Float, y: Float) {
  val prev = activeStroke ?: return
  val path = Path().apply { moveTo(lastX, lastY); lineTo(x, y) }
  val last = prev.continueStroke(path, 0, 0, false)  // ← 收尾，false
  activeStroke = null
  dispatchGesture(GestureDescription.Builder().addStroke(last).build(), null, null)
}
```

**三个必须注意的点**：

1. `continueStroke` 要在**当前手势结束前**调用，窗口期很短。官方建议用 `onCompleted` 回调驱动下一段，而不是定时器轮询。
2. 拖拽会话期间**不能 dispatch 其他手势**，否则会 cancel 掉它。注入层需要一把锁。
3. 拖拽超时保护：如果 60s 没收到 `DRAG_END`（网络断了），必须本地强制收尾，否则触摸点永久按住，屏幕"卡死"。

### 3.4 双指缩放

```kotlin
fun pinch(cx: Float, cy: Float, startSpan: Float, endSpan: Float, duration: Long) {
  val half1 = Path().apply {
    moveTo(cx, cy - startSpan / 2); lineTo(cx, cy - endSpan / 2)
  }
  val half2 = Path().apply {
    moveTo(cx, cy + startSpan / 2); lineTo(cx, cy + endSpan / 2)
  }
  // 两个 stroke 必须同 startTime，才会被识别为双指
  val g = GestureDescription.Builder()
    .addStroke(GestureDescription.StrokeDescription(half1, 0, duration))
    .addStroke(GestureDescription.StrokeDescription(half2, 0, duration))
    .build()
  dispatchGesture(g, null, null)
}
```

系统限制最多 10 个并发 stroke（`GestureDescription.getMaxStrokeCount()`），双指远够用。

### 3.5 注入串行化

`dispatchGesture` 并发调用会被丢弃。需要一个串行队列：

```
CTRL 帧到达 → 入队 → 单线程执行 → onCompleted/onCancelled → 出队
```

- `tap` 队列积压 > 3 时**丢最旧**（保新不保旧，否则延迟累积到没法用）；
- `drag` 序列不可丢，但可以合并 `MOVE`（只保留最后一帧）；
- 队列深度暴露给控制端 UI，超过阈值显示"网络拥塞"。

---

## 4. MQTT 保留，但必须加固

### 4.1 现在的问题有多严重

```dart
// signaling_config.dart:29
static const String host = String.fromEnvironment('MQTT_HOST', defaultValue: 'test.mosquitto.org');
// signaling_service.dart:197
final topic = '${SignalingConfig.topicPrefix}/$deviceId/#';   // remote_control/signal/<6位数字>/#
```

公共 broker + 可预测 topic，意味着：

| 攻击 | 可行性 | 后果 |
|---|---|---|
| `subscribe remote_control/signal/#` | 一行命令 | 拿到全网所有 SDP、ICE 候选、deviceId |
| 往任意 `/<deviceId>/offer` publish | 同上 | 向任意用户弹授权框（钓鱼） |
| 抢注 clientId | 同上 | 挤掉真实用户连接 |
| 流量分析 | 同上 | 得知谁在用、什么时候用 |

虽然被控端有 `control_request` 弹框兜底，但"陌生人能反复给你弹框"本身就是骚扰面。

### 4.2 加固一：topic 由配对密钥派生

配对成功后，双方共享一个 32 字节 `pairKey`。topic 名：

```
anylink/<topicId>/<deviceId>/<type>
其中 topicId = Base32(HMAC-SHA256(pairKey, deviceId))[0..12]
```

- 未配对者不知道 `pairKey` → 算不出 `topicId` → **既订阅不到也投递不进**；
- broker 侧只看到随机字符串，看不出设备关系；
- 不需要改 broker 配置，在应用层就能做到。

### 4.3 加固二：首次配对走一次性 token

第一次连接时双方还没有共享密钥。做法：

1. 受控端用户主动点「允许配对」，生成 6 位一次性码（如 `482913`），TTL 120s；
2. 受控端订阅 `anylink/pair/<token>`（token 是完整随机串，不是 6 位码本身 —— 6 位码只用于本地验算，防止别人撞库）；
3. 控制端输入 6 位码，向该 topic publish 自己的 X25519 公钥；
4. 受控端回自己的公钥 + 6 位 SAS 确认码；
5. 双方 ECDH 出 `pairKey`，持久化，切到私有 topic。

配对完成后 topic 换掉，token 立即失效。

### 4.4 加固三：换 broker

| 方案 | 成本 | 适用 |
|---|---|---|
| 公共 `test.mosquitto.org` | 0 | ❌ 明文、无鉴权、限流、随时下线（`signaling_config.dart` 注释自认"3 轮往返 1 轮失败"） |
| 自建 Mosquitto / EMQX（1 核 1G VPS） | ~¥30/月 | ✅ 推荐。开 TLS + 用户名密码 + ACL |
| 托管 MQTT（EMQX Cloud / HiveMQ） | 免费额度够用 | ✅ 不想运维时选 |

无论哪种，都要开 **TLS（8883）+ 客户端证书或用户名密码**。当前默认 `MQTT_TLS=false` + 匿名连接，等于裸奔。

### 4.5 MQTT 仍然不解决跨网

必须说清：MQTT 只负责把 SDP 和 ICE 候选送到对面，**媒体通道能不能通是另一回事**。

| 网络组合 | 结果 |
|---|---|
| 同 Wi-Fi | ✅ host candidate 直连，不需要 STUN |
| 双方都是锥形 NAT | ✅ STUN 打洞成功率高 |
| 一方对称 NAT / 蜂窝 | ❌ 必须 TURN 中继 |
| 双方都对称 NAT | ❌ 必须 TURN 中继 |

现在 `rtc_config.dart:144` 只配了 Google STUN、没有 TURN。真实用户里蜂窝网络占比不低，这块迟早要补。要不要现在就上 TURN，取决于目标用户是不是主要在 Wi-Fi 下用。

---

## 5. 身份：deviceId 必须稳定

### 5.1 现状

```dart
// signaling_service.dart:90
String _generateDeviceId() => (100000 + Random().nextInt(900000)).toString();
```

- 只在内存里 `??=` 一次，**杀进程就换号**；
- 6 位数字空间 90 万，用户量上万后碰撞概率开始难看（生日悖论：1 万人约 5% 概率撞号）；
- 撞号后果：`_busy` 互斥 + 会话互相踩，两人都连不上。

### 5.2 改法

```dart
// 首次启动生成，之后从 SharedPreferences 读
final key = await _ensureKeypair();          // X25519，存 Keystore 加密存储
final deviceId = base32Crockford(sha256(key.publicKey)).substring(0, 9);  // 如 "A7K2-9QX4"
```

- 持久、唯一、可作地址；
- 9 位 Base32 去掉易混字符（I/L/O/U），可口头念、可手输；
- 与 §4.2 的 topic 派生天然配套（topicId 由它派生）。

6 位数字可以保留为**配对码**（一次性、短 TTL），两个概念不要混用。

---

## 6. 代码改造清单

### 6.1 P0：打通坐标链路（1–2 天）

| 文件 | 改动 |
|---|---|
| `js_ui/src/pages/controller_control.tsx` | ① 去掉 `isManual` 三元，`screen_info` 订阅两种模式都建立；② 删掉 `originalScreenSize` 与 `* 2` 兜底；③ 抽 `toNormalized()` 供 down/up 共用 |
| `flutter_app/lib/services/control_service.dart` | `_buildScreenInfo()` 改上报 `screenW/screenH/rotation`；监听旋转后重发 |
| `android/.../AccessibilityControlPlugin.kt` | 新增 `getScreenMetrics`，返回 `WindowMetrics.bounds` + rotation |
| `android/.../ScreenCapturePlugin.kt` | 把 `captureWidth/Height` 暴露给 Dart 层（仅排障用） |

### 6.2 P0：修长按 + 队列（1 天）

| 文件 | 改动 |
|---|---|
| `RemoteControlAccessibilityService.kt` | 去掉 `performLongPress` 的 `willContinue=true` |
| `AccessibilityControlPlugin.kt` | 注入串行队列 + 超时保护 |

### 6.3 P1：拖拽 + 双指（3–4 天）

| 文件 | 改动 |
|---|---|
| `RemoteControlAccessibilityService.kt` | 新增 `dragStart/dragMove/dragEnd`（stroke 会话）、`pinch` |
| `AccessibilityControlPlugin.kt` | 新增 `injectDragStart/Move/End`、`injectPinch` |
| `dart/control_service.dart` | 新增 `sendDragStart/Move/End`、`sendPinch` |
| `js_ui/services/control_service.ts` | 同上，映射到 `dartCallNativeAsync` |
| `js_ui/pages/controller_control.tsx` | `PointerListener` 增加 `onPointerMove`；双指手势识别（两指距离变化 > 阈值） |

### 6.4 P1：身份 + 信令加固（3 天）

| 文件 | 改动 |
|---|---|
| `dart/services/identity/identity_store.dart` | **新增**：X25519 生成/持久化/deviceId 派生 |
| `dart/services/identity/pairing_service.dart` | **新增**：一次性 token 配对、pairKey 协商、SAS 确认 |
| `dart/services/config/signaling_config.dart` | 默认 host 改为必须显式注入；TLS 默认 true；匿名连接移除 |
| `dart/services/signaling_service.dart` | `_generateDeviceId` → 从 `IdentityStore` 读；topic 改 `pairKey` 派生；`_sendSignal` 按新 topic 格式 |

### 6.5 P2：保留（不动）

这几块设计得不错，改造时别碰：

- `capture/` 的 `CaptureCoordinator` 抽象与 Android 14+ FGS 顺序处理；
- `peer/peer_session.dart` 的 ICE 候选排队、`stream_map` 双端 trackId 映射、`_chunkCache` 分片重组；
- `signaling_service.dart` 的 `_pendingOffer`（先挂起、等用户授权、再开采集）时序 —— 这个很关键，别简化；
- `signaling_service.dart` 的 `_sessionId` 会话隔离与 `_busy` 释放逻辑（`onConnectionEnded` → `_resetSession`）。

---

## 7. 里程碑与风险

### 7.1 排期

| 阶段 | 验收 | 工期 |
|---|---|---|
| **M1** | WebRTC 模式下能点中图标（误差 < 半个图标） | 1–2 天 |
| **M2** | 滑动手感接近本地（无明显延迟感） | 1 天 |
| **M3** | 长按后能继续操作；地图可拖、图片可缩 | 3–4 天 |
| **M4** | deviceId 跨重启不变；抓包看不到明文 topic | 3 天 |
| **M5** | 建连时间 < 1.5s（可选：局域网 mDNS 抢跑） | 2–3 天 |
| **M6** | 弱网 / 断线重连不卡死 | 2 天 |

**M1 就是现在最该做的事** —— 它把"看起来能用"变成"真的能用"，成本不到两天。

### 7.2 风险

| 风险 | 影响 | 对策 |
|---|---|---|
| 部分 ROM 限制无障碍手势（MIUI / EMUI 需额外开关） | 注入静默失败 | `dispatchGesture` 返回 false 时回 ACK 错误码，UI 明确提示 |
| `FLAG_SECURE` 窗口截图黑屏 | 看不见但能操作 | 检测并提示；必要时降级为盲操作 |
| 游戏内文本输入无效 | 输入框打不进字 | 明确提示；兜底需自带 IME（成本高，暂不做） |
| 拖拽中途断网 | 触摸点永久按住 | 60s 超时强制收尾 |
| 公共 broker 被挤下线 | 连不上 | 自建 broker（§4.4） |
| 跨网无 TURN | 蜂窝用户连不上 | 视目标用户决定是否上 TURN |

### 7.3 iOS 边界（需要产品对齐）

iOS 无公开的系统级触摸注入 API。`XCUIElement` 只能驱动测试包，`IOHIDEvent` 是私有 API 需越狱。所以：

- iOS 只能做**控制端**；
- iOS 做受控端只能"看不能控"。

README 现在写的"支持 Android 和 iOS 平台"会误导，建议改为"Android 远控 / iOS 观看"。

---

## 8. 待确认

1. **broker 怎么办**：自建（推荐，~¥30/月，TLS + ACL 可控）/ 托管 / 继续用公共的（仅内测）？
2. **跨网是否在需求内**：如果用户主要在 Wi-Fi 下用，TURN 可以先不上，省一笔服务器和带宽。
3. **手势优先级**：拖拽和双指缩放哪个更急？只做一个的话建议先拖拽（地图、列表都用得上）。
4. **是否保留 manual 截图模式**：坐标链路统一后，manual 的价值只剩"WebRTC 建不起来时兜底"，可以考虑下线以减少两套逻辑的维护成本。
