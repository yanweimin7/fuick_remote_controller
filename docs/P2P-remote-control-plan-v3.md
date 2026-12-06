# AnyLink 无中心服务 P2P 远控技术方案（v3）

> 前提：本次需求明确为「P2P 通信，不依赖中心服务」。
>
> 现有 `docs/P2P-remote-control-plan.md`（v2）的前提是「保留 MQTT 信令」，与本次目标冲突；
> 本方案按新前提重做，v2 中关于坐标、手势、授权时序的结论仍然有效。
>
> 适用范围：受控端 Android；iOS 只能做控制端（原因见 §5.7）。

---

## 0. 结论先行

| 判断 | 内容 |
|---|---|
| 是否重写 WebRTC | **不重写**。WebRTC 已经提供 P2P、DTLS-SRTP 加密、拥塞控制、硬件编解码和 DataChannel，重写成本高、风险大 |
| 真正要拆的中心依赖 | **MQTT broker 信令**。它是当前唯一的中心服务 |
| 局域网方案 | mDNS/DNS-SD 发现 + 受控端内嵌 WebSocket 信令服务，**零中心服务** |
| 跨网方案 | **双模**：P2P 直连优先 + 可配置会合/中继。带外 SDP 可做到无服务，但受 NAT 限制；对称 NAT 必须有 TURN |
| 控制链路 | 保留现有 Android 无障碍注入（点击/滑动/长按/拖拽/缩放/按键/文本） |
| 身份 | 持久化 Ed25519 密钥，deviceId 由公钥指纹派生；PIN/二维码首次配对 |
| iOS | 只能做控制端；做受控端只能看、不能控（系统无公开触摸注入 API） |
| MVP 范围 | 局域网：两台 Android 同一 Wi-Fi、**完全断网**可发现/配对/看屏/控制；跨网：P2P 优先 + 可配置会合/中继 |
| 预估工期 | 局域网去中心化 MVP（M0–M2）约 10–14 人日；跨网（M5）再加 5–8 人日 |
| 当前进度 | **M0、M1 已完成**（信令解耦 + 局域网 mDNS/WS 直连 + 首页设备列表/手动 IP）；M2 未开始 |

一句话：**保留 WebRTC 数据面，把 MQTT 换成「局域网发现 + 直连信令」，再加身份配对和安全层。**

---

## 1. 现状核对

### 1.1 已经具备的能力（不要推翻）

| 能力 | 位置 | 说明 |
|---|---|---|
| WebRTC 媒体 + DataChannel | `flutter_app/lib/services/webrtc_service.dart`、`peer/peer_session.dart` | 屏幕/摄像头采集、多路流、ICE 候选排队、`stream_map` trackId 映射、12KB 分片 |
| 控制指令协议 | `flutter_app/lib/domain/protocol/input_command.dart` | click / swipe / longPress / dragStart/Move/End / pinch / key / text |
| 归一化坐标 | `flutter_app/lib/domain/geometry/pointer_mapper.dart` | 控制端只发 0..1，受控端用真实屏幕尺寸还原；旋转/分辨率变化无需重协商 |
| 手势注入 | `android/.../RemoteControlAccessibilityService.kt` | `dispatchGesture`、拖拽 `continueStroke` 会话、超时收尾、并发保护 |
| 授权时序 | `flutter_app/lib/services/signaling_service.dart` | 收到 offer 先挂起，等用户允许后才开采集，避免偷偷录屏 |
| 采集编排 | `flutter_app/lib/services/capture/capture_coordinator.dart` | Android 14+ 先起 `mediaProjection` 前台服务，再申请录屏权限 |
| 控制端手势 UI | `js_ui/src/pages/controller_control.tsx` | tap / longPress / drag / pinch 已接入，坐标换算已改为 contain 适配 |
| 屏幕度量 | `flutter_app/lib/domain/geometry/screen_metrics.dart` | 上报 width/height/rotation，DataChannel 打开时发送 |

### 1.2 真正的缺口

| 缺口 | 现状 | 影响 |
|---|---|---|
| 信令中心化 | `signaling_service.dart` 直接依赖 `mqtt_client`，默认公共 broker `test.mosquitto.org` | 无网/无 broker 完全不能用；公共 broker 无鉴权、可被订阅和投递 |
| 没有局域网发现 | `network_discovery_service.dart` 只取本机 IP/设备信息，没有 mDNS | 用户只能手输 6 位 ID，而 ID 只是 broker topic 的寻址键 |
| deviceId 不稳定 | `_generateDeviceId()` 每次进程启动随机生成 | 杀进程换号；6 位数字空间小，用户量大后碰撞 |
| 没有身份与配对 | 只有 6 位 ID + 每次控制授权弹框 | 无法防冒充、无法记住可信设备、无法做权限分级 |
| 没有跨网/NAT 方案 | 默认不配 STUN；没有 TURN | 同 Wi-Fi 可用，蜂窝/对称 NAT 基本连不上 |
| 控制通道无可靠性机制 | DataChannel 裸 JSON，无 seq/ACK/心跳 | 弱网下指令可能丢、延迟累积、断线不能及时发现 |
| iOS 受控不可行 | 只有应用内录屏 | iOS 不能系统级注入触摸，README 的「支持 Android 和 iOS」需要修正 |

### 1.3 改造时必须保留的设计

- `CaptureCoordinator` 的平台差异收敛（Android 14+ FGS 顺序）。
- `PeerSession` 的 ICE 候选排队、`stream_map` 双端 trackId 映射、分片重组。
- `SignalingService` 的 `_pendingOffer` 授权时序、`_sessionId` 会话隔离、`_busy` 释放逻辑。
- `ControlService` 的归一化坐标与 `PointerMapper`。
- `RemoteControlAccessibilityService` 的拖拽会话、超时、串行化。

---

## 2. 需求边界：什么叫「不依赖中心服务」

这是方案里最需要先对齐的部分。P2P 的「发现/信令」和「媒体直连」是两件事：

| 场景 | 能否零中心服务 | 说明 |
|---|---|---|
| 同一 Wi-Fi / 同一交换机 | ✅ | mDNS 发现 + host candidate 直连，完全不需要外网 |
| 手机开热点，另一台连热点 | ✅ | 同上；mDNS 可能受热点实现影响，需 IP/二维码兜底 |
| 一方有公网 IP / 已做端口映射 | ✅ | 手动 IP:port 或二维码直连 |
| 双方都在普通 NAT 后 | ⚠️ | 需要 STUN 辅助发现公网地址；STUN 是无状态公共设施，不是业务中心服务 |
| 一方对称 NAT / 蜂窝网络 | ❌ | 没有 TURN 中继就无法直连；TURN 是中心服务 |
| 双方都对称 NAT | ❌ | 必须中继 |
| 带外交换 SDP（二维码/聊天工具） | ✅ | 信令不经过服务器；但媒体能否直连仍受上面的 NAT 限制 |
| DHT / libp2p 去中心化信令 | ⚠️ | 理论可行，但复杂度、耗电、bootstrap 依赖都不适合 v1 |

**结论：**

1. **局域网是「完全零中心服务」的主战场**，也是本方案的第一优先级。
2. 跨网如果要求「任意网络都能连」，物理上必须有中继；中继就是中心服务。方案只能提供：
   - 带外 SDP 交换（无服务，但受 NAT 限制）；
   - 可选的用户自建 TURN/MQTT（用户自己承担中心角色）；
   - 或者明确产品只支持同网/可直连场景。
3. 不要把「P2P」误解成「任何网络都能不经过服务器直连」。这个预期必须在产品文档里写清楚。

### 2.1 双模策略（本次确认：局域网 + 跨网都要）

跨网要「能用」，就不能只做一种传输。建议做成三层可插拔：

