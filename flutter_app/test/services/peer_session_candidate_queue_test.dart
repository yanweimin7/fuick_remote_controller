import 'package:flutter_test/flutter_test.dart';
import 'package:remote_control_app/services/peer/peer_session.dart';

/// 候选队列的回归测试。
///
/// 关键场景：被控端在授权弹框期间就会收到主叫候选，此时还没有
/// PeerConnection（_pc == null），候选只能排队。用户点「允许」后
/// startCall() → start() → close() 会重建 PC；如果 close() 无条件清空
/// 队列，answer 发出后没有任何候选可加，建链会随机失败。
void main() {
  Map<String, dynamic> candidate(int index) => {
        'type': 'candidate',
        'candidate': {
          'candidate': 'candidate:$index 1 udp 1 127.0.0.1 5000 typ host',
          'sdpMid': '0',
          'sdpMLineIndex': 0,
        },
      };

  test('PC 未就绪时候选进入队列', () async {
    final session = PeerSession();
    expect(session.pendingCandidateCount, 0);

    await session.handleSignal(candidate(1));
    await session.handleSignal(candidate(2));

    expect(session.pendingCandidateCount, 2);
  });

  test('prepareForSession 清掉上一轮残留候选', () async {
    final session = PeerSession();
    await session.handleSignal(candidate(1));
    expect(session.pendingCandidateCount, 1);

    session.prepareForSession();
    expect(session.pendingCandidateCount, 0);

    // 新会话的早期候选仍然可以入队
    await session.handleSignal(candidate(2));
    expect(session.pendingCandidateCount, 1);
  });

  test('start 重建 PC 时保留本轮候选（close clearCandidates=false）', () async {
    final session = PeerSession()..prepareForSession();
    await session.handleSignal(candidate(1));

    // start() 内部以 clearCandidates: false 调用 close()
    await session.close(clearCandidates: false);

    expect(session.pendingCandidateCount, 1);
  });

  test('真正结束会话时 clearCandidates 默认清空队列', () async {
    final session = PeerSession()..prepareForSession();
    await session.handleSignal(candidate(1));

    await session.close();

    expect(session.pendingCandidateCount, 0);
  });

  test('非候选信令在 PC 未就绪时被丢弃且不抛异常', () async {
    final session = PeerSession();

    await session.handleSignal({'type': 'answer', 'sdp': 'v=0'});
    await session.handleSignal({'type': 'offer', 'sdp': 'v=0'});

    expect(session.pendingCandidateCount, 0);
  });
}
