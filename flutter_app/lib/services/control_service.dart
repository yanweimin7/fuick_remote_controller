import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:fuickjs_flutter/core/service/base_fuick_service.dart';
import 'package:fuickjs_flutter/core/service/native_event_service.dart';
import 'package:fuickjs_flutter/core/service/native_services.dart';
import 'package:fuickjs_flutter/core/utils/extensions.dart';

import '../domain/geometry/pointer_mapper.dart';
import '../domain/geometry/screen_metrics.dart';
import '../domain/protocol/input_command.dart';
import '../domain/session/session_state.dart';
import 'session/remote_session.dart';
import 'webrtc_service.dart';

/// Control Service：控制指令的收发与注入。
///
/// 坐标约定：**控制端只发归一化坐标（0..1），受控端用自己的屏幕尺寸还原**
/// （见 [PointerMapper]）。这样旋转、分辨率变化、缩放显示都无需重新协商。
class ControlService extends BaseFuickService {
  static final ControlService _instance = ControlService._internal();

  factory ControlService() => _instance;

  @override
  String get name => 'Control';

  static const MethodChannel _channel = MethodChannel('accessibility_control');

  ScreenMetrics? _metrics;

  /// 最近一次收到的对端屏幕度量。
  ///
  /// DataChannel 打开瞬间就会收到 screen_info，而控制页是随后才 push 的，
  /// 事件不会重放。这里缓存一份，供页面挂载后主动拉取，否则 screenSize
  /// 恒为 0，点击会被坐标守卫直接丢弃（表现为「能看不能控」）。
  Map<String, dynamic>? _lastScreenInfo;

  ControlService._internal() {
    registerAsyncMethod('disconnect', (args) async => disconnect());

    // ---- 控制端：发送手势（归一化坐标）----
    registerAsyncMethod('sendClick', (args) async {
      return _send(ClickCommand(
        u: _unit(args['u']),
        v: _unit(args['v']),
      ));
    });

    registerAsyncMethod('sendSwipe', (args) async {
      return _send(SwipeCommand(
        u1: _unit(args['u1']),
        v1: _unit(args['v1']),
        u2: _unit(args['u2']),
        v2: _unit(args['v2']),
        duration: asIntOrNull(args['duration']) ?? 300,
      ));
    });

    registerAsyncMethod('sendLongPress', (args) async {
      return _send(LongPressCommand(
        u: _unit(args['u']),
        v: _unit(args['v']),
        duration: asIntOrNull(args['duration']) ?? 1000,
      ));
    });

    registerAsyncMethod('sendDragStart', (args) async {
      return _send(DragStartCommand(
        u: _unit(args['u']),
        v: _unit(args['v']),
      ));
    });

    registerAsyncMethod('sendDragMove', (args) async {
      return _send(DragMoveCommand(
        u: _unit(args['u']),
        v: _unit(args['v']),
      ));
    });

    registerAsyncMethod('sendDragEnd', (args) async {
      return _send(DragEndCommand(
        u: _unit(args['u']),
        v: _unit(args['v']),
      ));
    });

    registerAsyncMethod('sendPinch', (args) async {
      return _send(PinchCommand(
        u: _unit(args['u']),
        v: _unit(args['v']),
        startSpan: _unit(args['startSpan']),
        endSpan: _unit(args['endSpan']),
        duration: asIntOrNull(args['duration']) ?? 300,
      ));
    });

    // ---- 按键 / 文本 ----
    registerAsyncMethod(
        'sendBack', (args) async => _send(const KeyCommand('back')));
    registerAsyncMethod(
        'sendHome', (args) async => _send(const KeyCommand('home')));
    registerAsyncMethod(
        'sendRecent', (args) async => _send(const KeyCommand('recent')));

    registerAsyncMethod('sendText', (args) async {
      return _send(TextCommand('${args['text'] ?? ''}'));
    });

    // ---- 状态 ----
    registerAsyncMethod('isConnected', (args) async {
      return WebRTCService().isDataChannelOpen;
    });

    /// 控制页挂载后补拉一次对端屏幕度量，避免错过 DataChannel 打开时的事件。
    registerAsyncMethod('getScreenInfo', (args) async {
      return _lastScreenInfo;
    });

    /// 当前会话阶段，控制页挂载时用它识别「导航前就已经失败」的竞态。
    registerAsyncMethod('getSessionState', (args) async {
      return RemoteSession().state.wireName;
    });

    /// 系统设置里是否已启用（≠ 此刻可立即注入）
    registerAsyncMethod('isAccessibilityEnabled', (args) async {
      final enabled = await _channel.invokeMethod('isAccessibilityEnabled');
      return enabled == true;
    });

    /// 服务是否已连接、可立即注入。
    ///
    /// 与 isAccessibilityEnabled 分开：服务崩溃或刚启动未绑定时，配置仍是启用的，
    /// 此时「已启用」为 true 而「可注入」为 false。
    registerAsyncMethod('isAccessibilityReady', (args) async {
      final ready = await _channel.invokeMethod('isAccessibilityReady');
      return ready == true;
    });

    registerAsyncMethod('openAccessibilitySettings', (args) async {
      await _channel.invokeMethod('openAccessibilitySettings');
      return true;
    });

    // ---- 自动开启无障碍（Android：一次性无线调试配对授权）----

    registerAsyncMethod('isAutoEnableSupported', (args) async {
      return _invokeBoolSafe('isAutoEnableSupported');
    });

    registerAsyncMethod('isSecureSettingsGranted', (args) async {
      return _invokeBoolSafe('isSecureSettingsGranted');
    });

    registerAsyncMethod('isWirelessDebuggingEnabled', (args) async {
      return _invokeBoolSafe('isWirelessDebuggingEnabled');
    });

    registerAsyncMethod('tryEnableAccessibility', (args) async {
      return _invokeBoolSafe('tryEnableAccessibility');
    });

    registerAsyncMethod('openDeveloperSettings', (args) async {
      return _invokeBoolSafe('openDeveloperSettings');
    });

    /// 用无线调试的配对端口 + 6 位配对码完成一次性授权。
    /// 成功后会直接开启无障碍，返回 {success, granted, enabled, message}。
    registerAsyncMethod('pairAndGrantAccessibility', (args) async {
      try {
        final res = await _channel.invokeMethod<Map>(
          'pairAndGrantAccessibility',
          {
            'port': asIntOrNull(args['port']) ?? 0,
            'code': '${args['code'] ?? ''}',
          },
        );
        return res == null ? <String, dynamic>{} : Map<String, dynamic>.from(res);
      } on MissingPluginException {
        return {'success': false, 'message': '当前平台不支持' };
      } catch (e) {
        debugPrint('ControlService: 配对授权失败: $e');
        return {'success': false, 'message': '$e'};
      }
    });

    registerAsyncMethod('copyToClipboard', (args) async {
      final text = args['text'] as String?;
      if (text == null) return false;
      await Clipboard.setData(ClipboardData(text: text));
      return true;
    });

    /// 旋转 / 分辨率变化后由 UI 触发，把新的度量重新推给控制端
    registerAsyncMethod('refreshScreenInfo', (args) async {
      _metrics = null;
      await _sendScreenInfo();
      return true;
    });

    // DataChannel 一打开就把屏幕度量推给控制端，坐标换算依赖它
    WebRTCService().setOnDataChannelOpen(() {
      unawaited(_sendScreenInfo());
    });
  }