| 模式 | 信令 | 媒体 | 中心依赖 | 适用 |
|---|---|---|---|---|
| **LAN 直连** | mDNS + 直连 WebSocket | WebRTC host candidate | 无 | 同 Wi-Fi / 热点 / 同一交换机 |
| **WAN 直连** | 自建会合服务（MQTT/WS）或带外 SDP | STUN + WebRTC 打洞 | 会合服务（可自建）；STUN 无状态 | 双方锥形 NAT、可打洞 |
| **WAN 中继** | 同上 | TURN 中继 | 会合 + TURN（可自建） | 对称 NAT / 蜂窝 / 打洞失败 |

产品上给用户三个选项：

1. **局域网模式（默认）**：不连任何服务器，mDNS 发现即用。
2. **跨网模式**：用户填写/扫码一个会合地址（自建 MQTT/WS），App 先尝试 P2P 直连；失败后按配置回落 TURN。
3. **离线直连模式**：二维码/复制粘贴交换 SDP，不经过任何服务器；适合双方网络可直连的临时场景。

技术实现上，`SignalingTransport` 接口同时容纳：

- `LanSignalingTransport`（mDNS + WebSocket）
- `MqttSignalingTransport`（现有代码，作为跨网会合）
- `ManualSignalingTransport`（带外 SDP）
- 未来可加 `WebSocketRendezvousTransport`（比 MQTT 更轻的会合服务）

媒体面统一由 `RtcConfig` 按模式注入 ICE servers：

- LAN：`iceServers: []`
- WAN 直连：`STUN_URL`（可多个）
- WAN 中继：`TURN_URL/USERNAME/CREDENTIAL`，并在直连失败后重试 `iceTransportPolicy: relay`

**关键原则：会合/中继是可选的、可自建的，不绑定任何厂商；默认安装不依赖它们。**

---

## 3. 目标架构

```
┌──────────────────────────── Controller ────────────────────────────┐
│  FuickJS UI                                                         │
│    ├─ 附近设备列表 / 扫码 / 手动 IP                                  │
│    └─ 控制页（视频 + 手势）                                          │
│  P2PFacade（Dart）                                                   │
│    ├─ DiscoveryService（mDNS browse）                                │
│    ├─ IdentityService（Ed25519 / deviceId / trust store）            │
│    ├─ PairingService（PIN / QR / 权限）                              │
│    ├─ LanSignalingClient（WebSocket client）                         │
│    └─ SignalingService（会话编排，复用现有授权/会话逻辑）             │
│  WebRTCService / PeerSession                                        │
│    ├─ 接收视频流                                                     │
│    └─ DataChannel：控制指令 / ACK / 心跳                             │
│  ControlService（归一化坐标 → 指令）                                 │
└─────────────────────────────────────────────────────────────────────┘
                 │  mDNS 发现            │  WebSocket 信令        │ WebRTC P2P
                 ▼                       ▼                        ▼
┌──────────────────────────── Controlee ─────────────────────────────┐
│  P2PFacade                                                          │
│    ├─ DiscoveryService（mDNS advertise）                             │
│    ├─ LanSignalingServer（内嵌 WebSocket server）                    │
│    ├─ IdentityService / PairingService                               │
│    └─ SignalingService（复用 _pendingOffer 授权时序）                 │
│  WebRTCService / PeerSession                                        │
│    ├─ MediaProjection / Camera 采集                                  │
│    └─ DataChannel：执行控制指令                                       │
│  ControlService → AccessibilityControlPlugin                        │
│    └─ RemoteControlAccessibilityService（dispatchGesture）           │
│  SessionForegroundService（Android，dataSync/mediaProjection）       │
└─────────────────────────────────────────────────────────────────────┘
```

分层约束：

| 层 | 职责 | 不允许 |
|---|---|---|
| UI（FuickJS） | 发现列表、配对、控制页、质量选择 | 直接拼 SDP / 碰 MQTT |
| 会话编排（SignalingService） | 角色、会话状态、授权、超时、重连 | 依赖具体传输实现 |
| 传输（SignalingTransport） | mDNS、WebSocket、二维码、可选 MQTT | 碰 WebRTC/采集 |
| 数据面（WebRTC/PeerSession） | 媒体、DataChannel、ICE | 碰 UI |
| 平台（Android/iOS） | 采集、注入、前台服务、权限 | 碰业务协议 |

---

## 4. 技术选型

| 能力 | 选型 | 理由 |
|---|---|---|
| 局域网发现 | `bonsoir`（mDNS/DNS-SD） | Android/iOS/macOS 统一 API；支持 advertise + browse + TXT |
| 信令传输 | `dart:io` `HttpServer` + `WebSocketTransformer`（受控端）；`web_socket_channel`（控制端） | 无额外服务；移动端可用；协议简单 |
| 身份 | `cryptography` 的 Ed25519 | 签名短、验证快、纯 Dart |
| 密钥交换 | X25519 + HKDF-SHA256 | 每会话前向保密 |
| 信令加密 | ChaCha20-Poly1305 | AEAD，移动端性能好 |
| 密钥存储 | `flutter_secure_storage` | Android Keystore / iOS Keychain |
| 数据面 | 继续用 `flutter_webrtc` | 已实现且稳定；不要重写 |
| 二维码 | `qr_flutter` + `mobile_scanner`（可选） | 首次配对/跨网带外 SDP；注意 iOS 13 兼容版本 |
| 设备信息 | 继续用 `device_info_plus` / `NetworkInterface` | 设备名、本机 IP |

**为什么不用纯 TCP/UDP 自定义协议替代 WebRTC：**

- 视频需要编码、抖动缓冲、拥塞控制、丢包恢复、硬件编解码，WebRTC 已经全部解决。
- 控制指令走 DataChannel 已经足够；单独造一套 TCP 协议只会增加 NAT/加密/重连的坑。
- 真正需要改的只是「怎么把 SDP 送到对面」，不是「怎么传媒体」。

**为什么 v1 不上 libp2p/DHT：**

- 需要 bootstrap 节点或持久化 DHT 表，移动端耗电/后台限制严重。
- NAT 打洞仍需要 relay/协调，不能保证零中心。
- 复杂度远超收益；先把局域网做好。

---

## 5. 详细设计

### 5.1 发现与寻址

#### 5.1.1 mDNS 服务定义

服务类型：`_anylink._tcp.local.`

TXT 记录：

| Key | 示例 | 说明 |
|---|---|---|
| `v` | `1` | 协议版本 |
| `id` | `A7K2-9QX4` | 设备 ID，由公钥指纹派生 |
| `name` | `Pixel 8` | 用户可读设备名 |
| `platform` | `android` | `android` / `ios` |
| `fp` | `3f9c2a7d1e4b8c60` | Ed25519 公钥 SHA-256 的 base64url 前 16 字符 |
| `port` | `47890` | WebSocket 信令端口 |
| `caps` | `screen,camera,input,clipboard` | 能力位 |
| `pair` | `0` / `1` | 0=可配对，1=仅可信设备 |

示例：

```
_anylink._tcp.local.
  id=A7K2-9QX4
  name=Pixel 8
  platform=android
  fp=3f9c2a7d1e4b8c60
  port=47890
  caps=screen,camera,input,clipboard
  pair=0
```

#### 5.1.2 角色行为

**受控端（Controlee）：**

1. 启动时加载/生成身份（§5.3）。
2. 启动 `LanSignalingServer`，绑定 `0.0.0.0:0` 或固定端口 `47890`，拿到实际端口。
3. 通过 `bonsoir` 广播 `_anylink._tcp`，TXT 填上 id/name/fp/port/caps/pair。
4. 前台服务保持运行（Android），App 退到后台仍可被发现和连接。
5. 用户关闭「允许被发现」时停止广播，但保留手动 IP/二维码连接能力。

**控制端（Controller）：**

1. 通过 `bonsoir` 浏览 `_anylink._tcp`，解析服务，得到 `{id, name, host, port, fp, caps}`。
2. 列表去重（同一 id 只保留最新），过滤自己。
3. 用户点选设备 → 建立 WebSocket → 握手/配对 → 发起 WebRTC offer。
4. 支持手动输入 `IP:port` 和扫码作为兜底。

#### 5.1.3 Android 注意事项

