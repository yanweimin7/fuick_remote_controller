import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:fuickjs_flutter/core/service/base_fuick_service.dart';
import 'package:fuickjs_flutter/core/service/native_event_service.dart';
import 'package:fuickjs_flutter/core/service/native_services.dart';

import '../domain/session/session_state.dart';
import 'config/signaling_config.dart';
import 'session/remote_session.dart';
import 'signaling/hybrid_signaling_transport.dart';
import 'signaling/lan_signaling_transport.dart';
import 'signaling/mqtt_signaling_transport.dart';
import 'signaling/signaling_transport.dart';
import 'webrtc_service.dart';

/// 信令编排。
///
/// 本类只负责：角色、授权时序、超时、信令消息路由。
/// 会话占用（busy）与状态迁移统一由 [RemoteSession] 持有；
/// 具体传输（MQTT / 局域网 WebSocket / 二维码）由 [SignalingTransport] 实现，
/// 通过 [SignalingConfig.transport] 选择。
class SignalingService extends BaseFuickService {
  static final SignalingService _instance = SignalingService._internal();
  factory SignalingService() => _instance;

  @override
  String get name => 'Signaling';

  SignalingTransport? _transport;
  StreamSubscription<List<PeerRef>>? _peersSub;
  List<PeerRef> _knownPeers = const [];
  String? _deviceId;
  PeerRef? _targetPeer;

  /// 当前会话标识由 [RemoteSession] 持有。
  ///
  /// 作用：broker 是公共 topic，任何人都能往 `.../<deviceId>/offer` 发消息。
  /// 仅靠 sourceId 去重不足以防止上一轮会话的残留 answer/candidate 被打到
  /// 新的 PeerConnection 上（表现为建连后立刻失败，或 ICE 用了过期 ufrag）。
  String? get _sessionId => RemoteSession().sessionId;

  /// 已有活跃会话时拒绝新的接入请求，避免同 id 撞车导致两路会话互相踩踏。
  bool get _busy => RemoteSession().isBusy;

  /// 已挂起、等待被控端用户确认授权的 offer。
  ///
  /// 收到 offer 时不能直接开采集 —— startCall 会拉起 MediaProjection 录屏，
  /// 必须在用户明确同意之后才允许。
  Map<String, dynamic>? _pendingOffer;
  String? _pendingOfferSource;
  PeerRef? _pendingOfferPeer;
  Timer? _pendingTimer;

  SignalingService._internal() {
    registerAsyncMethod('getDeviceId', (args) async {
      _deviceId ??= _generateDeviceId();
      return _deviceId;
    });

    registerAsyncMethod('connect', (args) async {
      final role = args['role']; // 'controller' or 'controlee'
      return await _connect(SignalingRole.parse(role));
    });

    /// 局域网设备列表。发现是持续过程，UI 应同时监听 `signaling_peers` 事件。
    registerAsyncMethod('getPeers', (args) async {
      return _knownPeers.map((p) => p.toJson()).toList();
    });

    /// 本机局域网接入信息（IP / 端口），用于「手动连接」展示。
    registerAsyncMethod('getLocalEndpoint', (args) async {
      return await _transport?.localEndpoint();
    });

    registerAsyncMethod('disconnect', (args) async {
      await _disconnect();
      return true;
    });

    registerAsyncMethod('connectToDevice', (args) async {
      final targetId = args['targetId'];
      final captureMode = args['captureMode'];
      if (targetId is! String || targetId.isEmpty) return false;
      final peer = PeerRef(id: targetId);
      WebRTCService().setPeerDeviceId(targetId);
      return await _startConnectionFlow(peer, captureMode: captureMode);
    });

    /// 局域网/二维码场景：直接带 host/port 连接。
    registerAsyncMethod('connectToPeer', (args) async {
      final raw = args['peer'];
      if (raw is! Map) return false;
      final peer = PeerRef.fromJson(raw);
      if (peer == null) return false;
      WebRTCService().setPeerDeviceId(peer.id);
      return await _startConnectionFlow(
        peer,
        captureMode: args['captureMode'] as String?,
      );
    });

    /// 被控端用户在弹框上的选择。
    ///
    /// allow=true  → 建链并回 answer；allow=false → 回 reject 并释放挂起状态。
    registerAsyncMethod('respondControlRequest', (args) async {
      final allow = args['allow'] == true;
      await _respondControlRequest(allow);
      return true;
    });
  }

