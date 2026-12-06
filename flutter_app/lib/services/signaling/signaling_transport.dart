import 'dart:async';

/// 本机在会话中的角色。
///
/// 局域网 transport 需要知道角色来决定「谁开服务端」；MQTT 是共享 broker，
/// 角色只用于日志。当前产品里每台设备同时具备两种能力（可被控、可控制），
/// 所以 LAN transport 对两种角色都会启动服务端 + 发现。
enum SignalingRole {
  controller,
  controlee;

  static SignalingRole parse(Object? raw) {
    return raw == 'controlee' ? SignalingRole.controlee : SignalingRole.controller;
  }
}

/// 对端引用。
///
/// - MQTT 会合：只有 [id]（broker topic 的寻址键）。
/// - 局域网直连：带 [host]/[port]/[fingerprint]，可直接建 WebSocket。
/// - 二维码/手动连接：至少带 [host]/[port]，[id]/[fingerprint] 用于校验。
class PeerRef {
  const PeerRef({
    required this.id,
    this.name,
    this.host,
    this.port,
    this.platform,
    this.fingerprint,
    this.capabilities = const [],
  });

  final String id;
  final String? name;
  final String? host;
  final int? port;

  /// `android` / `ios` / `macos` / `windows` / `linux`
  final String? platform;

  /// Ed25519 公钥指纹（base64url 前 16 字符），用于首次配对/防冒充。
  final String? fingerprint;

  /// `screen` / `camera` / `input` / `clipboard`
  final List<String> capabilities;

  bool get hasEndpoint => host != null && port != null;

  PeerRef copyWith({
    String? id,
    String? name,
    String? host,
    int? port,
    String? platform,
    String? fingerprint,
    List<String>? capabilities,
  }) {
    return PeerRef(
      id: id ?? this.id,
      name: name ?? this.name,
      host: host ?? this.host,
      port: port ?? this.port,
      platform: platform ?? this.platform,
      fingerprint: fingerprint ?? this.fingerprint,
      capabilities: capabilities ?? this.capabilities,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        if (name != null) 'name': name,
        if (host != null) 'host': host,
        if (port != null) 'port': port,
        if (platform != null) 'platform': platform,
        if (fingerprint != null) 'fingerprint': fingerprint,
        if (capabilities.isNotEmpty) 'caps': capabilities,
      };

  static PeerRef? fromJson(Map<dynamic, dynamic> raw) {
    final id = raw['id'];
    if (id is! String || id.isEmpty) return null;
    final caps = raw['caps'];
    return PeerRef(
      id: id,
      name: raw['name'] as String?,
      host: raw['host'] as String?,
      port: (raw['port'] as num?)?.toInt(),
      platform: raw['platform'] as String?,
      fingerprint: raw['fingerprint'] as String?,
      capabilities: caps is List
          ? caps.map((e) => e.toString()).toList(growable: false)
          : const [],
    );
  }

  @override
  String toString() =>
      'PeerRef(id=$id, name=$name, host=$host, port=$port, fp=$fingerprint)';
}

/// 收到一条已解析的信令消息。实现方负责把 JSON 解成 Map。
typedef SignalingMessageHandler = void Function(
  PeerRef peer,
  Map<String, dynamic> data,
);

/// transport 连接断开（broker 掉线 / WebSocket 关闭 / 对端退出）。
///
/// [peer] 为 null 表示整条传输通道断开（MQTT broker 掉线）；
/// 非 null 表示某个对端的连接断开。
typedef SignalingDisconnectedHandler = void Function(PeerRef? peer);

/// 信令传输抽象。
///
/// 目标：让 [SignalingService] 不再直接依赖 MQTT。
/// 具体实现可以是：
/// - [MqttSignalingTransport]：跨网会合（可自建 broker）；
/// - LanSignalingTransport：mDNS + 直连 WebSocket；
/// - ManualSignalingTransport：二维码/复制粘贴交换 SDP（M5 接入）。
abstract class SignalingTransport {
  /// 传输名，用于日志和 UI 展示。
  String get name;

  /// 启动传输。
  ///
  /// [localId] 是本机 deviceId；[role] 决定局域网 transport 是否开服务端；
  /// [onMessage] 收到对端消息时回调；[onDisconnected] 在已建立的连接断开时
  /// 回调（首次连接失败不回调）。
  Future<bool> start({
    required String localId,
    required SignalingRole role,
    required SignalingMessageHandler onMessage,
    SignalingDisconnectedHandler? onDisconnected,
  });

  /// 确保到 [peer] 的连接可用。
  ///
  /// MQTT 是共享 broker，此方法只检查 broker 是否已连接；
  /// 局域网 transport 会在这里建立 WebSocket。
  Future<bool> connect(PeerRef peer);

  /// 发送一条信令消息。[type] 用于路由（MQTT topic 后缀 / WS envelope）。
  Future<bool> send(PeerRef peer, String type, Map<String, dynamic> data);

  /// 停止传输并释放资源。
  Future<void> stop();

  /// 局域网 transport 用于推送发现到的设备列表；MQTT 返回空流。
  Stream<List<PeerRef>> get discoveredPeers => Stream<List<PeerRef>>.empty();

  /// 当前发现快照。订阅 [discoveredPeers] 之前先取一次，避免丢掉
  /// start() 期间已经发现的设备（broadcast 流不会重放）。
  List<PeerRef> get currentPeers => const [];

  /// 本机局域网接入信息，用于 UI 展示「手动 IP:端口」。
  /// 非局域网 transport 返回 null。
  Future<Map<String, dynamic>?> localEndpoint() async => null;
}
