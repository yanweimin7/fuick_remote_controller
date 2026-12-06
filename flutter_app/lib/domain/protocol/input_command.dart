/// 控制指令协议。
///
/// 所有坐标都是**归一化值（0..1）**，由受控端换算成像素。
/// 用 sealed class 而非 `Map<String, dynamic>`：switch 时编译器强制穷尽，
/// 新增指令忘了处理会直接编译报错 —— 不会出现「发了但没人执行」。
sealed class InputCommand {
  const InputCommand();

  String get action;

  Map<String, dynamic> toParams();

  Map<String, dynamic> toJson() => {'action': action, 'params': toParams()};

  /// 解析对端发来的 JSON。无法识别时返回 null（向前兼容未知指令）。
  static InputCommand? fromJson(Map<dynamic, dynamic> json) {
    final action = json['action'];
    final raw = json['params'];
    final p = raw is Map ? raw : const {};

    return switch (action) {
      'click' => ClickCommand(u: _unit(p['u']), v: _unit(p['v'])),
      'swipe' => SwipeCommand(
          u1: _unit(p['u1']),
          v1: _unit(p['v1']),
          u2: _unit(p['u2']),
          v2: _unit(p['v2']),
          duration: _duration(p['duration'], 300),
        ),
      'longPress' => LongPressCommand(
          u: _unit(p['u']),
          v: _unit(p['v']),
          duration: _duration(p['duration'], 1000),
        ),
      'dragStart' => DragStartCommand(u: _unit(p['u']), v: _unit(p['v'])),
      'dragMove' => DragMoveCommand(u: _unit(p['u']), v: _unit(p['v'])),
      'dragEnd' => DragEndCommand(u: _unit(p['u']), v: _unit(p['v'])),
      'pinch' => PinchCommand(
          u: _unit(p['u']),
          v: _unit(p['v']),
          startSpan: _unit(p['startSpan']),
          endSpan: _unit(p['endSpan']),
          duration: _duration(p['duration'], 300),
        ),
      'key' => KeyCommand('${p['key'] ?? ''}'),
      'text' => TextCommand('${p['text'] ?? ''}'),
      _ => null,
    };
  }

  static double _unit(dynamic value) =>
      (value is num ? value.toDouble() : 0.0).clamp(0.0, 1.0);

  static int _duration(dynamic value, int fallback) =>
      value is num ? value.toInt() : fallback;
}

final class ClickCommand extends InputCommand {
  const ClickCommand({required this.u, required this.v});
  final double u;
  final double v;

  @override
  String get action => 'click';

  @override
  Map<String, dynamic> toParams() => {'u': u, 'v': v};
}

final class SwipeCommand extends InputCommand {
  const SwipeCommand({
    required this.u1,
    required this.v1,
    required this.u2,
    required this.v2,
    this.duration = 300,
  });

  final double u1, v1, u2, v2;
  final int duration;

  @override
  String get action => 'swipe';

  @override
  Map<String, dynamic> toParams() => {
        'u1': u1,
        'v1': v1,
        'u2': u2,
        'v2': v2,
        'duration': duration,
      };
}

final class LongPressCommand extends InputCommand {
  const LongPressCommand({
    required this.u,
    required this.v,
    this.duration = 1000,
  });

  final double u, v;
  final int duration;

  @override
  String get action => 'longPress';

  @override
  Map<String, dynamic> toParams() => {'u': u, 'v': v, 'duration': duration};
}

final class DragStartCommand extends InputCommand {
  const DragStartCommand({required this.u, required this.v});
  final double u, v;

  @override
  String get action => 'dragStart';

  @override
  Map<String, dynamic> toParams() => {'u': u, 'v': v};
}

final class DragMoveCommand extends InputCommand {
  const DragMoveCommand({required this.u, required this.v});
  final double u, v;

  @override
  String get action => 'dragMove';

  @override
  Map<String, dynamic> toParams() => {'u': u, 'v': v};
}

final class DragEndCommand extends InputCommand {
  const DragEndCommand({required this.u, required this.v});
  final double u, v;

  @override
  String get action => 'dragEnd';

  @override
  Map<String, dynamic> toParams() => {'u': u, 'v': v};
}

final class PinchCommand extends InputCommand {
  const PinchCommand({
    required this.u,
    required this.v,
    required this.startSpan,
    required this.endSpan,
    this.duration = 300,
  });

  final double u, v;

  /// 双指间距，以画面高度归一化
  final double startSpan;
  final double endSpan;
  final int duration;

  @override
  String get action => 'pinch';

  @override
  Map<String, dynamic> toParams() => {
        'u': u,
        'v': v,
        'startSpan': startSpan,
        'endSpan': endSpan,
        'duration': duration,
      };
}

final class KeyCommand extends InputCommand {
  const KeyCommand(this.key);
  final String key;

  @override
  String get action => 'key';

  @override
  Map<String, dynamic> toParams() => {'key': key};
}

final class TextCommand extends InputCommand {
  const TextCommand(this.text);
  final String text;

  @override
  String get action => 'text';

  @override
  Map<String, dynamic> toParams() => {'text': text};
}