  void register() {
    NativeServiceManager().registerService(() => this);
  }

  String _generateDeviceId() => (100000 + Random().nextInt(900000)).toString();

  // ==================== transport ====================

  SignalingTransport _createTransport() {
    switch (SignalingConfig.transport) {
      case 'lan':
        return LanSignalingTransport();
      case 'hybrid':
        return HybridSignalingTransport();
      case 'manual':
        debugPrint('SignalingService: manual transport 尚未接入，回落到 mqtt');
        return MqttSignalingTransport();
      case 'mqtt':
      default:
        return MqttSignalingTransport();
    }
  }

  Future<bool> _ensureTransport({
    SignalingRole role = SignalingRole.controller,
  }) async {
    if (_transport != null) return true;

    final deviceId = _deviceId;
    if (deviceId == null) {
      debugPrint('SignalingService: deviceId 为空，无法启动 transport');
      return false;
    }

    final transport = _createTransport();
    // 先赋值再 start：start 过程中可能立刻收到 offer，
    // 此时 _sendSignal 必须能拿到 transport 回 reject/answer。
    _transport = transport;

    final ok = await transport.start(
      localId: deviceId,
      role: role,
      onMessage: _handleIncomingMessage,
      onDisconnected: _handleTransportDisconnected,
    );

    if (!ok) {
      debugPrint('SignalingService: transport=${transport.name} 启动失败');
      _transport = null;
      await transport.stop();
      return false;
    }

    _peersSub?.cancel();
    _peersSub = transport.discoveredPeers.listen(_handlePeersChanged);
    // broadcast 流不重放：把 start() 期间已发现的设备补推给 UI。
    _handlePeersChanged(transport.currentPeers);

    debugPrint('SignalingService: transport=${transport.name} 已启动');
    return true;
  }

  void _handlePeersChanged(List<PeerRef> peers) {
    _knownPeers = peers;
    controller?.getService<NativeEventService>()?.emit('signaling_peers', {
      'peers': peers.map((p) => p.toJson()).toList(growable: false),
    });
  }

  void _handleIncomingMessage(PeerRef peer, Map<String, dynamic> data) {
    unawaited(_handleSignalingData(peer, data));
  }

  void _handleTransportDisconnected(PeerRef? peer) {
    final remote = RemoteSession();
    if (!remote.isBusy) return;

    // 已建立会话的媒体/控制走 P2P，信令断开不必然代表连接中断。
    // 交给 PeerSession 的 ICE 宽限期判定，避免 broker / WebSocket 抖动
    // 误杀正在进行的控制。
    if (remote.state == SessionState.active) {
      debugPrint('SignalingService: 会话已建立，忽略 transport 断开');
      return;
    }

    // MQTT 是共享 broker，掉线是全局事件（peer == null）；hybrid 模式下
    // LAN 可能仍然可用，不据此结束会话，由 45s 拨号 / 60s 授权超时兜底。
    if (peer == null) {
      debugPrint('SignalingService: 全局 transport 断开，等待会话超时兜底');
      return;
    }

    // 单个对端断开时，只释放与它相关的会话；否则别的控制端关掉一条空闲
    // WebSocket 就会把当前正在进行的会话踢掉。
    if (remote.peerId != peer.id) {
      debugPrint('SignalingService: 非当前会话的对端断开 ${peer.id}，忽略');
      return;
    }

    // 尚未建立会话时对端信令断开，重试也无从谈起，直接释放占用，
    // 否则重连后本机将一直拒绝接入。
    debugPrint('SignalingService: 对端信令断开，结束未建立的会话');
    unawaited(remote.end(SessionEndReason.transportLost));
  }

  // ==================== 会话流程 ====================

  Future<bool> _connect(SignalingRole role) async {
    _deviceId ??= _generateDeviceId();
    return _ensureTransport(role: role);
  }