  void register() {
    NativeServiceManager().registerService(() => this);
  }

  /// 原生方法可能不存在（macOS/Windows），统一降级为 false，避免抛到 JS。
  Future<bool> _invokeBoolSafe(String method) async {
    try {
      final result = await _channel.invokeMethod(method);
      return result == true;
    } on MissingPluginException {
      return false;
    } catch (e) {
      debugPrint('ControlService: $method failed: $e');
      return false;
    }
  }

  double _unit(dynamic value) =>
      (value is num ? value.toDouble() : 0.0).clamp(0.0, 1.0);

  // ==================== 屏幕度量 ====================

  Future<ScreenMetrics> _ensureMetrics() async {
    final cached = _metrics;
    if (cached != null) return cached;

    try {
      final raw = await _channel.invokeMethod<Map>('getScreenMetrics');
      if (raw != null) {
        final metrics = ScreenMetrics.fromJson(raw);
        if (metrics.isValid) {
          _metrics = metrics;
          return metrics;
        }
      }
    } catch (e) {
      debugPrint('ControlService: 读取屏幕度量失败: $e');
    }

    // 兜底：无障碍服务未启动时仍需要一个尺寸做换算，用 Flutter 视图估算。
    // 这是估算值，服务就绪后会被真实值覆盖。
    final views = PlatformDispatcher.instance.views;
    final view = views.isEmpty ? null : views.first;
    final size = view?.physicalSize;
    return ScreenMetrics(
      width: size?.width.toInt() ?? 1080,
      height: size?.height.toInt() ?? 1920,
    );
  }

  Future<void> _sendScreenInfo() async {
    try {
      _metrics = null;
      final metrics = await _ensureMetrics();
      debugPrint('ControlService: 上报屏幕度量 $metrics');
      await WebRTCService().sendData(jsonEncode(metrics.toJson()));
    } catch (e) {
      debugPrint('ControlService: 上报屏幕度量失败: $e');
    }
  }

  // ==================== 受控端：执行指令 ====================

  Future<void> processCommand(Map<String, dynamic> command) async {
    final cmd = InputCommand.fromJson(command);
    if (cmd == null) {
      debugPrint('ControlService: 无法识别的指令 $command');
      return;
    }

    final mapper = PointerMapper(await _ensureMetrics());

    try {
      await _execute(cmd, mapper);
    } catch (e) {
      debugPrint('ControlService: 指令执行失败 ${cmd.action}: $e');
      _sendResponse({'action': cmd.action, 'success': false, 'error': '$e'});
      return;
    }

    _sendResponse({'action': cmd.action, 'success': true});
  }

