import { NativeEvent } from "fuickjs";

/**
 * 控制指令传输层。
 *
 * 坐标一律用**归一化值（0..1）**：控制端不需要知道对方分辨率，受控端用自己
 * 的真实屏幕尺寸还原。旋转、分辨率变化、缩放显示都无需重新协商。
 */
export class ControlService {
  static async disconnect(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.disconnect",
      {}
    );
    return result === true;
  }

  static async isConnected(): Promise<boolean> {
    // 旧版用 dartCallNative + await 把 Promise 当同步结果用, 在 worker isolate
    // 里实际拿到的是 trampoline 经主 isolate 异步返回的对象, 行为完全错误。
    // 改用 dartCallNativeAsync, 语义才正确。
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.isConnected",
      {}
    );
    return result === true;
  }

  /** 当前会话阶段：idle / dialing / ringing / negotiating / active / closing */
  static async getSessionState(): Promise<string> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.getSessionState",
      {}
    );
    return typeof result === "string" ? result : "idle";
  }

  /** @param u 横向归一化坐标 0..1 */
  static async sendClick(u: number, v: number): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.sendClick",
      { u, v }
    );
    return result === true;
  }

  static async sendSwipe(
    u1: number,
    v1: number,
    u2: number,
    v2: number,
    duration: number = 300
  ): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.sendSwipe",
      { u1, v1, u2, v2, duration }
    );
    return result === true;
  }

  static async sendLongPress(
    u: number,
    v: number,
    duration: number = 800
  ): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.sendLongPress",
      { u, v, duration }
    );
    return result === true;
  }

  // ---- 拖拽会话：start → move* → end ----

  static async sendDragStart(u: number, v: number): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.sendDragStart",
      { u, v }
    );
    return result === true;
  }

  static async sendDragMove(u: number, v: number): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.sendDragMove",
      { u, v }
    );
    return result === true;
  }

  static async sendDragEnd(u: number, v: number): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.sendDragEnd",
      { u, v }
    );
    return result === true;
  }

  /**
   * 双指缩放（一次性）。
   * @param startSpan 起始双指间距，以画面高度归一化（0..1）
   * @param endSpan   结束双指间距，同上
   */
  static async sendPinch(
    u: number,
    v: number,
    startSpan: number,
    endSpan: number,
    duration: number = 300
  ): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.sendPinch",
      { u, v, startSpan, endSpan, duration }
    );
    return result === true;
  }

  static async sendBack(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.sendBack",
      {}
    );
    return result === true;
  }

  static async sendHome(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.sendHome",
      {}
    );
    return result === true;
  }

  static async sendRecent(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.sendRecent",
      {}
    );
    return result === true;
  }

  static async sendText(text: string): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.sendText",
      { text }
    );
    return result === true;
  }

  /** 系统设置里是否已启用无障碍（≠ 此刻可立即注入） */
  static async isAccessibilityEnabled(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.isAccessibilityEnabled",
      {}
    );
    return result === true;
  }

  /** 无障碍服务是否已连接、可立即注入 */
  static async isAccessibilityReady(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.isAccessibilityReady",
      {}
    );
    return result === true;
  }

  static async openAccessibilitySettings(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.openAccessibilitySettings",
      {}
    );
    return result === true;
  }

  /** Android 11+：是否支持用无线调试配对来一次性授权 */
  static async isAutoEnableSupported(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.isAutoEnableSupported",
      {}
    );
    return result === true;
  }

  /** 是否已拿到 WRITE_SECURE_SETTINGS，可自动写无障碍开关 */
  static async isSecureSettingsGranted(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.isSecureSettingsGranted",
      {}
    );
    return result === true;
  }

  /** 无线调试总开关是否打开（用于配对页提示） */
  static async isWirelessDebuggingEnabled(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.isWirelessDebuggingEnabled",
      {}
    );
    return result === true;
  }

  /** 已授权时直接开启无障碍；未授权返回 false */
  static async tryEnableAccessibility(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.tryEnableAccessibility",
      {}
    );
    return result === true;
  }

  static async openDeveloperSettings(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.openDeveloperSettings",
      {}
    );
    return result === true;
  }

  /**
   * 用系统「使用配对码配对设备」弹窗里的端口和 6 位码完成一次性授权。
   * 成功后本机 adbd 会执行 pm grant，并立即尝试开启无障碍。
   */
  static async pairAndGrantAccessibility(
    port: number,
    code: string
  ): Promise<{
    success: boolean;
    granted?: boolean;
    enabled?: boolean;
    message?: string;
  }> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.pairAndGrantAccessibility",
      { port, code }
    );
    if (result && typeof result === "object") return result;
    return { success: false, message: "配对失败" };
  }

  /** 旋转 / 分辨率变化后调用，把新的屏幕度量重新推给控制端 */
  static async refreshScreenInfo(): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.refreshScreenInfo",
      {}
    );
    return result === true;
  }

  static async copyToClipboard(text: string): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.copyToClipboard",
      { text }
    );
    return result === true;
  }

  static onConnectionStateChange(
    callback: (state: "connected" | "disconnected", data?: any) => void
  ): () => void {
    const handleConnected = (data: any) => callback("connected", data);
    const handleDisconnected = () => callback("disconnected");

    NativeEvent.on("connected", handleConnected);
    NativeEvent.on("disconnected", handleDisconnected);

    return () => {
      NativeEvent.off("connected", handleConnected);
      NativeEvent.off("disconnected", handleDisconnected);
    };
  }

  /**
   * 主动拉取对端屏幕度量。
   *
   * DataChannel 打开时下发的 screen_info 可能早于控制页挂载，事件不会重放；
   * 页面挂载后必须补拉一次，否则坐标换算拿不到屏幕尺寸，点击会被丢弃。
   */
  static async getScreenInfo(): Promise<{
    width: number;
    height: number;
    rotation?: number;
  } | null> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Control.getScreenInfo",
      {}
    );
    if (
      result &&
      typeof result.width === "number" &&
      typeof result.height === "number"
    ) {
      return result;
    }
    return null;
  }

  static onScreenInfo(callback: (info: any) => void): () => void {
    const handleInfo = (data: any) => callback(data);
    NativeEvent.on("screen_info", handleInfo);
    return () => {
      NativeEvent.off("screen_info", handleInfo);
    };
  }

  static onClientConnected(callback: (data: any) => void): () => void {
    const handleConnect = (data: any) => callback(data);
    NativeEvent.on("onClientConnected", handleConnect);
    return () => {
      NativeEvent.off("onClientConnected", handleConnect);
    };
  }

  /**
   * 有人请求控制本机。
   * 被控端必须弹框让用户确认，未确认前 Dart 侧不会启动采集。
   */
  static onControlRequest(
    callback: (data: { sourceId?: string; captureMode?: string }) => void
  ): () => void {
    const handle = (data: any) => callback(data ?? {});
    NativeEvent.on("control_request", handle);
    return () => {
      NativeEvent.off("control_request", handle);
    };
  }

  /** 主叫端：被控端拒绝了本次控制请求。 */
  static onControlRejected(
    callback: (data: { sourceId?: string }) => void
  ): () => void {
    const handle = (data: any) => callback(data ?? {});
    NativeEvent.on("control_rejected", handle);
    return () => {
      NativeEvent.off("control_rejected", handle);
    };
  }

  /**
   * 被控端：主叫在用户授权前取消（拨号超时 / 主动退出）。
   * UI 需要关闭仍挂着的授权弹框，否则用户会对失效请求点「允许」。
   */
  static onControlCancelled(
    callback: (data: { sourceId?: string; reason?: string }) => void
  ): () => void {
    const handle = (data: any) => callback(data ?? {});
    NativeEvent.on("control_cancelled", handle);
    return () => {
      NativeEvent.off("control_cancelled", handle);
    };
  }

  /** 回应控制请求。allow=false 会回 reject 给主叫端并释放挂起状态。 */
  static async respondControlRequest(allow: boolean): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Signaling.respondControlRequest",
      { allow }
    );
    return result === true;
  }

  /**
   * 可用的远端流列表变化。
   * 由 Dart 侧 StreamRegistry 推送，UI 据此决定渲染几路 RTCVideoView。
   */
  static onRemoteStreams(callback: (streamIds: string[]) => void): () => void {
    const handle = (data: any) => {
      const ids = Array.isArray(data?.streamIds) ? data.streamIds : [];
      callback(ids);
    };
    NativeEvent.on("rtc_streams", handle);
    return () => {
      NativeEvent.off("rtc_streams", handle);
    };
  }
}
