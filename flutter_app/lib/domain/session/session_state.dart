/// 会话角色。
///
/// 一台设备在一次会话里只扮演一种角色；角色由会话开始时确定，
/// 结束（回到 idle）后清空。
enum SessionRole {
  none('none'),
  controller('controller'),
  controlee('controlee');

  const SessionRole(this.wireName);

  /// 下发给 JS / 日志的稳定字符串，避免直接依赖 enum 名称。
  final String wireName;
}

/// 会话阶段。
///
/// 正常路径：
/// - 主叫：idle → dialing → negotiating → active
/// - 被叫：idle → ringing → negotiating → active
///
/// 任一非 idle 状态都可能进入 closing，资源释放完成后回到 idle。
enum SessionState {
  idle('idle'),
  dialing('dialing'),
  ringing('ringing'),
  negotiating('negotiating'),
  active('active'),
  closing('closing');

  const SessionState(this.wireName);

  final String wireName;

  /// closing 也算占用：清理尚未完成时不能接新会话。
  bool get isBusy => this != SessionState.idle;
}

/// 会话结束原因。
///
/// 只保留协议层需要区分的值；UI 文案由 JS 侧决定。
enum SessionEndReason {
  /// 本机用户主动结束（控制页返回 / 被控端点「结束」）。
  localStop('local_stop'),

  /// 收到对端的 cancel（对方结束或拨号超时）。
  remoteCancel('remote_cancel'),

  /// 主叫收到被叫的 reject。
  rejected('rejected'),

  /// 被叫用户拒绝授权。
  declined('declined'),

  /// 主叫拨号 / 协商超时。
  timeout('timeout'),

  /// 信令通道断开（broker 掉线、WebSocket 关闭）。
  transportLost('transport_lost'),

  /// PeerConnection 终止（ICE failed / 宽限期后仍 disconnected）。
  networkLost('network_lost'),

  /// 建链或采集失败。
  failed('failed');

  const SessionEndReason(this.wireName);

  final String wireName;

  /// 结束本机会话时是否需要主动告诉对端，避免对端继续采集 / 一直转圈。
  ///
  /// reject / declined / remoteCancel 本身已有对应信令；网络类原因通常也发不出去。
  bool get notifyPeer =>
      this == SessionEndReason.localStop || this == SessionEndReason.timeout;
}

/// 纯会话状态机：只做状态与身份字段的迁移，不发事件、不碰 IO。
///
/// 拆出来是为了能脱离 Flutter / WebRTC 做单元测试；真正的定时器、
/// 事件发送和资源清理由 [RemoteSession] 负责。
///
/// 约定：
/// - 非法迁移返回 false 且不改变状态；
/// - 重复调用 finishClosing 等幂等操作不会抛异常；
/// - 任何非 idle 状态都算 busy。
class SessionStateMachine {
  SessionState _state = SessionState.idle;
  SessionRole _role = SessionRole.none;
  String? _sessionId;
  String? _peerId;

  SessionState get state => _state;

  SessionRole get role => _role;

  String? get sessionId => _sessionId;

  String? get peerId => _peerId;

  bool get isBusy => _state.isBusy;

  /// 主叫开始拨号。
  bool beginOutgoing({
    required String sessionId,
    required String peerId,
  }) =>
      _begin(SessionRole.controller, SessionState.dialing, sessionId, peerId);

  /// 被叫收到 offer，进入等待用户授权。
  bool beginIncoming({
    required String sessionId,
    required String peerId,
  }) =>
      _begin(SessionRole.controlee, SessionState.ringing, sessionId, peerId);

  /// SDP 交换开始。
  ///
  /// 主叫在收到 answer 时调用；被叫在用户点「允许」、开始 startCall 时调用。
  bool markNegotiating() {
    if (_state != SessionState.dialing && _state != SessionState.ringing) {
      return false;
    }
    _state = SessionState.negotiating;
    return true;
  }

  /// DataChannel 打开，控制通道可用。
  ///
  /// 允许 dialing 直接进入 active：DataChannel 的 open 事件与 SDP 处理
  /// 可能发生事件循环交错，不能因此把一次成功建链判成非法。
  bool markActive() {
    if (_state == SessionState.active) return true;
    if (_state != SessionState.negotiating && _state != SessionState.dialing) {
      return false;
    }
    _state = SessionState.active;
    return true;
  }

  /// 开始关闭。只有非 idle、非 closing 的状态可以进入 closing。
  bool beginClosing() {
    if (_state == SessionState.idle || _state == SessionState.closing) {
      return false;
    }
    _state = SessionState.closing;
    return true;
  }

  /// 资源释放完成，清空身份字段并回到 idle。
  bool finishClosing() {
    if (_state != SessionState.closing) return false;
    _state = SessionState.idle;
    _role = SessionRole.none;
    _sessionId = null;
    _peerId = null;
    return true;
  }

  bool _begin(
    SessionRole role,
    SessionState next,
    String sessionId,
    String peerId,
  ) {
    if (_state != SessionState.idle) return false;
    if (sessionId.isEmpty || peerId.isEmpty) return false;
    _role = role;
    _sessionId = sessionId;
    _peerId = peerId;
    _state = next;
    return true;
  }
}