  Future<void> _handleSignalingData(
    PeerRef peer,
    Map<String, dynamic> data,
  ) async {
    final type = data['type'];
    final sourceId = peer.id;

    if (sourceId.isEmpty || sourceId == _deviceId) return;

    // 会话匹配：已有会话时只接受本会话消息，新 offer 则开新会话。
    // 这样既能挡掉上一轮残留消息，又允许对方重试发起连接。
    final incomingSession = data['sessionId'] as String?;
    // offer 必须先于 busy 拦截处理：否则被控端 busy 时会在这里被静默 return，
    // 主叫端收不到任何回应，只能一直停在"连接中"等到超时。
    if (type == 'offer') {
      // MQTT QoS 1 / LAN 重连都可能重复投递同一条 offer。
      // 同一 session 的重复包直接丢弃，避免等待授权期间把主叫 reject 掉。
      final remote = RemoteSession();
      if (remote.isBusy &&
          incomingSession != null &&
          remote.sessionId == incomingSession) {
        debugPrint('SignalingService: 忽略重复 offer '
            'source=$sourceId session=$incomingSession');
        return;
      }
      await _requestControlPermission(peer, data, incomingSession);
      return;
    }

    if (_busy && incomingSession != _sessionId) {
      // 静默 return 会让 offer 无声消失，被控端一直停在"准备连接"
      debugPrint('SignalingService: 丢弃 $type，busy=true '
          '本地 session=$_sessionId 远端 session=$incomingSession');
      return;
    }

    // 超时/本地结束之后到达的 reject/cancel 不应再改 UI 状态。
    if ((type == 'reject' || type == 'cancel') && !_busy) {
      debugPrint('SignalingService: 当前无会话，忽略 $type');
      return;
    }

    if (type == 'reject') {
      await _handleRejected(data);
    } else if (type == 'cancel') {
      await _handleCancelled(data);
    } else if (type == 'answer') {
      try {
        await WebRTCService()
            .handleSignal({'type': 'answer', 'sdp': data['sdp']});
        RemoteSession().markNegotiating();
      } catch (e) {
        debugPrint('SignalingService: answer 处理失败: $e');
        await RemoteSession().end(SessionEndReason.failed);
      }
    } else if (type == 'candidate') {
      await WebRTCService().handleSignal(
        {'type': 'candidate', 'candidate': data['candidate']},
      );
    }
  }

  /// 主叫端收到被控端的拒绝。
  Future<void> _handleRejected(Map<String, dynamic> data) async {
    debugPrint('SignalingService: 对方拒绝了本次控制请求');
    controller?.getService<NativeEventService>()?.emit('control_rejected', {
      'sourceId': data['sourceId'],
      'sessionId': data['sessionId'],
    });
    await RemoteSession().end(SessionEndReason.rejected);
  }

  /// 对端主动结束 / 拨号超时。
  Future<void> _handleCancelled(Map<String, dynamic> data) async {
    debugPrint('SignalingService: 对端取消了会话 '
        'source=${data['sourceId']} reason=${data['reason']}');
    // 只有还在等用户授权的弹框需要立即关闭；
    // 已建立的会话直接走清理，避免首页状态被「请求已取消」覆盖。
    if (_pendingOffer != null) {
      controller?.getService<NativeEventService>()?.emit('control_cancelled', {
        'sourceId': data['sourceId'],
        'sessionId': data['sessionId'],
        'reason': data['reason'],
      });
    }
    await RemoteSession().end(SessionEndReason.remoteCancel);
  }

