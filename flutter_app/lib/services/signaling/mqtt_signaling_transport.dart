import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';

import '../config/signaling_config.dart';
import 'signaling_transport.dart';

/// MQTT 会合传输。
///
/// 只负责「把信令送到对端 topic」和「从本机 topic 收信令」，不碰会话状态。
/// 会话隔离、授权时序、busy 锁仍由 SignalingService 负责。
///
/// 适用场景：跨网（自建 Mosquitto/EMQX）；局域网优先走 LanSignalingTransport。
class MqttSignalingTransport implements SignalingTransport {
  MqttServerClient? _client;
  String? _localId;
  SignalingRole _role = SignalingRole.controller;
  SignalingMessageHandler? _onMessage;
  SignalingDisconnectedHandler? _onDisconnected;
  bool _connected = false;

  @override
  String get name => 'mqtt';

  @override
  Stream<List<PeerRef>> get discoveredPeers => Stream<List<PeerRef>>.empty();

  @override
  List<PeerRef> get currentPeers => const [];

  @override
  Future<Map<String, dynamic>?> localEndpoint() async => null;

  @override
  Future<bool> start({
    required String localId,
    required SignalingRole role,
    required SignalingMessageHandler onMessage,
    SignalingDisconnectedHandler? onDisconnected,
  }) async {
    _localId = localId;
    _role = role;
    _onMessage = onMessage;
    _onDisconnected = onDisconnected;

    final existing = _client;
    if (existing != null) {
      if (existing.connectionStatus?.state == MqttConnectionState.connected) {
        return true;
      }
      // 旧 client 可能还在 autoReconnect，先彻底断开，避免两个 client
      // 同时订阅同一 topic、重复投递。
      _client = null;
      try {
        existing.disconnect();
      } catch (e) {
        debugPrint('MqttSignalingTransport: 清理旧 client 失败: $e');
      }
    }

    final clientId =
        '${SignalingConfig.clientIdPrefix}_${localId}_${Random().nextInt(1000)}';
    final client = MqttServerClient.withPort(
      SignalingConfig.host,
      clientId,
      SignalingConfig.port,
    );
    client.logging(on: false);
    client.keepAlivePeriod = 60;
    client.autoReconnect = true;
    client.secure = SignalingConfig.tls;

    client.onConnected = _subscribeToMyTopics;
    client.onDisconnected = () {
      if (!_connected) return;
      _connected = false;
      debugPrint('MqttSignalingTransport: broker 连接断开');
      _onDisconnected?.call(null);
    };

    final connMess = MqttConnectMessage()
        .withClientIdentifier(clientId)
        .startClean()
        .withWillQos(MqttQos.atLeastOnce);
    client.connectionMessage = connMess;

    // 匿名连接同样需要断线重连后恢复订阅。
    client.resubscribeOnAutoReconnect = true;

    // _client 必须在 connect() 之前赋值：onConnected 在 connect() 内就会触发，
    // 而 _subscribeToMyTopics 从 _client 取 client。
    _client = client;

    try {
      await client
          .connect(
            SignalingConfig.username.isEmpty ? null : SignalingConfig.username,
            SignalingConfig.password,
          )
          .timeout(SignalingConfig.connectTimeout);
    } catch (e) {
      debugPrint('MqttSignalingTransport: 连接失败: $e');
      _dropClient(client);
      return false;
    }

    if (client.connectionStatus?.state != MqttConnectionState.connected) {
      _dropClient(client);
      return false;
    }

    _connected = true;

    // 监听器必须在 connect() 之后挂：client.updates 内部依赖
    // connect() 才创建的 subscriptionsManager。
    final updates = client.updates;
    if (updates == null) {
      debugPrint('MqttSignalingTransport: updates 为 null，收包监听无法挂载');
      return true;
    }
    updates.listen(_onMessages, onError: (Object e) {
      debugPrint('MqttSignalingTransport: updates 流异常: $e');
    });
    debugPrint('MqttSignalingTransport: 收包监听已挂载');

    // onConnected 在 connect() 内部已触发订阅；MQTT subscribe 幂等，补一次
    // 消除「offer 在监听器挂上之前到达」的窗口。
    _subscribeToMyTopics();

    return true;
  }