- `INTERNET`、`ACCESS_NETWORK_STATE`、`CHANGE_WIFI_MULTICAST_STATE` 已有。
- mDNS 在部分 ROM 上需要 `WifiManager.MulticastLock` 才能稳定收包；在 DiscoveryService 启动时 acquire，停止时 release。
- 不要依赖 `ACCESS_FINE_LOCATION` 做 mDNS；如果后续加 Wi-Fi Direct 再申请 `NEARBY_WIFI_DEVICES`（API 33+）。
- 部分企业 Wi-Fi/访客网络开启 AP isolation，mDNS 和 P2P 都会被阻断；UI 要能提示「尝试手机热点或手动 IP」。

#### 5.1.4 iOS 注意事项

- `Info.plist` 增加：
  ```xml
  <key>NSBonjourServices</key>
  <array>
    <string>_anylink._tcp</string>
  </array>
  ```
- `NSLocalNetworkUsageDescription` 已有，保留。
- 首次 browse/advertise 会弹「本地网络」权限；用户拒绝后 mDNS 静默失败，必须提供手动 IP/二维码兜底。
- iOS 后台不能长期 advertise；受控端本来也只能应用内录屏，影响可接受。

#### 5.1.5 兜底连接方式

| 方式 | 使用场景 | 做法 |
|---|---|---|
| 手动 IP:port | mDNS 被禁 / 跨网直连 | UI 输入受控端 IP 和端口 |
| 二维码 | 首次配对、跨网带外 | QR 含 `host/port/id/fp/token`，扫完直接连 |
| 手机热点 | AP isolation | 受控端开热点，控制端连热点；用网关地址或二维码 |
| 复制连接码 | 跨网、无法扫码 | 连接码 = gzip+base64url 的 `{host,port,id,fp,token}`，通过任意聊天工具发给对方 |

### 5.2 连接与信令

#### 5.2.1 端点

- 受控端 WebSocket：`ws://<host>:<port>/signal`
- 控制端只作为 client；受控端只作为 server。
- 单受控端同一时刻只接受一个控制会话（沿用 `_busy`），新连接收到 `busy` 后关闭。
- 信令端口可以固定 `47890`，也可以 `0` 让系统分配并通过 mDNS 广播实际端口；推荐固定端口 + mDNS TXT 双保险，便于手动输入。

#### 5.2.2 握手时序

```
Controller                                   Controlee
    │                                            │
    │  1. hello {idC, pkC_ed, pkC_x, nonceC,     │
    │            name, platform, caps}           │
    │ ──────────────────────────────────────────▶│
    │                                            │ 校验 id/fp；生成 eS
    │  2. challenge {idS, pkS_ed, pkS_x,         │
    │                nonceS, sigS}               │
    │ ◀──────────────────────────────────────────│
    │ 验证 sigS / 指纹                             │
    │  3. auth {sigC, pairProof?}                │
    │ ──────────────────────────────────────────▶│
    │                                            │ 验证 sigC / 配对状态
    │  4. auth_ok {sid, trusted, permissions}    │
    │ ◀──────────────────────────────────────────│
    │                                            │
    │  5. 后续消息用会话密钥加密                    │
    │                                            │
    │  6. pair_request / pair_accept（首次）       │
    │  7. offer {sdp, captureMode}                │
    │ ──────────────────────────────────────────▶│
    │                                            │ 等用户授权后才开采集
    │  8. answer {sdp}                            │
    │ ◀──────────────────────────────────────────│
    │  9. candidate ↔ candidate                   │
    │ 10. DataChannel open → 控制指令              │
    │ 11. ping/pong 心跳                          │
    │ 12. bye / WebSocket close                   │
```

关键点：

- **签名覆盖双方 ephemeral 公钥**，防止中间人替换 X25519 公钥：
  - `sigS = Ed25519(skS, "anylink-v1" || nonceC || nonceS || pkC_x || pkS_x)`
  - `sigC = Ed25519(skC, "anylink-v1" || nonceC || nonceS || pkS_x || pkC_x)`
  - 双方各自验证对方签名，并检查 `edPub` 指纹是否与 mDNS/二维码/信任列表一致。
- **受控端在用户授权前不启动 MediaProjection**，沿用现有 `_pendingOffer` 时序。
- **WebSocket 断开不等于 WebRTC 断开**：ICE 已连接时媒体/DataChannel 继续；WebSocket 只用于信令和重协商。控制端 UI 不要因为 WS 断开就立刻销毁 PeerConnection。
- **重连**：WS 断开后指数退避重连（1s/2s/4s/8s，上限 30s）；如果 PeerConnection 也断了，重新走完整握手 + offer。

#### 5.2.3 消息信封

握手阶段：

```json
{
  "v": 1,
  "type": "hello",
  "seq": 1,
  "ts": 1760000000000,
  "data": { "...": "..." }
}
```

握手完成后：

```json
{
  "v": 1,
  "sid": "c_1760000000000_ab12",
  "seq": 42,
  "ts": 1760000001234,
  "type": "offer",
  "box": "base64(nonce || ciphertext || tag)"
}
```

- `type` 明文，用于路由；`data` 全部放进 `box` 加密。
- `seq` 单调递增，每方向独立；接收端拒绝重复/倒退的 seq。
- `ts` 与本地时间偏差超过 30s 拒绝（防重放）；允许一定时钟漂移。
- 单条消息上限 1MB；超过直接断开。
- `sid` 由控制端生成，受控端在所有回复里带回；用于隔离上一轮残留消息。

#### 5.2.4 信令类型

| type | 方向 | 说明 |
|---|---|---|
| `hello` / `challenge` / `auth` / `auth_ok` | 双向 | 握手与身份认证 |
| `pair_request` / `pair_accept` / `pair_reject` | C→S / S→C | 首次配对 |
| `offer` / `answer` / `candidate` | 双向 | WebRTC 信令，payload 与现有 `handleSignal` 兼容 |
| `reject` | S→C | 受控端用户拒绝控制，或忙/失败；`answer` 即代表接受 |
| `busy` | S→C | 已有会话 |
| `bye` | 双向 | 主动结束 |
| `ping` / `pong` | 双向 | 心跳/RTT |

`offer` 的 `data` 保持现有格式：

```json
{ "sdp": "v=0...", "captureMode": "screen" }
```

`candidate` 保持现有格式：

```json
{ "candidate": { "candidate": "candidate:...", "sdpMid": "0", "sdpMLineIndex": 0 } }
```

这样 `WebRTCService.handleSignal` 和 `PeerSession` 不需要改。

### 5.3 身份与配对

#### 5.3.1 身份

- 首次启动生成 Ed25519 密钥对，存入 `flutter_secure_storage`。
- `deviceId = Base32Crockford(SHA256(publicKey))[0..8]`，展示为 `A7K2-9QX4`。
- `fingerprint = Base64Url(SHA256(publicKey))[0..16]`（前 16 字符），用于 mDNS TXT、二维码、握手校验。
- 设备名默认取 `androidInfo.model` / `iosInfo.name`，允许用户修改。
- 提供「重置身份」：删除密钥和信任列表，所有旧配对失效。

#### 5.3.2 配对流程

**首次配对（PIN）：**

1. 受控端打开「允许被发现」，显示 6 位配对码（TTL 120s，最多 5 次尝试）。
2. 控制端连接后收到 `auth_ok {trusted:false}`，弹 PIN 输入框。
3. 控制端发 `pair_request {pin, name}`（`pkC_ed` 已在 `hello` 中提供）。
4. 受控端校验 PIN（常量时间比较、限流），成功后把控制端公钥写入信任列表，回 `pair_accept {permissions}`。
5. 双方进入控制授权流程。

**首次配对（二维码）：**

- 受控端显示 QR：
  ```
  anylink://pair?v=1&h=192.168.1.5&p=47890&id=A7K2-9QX4&fp=3f9c...&t=<one-time-token>
  ```
