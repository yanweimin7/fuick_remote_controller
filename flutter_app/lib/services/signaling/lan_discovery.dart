import 'dart:async';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';

import 'signaling_transport.dart';

/// 局域网 mDNS 发现 / 广播。
///
/// 服务类型固定 `_anylink._tcp`，TXT 记录：
/// `v/id/name/platform/fp/port/caps/pair`。
///
/// 设计约束：
/// - 只做发现，不碰信令；发现到的 endpoint 交给 LanSignalingTransport。
/// - 失败不抛异常：企业 Wi-Fi 的 AP isolation、iOS 本地网络权限被拒都会让
///   mDNS 静默失败，此时仍要保留「手动 IP」入口。
class LanDiscovery {
  LanDiscovery({this.serviceType = '_anylink._tcp'});

  final String serviceType;

  BonsoirBroadcast? _broadcast;
  BonsoirDiscovery? _discovery;
  StreamSubscription<BonsoirDiscoveryEvent>? _discoverySub;

  final Map<String, PeerRef> _peers = {};
  final Map<String, String> _idByServiceName = {};
  final StreamController<List<PeerRef>> _peersController =
      StreamController<List<PeerRef>>.broadcast();

  String? _selfId;

  Stream<List<PeerRef>> get peers => _peersController.stream;

  List<PeerRef> get currentPeers => List.unmodifiable(_peers.values);

  /// 启动广播 + 浏览。两者独立：广播失败不影响浏览，反之亦然。
  ///
  /// 返回是否至少有一项启动成功。
  Future<bool> start({
    required String selfId,
    required String name,
    required int port,
    String? platform,
    String? fingerprint,
    List<String> capabilities = const ['screen', 'input'],
    bool pairingAvailable = true,
  }) async {
    _selfId = selfId;

    final advertiseOk = await _startAdvertise(
      name: name,
      port: port,
      platform: platform,
      fingerprint: fingerprint,
      capabilities: capabilities,
      pairingAvailable: pairingAvailable,
    );
    final browseOk = await _startBrowse();

    debugPrint('LanDiscovery: advertise=$advertiseOk browse=$browseOk '
        'port=$port id=$selfId');
    return advertiseOk || browseOk;
  }

  Future<bool> _startAdvertise({
    required String name,
    required int port,
    String? platform,
    String? fingerprint,
    required List<String> capabilities,
    required bool pairingAvailable,
  }) async {
    try {
      final service = BonsoirService(
        name: name,
        type: serviceType,
        port: port,
        attributes: {
          'v': '1',
          'id': _selfId ?? '',
          'name': name,
          'port': '$port',
          if (platform != null) 'platform': platform,
          if (fingerprint != null) 'fp': fingerprint,
          'caps': capabilities.join(','),
          'pair': pairingAvailable ? '0' : '1',
        },
      );

      final broadcast = BonsoirBroadcast(service: service);
      await broadcast.initialize();
      _broadcast = broadcast;
      await broadcast.start();
      return true;
    } catch (e) {
      debugPrint('LanDiscovery: 广播失败: $e');
      return false;
    }
  }

  Future<bool> _startBrowse() async {
    try {
      final discovery = BonsoirDiscovery(type: serviceType);
      await discovery.initialize();
      _discovery = discovery;

      _discoverySub = discovery.eventStream?.listen(
        _onDiscoveryEvent,
        onError: (Object e) {
          debugPrint('LanDiscovery: 浏览流异常: $e');
        },
      );

      await discovery.start();
      return true;
    } catch (e) {
      debugPrint('LanDiscovery: 浏览失败: $e');
      return false;
    }
  }

