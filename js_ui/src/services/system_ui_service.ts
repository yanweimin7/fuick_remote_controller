/**
 * 系统 UI 外观控制。
 *
 * 首页浅色、控制页深色，状态栏图标要跟着反色，否则深色图标会压在深色页面上
 * 看不清。原生侧由 SystemUiService（Dart）实现，这里只做薄封装。
 */
export class SystemUiService {
  /** dark=true 表示页面是深色，状态栏图标转浅色 */
  static async setDark(dark: boolean): Promise<void> {
    try {
      await (globalThis as any).dartCallNativeAsync("SystemUI.setDark", {
        dark,
      });
    } catch (e) {
      // 服务未注册时静默失败：只是外观问题，不该阻断页面
    }
  }
}