  /// 收到 offer：挂起并请求用户授权，**不**在此处开采集。
  Future<void> _requestControlPermission(
    PeerRef peer,
    Map<String, dynamic> data,
    String? sessionId,
  ) async {
    final sourceId = peer.id;
    final remote = RemoteSession();

    if (remote.isBusy) {
      debugPrint('SignalingService: busy, rejecting offer from $sourceId');
      unawaited(_sendSignal(
        sourceId,
        'reject',
        {'reason': 'busy'},
        sessionId: sessionId,
      ));
      return;
    }

    // 先占住会话，避免弹框等待期间第二个 offer 挤进来。
    final adopted = remote.beginIncoming(
      peerId: sourceId,
      sessionId: sessionId,
    );
    if (adopted == null) {
      debugPrint('SignalingService: beginIncoming 失败，拒绝 offer');
      unawaited(_sendSignal(
        sourceId,
        'reject',
        {'reason': 'busy'},
        sessionId: sessionId,
      ));
      return;
    }

    _targetPeer = peer;
    _pendingOffer = data;
    _pendingOfferSource = sourceId;
    _pendingOfferPeer = peer;

    // 授权弹框期间主叫就会开始发候选；让 PeerSession 预留队列，
    // 避免用户点「允许」后 start() 把本轮候选一起清掉。
    WebRTCService().prepareForSession();

    // 兜底超时：用户一直不点弹框时不能让会话永远占着，
    // 否则本机之后再也接不进任何连接。
    _pendingTimer?.cancel();
    _pendingTimer = Timer(const Duration(seconds: 60), () {
      if (_pendingOffer == null) return;
      debugPrint('SignalingService: 授权请求 60s 未响应，自动拒绝');
      unawaited(_respondControlRequest(false));
    });

    debugPrint('SignalingService: 挂起 offer，等待被控端授权 from $sourceId');
    controller?.getService<NativeEventService>()?.emit('control_request', {
      'sourceId': sourceId,
      'sessionId': adopted,
      'captureMode': data['captureMode'],
    });
  }

  /// 被控端用户点「允许 / 拒绝」后的处理。
  Future<void> _respondControlRequest(bool allow) async {
    _pendingTimer?.cancel();
    _pendingTimer = null;
    final offer = _pendingOffer;
    final source = _pendingOfferSource;
    final peer = _pendingOfferPeer;
    _pendingOffer = null;
    _pendingOfferSource = null;
    _pendingOfferPeer = null;

    if (offer == null || source == null || peer == null) {
      debugPrint('SignalingService: respondControlRequest 无挂起请求，忽略');
      return;
    }

    final sessionId = _sessionId;

    if (!allow) {
      debugPrint('SignalingService: 用户拒绝，回 reject 给 $source');
      unawaited(_sendSignal(
        source,
        'reject',
        {'reason': 'denied'},
        sessionId: sessionId,
      ));
      await RemoteSession().end(SessionEndReason.declined);
      return;
    }

    // 弹框期间会话可能已被 cancel / transportLost 结束；
    // 此时不能再 startCall，否则会绕过授权清理出一条无主会话。
    if (!RemoteSession().markNegotiating()) {
      debugPrint('SignalingService: 会话已结束，忽略「允许」');
      unawaited(_sendSignal(
        source,
        'reject',
        {'reason': 'cancelled'},
        sessionId: sessionId,
      ));
      return;
    }

    await _acceptOffer(offer, peer);
  }

  Future<void> _acceptOffer(
    Map<String, dynamic> data,
    PeerRef peer,
  ) async {
    final sessionId = _sessionId;
    if (sessionId == null) {
      debugPrint('SignalingService: 会话标识丢失，取消接受 offer');
      unawaited(_sendSignal(peer.id, 'reject', {'reason': 'failed'}));
      return;
    }

    _targetPeer = peer;

    controller?.getService<NativeEventService>()?.emit('signaling_state', {
      'state': 'accepted',
      'sourceId': peer.id,
    });

    final webRTC = WebRTCService();
    webRTC.setPeerDeviceId(peer.id);
    webRTC.setSignalingCallback((signalData) {
      final type = signalData['type'] as String? ?? 'unknown';
      unawaited(_sendSignal(peer.id, type, signalData));
    });

    try {
      final started = await webRTC.startCall(
        false,
        captureMode: data['captureMode'] as String?,
      );
      if (!started) {
        debugPrint('SignalingService: 采集源全部启动失败，回 reject');
        unawaited(_sendSignal(
          peer.id,
          'reject',
          {'reason': 'capture_failed'},
          sessionId: sessionId,
        ));
        await RemoteSession().end(SessionEndReason.failed);
        return;
      }
      await webRTC.handleSignal({'type': 'offer', 'sdp': data['sdp']});
    } catch (e) {
      debugPrint('SignalingService: failed to accept offer: $e');
      unawaited(_sendSignal(
        peer.id,
        'reject',
        {'reason': 'failed'},
        sessionId: sessionId,
      ));
      await RemoteSession().end(SessionEndReason.failed);
    }
  }