- `t` 是 128-bit 一次性 token，内存保存，TTL 120s；扫码即视为持有受控端授权。
- 控制端扫码后直接带 token 连接，受控端校验 token 后完成配对，无需手输 PIN。
- QR 只应展示给可信的人；截图泄露风险由 TTL 和一次性使用控制。

**后续连接：**

- 控制端用已保存的 `deviceId + fingerprint` 连接。
- 受控端校验 `pkC_ed` 是否在信任列表；若在，`auth_ok {trusted:true}`。
- 控制授权策略可配置：
  - `always_ask`（默认）：每次控制都弹「允许控制」；
  - `trusted_auto`：可信设备自动允许查看，但控制仍需确认；
  - `full_auto`：可信设备自动允许（仅建议个人设备）。
- 任何一侧都可以在「已配对设备」里撤销信任。

#### 5.3.3 信任存储

```json
{
  "peers": [
    {
      "id": "B8M3-1QW7",
      "name": "MacBook",
      "publicKey": "base64...",
      "fingerprint": "…",
      "permissions": ["view", "control"],
      "lastSeen": 1760000000000,
      "autoAccept": false
    }
  ]
}
```

- 存储在 `flutter_secure_storage`；不要放 SharedPreferences 明文。
- 每条记录包含公钥，不依赖 mDNS 的 `fp`（mDNS 只作为提示）。
- 撤销后，下一次连接必须重新配对。

### 5.4 安全模型

| 威胁 | 场景 | 对策 |
|---|---|---|
| 被动窃听 | 同 LAN 抓包 | 握手后 ChaCha20-Poly1305 加密；WebRTC 媒体本身 DTLS-SRTP |
| 中间人替换 SDP | 伪造 mDNS/代理 WS | 双方签名覆盖 ephemeral 公钥；AEAD 保护后续消息；首次 PIN/QR 绑定 |
| mDNS 冒充 | 广播假设备名/ID | mDNS 只作提示；以握手签名和信任列表为准；指纹不匹配直接拒绝 |
| 重放旧指令 | 重放 DataChannel/WS 消息 | `seq` 单调 + `ts` 窗口；DataChannel 侧加命令 seq 去重 |
| 未授权控制 | 陌生人连接 | 默认每次控制弹框；PIN 限流；权限分级；可撤销信任 |
| PIN 暴力破解 | 反复尝试 6 位码 | 5 次失败锁定 5 分钟；TTL 120s；按 IP 限流 |
| 恶意 App 调 MethodChannel | 本机其他应用 | MethodChannel 仅应用内可用；无障碍服务由系统绑定；不要导出组件 |
| 录屏/控制被偷看 | 受控端不知情 | 前台服务常驻通知 + 可点击停止；控制中状态明显展示 |

**关于 TLS vs 应用层加密：**

- 方案默认用 **应用层 E2E**（Ed25519 + X25519 + ChaCha20-Poly1305），因为移动端生成/轮换自签名证书比较麻烦，而应用层密钥可以复用身份密钥。
- 如果团队更倾向标准 TLS：受控端用自签名证书 + `HttpServer.bindSecure`，控制端用 `HttpClient.badCertificateCallback` 做指纹 pinning；mDNS/QR 广播证书指纹。两种方案二选一，不要混用。
- 无论哪种，**WebRTC 媒体/DataChannel 的 DTLS 不受影响**；信令层只负责 SDP/候选的机密性与完整性。

### 5.5 控制协议

现有 `InputCommand` 的 JSON 格式可以保留，增加外层信封：

```json
{
  "v": 1,
  "seq": 1024,
  "ts": 1760000001234,
  "action": "click",
  "params": { "u": 0.42, "v": 0.61 }
}
```

建议改动：

| 改动 | 目的 |
|---|---|
| 增加 `seq` | 去重、检测乱序、统计丢包 |
| 增加 `ack` | 点击/按键/文本等关键指令确认；拖拽 move 不需要逐条 ACK |
| 增加 `ping`/`pong` | RTT 展示、弱网检测、断线判定 |
| 增加 `screen_info` 版本 | `screenW/screenH/rotation/version`；旋转后重发，控制端据此重算 aspect |
| 增加 `quality` 指令 | 控制端切换清晰度/帧率/码率 |
| 增加 `clipboard` 指令（可选） | 读取/写入剪贴板，需单独权限 |
| 双通道 | `control` 有序可靠；`pointer` 无序不可靠，用于高频拖拽 move，只保留最新坐标 |

**双通道建议：**

- `control`：`ordered=true`，可靠；承载 click/swipe/longPress/dragStart/dragEnd/key/text。
- `pointer`：`ordered=false`，`maxRetransmits=0`；承载 dragMove。接收端按 seq 丢弃旧坐标，只应用最新值。
- 这样拖拽不会因为一次丢包而阻塞后续点击，也不会让可靠通道队列积压。

**坐标与旋转：**

- 保持「控制端只发 0..1」的约定。
- `screen_info` 增加 `version`；受控端在 `onConfigurationChanged` 时递增并重发。
- 控制端收到新版本后重算 contain 适配；如果旋转导致宽高互换，UI 需要重新布局视频容器。
- 受控端 `PointerMapper` 始终用最新 `ScreenMetrics`，不要在会话开始时缓存死。

**文本输入：**

- 现有 `ACTION_SET_TEXT` 只能作用于当前焦点输入框；对游戏/Canvas 无效。
- UI 要明确提示「文本输入仅支持标准输入框」；不要承诺万能输入。
- 如果需要硬件按键/游戏控制，需要 Shizuku/ADB/root，属于另一个权限等级，不在本方案范围。

### 5.6 视频与性能

| 项 | 现状 | 建议 |
|---|---|---|
| 编码 | H.264 优先，硬编 | 保留；`FORCE_SW_CODEC` 仅排障 |
| 分辨率 | screen 1280×720，30fps，2.5Mbps | 增加档位：流畅 720p30/2.5M、均衡 1080p30/4M、清晰 1080p30/5M；60fps 仅在设备支持 H.264 Level 4.2 时开放 |
| 下采样 | `scaleResolutionDownBy` 处理 1080×2400 超 H264 Level 4.1 | 保留；1080p 是 8160 宏块，接近 8192 上限，不要盲目上 1440p |
| 自适应码率 | 无 | 每 2s 读 `getStats`：丢包 >2% 或 RTT >200ms 降 20%，稳定则升 10% |
| 关键帧 | 无主动请求 | 弱网恢复/切档后请求关键帧，减少花屏时间 |
| 屏幕内容 | 未设置 contentHint | 若 `flutter_webrtc` 支持，设为 `text`/`detail`，提升文字清晰度 |
| 统计 | `getStats` 已有 | UI 展示分辨率/帧率/码率/RTT/丢包 |

**注意：** 屏幕采集的分辨率不等于屏幕分辨率。控制端坐标换算只用 `screen_info` 的真实屏幕尺寸，不要用视频分辨率；视频只是显示层。

### 5.7 平台适配

#### Android

| 项 | 改动 |
|---|---|
| 前台服务 | 新增 `SessionForegroundService`（`dataSync` 类型）用于纯控制会话；屏幕共享继续用现有 `mediaProjection` 服务。通知带「停止控制」动作 |
| 权限 | `FOREGROUND_SERVICE_DATA_SYNC`、`WAKE_LOCK`；`POST_NOTIFICATIONS` 已有；Wi-Fi Direct 才需要 `NEARBY_WIFI_DEVICES` |
| mDNS | `MulticastLock` acquire/release；监听网络切换，重新广播/浏览 |
| 无障碍 | 保持现有服务；增加 `onConfigurationChanged` 回调，通知 Dart 层刷新 `screen_info` |
| 电池 | 提示用户将 App 加入「不受限制」；不要在未获得同意时引导关闭电池优化 |
| 安全窗口 | `FLAG_SECURE` 窗口会黑屏；检测不到时给用户提示「该页面可能禁止截屏」 |
| 厂商 ROM | MIUI/EMUI 可能限制无障碍/后台；`dispatchGesture` 返回 false 时回错误码，UI 明确提示 |

