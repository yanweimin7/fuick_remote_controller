import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';

import '../config/signaling_config.dart';
import 'lan_discovery.dart';
import 'signaling_transport.dart';

/// 局域网信令传输：mDNS 发现 + 受控端内嵌 WebSocket 服务。
///
/// 拓扑：
/// - 每台设备都启动 `HttpServer` 并广播 `_anylink._tcp`（既能被控也能控制）；
/// - 控制端通过 mDNS 拿到 `host/port` 后直连 `ws://host:port/signal`；
/// - WebSocket 只承载 SDP/候选，媒体仍然走 WebRTC P2P。
///
/// 当前阶段（M1）消息是明文 JSON；M2 会在这层之上加 Ed25519 身份握手和
/// ChaCha20-Poly1305 加密。协议格式故意做成 `{type, data}` 信封，便于后续
/// 在 data 外面套 `box` 而不影响 [SignalingService]。
class LanSignalingTransport implements SignalingTransport {
  static const String wsPath = '/signal';

  final LanDiscovery _discovery = LanDiscovery();

  HttpServer? _server;
  String? _localId;
  String? _localName;
  SignalingMessageHandler? _onMessage;
  SignalingDisconnectedHandler? _onDisconnected;

  /// 服务端侧：对端 id → 已建立的 WebSocket。
  final Map<String, WebSocket> _serverSockets = {};

  /// 还没完成 `__hello` 的服务端连接。
  final Set<WebSocket> _pendingSockets = {};

  /// 控制端侧：到受控端的唯一 WebSocket。
  WebSocket? _clientSocket;
  String? _clientPeerId;
  StreamSubscription<dynamic>? _clientSub;
  Completer<bool>? _clientReady;

  final StreamController<List<PeerRef>> _peersController =
      StreamController<List<PeerRef>>.broadcast();
  StreamSubscription<List<PeerRef>>? _discoverySub;
  List<PeerRef> _latestPeers = const [];

  @override
  String get name => 'lan';

  @override
  Stream<List<PeerRef>> get discoveredPeers => _peersController.stream;

  @override
  List<PeerRef> get currentPeers => _latestPeers;

  List<PeerRef> get latestPeers => _latestPeers;

  int? get localPort => _server?.port;

  @override
  Future<bool> start({
    required String localId,
    required SignalingRole role,
    required SignalingMessageHandler onMessage,
    SignalingDisconnectedHandler? onDisconnected,
  }) async {
    if (_server != null) return true;

    _localId = localId;
    _onMessage = onMessage;
    _onDisconnected = onDisconnected;
    _localName = await _resolveDeviceName();

    final server = await _bindServer();
    if (server == null) return false;
    _server = server;

    server.listen(_handleHttpRequest, onError: (Object e) {
      debugPrint('LanSignalingTransport: server 异常: $e');
    });

    // mDNS 失败不阻断手动 IP 连接：服务端已经起来了。
    final discoveryOk = await _discovery.start(
      selfId: localId,
      name: _localName ?? 'AnyLink',
      port: server.port,
      platform: Platform.operatingSystem,
      capabilities: Platform.isAndroid
          ? const ['screen', 'camera', 'input', 'clipboard']
          : const ['screen', 'camera'],
      pairingAvailable: true,
    );

    _discoverySub = _discovery.peers.listen((peers) {
      _latestPeers = peers;
      if (!_peersController.isClosed) _peersController.add(peers);
    });
    // 订阅前可能已经发现过设备，补一次快照，避免首页要等下一次广播。
    _latestPeers = _discovery.currentPeers;
    if (_latestPeers.isNotEmpty && !_peersController.isClosed) {
      _peersController.add(_latestPeers);
    }

    debugPrint('LanSignalingTransport: 已启动 role=${role.name} '
        'port=${server.port} discovery=$discoveryOk');
    return true;
  }

  Future<HttpServer?> _bindServer() async {
    final preferred = SignalingConfig.lanPort;
    try {
      return await HttpServer.bind(InternetAddress.anyIPv4, preferred);
    } catch (e) {
      debugPrint('LanSignalingTransport: 端口 $preferred 不可用 ($e)，改用随机端口');
    }
    try {
      return await HttpServer.bind(InternetAddress.anyIPv4, 0);
    } catch (e) {
      debugPrint('LanSignalingTransport: 绑定随机端口失败: $e');
      return null;
    }
  }

