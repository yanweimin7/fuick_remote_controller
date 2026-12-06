import 'package:flutter_test/flutter_test.dart';
import 'package:remote_control_app/domain/session/session_state.dart';
import 'package:remote_control_app/services/session/remote_session.dart';

/// RemoteSession 协调层测试。
///
/// 状态迁移本身由 SessionStateMachine 的单测覆盖；这里只验证协调层独有的
/// 行为：拨号超时、end() 幂等、active 后取消超时、终止回调只跑一次。
void main() {
  late RemoteSession session;
  late int handlerCalls;
  late List<SessionTermination> terminations;

  setUp(() {
    session = RemoteSession();
    session.dialTimeout = const Duration(milliseconds: 40);
    handlerCalls = 0;
    terminations = [];
    session.setTerminationHandler((termination) async {
      handlerCalls++;
      terminations.add(termination);
      // 模拟真实清理耗时，确保并发 end() 落在同一轮终止流程内
      await Future<void>.delayed(const Duration(milliseconds: 5));
    });
  });

  tearDown(() async {
    await session.end(SessionEndReason.localStop);
    session.dialTimeout = RemoteSession.defaultDialTimeout;
  });

  test('拨号超时自动结束会话并通知一次', () async {
    final id = session.beginOutgoing(peerId: 'peer1', sessionId: 's1');
    expect(id, 's1');
    expect(session.state, SessionState.dialing);
    expect(session.isBusy, isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(session.state, SessionState.idle);
    expect(session.isBusy, isFalse);
    expect(session.sessionId, isNull);
    expect(handlerCalls, 1);
    expect(terminations.single.reason, SessionEndReason.timeout);
    expect(terminations.single.role, SessionRole.controller);
    expect(terminations.single.sessionId, 's1');
  });

  test('并发 end() 复用同一轮终止，回调只执行一次', () async {
    session.beginOutgoing(peerId: 'peer1', sessionId: 's1');

    final first = session.end(SessionEndReason.localStop);
    final second = session.end(SessionEndReason.remoteCancel);

    expect(await first, isTrue);
    expect(await second, isTrue);
    expect(session.state, SessionState.idle);
    expect(handlerCalls, 1);
    expect(terminations.single.reason, SessionEndReason.localStop);
  });

  test('idle 时 end() 返回 false 且不触发回调', () async {
    expect(await session.end(SessionEndReason.localStop), isFalse);
    expect(handlerCalls, 0);
    expect(session.state, SessionState.idle);
  });

  test('markActive 后拨号超时不再生效', () async {
    session.beginOutgoing(peerId: 'peer1', sessionId: 's1');
    expect(session.markActive(), isTrue);
    expect(session.state, SessionState.active);

    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(session.state, SessionState.active);
    expect(handlerCalls, 0);

    expect(await session.end(SessionEndReason.localStop), isTrue);
    expect(terminations.single.reason, SessionEndReason.localStop);
  });

  test('closing 期间拒绝新会话', () async {
    session.beginOutgoing(peerId: 'peer1', sessionId: 's1');

    // 不 await：让状态停在 closing，验证新会话被挡回。
    final ending = session.end(SessionEndReason.localStop);
    expect(session.state, SessionState.closing);
    expect(
      session.beginOutgoing(peerId: 'peer2', sessionId: 's2'),
      isNull,
    );
    expect(
      session.beginIncoming(peerId: 'peer3', sessionId: 's3'),
      isNull,
    );

    await ending;
    expect(session.state, SessionState.idle);
  });
}
