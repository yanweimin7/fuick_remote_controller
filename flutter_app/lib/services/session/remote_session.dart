import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:fuickjs_flutter/core/service/base_fuick_service.dart';
import 'package:fuickjs_flutter/core/service/native_event_service.dart';
import 'package:fuickjs_flutter/core/service/native_services.dart';

import '../../domain/session/session_state.dart';

/// 会话终止时的快照，供清理方决定要不要通知对端、清理哪些资源。
class SessionTermination {
  const SessionTermination({
    required this.reason,
    required this.role,
    this.sessionId,
    this.peerId,
  });

  final SessionEndReason reason;
  final SessionRole role;
  final String? sessionId;
  final String? peerId;

  Map<String, dynamic> toJson() => {
        'reason': reason.wireName,
        'role': role.wireName,
        if (sessionId != null) 'sessionId': sessionId,
        if (peerId != null) 'peerId': peerId,
      };
}

typedef SessionTerminationHandler = Future<void> Function(
  SessionTermination termination,
);

/// 会话生命周期协调器。
///
/// 它只持有状态机、拨号超时和终止回调，不直接依赖 SignalingService /
/// WebRTCService —— 具体清理由 main.dart 注入，避免三方互相 import 形成环。
///
/// 事件：
/// - `session_state`：每次状态迁移（idle/dialing/ringing/negotiating/active/closing）
/// - `session_ended`：会话结束（含 reason/role/sessionId/peerId）
/// - `disconnected`：主叫端兼容事件，控制页据此显示「连接已中断」
class RemoteSession extends BaseFuickService {
  static final RemoteSession _instance = RemoteSession._internal();

  factory RemoteSession() => _instance;

  @override
  String get name => 'RemoteSession';

  /// 主叫拨号 / 协商超时。
  ///
  /// 被叫的授权弹框由 SignalingService 的 60s 兜底计时器负责；
  /// 主叫超时后会发送 cancel，让被叫立即关闭弹框。
  static const Duration defaultDialTimeout = Duration(seconds: 45);

  Duration dialTimeout = defaultDialTimeout;

  final SessionStateMachine _machine = SessionStateMachine();
  SessionTerminationHandler? _terminationHandler;
  Timer? _timeoutTimer;
  Completer<bool>? _endCompleter;

  RemoteSession._internal();

  void register() {
    NativeServiceManager().registerService(() => this);
  }

  /// 注入底层资源清理（停采集、释放 PeerConnection、清理信令字段）。
  ///
  /// [handler] 会在状态进入 closing 后执行一次；期间再次调用 [end] 只会拿到
  /// 同一个 Future，因此 handler 内**不能** await [end]，否则会自锁。
  void setTerminationHandler(SessionTerminationHandler handler) {
    _terminationHandler = handler;
  }

  SessionState get state => _machine.state;

  SessionRole get role => _machine.role;

  String? get sessionId => _machine.sessionId;

  String? get peerId => _machine.peerId;

  bool get isBusy => _machine.isBusy;

  /// 主叫开始拨号。返回采用的 sessionId；失败返回 null。
  String? beginOutgoing({required String peerId, String? sessionId}) {
    final id = sessionId ?? _newSessionId();
    if (!_machine.beginOutgoing(sessionId: id, peerId: peerId)) {
      debugPrint('RemoteSession: beginOutgoing 被拒绝 '
          'state=${_machine.state.wireName}');
      return null;
    }
    debugPrint('RemoteSession: 主叫拨号 peer=$peerId session=$id');
    _scheduleTimeout();
    _emitState();
    return id;
  }

  /// 被叫收到 offer，进入等待授权。返回采用的 sessionId；失败返回 null。
  String? beginIncoming({required String peerId, String? sessionId}) {
    final id = sessionId ?? _newSessionId();
    if (!_machine.beginIncoming(sessionId: id, peerId: peerId)) {
      debugPrint('RemoteSession: beginIncoming 被拒绝 '
          'state=${_machine.state.wireName}');
      return null;
    }
    debugPrint('RemoteSession: 被叫响铃 peer=$peerId session=$id');
    _emitState();
    return id;
  }

  bool markNegotiating() {
    if (!_machine.markNegotiating()) return false;
    debugPrint('RemoteSession: 开始协商 session=${_machine.sessionId}');
    _emitState();
    return true;
  }

  bool markActive() {
    if (!_machine.markActive()) return false;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    debugPrint('RemoteSession: 会话已建立 session=${_machine.sessionId}');
    _emitState();
    return true;
  }

  /// 结束当前会话。
  ///
  /// 幂等：会话已结束后返回 false；正在结束时复用同一个 Future。
  /// 终止回调只执行一次，保证采集/前台服务不会因重复 stop 泄漏。
  Future<bool> end(SessionEndReason reason) {
    final inFlight = _endCompleter;
    if (inFlight != null) return inFlight.future;

    if (!_machine.beginClosing()) return Future.value(false);

    final completer = Completer<bool>();
    _endCompleter = completer;
    unawaited(_runEnd(reason, completer));
    return completer.future;
  }

  Future<void> _runEnd(
    SessionEndReason reason,
    Completer<bool> completer,
  ) async {
    _timeoutTimer?.cancel();
    _timeoutTimer = null;

    final termination = SessionTermination(
      reason: reason,
      role: _machine.role,
      sessionId: _machine.sessionId,
      peerId: _machine.peerId,
    );
    debugPrint('RemoteSession: 结束会话 reason=${reason.wireName} '
        'role=${termination.role.wireName} session=${termination.sessionId}');

    try {
      _emitState();
      _emit('session_ended', termination.toJson());

      // 控制页只监听旧的 connected/disconnected；异常结束必须补发。
      if (termination.role == SessionRole.controller) {
        _emit('disconnected', termination.toJson());
      }

      final handler = _terminationHandler;
      if (handler != null) await handler(termination);
    } catch (e) {
      debugPrint('RemoteSession: 终止回调异常: $e');
    } finally {
      _machine.finishClosing();
      _emitState();
      _endCompleter = null;
      if (!completer.isCompleted) completer.complete(true);
    }
  }

  void _scheduleTimeout() {
    _timeoutTimer?.cancel();
    _timeoutTimer = Timer(dialTimeout, () {
      final state = _machine.state;
      if (state != SessionState.dialing && state != SessionState.negotiating) {
        return;
      }
      debugPrint('RemoteSession: 拨号超时（${dialTimeout.inSeconds}s），结束会话');
      unawaited(end(SessionEndReason.timeout));
    });
  }

  void _emitState() {
    _emit('session_state', {
      'state': _machine.state.wireName,
      'role': _machine.role.wireName,
      if (_machine.sessionId != null) 'sessionId': _machine.sessionId,
      if (_machine.peerId != null) 'peerId': _machine.peerId,
    });
  }

  void _emit(String event, Map<String, dynamic> data) {
    controller?.getService<NativeEventService>()?.emit(event, data);
  }

  String _newSessionId() {
    final rand = Random();
    final suffix = List.generate(
      6,
      (_) => rand.nextInt(36).toRadixString(36),
    ).join();
    return '${DateTime.now().millisecondsSinceEpoch}_$suffix';
  }

  @override
  void dispose() {
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    super.dispose();
  }
}