#### iOS

| 项 | 改动 |
|---|---|
| 发现 | `NSBonjourServices` + 本地网络权限；拒绝后手动 IP/QR 兜底 |
| 受控端 | **只能应用内录屏**；系统级录屏需要 ReplayKit Broadcast Upload Extension，且仍然不能注入触摸 |
| 控制端 | 完整可用：浏览、配对、看屏、点击/滑动（控制 Android 受控端） |
| 后台 | App 进入后台会挂起；受控端会话结束；控制端重连需回前台 |
| 文本 | 无系统级注入；只能作为控制端 |

**产品文案必须改：**

- 现在 README 写「支持 Android 和 iOS 平台」容易被理解为双端都能被控。
- 建议改为：「Android 可被控；iOS 可作控制端；iOS 受控仅支持应用内观看，不支持系统级触摸控制。」

### 5.8 跨网方案（第一优先级）

跨网不再作为「可选」：产品要同时支持局域网和跨网。推荐做成「会合可配置、媒体 P2P 优先、失败可中继」的三层结构。

#### 5.8.1 推荐拓扑

```
控制端                          会合服务（可选/自建）                         受控端
  │                                  │                                        │
  │  1. 连接会合（MQTT/WS，TLS）      │                                        │
  │ ────────────────────────────────▶│◀──────────────────────────────────────│
  │  2. 交换 SDP / ICE candidate      │                                        │
  │ ◀───────────────────────────────▶│◀──────────────────────────────────────▶│
  │                                  │                                        │
  │  3. WebRTC 打洞（STUN）           │                                        │
  │ ◀───────────────────────────────────────────────────────────────────────▶│
  │  4. 打洞失败 → TURN 中继           │                                        │
  │ ◀───────────────────── TURN ─────────────────────────────────────────────▶│
```

- **会合服务**：只转发 SDP/候选，不碰媒体。可以用现有 MQTT，也可以换成更轻的 WebSocket rendezvous；两者都通过 `SignalingTransport` 抽象。
- **STUN**：帮助发现公网地址；默认不配置（局域网不需要），跨网模式由用户/部署方配置。
- **TURN**：只在直连失败时使用；带宽成本高，默认关闭，按需开启。
- **媒体/控制**：一旦 ICE 连通，仍然走 WebRTC P2P；TURN 只是媒体中继，不是业务中心。

#### 5.8.2 三种跨网信令

| 方式 | 中心依赖 | 自动化 | 适用 |
|---|---|---|---|
| **自建 MQTT/WS 会合** | 有（可自建） | 全自动 | 日常跨网使用；推荐 |
| **带外 SDP（二维码/连接码）** | 无 | 手动 | 临时协助、无法部署服务、双方可直连 |
| **DHT / libp2p** | 无（但需要 bootstrap/relay） | 半自动 | 未来研究，不建议 v1 |

**建议默认产品策略：**

1. 局域网优先：能 mDNS 发现就不连会合服务。
2. 跨网模式：用户填写/扫码一个会合地址（MQTT 或 WS），App 自动交换 SDP。
3. 会合地址可以是自建 Mosquitto/EMQX/coturn，也可以是团队共享的轻量服务；不绑定厂商。
4. 没有会合服务时，提供「离线直连」：二维码/连接码交换 SDP。

#### 5.8.3 带外 SDP 交换（无中心服务）

1. 控制端创建 offer，**等待 ICE gathering complete**（非 trickle），把完整 SDP 压缩。
2. 生成二维码/连接码，通过面对面扫码或任意聊天工具发给受控端。
3. 受控端导入 SDP，`setRemoteDescription`，创建 answer，同样生成二维码/连接码回传。
4. 控制端导入 answer，ICE 开始。
5. 双方只使用 host/srflx candidate；如果网络可直连则成功，否则失败。

优点：不需要任何服务器。
缺点：每次连接都要双向交换；对称 NAT/蜂窝基本失败；二维码容量有限（SDP 1–3KB，需压缩/多段 QR）。

#### 5.8.4 STUN / TURN 配置

- 设置页允许用户填多个 `STUN_URL`；默认空。
- TURN 配置支持 `TURN_URL/USERNAME/CREDENTIAL`，并支持短时凭证（如果自建 TURN 提供 REST API）。
- ICE 策略：
  - `all`：先尝试直连，失败后走 TURN；
  - `relay`：强制中继（隐私/排障用）；
  - 局域网模式强制 `all` 且不注入 TURN，避免无谓中继。
- 连接质量展示：`P2P 直连` / `中继` / `局域网`，让用户知道当前是否经过服务器。

#### 5.8.5 失败与降级

- 直连失败：先 ICE restart，再按配置回落 TURN；没有 TURN 时明确提示「当前网络无法直连，请配置中继或使用同一 Wi-Fi」。
- 会合服务不可用：提示切换「离线直连」或局域网。
- TURN 带宽/流量：默认关闭；开启时提示流量消耗。
- 安全：会合服务只看到加密后的信令（如果启用应用层加密）；TURN 只看到 DTLS-SRTP 密文。

### 5.9 失败降级矩阵

| 失败点 | 用户看到 | 降级 |
|---|---|---|
| mDNS 发现不到 | 「附近没有设备」 | 手动 IP、扫码、热点 |
| AP isolation | 发现到但连不上 | 提示开热点/换网络 |
| WebSocket 连不上 | 「连接失败」 | 检查端口/防火墙；二维码带外 |
| 配对失败 | 「配对码错误/过期」 | 重新生成 PIN/QR |
| 无障碍未开启 | 「无法控制，请开启无障碍」 | 跳系统设置；查看模式仍可用 |
| 录屏权限拒绝 | 「仅控制，无画面」 | manual 模式/纯控制 |
| ICE 失败 | 「无法建立直连」 | 重试、换网络、可选 TURN |
| WS 断开但 ICE 正常 | 不打断画面 | 后台重连；仅信令受影响 |
| 受控端被系统杀 | 「连接已断开」 | 前台服务/电池白名单提示 |

---

## 6. 代码改造清单

### 6.1 新增模块

```
flutter_app/lib/services/signaling/
├── signaling_transport.dart     # 接口 + PeerRef/SignalingRole（✅ M0）
├── lan_discovery.dart           # bonsoir advertise/browse（✅ M1）
├── lan_signaling_transport.dart # 内嵌 WS server + client（✅ M1）
├── hybrid_signaling_transport.dart # LAN 优先 + MQTT 兜底（✅ M1）
├── mqtt_signaling_transport.dart   # 跨网会合，保留兼容（✅ M0）
├── manual_signaling_transport.dart # 手动 IP / 二维码 / 带外 SDP（M5）
└── identity/                     # M2
    ├── identity_service.dart     # Ed25519 密钥、deviceId、fingerprint
    ├── pairing_service.dart      # PIN/QR/token、权限、限流
    ├── signaling_protocol.dart   # 信封、类型、编解码、seq/ts 校验
    ├── handshake.dart            # Ed25519/X25519/HKDF/ChaCha20 握手
    └── trust_store.dart          # 信任设备持久化
```

### 6.2 修改文件

