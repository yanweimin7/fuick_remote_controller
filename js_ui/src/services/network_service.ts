import { NativeEvent } from "fuickjs";
import { DeviceInfo } from "../types";

/** 局域网发现到的设备。字段与 Dart 侧 PeerRef.toJson 一致。 */
export interface DiscoveredPeer {
  id: string;
  name?: string;
  host?: string;
  port?: number;
  platform?: string;
  fingerprint?: string;
  caps?: string[];
}

export interface LocalEndpoint {
  ip?: string;
  port: number;
  serviceType?: string;
}

export class NetworkService {
  static async getDeviceInfo(): Promise<DeviceInfo> {
    // 必须 async: 在 worker isolate 中 NetworkDiscovery 不在白名单, 同步调用
    // 实际拿到的是 trampoline 转主 isolate 返回的 Promise, 行为完全错误。
    const result = await (globalThis as any).dartCallNativeAsync(
      "NetworkDiscovery.getDeviceInfo",
      {}
    );
    return result as DeviceInfo;
  }

  static async getLocalIp(): Promise<string | null> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "NetworkDiscovery.getLocalIp",
      {}
    );
    return result;
  }

  // MQTT Signaling Methods
  static async connectSignaling(role: 'controller' | 'controlee'): Promise<boolean> {
    return await (globalThis as any).dartCallNativeAsync("Signaling.connect", { role });
  }

  static async getDeviceId(): Promise<string> {
    return await (globalThis as any).dartCallNativeAsync("Signaling.getDeviceId", {});
  }

  static async connectToDevice(targetId: string, captureMode: string): Promise<boolean> {
    return await (globalThis as any).dartCallNativeAsync("Signaling.connectToDevice", { targetId, captureMode });
  }

  // ==================== 局域网 ====================

  /** 当前已发现设备快照。持续变化请监听 onPeersChanged。 */
  static async getPeers(): Promise<DiscoveredPeer[]> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Signaling.getPeers",
      {}
    );
    return Array.isArray(result) ? (result as DiscoveredPeer[]) : [];
  }

  /** 局域网设备列表变化。 */
  static onPeersChanged(
    callback: (peers: DiscoveredPeer[]) => void
  ): () => void {
    const handle = (data: any) => {
      const peers = Array.isArray(data?.peers) ? data.peers : [];
      callback(peers as DiscoveredPeer[]);
    };
    NativeEvent.on("signaling_peers", handle);
    return () => {
      NativeEvent.off("signaling_peers", handle);
    };
  }

  /** 本机局域网接入信息，用于「手动连接」提示。 */
  static async getLocalEndpoint(): Promise<LocalEndpoint | null> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Signaling.getLocalEndpoint",
      {}
    );
    return result ?? null;
  }

  /**
   * 直接按 host/port 连接（mDNS 列表 / 手动 IP / 二维码）。
   * id 可以是真实设备 ID，也可以是 `host:port` 占位；真实 ID 会在
   * WebSocket 握手时由受控端确认。
   */
  static async connectToPeer(
    peer: DiscoveredPeer,
    captureMode: string
  ): Promise<boolean> {
    const result = await (globalThis as any).dartCallNativeAsync(
      "Signaling.connectToPeer",
      { peer, captureMode }
    );
    return result === true;
  }

  static async disconnectSignaling(): Promise<boolean> {
    return await (globalThis as any).dartCallNativeAsync("Signaling.disconnect", {});
  }
}
