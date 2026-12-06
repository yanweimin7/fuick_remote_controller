import 'package:flutter_test/flutter_test.dart';
import 'package:remote_control_app/domain/session/session_state.dart';

void main() {
  group('SessionStateMachine 初始状态', () {
    test('idle 且不占用', () {
      final machine = SessionStateMachine();
      expect(machine.state, SessionState.idle);
      expect(machine.role, SessionRole.none);
      expect(machine.sessionId, isNull);
      expect(machine.peerId, isNull);
      expect(machine.isBusy, isFalse);
    });
  });

  group('SessionStateMachine 开始会话', () {
    test('主叫 idle → dialing', () {
      final machine = SessionStateMachine();
      expect(
        machine.beginOutgoing(sessionId: 's1', peerId: 'peer1'),
        isTrue,
      );
      expect(machine.state, SessionState.dialing);
      expect(machine.role, SessionRole.controller);
      expect(machine.sessionId, 's1');
      expect(machine.peerId, 'peer1');
      expect(machine.isBusy, isTrue);
    });

    test('被叫 idle → ringing', () {
      final machine = SessionStateMachine();
      expect(
        machine.beginIncoming(sessionId: 's2', peerId: 'peer2'),
        isTrue,
      );
      expect(machine.state, SessionState.ringing);
      expect(machine.role, SessionRole.controlee);
      expect(machine.isBusy, isTrue);
    });

    test('非 idle 时拒绝第二条会话', () {
      final machine = SessionStateMachine()
        ..beginOutgoing(sessionId: 's1', peerId: 'peer1');

      expect(
        machine.beginOutgoing(sessionId: 's2', peerId: 'peer2'),
        isFalse,
      );
      expect(
        machine.beginIncoming(sessionId: 's3', peerId: 'peer3'),
        isFalse,
      );
      expect(machine.sessionId, 's1');
      expect(machine.role, SessionRole.controller);
    });

    test('空 sessionId / peerId 拒绝迁移', () {
      final machine = SessionStateMachine();
      expect(
        machine.beginOutgoing(sessionId: '', peerId: 'peer1'),
        isFalse,
      );
      expect(
        machine.beginOutgoing(sessionId: 's1', peerId: ''),
        isFalse,
      );
      expect(machine.state, SessionState.idle);
    });
  });

  group('SessionStateMachine 协商与激活', () {
    test('主叫 dialing → negotiating → active', () {
      final machine = SessionStateMachine()
        ..beginOutgoing(sessionId: 's1', peerId: 'peer1');

      expect(machine.markNegotiating(), isTrue);
      expect(machine.state, SessionState.negotiating);
      expect(machine.markActive(), isTrue);
      expect(machine.state, SessionState.active);
      expect(machine.isBusy, isTrue);
    });

    test('被叫 ringing → negotiating → active', () {
      final machine = SessionStateMachine()
        ..beginIncoming(sessionId: 's2', peerId: 'peer2');

      expect(machine.markNegotiating(), isTrue);
      expect(machine.state, SessionState.negotiating);
      expect(machine.markActive(), isTrue);
      expect(machine.state, SessionState.active);
    });

    test('DataChannel 抢在标记协商前打开时允许 dialing → active', () {
      final machine = SessionStateMachine()
        ..beginOutgoing(sessionId: 's1', peerId: 'peer1');

      expect(machine.markActive(), isTrue);
      expect(machine.state, SessionState.active);
    });

    test('active 重复标记是幂等的', () {
      final machine = SessionStateMachine()
        ..beginOutgoing(sessionId: 's1', peerId: 'peer1')
        ..markNegotiating()
        ..markActive();

      expect(machine.markActive(), isTrue);
      expect(machine.state, SessionState.active);
    });

    test('非法阶段不能协商或激活', () {
      final machine = SessionStateMachine();
      expect(machine.markNegotiating(), isFalse);
      expect(machine.markActive(), isFalse);

      machine.beginIncoming(sessionId: 's2', peerId: 'peer2');
      // 被叫未点允许前不能直接 active
      expect(machine.markActive(), isFalse);
      expect(machine.state, SessionState.ringing);
    });
  });

  group('SessionStateMachine 结束会话', () {
    test('各阶段都能进入 closing，完成后回到 idle', () {
      for (final begin in [
        (SessionStateMachine m) =>
            m.beginOutgoing(sessionId: 's1', peerId: 'peer1'),
        (SessionStateMachine m) =>
            m.beginIncoming(sessionId: 's2', peerId: 'peer2'),
        (SessionStateMachine m) {
          if (!m.beginOutgoing(sessionId: 's3', peerId: 'peer3')) {
            return false;
          }
          return m.markNegotiating();
        },
        (SessionStateMachine m) {
          if (!m.beginIncoming(sessionId: 's4', peerId: 'peer4')) {
            return false;
          }
          if (!m.markNegotiating()) return false;
          return m.markActive();
        },
      ]) {
        final machine = SessionStateMachine();
        expect(begin(machine), isTrue);

        expect(machine.beginClosing(), isTrue);
        expect(machine.state, SessionState.closing);
        expect(machine.isBusy, isTrue);

        // closing 期间身份字段仍可用于通知对端
        expect(machine.sessionId, isNotNull);
        expect(machine.peerId, isNotNull);

        expect(machine.finishClosing(), isTrue);
        expect(machine.state, SessionState.idle);
        expect(machine.role, SessionRole.none);
        expect(machine.sessionId, isNull);
        expect(machine.peerId, isNull);
        expect(machine.isBusy, isFalse);
      }
    });

    test('idle 结束返回 false，不产生 closing', () {
      final machine = SessionStateMachine();
      expect(machine.beginClosing(), isFalse);
      expect(machine.state, SessionState.idle);
    });

    test('closing 期间再次 beginClosing 返回 false', () {
      final machine = SessionStateMachine()
        ..beginOutgoing(sessionId: 's1', peerId: 'peer1')
        ..beginClosing();

      expect(machine.beginClosing(), isFalse);
      expect(machine.state, SessionState.closing);
    });

    test('未进入 closing 不能 finish', () {
      final machine = SessionStateMachine()
        ..beginOutgoing(sessionId: 's1', peerId: 'peer1');
      expect(machine.finishClosing(), isFalse);
      expect(machine.state, SessionState.dialing);
      expect(machine.sessionId, 's1');
    });

    test('closing 期间不能开新会话', () {
      final machine = SessionStateMachine()
        ..beginIncoming(sessionId: 's1', peerId: 'peer1')
        ..beginClosing();

      expect(
        machine.beginOutgoing(sessionId: 's2', peerId: 'peer2'),
        isFalse,
      );
      expect(machine.sessionId, 's1');
    });
  });

  group('SessionEndReason', () {
    test('只有本地主动结束和超时需要通知对端', () {
      const notify = {
        SessionEndReason.localStop,
        SessionEndReason.timeout,
      };

      for (final reason in SessionEndReason.values) {
        expect(
          reason.notifyPeer,
          notify.contains(reason),
          reason: reason.wireName,
        );
      }
    });

    test('wireName 稳定且唯一', () {
      final names = SessionEndReason.values.map((e) => e.wireName).toSet();
      expect(names.length, SessionEndReason.values.length);
      expect(SessionEndReason.localStop.wireName, 'local_stop');
      expect(SessionEndReason.remoteCancel.wireName, 'remote_cancel');
    });
  });
}