| 文件 | 改动 |
|---|---|
| `flutter_app/lib/services/signaling_service.dart` | 去掉 `mqtt_client` 直接依赖；改为持有 `SignalingTransport`；`_sendSignal` 走 transport；新增 `connectToPeer(PeerRef)`；保留 `_pendingOffer`/`_busy`/`_sessionId` 逻辑 |
| `flutter_app/lib/services/network_discovery_service.dart` | 删除或改为 `DiscoveryService` 的兼容门面；保留 `getLocalIp/getDeviceInfo` |
| `flutter_app/lib/services/webrtc_service.dart` | 清理未使用的 JS 信令事件路径；暴露 `onPeerConnectionState`/`onDataChannelState`；支持重连/ICE restart；`_wireCaptureMode` 修正 |
| `flutter_app/lib/services/peer/peer_session.dart` | 增加 `pointer` DataChannel（无序不可靠）；增加心跳/统计；保留现有 ICE 队列与 stream_map |
| `flutter_app/lib/services/control_service.dart` | 增加 seq/ack、screen_info version、quality 指令、clipboard（可选）；保留现有注入 |
| `flutter_app/lib/domain/protocol/input_command.dart` | 增加 `v`/`seq` 信封；新增 `PointerMoveCommand`（可选） |
| `flutter_app/lib/services/config/signaling_config.dart` | 删除公共 broker 默认值；MQTT 改为显式配置；新增 `P2PConfig`（端口、服务类型、开关） |
| `flutter_app/lib/main.dart` | 注册 `P2PFacade`/`DiscoveryService`/`IdentityService`/`PairingService`；按 `--dart-define=SIGNALING=lan|mqtt|manual` 选择 transport |
| `flutter_app/pubspec.yaml` | 移除 `mqtt_client`（或移到可选 flavor）；新增 `bonsoir`、`cryptography`、`flutter_secure_storage`、`qr_flutter`、`mobile_scanner`（可选）；`multicast_dns` 可移除 |
| `js_ui/src/pages/one_click_connect.tsx` | 目标 ID 输入改为「附近设备列表」；保留手动 IP/扫码入口；新增配对 PIN 弹框、可信设备管理 |
| `js_ui/src/pages/controller_control.tsx` | 增加 RTT/质量指示、清晰度切换、剪贴板；手势逻辑基本不变 |
| `js_ui/src/services/network_service.ts` | 新增 `startDiscovery/getDevices/connectToPeer/pair` 等 |
| `js_ui/src/services/control_service.ts` | 增加 `sendQuality`/`sendClipboard`/`onRtt`（可选） |
| `flutter_app/android/app/src/main/AndroidManifest.xml` | 新增 `FOREGROUND_SERVICE_DATA_SYNC`、`WAKE_LOCK`；如加 Wi-Fi Direct 再加 `NEARBY_WIFI_DEVICES` |
| `flutter_app/android/.../MainActivity.kt` | 注册 P2P 插件（如需 MulticastLock/前台服务桥接） |
| `flutter_app/android/.../AccessibilityControlPlugin.kt` | 增加屏幕旋转/尺寸变化监听，向 Dart 推 `screen_info` 刷新 |
| `flutter_app/android/.../RemoteControlAccessibilityService.kt` | `onConfigurationChanged` 回调；可选 `takeScreenshot` 兜底 |
| `flutter_app/ios/Runner/Info.plist` | 新增 `NSBonjourServices = [_anylink._tcp]` |
| `flutter_app/ios/Runner/AppDelegate.swift` | 如果用原生 NWListener/NWBrowser 才需要；用 bonsoir 则不动 |

### 6.3 依赖变更

```yaml
dependencies:
  # 新增
  bonsoir: 7.1.5              # 锁版本：7.1.6 要求 Dart 3.13，当前工具链 3.12.2
  cryptography: ^2.7.0
  flutter_secure_storage: ^9.2.0
  qr_flutter: ^4.1.0           # 可选
  mobile_scanner: ^5.2.0       # 可选；确认支持 iOS 13

  # 保留
  web_socket_channel: ^3.0.1
  device_info_plus: ^13.2.0
  connectivity_plus: ^6.1.5
  flutter_webrtc: ^1.6.2+hotfix.3
  mqtt_client: ^10.11.9        # 默认 hybrid 需要；纯 LAN 构建可后续做成条件依赖

  # 移除/可选
  # multicast_dns: ^0.3.2      # 只能 browse、不能 advertise，已被 bonsoir 取代
```

### 6.4 原生变更

**Android：**

- `SessionForegroundService`：`dataSync` 类型，通知「AnyLink 正在被控制」+ 停止按钮；纯控制会话使用。
- `ScreenCaptureService`：保留 `mediaProjection` 类型；Android 14+ 必须先起服务再申请权限（现有逻辑已正确）。
- `MulticastLock`：在 `DiscoveryService` 启动/停止时 acquire/release。
- 网络切换监听：`ConnectivityManager.NetworkCallback`，Wi-Fi 切换后重启 mDNS 广播/浏览。
- 无障碍服务配置变化：`onConfigurationChanged` → 通过静态回调/广播通知 Dart 层刷新 `screen_info`。

**iOS：**

- `NSBonjourServices` 必须加，否则 `NWBrowser` 会失败。
- 本地网络权限首次弹窗；拒绝后给设置跳转引导。
- ReplayKit Broadcast Upload Extension（可选）：如果产品要求 iOS 系统级看屏；控制仍然不可用。

---

## 7. 迁移计划

### M0：信令解耦（1–2 人日）✅ 已完成

**目标：** 不改变现有行为，把 MQTT 关进 `SignalingTransport`。

- 新增 `SignalingTransport` 接口和 `MqttSignalingTransport`。
- `SignalingService` 只依赖接口；`_sendSignal`/`_handleSignalingData` 改为 transport 收发。
- 增加 `--dart-define=SIGNALING_TRANSPORT=hybrid|mqtt|lan` 开关（默认 `hybrid`）。
- 回归测试：现有 MQTT 流程不变。

**验收：** 现有两台设备仍能通过 MQTT 连接；`dart analyze` 无新增错误。

**落地记录：**

- `lib/services/signaling/signaling_transport.dart`：`SignalingTransport` / `PeerRef` / `SignalingRole`。
- `lib/services/signaling/mqtt_signaling_transport.dart`：原 MQTT 逻辑整体迁入，含 connect 超时、
  `resubscribeOnAutoReconnect`、断线回调。
- `SignalingService` 保留 `_pendingOffer`、`_busy`、`_sessionId`、授权时序与 60s 兜底；
  断线时只释放与断开对端匹配的会话。

### M1：局域网 MVP（4–6 人日）✅ 已完成（待双机真机联调）

**目标：** 同一 Wi-Fi、完全断网，发现 + 连接 + 看屏 + 点击/滑动。

- `bonsoir` advertise/browse；`PeerRef` 模型（id/name/host/port/platform/fp/caps）。
- `LanSignalingServer` / `LanSignalingClient`；握手（先不做加密，仅明文 JSON + sessionId）。
- `SignalingService.connectToPeer`；复用 offer/answer/candidate 和授权流程。
- JS 首页设备列表；手动 IP 兜底。
- Android MulticastLock；iOS `NSBonjourServices`。
- 修复 `webrtc_service.dart` 中未使用的 JS 信令路径。

**验收：**

- 两台 Android 同 Wi-Fi，关闭移动数据/外网，仍能发现、连接、看屏。
- 点击误差 < 半个图标；滑动/拖拽可用。
- mDNS 失败时手动 IP 可连。
- 无 MQTT 依赖（`SIGNALING_TRANSPORT=lan` 构建时运行期不触达 broker；
  `grep` 仍能看到 `mqtt_client` import，因为默认 hybrid 需要它）。

**落地记录：**

- `lib/services/signaling/lan_discovery.dart`：`_anylink._tcp` 广播 + 浏览，TXT
  `v/id/name/platform/fp/caps/pair`；地址优选 IPv4，跳过 IPv6 link-local，
  最后回退 SRV `.local` 主机名；本机 id 过滤；广播/浏览失败互不影响。
- `lib/services/signaling/lan_signaling_transport.dart`：每台设备都起
  `HttpServer`（默认 `47890`，占用时随机端口）+ `/signal` WebSocket；
  `__hello` / `__welcome` 握手交换 id/name/platform；`{type,data}` 信封；
  server/client 双向路由；断开只通知对应 peer。
- `lib/services/signaling/hybrid_signaling_transport.dart`：LAN 先返回，
  MQTT 后台连接；对端有 host/port 走 LAN，否则等 MQTT 就绪后走 broker；
  LAN 发送失败回落 MQTT。
- `SignalingService`：`getPeers` / `getLocalEndpoint` / `signaling_peers` 事件；
  `connectToPeer` 支持 mDNS 结果、手动 IP、二维码占位 id。