  /// sealed class 保证穷尽：新增指令类型若忘了处理会直接编译报错
  Future<void> _execute(InputCommand cmd, PointerMapper mapper) async {
    switch (cmd) {
      case ClickCommand():
        final p = mapper.toPixel(cmd.u, cmd.v);
        await _injectClick(p.dx, p.dy);

      case SwipeCommand():
        final from = mapper.toPixel(cmd.u1, cmd.v1);
        final to = mapper.toPixel(cmd.u2, cmd.v2);
        await _injectSwipe(from.dx, from.dy, to.dx, to.dy, cmd.duration);

      case LongPressCommand():
        final p = mapper.toPixel(cmd.u, cmd.v);
        await _injectLongPress(p.dx, p.dy, cmd.duration);

      case DragStartCommand():
        final p = mapper.toPixel(cmd.u, cmd.v);
        await _injectDragStart(p.dx, p.dy);

      case DragMoveCommand():
        final p = mapper.toPixel(cmd.u, cmd.v);
        await _injectDragMove(p.dx, p.dy);

      case DragEndCommand():
        final p = mapper.toPixel(cmd.u, cmd.v);
        await _injectDragEnd(p.dx, p.dy);

      case PinchCommand():
        final center = mapper.toPixel(cmd.u, cmd.v);
        await _injectPinch(
          center.dx,
          center.dy,
          mapper.spanToPixel(cmd.startSpan),
          mapper.spanToPixel(cmd.endSpan),
          cmd.duration,
        );

      case KeyCommand():
        await _injectKey(cmd.key);

      case TextCommand():
        await _injectText(cmd.text);
    }
  }

  void _sendResponse(Map<String, dynamic> response) {
    final webrtc = WebRTCService();
    if (webrtc.isDataChannelOpen) {
      webrtc.sendControlData(response);
    }
  }

  // ==================== 控制端：发送 ====================

  Future<bool> disconnect() async {
    // 用户主动结束：统一走状态机，保证同时停采集、释放信令占用并通知对端。
    final ended = await RemoteSession().end(SessionEndReason.localStop);
    // 没有活动会话时仍做一次底层清理，处理异常路径遗留的 PeerConnection。
    if (!ended) await WebRTCService().stopCall();
    return true;
  }

  Future<bool> _send(InputCommand cmd) async {
    final webrtc = WebRTCService();
    if (!webrtc.isDataChannelOpen) return false;
    return webrtc.sendData(jsonEncode(cmd.toJson()));
  }

  // ==================== 控制端：接收 ====================

  void processResponse(Map<String, dynamic> response) {
    if (response['type'] == 'screen_info') {
      _lastScreenInfo = Map<String, dynamic>.from(response);
      debugPrint('ControlService: 收到对端屏幕度量 $response');
      controller
          ?.getService<NativeEventService>()
          ?.emit('screen_info', response);
      return;
    }

    if (response['action'] == 'webrtc_signal') {
      controller
          ?.getService<NativeEventService>()
          ?.emit('webrtc_remote_signal', response['params']);
      return;
    }

    controller
        ?.getService<NativeEventService>()
        ?.emit('command_response', response);
  }

  // ==================== 原生注入 ====================

  Future<void> _injectClick(double x, double y) async {
    await _channel.invokeMethod('injectClick', {'x': x, 'y': y});
  }

  Future<void> _injectSwipe(
    double startX,
    double startY,
    double endX,
    double endY,
    int duration,
  ) async {
    await _channel.invokeMethod('injectSwipe', {
      'startX': startX,
      'startY': startY,
      'endX': endX,
      'endY': endY,
      'duration': duration,
    });
  }

  Future<void> _injectLongPress(double x, double y, int duration) async {
    await _channel.invokeMethod('injectLongPress', {
      'x': x,
      'y': y,
      'duration': duration,
    });
  }

  Future<void> _injectDragStart(double x, double y) async {
    await _channel.invokeMethod('injectDragStart', {'x': x, 'y': y});
  }

  Future<void> _injectDragMove(double x, double y) async {
    await _channel.invokeMethod('injectDragMove', {'x': x, 'y': y});
  }

  Future<void> _injectDragEnd(double x, double y) async {
    await _channel.invokeMethod('injectDragEnd', {'x': x, 'y': y});
  }

  Future<void> _injectPinch(
    double centerX,
    double centerY,
    double startSpan,
    double endSpan,
    int duration,
  ) async {
    await _channel.invokeMethod('injectPinch', {
      'centerX': centerX,
      'centerY': centerY,
      'startSpan': startSpan,
      'endSpan': endSpan,
      'duration': duration,
    });
  }

  Future<void> _injectKey(String key) async {
    await _channel.invokeMethod('injectKey', {'key': key});
  }

  Future<void> _injectText(String text) async {
    await _channel.invokeMethod('injectText', {'text': text});
  }
}
