import 'package:flutter_test/flutter_test.dart';
import 'package:remote_control_app/domain/geometry/pointer_mapper.dart';
import 'package:remote_control_app/domain/geometry/screen_metrics.dart';
import 'package:remote_control_app/domain/protocol/input_command.dart';

void main() {
  group('PointerMapper 归一化坐标换算', () {
    const metrics = ScreenMetrics(width: 1080, height: 2400);
    const mapper = PointerMapper(metrics);

    test('画面中心映射到屏幕中心', () {
      expect(mapper.toPixel(0.5, 0.5), const Offset(540, 1200));
    });

    test('四角映射到屏幕四角', () {
      expect(mapper.toPixel(0, 0), const Offset(0, 0));
      expect(mapper.toPixel(1, 1), const Offset(1080, 2400));
    });

    test('越界坐标被 clamp 到边界内', () {
      expect(mapper.toPixel(-0.3, 1.4), const Offset(0, 2400));
    });

    test('NaN 不会传播', () {
      expect(mapper.toPixel(double.nan, 0.5), const Offset(0, 1200));
    });

    test('双指跨度以画面高度换算', () {
      expect(mapper.spanToPixel(0.2), 480);
    });

    test('横屏度量按自己的宽高换算', () {
      const landscape = PointerMapper(
        ScreenMetrics(width: 2400, height: 1080, rotation: 90),
      );
      expect(landscape.toPixel(0.5, 0.5), const Offset(1200, 540));
    });
  });

  group('InputCommand 协议', () {
    test('往返编解码保持数值', () {
      const cmd = SwipeCommand(
        u1: 0.1,
        v1: 0.2,
        u2: 0.8,
        v2: 0.9,
        duration: 250,
      );
      final decoded = InputCommand.fromJson(cmd.toJson()) as SwipeCommand;
      expect(decoded.u1, 0.1);
      expect(decoded.v2, 0.9);
      expect(decoded.duration, 250);
    });

    test('未知指令返回 null 而不是崩溃', () {
      expect(InputCommand.fromJson({'action': 'fly'}), isNull);
    });

    test('缺失参数按 0 处理', () {
      final cmd = InputCommand.fromJson({'action': 'click'}) as ClickCommand;
      expect(cmd.u, 0);
      expect(cmd.v, 0);
    });

    test('超出 0..1 的参数在解析时就被 clamp', () {
      final cmd = InputCommand.fromJson({
        'action': 'click',
        'params': {'u': 3.5, 'v': -2.0},
      }) as ClickCommand;
      expect(cmd.u, 1.0);
      expect(cmd.v, 0.0);
    });

    test('按键与文本指令', () {
      final key = InputCommand.fromJson({
        'action': 'key',
        'params': {'key': 'back'},
      }) as KeyCommand;
      expect(key.key, 'back');

      final text = InputCommand.fromJson({
        'action': 'text',
        'params': {'text': '你好'},
      }) as TextCommand;
      expect(text.text, '你好');
    });
  });
}