  Future<void> _handleHttpRequest(HttpRequest request) async {
    if (request.uri.path != wsPath ||
        !WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    try {
      final socket = await WebSocketTransformer.upgrade(request);
      _pendingSockets.add(socket);
      socket.listen(
        (raw) => _onServerData(socket, raw),
        onDone: () => _onServerDone(socket),
        onError: (Object e) {
          debugPrint('LanSignalingTransport: 服务端连接异常: $e');
        },
        cancelOnError: true,
      );
    } catch (e) {
      debugPrint('LanSignalingTransport: WebSocket upgrade 失败: $e');
    }
  }

  void _onServerData(WebSocket socket, dynamic raw) {
    final frame = _decodeFrame(raw);
    if (frame == null) return;
    final type = frame.$1;
    final data = frame.$2;

    if (type == '__hello') {
      final id = data['id'];
      if (id is! String || id.isEmpty) {
        unawaited(socket.close(WebSocketStatus.policyViolation, 'no id'));
        return;
      }
      _pendingSockets.remove(socket);
      _serverSockets[id] = socket;
      _sendFrame(socket, '__welcome', {
        'id': _localId,
        'name': _localName,
        'platform': Platform.operatingSystem,
      });
      debugPrint('LanSignalingTransport: 控制端已接入 id=$id');
      return;
    }

    if (type.startsWith('__')) return;

    final peerId = _peerIdForSocket(socket);
    if (peerId == null) return;
    _deliver(_peerRefFor(peerId), type, data);
  }

  void _onServerDone(WebSocket socket) {
    _pendingSockets.remove(socket);
    String? closedId;
    _serverSockets.removeWhere((id, ws) {
      if (!identical(ws, socket)) return false;
      closedId = id;
      return true;
    });
    if (closedId == null) return;
    debugPrint('LanSignalingTransport: 控制端断开 id=$closedId');
    _onDisconnected?.call(PeerRef(id: closedId!));
  }

  String? _peerIdForSocket(WebSocket socket) {
    for (final entry in _serverSockets.entries) {
      if (identical(entry.value, socket)) return entry.key;
    }
    return null;
  }

  PeerRef _peerRefFor(String id) {
    for (final peer in _latestPeers) {
      if (peer.id == id) return peer;
    }
    // 没发现过该设备（例如它没广播）时，仅保留 id；回包仍然走 socket map。
    return PeerRef(id: id);
  }

  @override
  Future<bool> connect(PeerRef peer) async {
    if (!peer.hasEndpoint) {
      debugPrint('LanSignalingTransport: connect(${peer.id}) 缺少 host/port');
      return false;
    }

    if (_clientSocket != null &&
        _clientPeerId == peer.id &&
        _clientSocket!.readyState == WebSocket.open) {
      return true;
    }

    await _closeClient();

    final host = peer.host!;
    final port = peer.port!;
    final uri = Uri(scheme: 'ws', host: host, port: port, path: wsPath);

    try {
      final socket = await WebSocket.connect(uri.toString())
          .timeout(const Duration(seconds: 5));
      _clientSocket = socket;
      _clientPeerId = peer.id;

      final ready = Completer<bool>();
      _clientReady = ready;

      _clientSub = socket.listen(
        (raw) => _onClientData(peer, raw),
        onDone: _onClientDone,
        onError: (Object e) {
          debugPrint('LanSignalingTransport: 客户端连接异常: $e');
          _finishClientReady(false);
        },
        cancelOnError: true,
      );

      _sendFrame(socket, '__hello', {
        'id': _localId,
        'name': _localName,
        'platform': Platform.operatingSystem,
      });

      final ok = await ready.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => false,
      );
      if (!ok) await _closeClient();
      return ok;
    } catch (e) {
      debugPrint('LanSignalingTransport: 连接 $uri 失败: $e');
      await _closeClient();
      return false;
    }
  }

  void _onClientData(PeerRef peer, dynamic raw) {
    final frame = _decodeFrame(raw);
    if (frame == null) return;
    final type = frame.$1;
    final data = frame.$2;

    if (type == '__welcome') {
      final name = data['name'];
      if (name is String && name.isNotEmpty && name != peer.name) {
        _rememberPeerName(peer.id, name);
      }
      _finishClientReady(true);
      return;
    }
    if (type.startsWith('__')) return;

    _deliver(peer, type, data);
  }

  void _finishClientReady(bool ok) {
    final ready = _clientReady;
    if (ready == null || ready.isCompleted) return;
    _clientReady = null;
    ready.complete(ok);
  }

  void _onClientDone() {
    final peerId = _clientPeerId;
    _clientSocket = null;
    _clientPeerId = null;
    _clientSub = null;
    _finishClientReady(false);
    if (peerId == null) return;
    debugPrint('LanSignalingTransport: 与 $peerId 的连接断开');
    _onDisconnected?.call(PeerRef(id: peerId));
  }