- JS：首页「附近设备」横向列表（点一下直连）、「手动 IP」输入、本机 `IP:端口` 展示；
  `network_service.ts` 暴露 `getPeers` / `onPeersChanged` / `getLocalEndpoint` /
  `connectToPeer`。
- 平台：iOS `NSBonjourServices=_anylink._tcp`；Android 已有 `INTERNET`、
  `CHANGE_WIFI_MULTICAST_STATE`、`usesCleartextTraffic=true`；`bonsoir_android`
  自带 `MulticastLock`。
- 依赖：`bonsoir: 7.1.5`（7.1.6 要求 Dart 3.13，当前 3.12.2）。

**已知限制：**

- 信令仍是明文 JSON，任何同网设备都能发起 offer；当前靠被控端弹框授权兜底，
  M2 加身份握手后才能防冒充。
- `deviceId` 仍是 6 位随机数，存在碰撞可能；M2 改为由公钥指纹派生。
- iOS 受控端只能应用内录屏，无法系统级注入触摸；iOS 只作为控制端。
- 企业 Wi-Fi 的 AP isolation 会让 mDNS/直连都失败，需热点或手动 IP。


### M2：身份与安全（4–6 人日）

**目标：** 不能随便连，配对可记住，信令加密。

- `IdentityService`：Ed25519、deviceId、fingerprint、安全存储。
- 握手签名 + X25519 + ChaCha20-Poly1305。
- PIN 配对、QR 配对、信任列表、撤销。
- 权限分级（view/control/clipboard）。
- 限流、重放保护、日志脱敏。

**验收：**

- 未配对设备无法控制；伪造 mDNS 设备握手失败。
- 重启 App 后 deviceId 不变；可信设备免 PIN（但控制仍可要求确认）。
- 抓包看不到明文 SDP/控制指令（WebSocket 层）。
- PIN 连续错误 5 次锁定。

### M3：稳定性与体验（3–5 人日）

- WebSocket 心跳/重连；PeerConnection 状态机；ICE restart。
- 前台服务 + 通知 + 停止按钮；电池优化引导。
- 手动 IP/二维码/连接码；热点引导。
- 诊断页：本机 IP、mDNS 状态、端口、握手耗时、ICE 耗时、RTT。
- 错误码与用户提示。

**验收：**

- 断网/切网/锁屏/后台 5 分钟后能恢复或明确提示。
- 受控端被系统杀后，控制端 3s 内显示断开。
- 无障碍服务被杀后，UI 能检测并引导重新开启。

### M4：控制与性能（4–6 人日）

- `control`/`pointer` 双通道；seq/ACK/去重。
- 清晰度档位、自适应码率、关键帧请求、RTT 展示。
- 旋转/分辨率变化重发 `screen_info`；多指缩放体验优化。
- 剪贴板/文本输入提示（可选）。
- 性能埋点：发现耗时、握手耗时、首帧耗时、点击 RTT。

**验收：**

- 拖拽 60Hz 输入不积压；点击 RTT 局域网 <100ms。
- 720p30 稳定 2.5Mbps；弱网降档不花屏。
- 旋转后点击仍准确。

### M5：跨网双模（5–8 人日，第一优先级）

- 自建 MQTT/WS 会合 transport（复用现有 MQTT，补 TLS/ACL/配对 topic）。
- 带外 SDP 二维码/连接码（非 trickle ICE）。
- STUN 配置；TURN 配置 + 直连失败回落。
- 连接质量展示（P2P/中继/局域网）与失败提示。
- 评估 DHT/libp2p（仅调研，不承诺）。

**验收：**

- 同一公网/可直连网络下，P2P 直连成功。
- 对称 NAT 下配置 TURN 后能连；未配置时明确提示「需要中继」。
- 会合服务不可用时，可切换到「离线直连」或局域网。
- 无中心服务模式（局域网/离线直连）仍可用。

### 关键路径

```
M0 解耦 ✅ → M1 局域网 MVP ✅ → M2 身份安全 ← 当前 → M3 稳定体验 → M4 控制性能 → M5 跨网双模
```

**建议先做 M0–M2**：这三步就能交付「局域网无中心服务、可配对、可远控」的可用版本；
**M5 与 M1–M4 可以并行设计**，但跨网联调依赖 M2 的身份/配对和 M3 的重连/降级。

---

## 8. 测试计划

### 8.1 单元测试

- `InputCommand` / 信封编解码 round-trip；未知 action 向前兼容。
- `PointerMapper` 边界：0/1/NaN/越界/旋转。
- `ScreenMetrics` 序列化/反序列化。
- 握手：签名验证、密钥派生、AEAD 加解密、seq/ts 拒绝。
- 配对：PIN 正确/错误/过期/锁定；token 一次性。
- 信任列表：增删改查、撤销后拒绝。
- mDNS TXT 解析、PeerRef 去重。
- `LanSignalingTransport` 双端握手：`__hello` 真实 id 映射、`{type,data}` 信封、
  双向 answer/candidate 路由（`test/lan_signaling_transport_test.dart`）。

### 8.2 集成测试（手工/双机）

| 场景 | 步骤 | 期望 |
|---|---|---|
| 同 Wi-Fi 发现 | 两台 Android 同网，关闭外网 | 3s 内出现在列表 |
| 配对 | 输入 PIN / 扫码 | 配对成功，信任列表可见 |
| 看屏 | 选择 screen | 1.5s 内首帧 |
| 点击 | 点图标 | 受控端准确响应 |
| 滑动 | 桌面左右滑 | 跟手，无明显延迟 |
| 拖拽 | 地图/列表 | 连续跟手，松手不卡住 |
| 缩放 | 图片双指 | 一次性缩放生效 |
| 旋转 | 受控端旋转 | 控制端画面/坐标自动适配 |
| 拒绝 | 受控端点拒绝 | 控制端收到 reject，回到首页 |
| 忙 | 第二台控制端连接 | 收到 busy，不弹授权 |
| 断 WS | 关闭 Wi-Fi 再开 | 媒体若仍连通则不中断；否则重连 |
| 杀进程 | 杀受控端 | 控制端 3s 内断开提示 |
| 无障碍关闭 | 关闭服务 | 看屏可用，控制提示开启 |
| AP isolation | 访客 Wi-Fi | 发现失败/连接失败，提示热点/手动 IP |
| 热点 | 受控端开热点 | 可发现/可手动 IP 连接 |

### 8.3 网络矩阵

- 同一路由器 2.4G / 5G / 双频分离。
- 手机热点（Android / iOS）。
- IPv4-only、IPv6-only、双栈。
- 企业 Wi-Fi（AP isolation、客户端隔离）。
- Wi-Fi ↔ 蜂窝切换。
- 弱网：限速 1Mbps、丢包 5%、延迟 100ms（可用 Network Link Conditioner / tc）。

### 8.4 安全测试

- 未配对设备直接发 offer → 拒绝。
- 伪造 mDNS 设备（同 id、不同公钥）→ 握手失败。
- 重放旧 `offer`/`candidate`/控制指令 → 拒绝。
- PIN 暴力尝试 → 锁定。
- 撤销信任后连接 → 拒绝。
- 抓包确认 WebSocket  payload 无明文 SDP/控制指令。
- 检查日志不打印私钥/PIN/完整 SDP。

### 8.5 性能与回归

- 冷启动到可被发现时间。
- 发现→配对→首帧总耗时。
- 点击 RTT（控制端触摸到受控端注入）。
- 拖拽 60Hz 时控制端/受控端 CPU、内存、队列深度。
- 720p30 连续 30 分钟，内存不增长、不过热。
- 现有 MQTT 模式回归（如果保留）。

---

## 9. 风险与对策

