import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:fuickjs_flutter/core/service/base_fuick_service.dart';
import 'package:fuickjs_flutter/core/service/native_services.dart';

/// 屏幕采集的**前台服务**管理。
///
/// 视频采集本身已交给 flutter_webrtc 的 getDisplayMedia（见 `capture/`），
/// 这里只保留 Android 14+ 的硬性要求：申请 MediaProjection 授权之前，必须先有
/// 一个 `foregroundServiceType="mediaProjection"` 的前台服务在运行。
///
/// 旧版的 JPEG 截图通道（ImageReader → Bitmap → JPEG → EventChannel → base64
/// → DataChannel 分片）已整体退役 —— 那条链路每帧要做一次 JPEG 编码 + base64
/// 膨胀 33% + 十余次 DataChannel 分片，接收端还要反向解析，CPU 全耗在编解码上。
class ScreenCaptureService extends BaseFuickService {
  static final ScreenCaptureService _instance =
      ScreenCaptureService._internal();

  factory ScreenCaptureService() => _instance;

  @override
  String get name => 'ScreenCapture';

  static const MethodChannel _channel = MethodChannel('screen_capture');

  ScreenCaptureService._internal();

  void register() {
    NativeServiceManager().registerService(() => this);
  }

  /// 启动 mediaProjection 类型的前台服务。
  ///
  /// 必须在 [Helper.requestCapturePermission] 之前调用，否则 Android 14+ 会
  /// 直接拒绝授权（系统强制要求）。
  Future<bool> startForegroundService() async {
    try {
      await _channel.invokeMethod('startForegroundService');
      return true;
    } catch (e) {
      debugPrint('ScreenCapture: Error starting foreground service: $e');
      return false;
    }
  }

  Future<void> stopForegroundService() async {
    try {
      await _channel.invokeMethod('stopForegroundService');
    } catch (e) {
      debugPrint('ScreenCapture: Error stopping foreground service: $e');
    }
  }
}
