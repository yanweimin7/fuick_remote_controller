import 'dart:async';

import 'package:flutter/foundation.dart';

import '../config/signaling_config.dart';
import 'lan_signaling_transport.dart';
import 'mqtt_signaling_transport.dart';
import 'signaling_transport.dart';

/// 双模信令：局域网优先，跨网走 MQTT 会合。
///
/// 路由规则：
/// - 对端有 `host/port`（mDNS 发现 / 手动 IP / 二维码）→ LAN；
/// - 只有 deviceId（6 位连接码）→ MQTT；
/// - LAN 发送失败时，如果 MQTT 可用则回落到 MQTT。
///
/// 两条通道同时启动：LAN 不可用（AP isolation / 权限被拒）不影响 MQTT；
/// MQTT 不可用（完全断网）也不影响局域网。
class HybridSignalingTransport implements SignalingTransport {
  final LanSignalingTransport _lan = LanSignalingTransport();
  final MqttSignalingTransport _mqtt = MqttSignalingTransport();

  bool _lanReady = false;
  bool _mqttReady = false;
  Completer<bool>? _mqttReadyCompleter;

  @override
  String get name => 'hybrid';

  @override
  Stream<List<PeerRef>> get discoveredPeers => _lan.discoveredPeers;

  @override
  List<PeerRef> get currentPeers => _lan.currentPeers;

  @override
  Future<bool> start({
    required String localId,
    required SignalingRole role,
    required SignalingMessageHandler onMessage,
    SignalingDisconnectedHandler? onDisconnected,
  }) async {
    // LAN 是本地操作，通常几十毫秒内完成；MQTT 可能要等 TLS/DNS 超时。
    // 不能 Future.wait：否则断网时首页会卡 15 秒才可用。
    final lanFuture = _lan.start(
      localId: localId,
      role: role,
      onMessage: onMessage,
      onDisconnected: onDisconnected,
    );
    final mqttFuture = _mqtt.start(
      localId: localId,
      role: role,
      onMessage: onMessage,
      onDisconnected: onDisconnected,
    );

    _lanReady = await lanFuture;
    if (_lanReady) {
      // MQTT 后台继续连，连上后自动可服务跨网连接。
      final ready = Completer<bool>();
      _mqttReadyCompleter = ready;
      unawaited(mqttFuture.then((ok) {
        _mqttReady = ok;
        if (!ready.isCompleted) ready.complete(ok);
        debugPrint('HybridSignalingTransport: mqtt 后台就绪=$ok');
      }, onError: (Object e) {
        if (!ready.isCompleted) ready.complete(false);
        debugPrint('HybridSignalingTransport: mqtt 后台连接异常: $e');
      }));
      debugPrint('HybridSignalingTransport: lan=true（mqtt 后台连接中）');
      return true;
    }

    _mqttReady = await mqttFuture;
    debugPrint('HybridSignalingTransport: lan=false mqtt=$_mqttReady');
    return _mqttReady;
  }

  @override
  Future<bool> connect(PeerRef peer) async {
    if (peer.hasEndpoint) {
      if (!_lanReady) return false;
      return _lan.connect(peer);
    }

    // 用户可能在 MQTT 还没连上时点「连接」。等它一小会儿，
    // 不要立刻回一个看不出原因的 false。
    if (!_mqttReady) {
      final pending = _mqttReadyCompleter;
      if (pending == null) return false;
      _mqttReady = await pending.future.timeout(
        SignalingConfig.connectTimeout,
        onTimeout: () => false,
      );
    }
    if (!_mqttReady) return false;
    return _mqtt.connect(peer);
  }

  @override
  Future<bool> send(
    PeerRef peer,
    String type,
    Map<String, dynamic> data,
  ) async {
    // 不能只看 peer.hasEndpoint：手动 IP 场景下，受控端回 answer 时只拿到
    // `__hello` 里的真实 id，没有 host/port，但服务端 socket 已经建立。
    if (_lanReady && (peer.hasEndpoint || _lan.hasConnection(peer))) {
      if (await _lan.send(peer, type, data)) return true;
    }
    if (_mqttReady) {
      return _mqtt.send(peer, type, data);
    }
    return false;
  }

  @override
  Future<Map<String, dynamic>?> localEndpoint() => _lan.localEndpoint();

  @override
  Future<void> stop() async {
    _lanReady = false;
    _mqttReady = false;
    final pending = _mqttReadyCompleter;
    _mqttReadyCompleter = null;
    if (pending != null && !pending.isCompleted) pending.complete(false);
    await Future.wait([_lan.stop(), _mqtt.stop()]);
  }
}