| 风险 | 影响 | 对策 |
|---|---|---|
| mDNS 在部分 Android ROM 不稳定 | 发现不到设备 | MulticastLock、周期重扫、手动 IP/二维码兜底 |
| 企业 Wi-Fi AP isolation | 发现/直连失败 | 提示热点/换网络；不要假装能连 |
| iOS 本地网络权限被拒 | 发现失败 | 设置引导 + 手动 IP |
| 对称 NAT/蜂窝 | 无法直连 | 明确提示；可选自建 TURN；不要承诺零服务跨网 |
| 自定义加密实现有漏洞 | 信令被篡改/泄露 | 用成熟原语；测试向量；安全评审；备选 TLS pinning |
| 无障碍服务被 ROM 限制 | 点击无效 | `dispatchGesture` 返回 false 回错误码；UI 明确提示 |
| 后台被杀 | 会话中断 | 前台服务、电池白名单、重连提示 |
| WebRTC host candidate 失败 | 无画面 | 可选 STUN；ICE restart；诊断日志 |
| 视频清晰度不足 | 文字看不清 | 清晰档位、contentHint、关键帧、下采样策略 |
| iOS 不能受控 | 产品预期不符 | 明确「iOS 仅控制端/仅观看」 |
| 二维码依赖增加包体/权限 | 构建复杂 | QR 作为可选功能；保留 PIN/手动 IP |
| 公共 STUN 不可用 | 跨网失败 | 允许用户配置 STUN；默认不依赖 |
| 端口被防火墙拦截 | 连不上 | 手动端口、二维码带外、提示检查防火墙 |

---

## 10. 待决策问题

1. **跨网采用哪种会合/中继策略？**（本次已确认要支持跨网）
   - 推荐：自建 MQTT/WS 会合 + STUN，TURN 按需开启；局域网模式不依赖它们。
   - 备选：完全不带会合服务，只做「离线直连」二维码/连接码；自动化程度低。
   - 不建议 v1 上 DHT/libp2p。
2. **iOS 受控端是否要做？**
   - 不做：iOS 只做控制端，产品文案改清楚。
   - 做「看屏」：ReplayKit Broadcast Extension，仍然不能控；成本高。
3. **安全等级？**
   - 内测：PIN 配对 + 明文 WS（仅局域网）可接受。
   - 正式：必须上 E2E 加密/签名 + 信任列表 + 限流。
4. **是否保留 MQTT 作为可选 transport？**
   - 建议保留代码但默认关闭，方便老用户/跨网过渡；发布构建可用 flavor 移除依赖。
5. **二维码是否必须？**
   - 如果团队不想加相机权限/扫码依赖，可以先做 PIN + 手动 IP；二维码后置。
6. **是否需要音频/语音？**
   - 当前 video-only；语音会增加采集/回声消除/权限，建议后置。
7. **最低系统版本？**
   - Android 7.0（API 24）已支持 `dispatchGesture`；连续拖拽 API 26+，现有代码已有降级。iOS 13 起步，注意扫码库版本。

---

## 11. 附录

### A. mDNS TXT 示例

```
_anylink._tcp.local.
  v=1
  id=A7K2-9QX4
  name=Pixel 8
  platform=android
  fp=3f9c2a7d1e4b8c60
  port=47890
  caps=screen,camera,input,clipboard
  pair=0
```

### B. 握手消息示例

```json
// 1. C -> S
{
  "v": 1,
  "type": "hello",
  "seq": 1,
  "ts": 1760000000000,
  "data": {
    "id": "B8M3-1QW7",
    "name": "MacBook",
    "platform": "macos",
    "edPub": "base64...",
    "xPub": "base64...",
    "nonce": "base64...",
    "caps": ["view", "control"]
  }
}

// 2. S -> C
{
  "v": 1,
  "type": "challenge",
  "seq": 1,
  "ts": 1760000000100,
  "data": {
    "id": "A7K2-9QX4",
    "name": "Pixel 8",
    "platform": "android",
    "edPub": "base64...",
    "xPub": "base64...",
    "nonce": "base64...",
    "sig": "base64..."
  }
}

// 3. C -> S
{
  "v": 1,
  "type": "auth",
  "seq": 2,
  "ts": 1760000000200,
  "data": {
    "sig": "base64...",
    "pairToken": "optional-one-time-token"
  }
}

// 4. S -> C
{
  "v": 1,
  "type": "auth_ok",
  "seq": 2,
  "ts": 1760000000300,
  "data": {
    "sid": "c_1760000000000_ab12",
    "trusted": false,
    "permissions": ["view"],
    "pairRequired": true
  }
}
```

### C. 控制消息示例

```json
// click
{ "v": 1, "seq": 100, "ts": 1760000001000, "action": "click", "params": { "u": 0.42, "v": 0.61 } }

// swipe
{ "v": 1, "seq": 101, "ts": 1760000001100, "action": "swipe", "params": { "u1": 0.2, "v1": 0.8, "u2": 0.8, "v2": 0.2, "duration": 300 } }

// drag start/move/end
{ "v": 1, "seq": 102, "ts": 1760000001200, "action": "dragStart", "params": { "u": 0.5, "v": 0.5 } }
{ "v": 1, "seq": 103, "ts": 1760000001216, "action": "dragMove", "params": { "u": 0.51, "v": 0.51 } }
{ "v": 1, "seq": 104, "ts": 1760000001400, "action": "dragEnd", "params": { "u": 0.6, "v": 0.6 } }

// screen_info
{ "type": "screen_info", "screenW": 1080, "screenH": 2400, "rotation": 0, "version": 1 }

// ack
{ "ack": 100, "ok": true }

// ping/pong
{ "type": "ping", "ts": 1760000002000 }
{ "type": "pong", "ts": 1760000002000, "now": 1760000002012 }
```

### D. 二维码/连接码

```
anylink://pair?v=1&h=192.168.1.5&p=47890&id=A7K2-9QX4&fp=3f9c2a7d1e4b8c60&t=9f2c...
```

- `h` 可以是局域网 IP、公网 IP 或域名。
- `t` 是一次性 token，TTL 120s。
- 连接码 = `base64url(gzip(json))`，用于复制粘贴。

### E. 依赖版本

以 pub.dev 当前稳定版为准；升级前确认：

- `bonsoir` 的 Android/iOS 实现与当前 Flutter 3.44 / iOS 13 兼容。
- `mobile_scanner` 是否要求 iOS 15+；若要求，改用支持 iOS 13 的版本或原生扫码。
- `cryptography` 的 Android/iOS 后端是否启用平台加速（纯 Dart 也能跑）。
- `flutter_secure_storage` 在 Android 上的 EncryptedSharedPreferences 配置。

### F. 参考

- WebRTC DataChannel / ICE / DTLS-SRTP 规范。
- RFC 6762/6763（mDNS/DNS-SD）。
- Android `AccessibilityService.dispatchGesture` / `GestureDescription`。
- Android 14 前台服务类型要求。
- Apple `NSBonjourServices` / `NSLocalNetworkUsageDescription`。
- iOS 无公开系统级触摸注入 API（ReplayKit 只解决采集，不解决注入）。

---

## 12. 最终建议

1. **不要重写 WebRTC/控制层**。现有代码的采集、坐标、手势、授权时序已经比较完整，重写收益低。
2. **先做 M0–M2**：把 MQTT 解耦，换成 mDNS + 直连 WebSocket，加身份配对。这是投入产出比最高的路径。
3. **跨网按「双模」交付**：局域网零服务；跨网 P2P 优先 + 可配置会合/中继。会合/TURN 都做成可自建、可关闭，不绑定厂商。
4. **把「无中心服务」的范围写进产品文档**：局域网/热点/可直连网络可以做到；任意 NAT 跨网必须中继，这不是代码能绕过的物理限制。
5. **iOS 受控端不要承诺**：只能做控制端；如果要做看屏，单独评估 ReplayKit 扩展。
6. **安全不要省**：即使局域网，也要 PIN/QR 配对 + 信令加密/签名；否则同一 Wi-Fi 下任何人都能尝试连接。
7. **保留可选 MQTT/TURN transport**：默认关闭，给跨网用户一个自建出口，不破坏「默认零中心服务」。
