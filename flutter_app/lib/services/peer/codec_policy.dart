import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../config/rtc_config.dart';

/// 视频编解码器协商策略。
///
/// 为什么要改：libwebrtc 默认把 VP8 排在 SDP 首位。Android 的
/// `HardwareVideoEncoderFactory` 对 H264 有普适硬编支持，VP8 则视芯片而定，
/// 多数机型会回落到 libvpx 软编 —— CPU 吃满、发热、掉帧，接收端同样软解。
///
/// 做法：把 H264 顶到列表首位，其余 codec 保留在尾部。`setCodecPreferences`
/// 的语义是「顺序即优先级」，不是白名单，所以保留兜底不会硬失败。
///
/// 注意：兜底是**静默**的。一旦回落 VP8，代码照跑、画面照出，但已是软编。
/// 所以必须配验证手段（见 WebRTCService 的 [logNegotiatedCodec]）。
class CodecPolicy {
  const CodecPolicy._();

  static const String _h264 = 'video/h264';

  /// codec 能力是固定值，取一次即可
  static List<RTCRtpCodecCapability>? _orderedCache;

  /// 对 [pc] 上所有视频 transceiver 应用偏好。
  ///
  /// 必须在 createOffer / createAnswer **之前**调用：m-line 一旦生成，
  /// codec 列表就固定了，再调无效。
  static Future<void> apply(RTCPeerConnection pc) async {
    if (!RtcConfig.preferHardwareCodec) {
      debugPrint('CodecPolicy: FORCE_SW_CODEC=true，保持默认 codec 顺序');
      return;
    }

    try {
      final transceivers = await pc.getTransceivers();
      final videoTransceivers = transceivers.where(_isVideoTransceiver).toList();
      if (videoTransceivers.isEmpty) {
        debugPrint('CodecPolicy: 无 video transceiver，跳过');
        return;
      }

      final ordered = await _orderedVideoCodecs();
      if (ordered.isEmpty) return;

      var applied = 0;
      for (final transceiver in videoTransceivers) {
        try {
          await transceiver.setCodecPreferences(ordered);
          applied++;
        } catch (e) {
          debugPrint('CodecPolicy: setCodecPreferences 失败: $e');
        }
      }

      debugPrint(
        'CodecPolicy: ${ordered.first.mimeType} 置于首选 '
        '($applied/${videoTransceivers.length} 个 transceiver，共 ${ordered.length} 个 codec)',
      );
    } catch (e) {
      // 编解码器协商失败不应中断建链，回落到默认顺序
      debugPrint('CodecPolicy: apply 异常，回落默认顺序: $e');
    }
  }

  /// 本项目只协商 video（audio 从未启用），未挂轨的 recvonly transceiver
  /// 拿不到 track.kind，按 video 处理。
  static bool _isVideoTransceiver(RTCRtpTransceiver transceiver) {
    try {
      final kind =
          transceiver.receiver.track?.kind ?? transceiver.sender.track?.kind;
      return kind == null || kind == 'video';
    } catch (_) {
      return true;
    }
  }

  static Future<List<RTCRtpCodecCapability>> _orderedVideoCodecs() async {
    final cached = _orderedCache;
    if (cached != null) return cached;

    final capabilities = await getRtpSenderCapabilities('video');
    final codecs = capabilities.codecs;
    if (codecs == null || codecs.isEmpty) {
      debugPrint('CodecPolicy: 取不到 video codec 能力');
      return const [];
    }

    final h264 = <RTCRtpCodecCapability>[];
    final others = <RTCRtpCodecCapability>[];
    for (final codec in codecs) {
      if (codec.mimeType.toLowerCase() == _h264) {
        h264.add(codec);
      } else {
        others.add(codec);
      }
    }

    if (h264.isEmpty) {
      debugPrint('CodecPolicy: 设备未上报 H264 能力，保持默认顺序');
      return codecs;
    }

    final ordered = <RTCRtpCodecCapability>[...h264, ...others];
    _orderedCache = ordered;
    return ordered;
  }

  /// 从 SDP 提取实际协商的 video codec 名，用于验证是否真的走了 H264。
  ///
  /// 不能简单扫 `a=rtpmap` —— 那是无序的。必须按 `m=video` 行的 payload
  /// 顺序取第一个「真视频」编码，那才是最终生效的 codec（rtx/red/ulpfec
  /// 等辅助编码要跳过）。
  ///
  /// 返回 `H264` / `VP8` / `VP9`；解析失败返回 null。
  static String? negotiatedVideoCodec(String? sdp) {
    if (sdp == null || sdp.isEmpty) return null;

    String? videoLine;
    final rtpmap = <String, String>{};

    for (final raw in sdp.split('\n')) {
      final line = raw.trim();
      if (line.startsWith('m=video ')) {
        videoLine = line;
      } else if (line.startsWith('a=rtpmap:')) {
        // a=rtpmap:102 H264/90000
        final body = line.substring('a=rtpmap:'.length);
        final parts = body.split(' ');
        if (parts.length >= 2) {
          rtpmap[parts[0]] = parts[1].split('/').first.toUpperCase();
        }
      }
    }

    if (videoLine == null) return null;

    // m=video 9 UDP/TLS/RTP/SAVPF 96 97 98 ...
    for (final payload in videoLine.split(' ').skip(3)) {
      final name = rtpmap[payload];
      if (name == 'H264' || name == 'VP8' || name == 'VP9') return name;
    }
    return null;
  }
}
