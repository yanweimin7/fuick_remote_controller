import 'screen_metrics.dart';

/// 归一化坐标 → 屏幕像素。
///
/// 协议约定：控制端只传 0..1 的归一化坐标，由受控端用自己的真实屏幕尺寸还原。
/// 这样控制端无需知道对方分辨率，旋转 / 分辨率变化也不用重新协商。
///
/// 本类只做纯计算，不依赖 Flutter 或平台，便于单测穷举边界。
class PointerMapper {
  const PointerMapper(this.metrics);

  final ScreenMetrics metrics;

  /// 归一化坐标 → 像素坐标（自动 clamp 到屏幕范围内）
  Offset toPixel(double u, double v) => Offset(
        _clamp(u) * metrics.width,
        _clamp(v) * metrics.height,
      );

  /// 归一化跨度 → 像素跨度（用于双指间距，约定以画面高度为基准）
  double spanToPixel(double span) => _clamp(span) * metrics.height;

  static double _clamp(double unit) {
    if (unit.isNaN) return 0;
    if (unit < 0) return 0;
    if (unit > 1) return 1;
    return unit;
  }
}

/// 极简二维点，避免 domain 层依赖 dart:ui。
class Offset {
  const Offset(this.dx, this.dy);

  final double dx;
  final double dy;

  @override
  String toString() => 'Offset(${dx.toStringAsFixed(1)}, ${dy.toStringAsFixed(1)})';

  @override
  bool operator ==(Object other) =>
      other is Offset && other.dx == dx && other.dy == dy;

  @override
  int get hashCode => Object.hash(dx, dy);
}
