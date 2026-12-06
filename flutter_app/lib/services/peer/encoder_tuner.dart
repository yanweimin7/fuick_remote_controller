import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../config/rtc_config.dart';

/// 发送端编码参数调优。
///
/// 为什么必须在编码侧调：Android 端 flutter_webrtc 的 getDisplayMedia 完全忽略
/// constraints（`GetUserMediaImpl.getDisplayMedia` 直接取 `display.getRealSize()`
/// 与 DEFAULT_FPS），因此 constraints 里写 maxWidth/maxHeight 对屏幕采集无效，
/// 实际分辨率只能靠 [RTCRtpEncoding.scaleResolutionDownBy] 收敛。
///
/// 注意：下采样倍数**必须是整数**。实测对竖屏手机（1220x2700 采集）下发非整数
/// 下采样倍数并把 maxFramerate 降到 15 后，MediaProjection 虚拟显示会在启动
/// 瞬间爆发一批 buffer 随后彻底停止出帧（`captured 8 / 60s`），接收端全黑。
/// 帧率保持 preset 原值不动。
class EncoderTuner {
  const EncoderTuner._();

  /// 屏幕共享：保分辨率优先，文字界面不因降帧而糊掉。
  ///
  /// [sourceWidth] / [sourceHeight] 为采集到的真实分辨率，用于按 H264 Level
  /// 上限计算下采样倍数。传 null 时退回 preset 的固定倍数（兼容旧调用点）。
  static Future<void> tuneScreen(
    RTCRtpSender sender,
    CapturePreset preset, {
    int? sourceWidth,
    int? sourceHeight,
  }) async {
    final scaleDown = screenScaleDownFor(sourceWidth, sourceHeight);
    await _apply(
      sender,
      preset,
      degradation: RTCDegradationPreference.MAINTAIN_RESOLUTION,
      scaleDown: scaleDown,
    );
  }

  /// 摄像头：兼顾运动流畅度
  static Future<void> tuneCamera(
    RTCRtpSender sender,
    CapturePreset preset,
  ) async {
    await _apply(
      sender,
      preset,
      degradation: RTCDegradationPreference.BALANCED,
    );
  }

  /// 按 H264 Level 4.1 的宏块上限，算出**整数倍**下采样。
  ///
  /// 竖屏全面屏普遍超限（1080×2400 = 10200 宏块 > 8192），不降采样会让硬编码器
  /// 拒绝配置，表现为协商失败或黑屏。降采样按整数倍取，避开上面提到的停帧雷区。
  ///
  /// 参考：1080×2400 → 2 倍 → 540×1200（2550 宏块）
  ///      1080×1920 → 1 倍 → 1080×1920（8160 宏块，刚好在限内）
  static double screenScaleDownFor(int? width, int? height) {
    if (width == null || height == null || width <= 0 || height <= 0) {
      return 1.0;
    }

    var ratio = 1;
    while (ratio < 8) {
      final scaledWidth = width ~/ ratio;
      final scaledHeight = height ~/ ratio;
      if (_macroblocks(scaledWidth, scaledHeight) <=
          RtcConfig.maxH264Macroblocks) {
        break;
      }
      ratio++;
    }

    if (ratio > 1) {
      debugPrint(
        'EncoderTuner: ${width}x$height 超 H264 宏块上限，'
        '${ratio}x 下采样为 ${width ~/ ratio}x${height ~/ ratio}',
      );
    }
    return ratio.toDouble();
  }

  /// H264 宏块为 16×16，向上取整后相乘
  static int _macroblocks(int width, int height) =>
      ((width + 15) ~/ 16) * ((height + 15) ~/ 16);

  static Future<void> _apply(
    RTCRtpSender sender,
    CapturePreset preset, {
    required RTCDegradationPreference degradation,
    double? scaleDown,
  }) async {
    try {
      // RTCRtpSender.parameters 是同步 getter（底层在 addTrack 时缓存的快照）
      final params = sender.parameters;

      if (params.encodings == null || params.encodings!.isEmpty) {
        params.encodings = <RTCRtpEncoding>[RTCRtpEncoding()];
      }
      final encoding = params.encodings!.first;
      encoding.maxBitrate = preset.targetBitrateKbps * 1000;
      encoding.maxFramerate = preset.maxFrameRate;
      encoding.scaleResolutionDownBy = scaleDown ?? preset.scaleResolutionDownBy;

      params.degradationPreference = degradation;

      final ok = await sender.setParameters(params);
      if (!ok) {
        debugPrint('EncoderTuner: setParameters rejected by peer');
      } else {
        debugPrint(
          'EncoderTuner: applied scaleDownBy=${encoding.scaleResolutionDownBy} '
          'fps=${encoding.maxFramerate} kbps=${preset.targetBitrateKbps}',
        );
      }
    } catch (e) {
      // 编码调优失败不应中断建链，仅影响画质
      debugPrint('EncoderTuner: tune failed: $e');
    }
  }
}