  void _rememberPeerName(String id, String name) {
    _latestPeers = [
      for (final peer in _latestPeers)
        if (peer.id == id) peer.copyWith(name: name) else peer,
    ];
    if (!_peersController.isClosed) _peersController.add(_latestPeers);
  }

  @override
  Future<bool> send(
    PeerRef peer,
    String type,
    Map<String, dynamic> data,
  ) async {
    final client = _clientSocket;
    if (client != null &&
        _clientPeerId == peer.id &&
        client.readyState == WebSocket.open) {
      _sendFrame(client, type, data);
      return true;
    }

    final server = _serverSockets[peer.id];
    if (server != null && server.readyState == WebSocket.open) {
      _sendFrame(server, type, data);
      return true;
    }

    debugPrint('LanSignalingTransport: send($type) 无可用连接 peer=${peer.id}');
    return false;
  }

  /// 是否已经和 [peer] 建立了任意方向的 LAN 连接。
  ///
  /// 用于 hybrid 路由：手动 IP 场景下受控端回包时 peer 只有真实 id、
  /// 没有 host/port，不能因此误判成 MQTT 对端。
  bool hasConnection(PeerRef peer) {
    final client = _clientSocket;
    if (client != null &&
        _clientPeerId == peer.id &&
        client.readyState == WebSocket.open) {
      return true;
    }
    final server = _serverSockets[peer.id];
    return server != null && server.readyState == WebSocket.open;
  }

  void _sendFrame(WebSocket socket, String type, Map<String, dynamic> data) {
    try {
      socket.add(jsonEncode({'type': type, 'data': data}));
    } catch (e) {
      debugPrint('LanSignalingTransport: 发送 $type 失败: $e');
    }
  }

  /// 把信封外层的 type 合回 payload。
  ///
  /// `SignalingService` 与 MQTT 路径都从 `data['type']` 读消息类型；
  /// WebSocket 信封把 type 放在外层只是为了路由，交付前必须还原。
  void _deliver(PeerRef peer, String type, Map<String, dynamic> data) {
    _onMessage?.call(peer, {...data, 'type': type});
  }

  (String, Map<String, dynamic>)? _decodeFrame(dynamic raw) {
    if (raw is! String) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final type = decoded['type'];
      final data = decoded['data'];
      if (type is! String || type.isEmpty) return null;
      return (
        type,
        data is Map ? Map<String, dynamic>.from(data) : <String, dynamic>{},
      );
    } catch (e) {
      debugPrint('LanSignalingTransport: 解析消息失败: $e');
      return null;
    }
  }

  Future<void> _closeClient() async {
    final socket = _clientSocket;
    final peerId = _clientPeerId;
    _clientSocket = null;
    _clientPeerId = null;
    await _clientSub?.cancel();
    _clientSub = null;
    _finishClientReady(false);

    if (socket != null) {
      try {
        await socket.close();
      } catch (_) {}
    }
    if (peerId != null) {
      debugPrint('LanSignalingTransport: 主动断开 $peerId');
    }
  }

  @override
  Future<Map<String, dynamic>?> localEndpoint() async {
    final port = _server?.port;
    if (port == null) return null;
    return {
      'ip': await _localIpv4(),
      'port': port,
      'serviceType': '_anylink._tcp',
    };
  }

  Future<String?> _localIpv4() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      String? fallback;
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          fallback ??= addr.address;
          if (iface.name.startsWith('wlan') ||
              iface.name.startsWith('en') ||
              iface.name.startsWith('eth')) {
            return addr.address;
          }
        }
      }
      return fallback;
    } catch (e) {
      debugPrint('LanSignalingTransport: 读取本机 IP 失败: $e');
      return null;
    }
  }

  Future<String?> _resolveDeviceName() async {
    try {
      final info = DeviceInfoPlugin();
      if (Platform.isAndroid) return (await info.androidInfo).model;
      if (Platform.isIOS) return (await info.iosInfo).name;
    } catch (e) {
      debugPrint('LanSignalingTransport: 读取设备名失败: $e');
    }
    try {
      return Platform.localHostname;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> stop() async {
    await _closeClient();

    for (final socket in [..._serverSockets.values, ..._pendingSockets]) {
      try {
        await socket.close();
      } catch (_) {}
    }
    _serverSockets.clear();
    _pendingSockets.clear();

    await _discoverySub?.cancel();
    _discoverySub = null;
    await _discovery.stop();

    await _server?.close(force: true);
    _server = null;

    _localId = null;
    _localName = null;
    _onMessage = null;
    _onDisconnected = null;
    _latestPeers = const [];
    if (!_peersController.isClosed) await _peersController.close();
  }
}
