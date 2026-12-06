import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_control_app/services/signaling/lan_signaling_transport.dart';
import 'package:remote_control_app/services/signaling/signaling_transport.dart';

/// 局域网 transport 的双端联调测试。
///
/// 用 `127.0.0.1` 手动指定端点，绕过 mDNS（单元测试里没有平台插件）。
/// 重点验证：
/// - `__hello` / `__welcome` 握手；
/// - 服务端用 `__hello` 里的真实 id 映射 socket，而不是调用方传入的占位 id；
/// - 信封外层的 `type` 在交付给 `SignalingService` 前被合回 payload。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('握手后双向收发，type 保留在 payload 里', () async {
    final a = LanSignalingTransport();
    final b = LanSignalingTransport();

    final bOffer = Completer<(PeerRef, Map<String, dynamic>)>();
    final aAnswer = Completer<(PeerRef, Map<String, dynamic>)>();
    final aCandidate = Completer<(PeerRef, Map<String, dynamic>)>();

    addTearDown(() async {
      await a.stop();
      await b.stop();
    });

    expect(
      await a.start(
        localId: '111111',
        role: SignalingRole.controller,
        onMessage: (peer, data) {
          if (data['type'] == 'answer' && !aAnswer.isCompleted) {
            aAnswer.complete((peer, data));
          } else if (data['type'] == 'candidate' && !aCandidate.isCompleted) {
            aCandidate.complete((peer, data));
          }
        },
      ),
      isTrue,
    );

    expect(
      await b.start(
        localId: '222222',
        role: SignalingRole.controlee,
        onMessage: (peer, data) {
          if (data['type'] == 'offer' && !bOffer.isCompleted) {
            bOffer.complete((peer, data));
          }
        },
      ),
      isTrue,
    );

    final bPort = b.localPort;
    expect(bPort, isNotNull);

    // 模拟「手动 IP / 二维码」：id 只是占位，真实身份由握手确认。
    final placeholder = PeerRef(
      id: '127.0.0.1:$bPort',
      host: '127.0.0.1',
      port: bPort,
    );
    expect(await a.connect(placeholder), isTrue);
    expect(
      await a.send(placeholder, 'offer', {'sdp': 'fake-offer'}),
      isTrue,
    );

    final (offerPeer, offer) =
        await bOffer.future.timeout(const Duration(seconds: 5));
    // 服务端必须用 __hello 的 id，而不是占位 id。
    expect(offerPeer.id, '111111');
    expect(offer['type'], 'offer');
    expect(offer['sdp'], 'fake-offer');

    // 受控端按真实 id 回 answer，应该路由回控制端的 client socket。
    expect(
      await b.send(PeerRef(id: '111111'), 'answer', {'sdp': 'fake-answer'}),
      isTrue,
    );
    final (answerPeer, answer) =
        await aAnswer.future.timeout(const Duration(seconds: 5));
    expect(answerPeer.id, placeholder.id);
    expect(answer['type'], 'answer');
    expect(answer['sdp'], 'fake-answer');

    // candidate 走同一条连接。
    expect(
      await b.send(
        PeerRef(id: '111111'),
        'candidate',
        {'candidate': 'fake-candidate'},
      ),
      isTrue,
    );
    final (_, candidate) =
        await aCandidate.future.timeout(const Duration(seconds: 5));
    expect(candidate['type'], 'candidate');
    expect(candidate['candidate'], 'fake-candidate');
  });

  test('localEndpoint 返回真实监听端口', () async {
    final transport = LanSignalingTransport();
    addTearDown(transport.stop);

    expect(
      await transport.start(
        localId: '333333',
        role: SignalingRole.controller,
        onMessage: (_, __) {},
      ),
      isTrue,
    );

    final endpoint = await transport.localEndpoint();
    expect(endpoint, isNotNull);
    expect(endpoint!['port'], transport.localPort);
    expect(endpoint['serviceType'], '_anylink._tcp');
  });

  test('没有发现结果时 currentPeers 为空且不抛异常', () async {
    final transport = LanSignalingTransport();
    addTearDown(transport.stop);

    await transport.start(
      localId: '444444',
      role: SignalingRole.controller,
      onMessage: (_, __) {},
    );
    expect(transport.currentPeers, isEmpty);
    expect(transport.discoveredPeers, isA<Stream<List<PeerRef>>>());
  });
}