  Future<void> _onDiscoveryEvent(BonsoirDiscoveryEvent event) async {
    switch (event) {
      case BonsoirDiscoveryServiceFoundEvent():
        // Android/iOS 的 found 事件通常不带地址，需要显式 resolve。
        try {
          await _discovery?.serviceResolver.resolveService(event.service);
        } catch (e) {
          debugPrint('LanDiscovery: resolve 失败 ${event.service.name}: $e');
        }
        // 有些平台 found 时已经带 hostAddresses，直接收下。
        _upsert(event.service);
      case BonsoirDiscoveryServiceResolvedEvent():
      case BonsoirDiscoveryServiceUpdatedEvent():
        _upsert(event.service!);
      case BonsoirDiscoveryServiceLostEvent():
        _remove(event.service);
      case BonsoirDiscoveryStartedEvent():
      case BonsoirDiscoveryStoppedEvent():
      case BonsoirDiscoveryServiceResolveFailedEvent():
      case BonsoirDiscoveryUnknownEvent():
        break;
    }
  }

  void _upsert(BonsoirService service) {
    final peer = _toPeer(service);
    if (peer == null) return;

    _idByServiceName[service.name] = peer.id;
    final previous = _peers[peer.id];
    if (previous != null && previous.toString() == peer.toString()) return;

    _peers[peer.id] = peer;
    _emit();
  }

  void _remove(BonsoirService service) {
    final id = service.attributes['id'] ?? _idByServiceName.remove(service.name);
    _idByServiceName.remove(service.name);
    if (id == null || _peers.remove(id) == null) return;
    _emit();
  }

  PeerRef? _toPeer(BonsoirService service) {
    final attrs = service.attributes;
    final id = attrs['id'];
    if (id == null || id.isEmpty || id == _selfId) return null;

    final host = _pickHost(service);
    // SRV 的 port 是权威值；个别平台 resolve 后仍为 0，回退 TXT。
    final port = service.port > 0
        ? service.port
        : int.tryParse(attrs['port'] ?? '') ?? 0;
    if (host == null || host.isEmpty || port <= 0) return null;

    final caps = (attrs['caps'] ?? '')
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);

    return PeerRef(
      id: id,
      name: attrs['name'] ?? service.name,
      host: host,
      port: port,
      platform: attrs['platform'],
      fingerprint: attrs['fp'],
      capabilities: caps,
    );
  }

  /// 从解析结果里挑一个最适合建 WebSocket 的地址。
  ///
  /// 优先 IPv4：Dart 的 `WebSocket.connect` 对 IPv6 link-local（`fe80::…%en0`）
  /// 支持不好，而 Android 的 NSD 常常把 IPv6 排在前面。
  /// 完全没有 IP 时回退 SRV 的 `.local` 主机名（iOS/macOS 能解析）。
  String? _pickHost(BonsoirService service) {
    String? ipv6;
    String? name;
    for (final raw in service.hostAddresses) {
      final addr = raw.trim();
      if (addr.isEmpty) continue;
      final bare = addr.startsWith('[') && addr.endsWith(']')
          ? addr.substring(1, addr.length - 1)
          : addr;
      final parsed = InternetAddress.tryParse(bare);
      if (parsed == null) {
        // 平台直接给了主机名
        name ??= bare;
        continue;
      }
      if (parsed.type == InternetAddressType.IPv4) return bare;
      // link-local 需要 zone id，跨设备不可用，跳过
      if (bare.contains('%')) continue;
      ipv6 ??= bare;
    }
    if (ipv6 != null) return ipv6;
    if (name != null) return name;

    final hostname = service.hostname?.trim();
    if (hostname == null || hostname.isEmpty) return null;
    // RFC 6763 允许结尾带点，Dart 解析器更习惯不带
    return hostname.endsWith('.')
        ? hostname.substring(0, hostname.length - 1)
        : hostname;
  }

  void _emit() {
    final list = _peers.values.toList()
      ..sort((a, b) => (a.name ?? a.id).compareTo(b.name ?? b.id));
    if (!_peersController.isClosed) _peersController.add(list);
  }

  Future<void> stop() async {
    await _discoverySub?.cancel();
    _discoverySub = null;

    try {
      await _discovery?.stop();
    } catch (e) {
      debugPrint('LanDiscovery: 停止浏览失败: $e');
    }
    _discovery = null;

    try {
      await _broadcast?.stop();
    } catch (e) {
      debugPrint('LanDiscovery: 停止广播失败: $e');
    }
    _broadcast = null;

    _peers.clear();
    _idByServiceName.clear();
    await _peersController.close();
  }
}
