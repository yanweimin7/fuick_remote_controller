/// 屏幕度量：受控端的真实像素尺寸与旋转角。
///
/// 这是坐标换算的唯一基准。必须由原生 `WindowManager.currentWindowMetrics`
/// 提供 —— Flutter 的 `physicalSize` 在分屏 / 折叠屏下是窗口尺寸，与
/// `dispatchGesture` 使用的屏幕绝对坐标不一致。
class ScreenMetrics {
  const ScreenMetrics({
    required this.width,
    required this.height,
    this.rotation = 0,
  });

  final int width;
  final int height;

  /// 0 / 90 / 180 / 270
  final int rotation;

  bool get isValid => width > 0 && height > 0;

  double get aspectRatio => height == 0 ? 1 : width / height;

  Map<String, dynamic> toJson() => {
        'type': 'screen_info',
        'width': width,
        'height': height,
        'rotation': rotation,
      };

  factory ScreenMetrics.fromJson(Map<dynamic, dynamic> json) => ScreenMetrics(
        width: (json['width'] as num?)?.toInt() ?? 0,
        height: (json['height'] as num?)?.toInt() ?? 0,
        rotation: (json['rotation'] as num?)?.toInt() ?? 0,
      );

  @override
  String toString() => 'ScreenMetrics(${width}x$height, rot=$rotation)';
}
