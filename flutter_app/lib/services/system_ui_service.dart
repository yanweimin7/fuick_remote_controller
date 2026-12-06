import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:fuickjs_flutter/core/service/base_fuick_service.dart';
import 'package:fuickjs_flutter/core/service/native_services.dart';

/// 系统 UI 外观（状态栏 / 导航栏图标明暗）。
///
/// 首页是浅色、控制页是深色，两页的状态栏图标必须反着来，否则会出现
/// 「深色图标压在深色页面上」的不可读状态。原先控制页靠 AppBar 隐式设置
/// overlay style，去掉 AppBar 后这条链路断了，所以显式暴露给 JS 调用。
class SystemUiService extends BaseFuickService {
  static final SystemUiService _instance = SystemUiService._internal();

  factory SystemUiService() => _instance;

  @override
  String get name => 'SystemUI';

  SystemUiService._internal() {
    registerAsyncMethod('setDark', (args) async {
      setDark(args['dark'] == true);
      return true;
    });
  }

  /// [dark] 为 true 表示页面背景是深色，图标要用浅色。
  void setDark(bool dark) {
    SystemChrome.setSystemUIOverlayStyle(
      SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        // Android：图标亮暗
        statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
        // iOS：状态栏底色亮暗，语义与 Android 相反
        statusBarBrightness: dark ? Brightness.dark : Brightness.light,
        systemNavigationBarColor:
            dark ? const Color(0xFF080C16) : const Color(0xFFF4F6FB),
        systemNavigationBarIconBrightness:
            dark ? Brightness.light : Brightness.dark,
      ),
    );
  }

  void register() {
    NativeServiceManager().registerService(() => this);
  }
}