  Future<bool> _startConnectionFlow(
    PeerRef target, {
    String? captureMode,
  }) async {
    if (RemoteSession().isBusy) {
      debugPrint('SignalingService: 已有会话，忽略新的连接请求');
      return false;
    }

    if (!await _ensureTransport()) return false;

    final transport = _transport;
    if (transport == null) return false;

    if (!await transport.connect(target)) {
      debugPrint('SignalingService: transport.connect(${target.id}) 失败');
      return false;
    }

    final sessionId = RemoteSession().beginOutgoing(peerId: target.id);
    if (sessionId == null) return false;

    _targetPeer = target;

    final webRTC = WebRTCService();
    // 清掉上一轮残留候选，并允许本轮候选在 startCall 前先入队。
    webRTC.prepareForSession();
    webRTC.setSignalingCallback((signal) {
      // captureMode 随 offer 一次性下发，之后无需重复携带
      if (signal['type'] == 'offer' && captureMode != null) {
        signal['captureMode'] = captureMode;
      }
      final type = signal['type'] as String? ?? 'unknown';
      unawaited(_sendSignal(target.id, type, signal));
    });

    try {
      await webRTC.startCall(true, captureMode: captureMode);
    } catch (e) {
      debugPrint('SignalingService: failed to start call: $e');
      await RemoteSession().end(SessionEndReason.failed);
      return false;
    }
    return true;
  }

  Future<void> _sendSignal(
    String targetId,
    String type,
    Map<String, dynamic> data, {
    String? sessionId,
  }) async {
    final transport = _transport;
    if (transport == null) {
      debugPrint('SignalingService: _sendSignal($type) 丢弃，transport 为空');
      return;
    }

    final payload = Map<String, dynamic>.from(data)
      ..['sourceId'] = _deviceId
      // sessionId 保证对端能把残留消息与本轮会话区分开。
      // 显式传入用于「拒绝一条新 offer」：此时本地 sessionId 属于旧会话，
      // 直接复用会让主叫把它当成过期消息丢弃。
      ..['sessionId'] = sessionId ?? _sessionId;

    final target =
        (_targetPeer?.id == targetId) ? _targetPeer! : PeerRef(id: targetId);
    final ok = await transport.send(target, type, payload);
    if (!ok) {
      debugPrint('SignalingService: _sendSignal($type) 失败 target=$targetId');
    }
  }

  /// [RemoteSession] 终止回调：通知对端并清理本类持有的信令字段。
  ///
  /// 由 main.dart 注入，避免 SignalingService 与 RemoteSession 互相依赖。
  Future<void> onSessionTerminated(SessionTermination termination) async {
    try {
      if (termination.reason.notifyPeer &&
          termination.peerId != null &&
          termination.sessionId != null) {
        debugPrint('SignalingService: 通知对端结束会话 '
            'reason=${termination.reason.wireName}');
        // 信令不可达时不能阻塞采集停止；给 cancel 一个很短的发送窗口。
        await _sendSignal(
          termination.peerId!,
          'cancel',
          {'reason': termination.reason.wireName},
          sessionId: termination.sessionId,
        ).timeout(const Duration(seconds: 2), onTimeout: () {
          debugPrint('SignalingService: cancel 发送超时，继续本地清理');
        });
      }
    } finally {
      _resetSession();
    }
  }

  void _resetSession() {
    _pendingTimer?.cancel();
    _pendingTimer = null;
    _targetPeer = null;
    // 挂起的 offer 必须一起清掉，否则被控端在弹框上点「允许」会走到
    // _acceptOffer，而此时状态机可能已回到 idle，等于绕过授权再建一条会话
    _pendingOffer = null;
    _pendingOfferSource = null;
    _pendingOfferPeer = null;
  }

  Future<void> _disconnect() async {
    // 先结束会话，让终止回调还能通过 transport 发出 cancel。
    if (RemoteSession().isBusy) {
      await RemoteSession().end(SessionEndReason.localStop);
    }

    final transport = _transport;
    _transport = null;
    await _peersSub?.cancel();
    _peersSub = null;
    _knownPeers = const [];
    controller?.getService<NativeEventService>()?.emit('signaling_peers', {
      'peers': const <Map<String, dynamic>>[],
    });
    _resetSession();
    await transport?.stop();
  }
}