  @override
  Future<bool> connect(PeerRef peer) async {
    // MQTT 是共享 broker，不需要按 peer 建连；只要 broker 已连接即可。
    final client = _client;
    if (client?.connectionStatus?.state == MqttConnectionState.connected) {
      return true;
    }

    // broker 掉线且 autoReconnect 尚未恢复时，主动重建一次。
    // 否则 SignalingService 会以为 transport 可用，直接发 offer 后丢包。
    final localId = _localId;
    final onMessage = _onMessage;
    final onDisconnected = _onDisconnected;
    if (localId == null || onMessage == null) return false;

    await stop();
    return start(
      localId: localId,
      role: _role,
      onMessage: onMessage,
      onDisconnected: onDisconnected,
    );
  }

  @override
  Future<bool> send(
    PeerRef peer,
    String type,
    Map<String, dynamic> data,
  ) async {
    final client = _client;
    if (client == null ||
        client.connectionStatus?.state != MqttConnectionState.connected) {
      debugPrint('MqttSignalingTransport: send($type) 丢弃，broker 未连接');
      return false;
    }

    final builder = MqttClientPayloadBuilder();
    builder.addString(jsonEncode(data));
    client.publishMessage(
      '${SignalingConfig.topicPrefix}/${peer.id}/$type',
      MqttQos.atLeastOnce,
      builder.payload!,
    );
    return true;
  }

  void _subscribeToMyTopics() {
    final client = _client;
    final localId = _localId;
    if (client == null || localId == null) return;

    final topic = '${SignalingConfig.topicPrefix}/$localId/#';
    debugPrint('MqttSignalingTransport: 订阅 $topic (id=$localId)');
    client.subscribe(topic, MqttQos.atLeastOnce);
  }

  void _onMessages(List<MqttReceivedMessage<MqttMessage?>>? messages) {
    if (messages == null || messages.isEmpty) return;

    // updates 推来的是一批消息，必须逐条处理。一次连接会产生数十个
    // candidate，offer 完全可能被挤在批次里丢掉。
    for (final msg in messages) {
      _handleOneMessage(msg);
    }
  }

  void _handleOneMessage(MqttReceivedMessage<MqttMessage?> msg) {
    try {
      final recMess = msg.payload as MqttPublishMessage;
      final payload =
          MqttPublishPayload.bytesToStringAsString(recMess.payload.message);

      final decoded = jsonDecode(payload);
      if (decoded is! Map) return;

      final data = Map<String, dynamic>.from(decoded);
      final sourceId = data['sourceId'] as String?;
      if (sourceId == null || sourceId.isEmpty) return;

      debugPrint('MqttSignalingTransport: 收到 ${data['type']} '
          'from=$sourceId session=${data['sessionId']}');
      _onMessage?.call(PeerRef(id: sourceId), data);
    } catch (e) {
      debugPrint('MqttSignalingTransport: 处理消息失败: $e');
    }
  }

  /// 仅当 [_client] 仍是该实例时才清空，避免误清掉并发建立的新连接。
  void _dropClient(MqttServerClient client) {
    if (identical(_client, client)) _client = null;
    _connected = false;
    try {
      client.disconnect();
    } catch (e) {
      debugPrint('MqttSignalingTransport: disconnect 失败: $e');
    }
  }

  @override
  Future<void> stop() async {
    final client = _client;
    _client = null;
    _connected = false;
    _localId = null;
    _onMessage = null;
    _onDisconnected = null;
    try {
      client?.disconnect();
    } catch (e) {
      debugPrint('MqttSignalingTransport: stop 失败: $e');
    }
  }
}
