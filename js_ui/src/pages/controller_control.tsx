import React, { useState, useEffect, useRef } from "react";
import {
  Column,
  Text,
  Container,
  Row,
  Icon,
  GestureDetector,
  CircularProgressIndicator,
  Scaffold,
  SizedBox,
  Expanded,
  Stack,
  Positioned,
  useNavigator,
  ClipRRect,
} from "fuickjs";
import { VisibilityDetector } from "@fuickjs-community/visibility_detector";
import { ControlService } from "../services/control_service";
import { SystemUiService } from "../services/system_ui_service";
import { WebRTCService } from "../services/webrtc_service";
import { DeviceInfo } from "../types";

// Custom WebRTC Video View Component
const RTCVideoView = (props: any) => React.createElement("RTCVideoView", props);

const C = {
  bg: "#080C16",
  panel: "#111A2ED9",
  panelLine: "#FFFFFF14",
  chip: "#FFFFFF14",
  ink: "#E8EEF9",
  inkSoft: "#7C8CA8",
  accent: "#6366F1",
  ok: "#34D399",
  danger: "#F87171",
};

const deco = (d: Record<string, any>) => d as any;

interface ControllerControlPageProps {
  device?: DeviceInfo;
  captureMode?: string;
}

/** 摄像头画面默认镜像（前置），屏幕不镜像 */
const isCamera = (id: string) => id === "camera";

interface VideoStageProps {
  activePrimary: string;
  secondaryIds: string[];
  onSelectPrimary: (id: string) => void;
}

/**
 * 视频区独立成 memo 组件。
 *
 * RTCVideoView 是裸宿主元素，fuickjs 运行时重渲染时不做就地复用，会把原生
 * 视图整个重建 —— 日志表现为每秒一次 `setVideoTrack(null)` 后重新 set，
 * 重建间隙 Surface 为空，表现为画面每秒闪一下黑屏。
 *
 * FPS 每秒更新一次，若与视频区同处一个组件就会持续触发重建。抽出来加
 * memo 后，FPS 变化不再波及视频区。
 */
const VideoStage = React.memo(
  ({ activePrimary, secondaryIds, onSelectPrimary }: VideoStageProps) => (
    <Stack>
      <RTCVideoView
        objectFit="contain"
        mirror={isCamera(activePrimary)}
        streamId={activePrimary}
      />
      {/* 副画面 PiP：点击切换为主画面 */}
      {secondaryIds.map((id) => (
        <Positioned key={id} right={12} top={64} width={92} height={152}>
          <GestureDetector onTap={() => onSelectPrimary(id)}>
            {/* fuickjs 的 Container 不支持 overflow，BoxDecoration 也没有
                clip 字段；圆角裁剪要用 ClipRRect，否则 PiP 会溢出圆角。 */}
            <ClipRRect borderRadius={12} clipBehavior="antiAlias">
              <Container
                decoration={{
                  border: { width: 1.5, color: "#FFFFFF4D" },
                  borderRadius: 12,
                }}
              >
                <RTCVideoView
                  objectFit="cover"
                  mirror={isCamera(id)}
                  streamId={id}
                />
              </Container>
            </ClipRRect>
          </GestureDetector>
        </Positioned>
      ))}
    </Stack>
  ),
  (prev, next) =>
    prev.activePrimary === next.activePrimary &&
    prev.secondaryIds.length === next.secondaryIds.length &&
    prev.secondaryIds.every((id, i) => id === next.secondaryIds[i]) &&
    prev.onSelectPrimary === next.onSelectPrimary,
);

VideoStage.displayName = "VideoStage";

interface FpsBadgeProps {
  enabled: boolean;
}

/**
 * FPS 显示做成独立叶子组件，自带 state 与轮询。
 *
 * fuickjs 的 _FuickNodeWidget 用 `ValueKey(node.id)` 作 key，页面每次重渲染
 * 都会给节点换新 id，于是整棵子树被销毁重建 —— RTCVideoView 的原生视图随之
 * 重建，间隙 Surface 为空，表现为每秒闪一次黑屏。
 *
 * 把每秒变化的 FPS 收进本组件后，页面本身不再每秒重渲染，视频区保持稳定。
 */
const FpsBadge = ({ enabled }: FpsBadgeProps) => {
  const [fps, setFps] = useState(0);

  useEffect(() => {
    if (!enabled) return;
    // 真实码流统计：屏幕帧已统一走 RTP，不再有截图帧可统计
    const timer = setInterval(async () => {
      try {
        const stats = await WebRTCService.getStats();
        const values = Object.values(stats);
        if (values.length === 0) return;
        setFps(values.reduce((sum, s) => sum + (s.fps ?? 0), 0));
      } catch (e) {
        // 连接未建立时会失败，忽略
      }
    }, 1000);
    return () => clearInterval(timer);
  }, [enabled]);

  if (!enabled) return null;
  return (
    <Container
      padding={{ left: 9, right: 10, top: 5, bottom: 5 }}
      decoration={{ color: C.chip, borderRadius: 20 }}
    >
      <Row crossAxisAlignment="center">
        <Container
          width={6}
          height={6}
          decoration={{ color: fps > 0 ? C.ok : C.inkSoft, borderRadius: 3 }}
        />
        <SizedBox width={6} />
        <Text
          text={`${fps} FPS`}
          fontSize={10}
          fontWeight="w700"
          color={C.ink}
        />
      </Row>
    </Container>
  );
};

FpsBadge.displayName = "FpsBadge";

interface DockItemProps {
  icon: string;
  label: string;
  onTap: () => void;
}

/** 底部控制条上的单个动作。图标在上、文字在下，命中区域整块可点。 */
function DockItem({ icon, label, onTap }: DockItemProps) {
  return (
    <Expanded>
      <GestureDetector onTap={onTap}>
        <Container padding={{ top: 8, bottom: 8 }} alignment="center">
          <Icon name={icon} size={21} color={C.ink} />
          <SizedBox height={4} />
          <Text
            text={label}
            fontSize={10}
            fontWeight="w600"
            color={C.inkSoft}
          />
        </Container>
      </GestureDetector>
    </Expanded>
  );
}

// DockItem 内用到了 Expanded，已在顶部引入

export default function ControllerControlPage(props: ControllerControlPageProps) {
  const { device, captureMode } = props;
  const navigator = useNavigator();
  const [error, setError] = useState<string | null>(null);
  const [screenSize, setScreenSize] = useState({ width: 0, height: 0 });
  const [localSize, setLocalSize] = useState({ width: 0, height: 0 });
  const [showControls, setShowControls] = useState(true);

  // 远端已就绪的流；空数组表示尚未收到
  const [streamIds, setStreamIds] = useState<string[]>([]);
  // 主画面（点击缩略图可切换），其余作为 PiP 小窗
  const [primaryId, setPrimaryId] = useState<string | null>(null);

  // 主画面默认取第一路；小窗 = 其余
  const activePrimary =
    primaryId && streamIds.includes(primaryId) ? primaryId : streamIds[0] ?? null;
  const secondaryIds = streamIds.filter((id) => id !== activePrimary);

  useEffect(() => {
    // 本页是深色底，状态栏图标必须转浅色；离开时还原，否则回到浅色首页
    // 会变成「浅色图标压在浅色背景上」。
    SystemUiService.setDark(true);

    // 远端流就绪通知 —— 决定渲染几路画面
    const unsubscribeStreams = ControlService.onRemoteStreams((ids) => {
      setStreamIds(ids);
    });

    return () => {
      unsubscribeStreams();
      SystemUiService.setDark(false);
    };
  }, []);

  useEffect(() => {
    // 受控端在 DataChannel 打开时下发真实屏幕尺寸，控制端据此做坐标换算。
    //
    // 这条订阅必须**无条件**建立。之前只在 manual 模式下订阅，导致 WebRTC
    // （默认模式）下 screenSize 恒为 0，坐标守卫直接短路 ——
    // 表现为「画面能看，但点了完全没反应」。
    const unsubscribeInfo = ControlService.onScreenInfo((info: any) => {
      if (typeof info.width === "number" && typeof info.height === "number") {
        setScreenSize({ width: info.width, height: info.height });
      }
    });

    // 补拉一次：DataChannel 打开时下发的 screen_info 可能早于本页挂载，
    // 事件不会重放，不拉取就会一直拿不到屏幕尺寸，点击全部落空。
    ControlService.getScreenInfo()
      .then((info) => {
        if (info) setScreenSize({ width: info.width, height: info.height });
      })
      .catch((e) => console.error("getScreenInfo failed:", e));

    // 连接状态 → 销毁 PeerConnection。
    //
    // connected 只表示 DataChannel 已打开：会话的 startCall 由 Dart
    // SignalingService 在拨号/接受 offer 时统一发起，这里绝不能再调一次，
    // 否则会把已建立的 PeerConnection 拆掉重建，媒体和控制通道全部中断。
    const unsubscribeState = ControlService.onConnectionStateChange((state) => {
      if (state === "connected") return;
      // 具体结束原因（如「对方拒绝」）先到，disconnected 随后到达；
      // 保留第一条更有信息量的文案。
      setError((prev) => prev ?? "连接已中断");
      WebRTCService.stopCall();
      setStreamIds([]);
    });

    // 主叫端：被拒时给明确提示，不用等随后到达的 disconnected 覆盖成通用文案。
    const unsubscribeRejected = ControlService.onControlRejected(() => {
      setError("对方拒绝了连接请求");
      setStreamIds([]);
    });

    // 拒绝/超时可能在本次页面 push 完成前就结束会话，事件不会重放。
    // 挂载后主动查一次状态，避免控制页永远停在「正在接收画面」。
    ControlService.getSessionState()
      .then((state) => {
        if (state === "idle" || state === "closing") {
          setError((prev) => prev ?? "连接已中断");
        }
      })
      .catch((e) => console.error("getSessionState failed:", e));

    return () => {
      unsubscribeInfo();
      unsubscribeState();
      unsubscribeRejected();
      WebRTCService.stopCall();
      setStreamIds([]);
      ControlService.disconnect();
    };
  }, [device, captureMode]);

  /**
   * 本地触点 → 归一化坐标（0..1）。
   *
   * 只处理 contain 适配的居中留边，不做任何像素换算：受控端会用自己的真实
   * 屏幕尺寸还原。这样旋转、分辨率变化、缩放显示都无需重新协商，也不会再出现
   * 「按 2 倍像素比硬编码」那类偏移。
   */
  const toNormalized = (localX: number, localY: number) => {
    if (!localSize.width || !localSize.height || !screenSize.width || !screenSize.height) {
      return null;
    }
    const aspect = screenSize.width / screenSize.height;
    let renderW = localSize.width;
    let renderH = localSize.width / aspect;
    if (renderH > localSize.height) {
      renderH = localSize.height;
      renderW = localSize.height * aspect;
    }
    const offsetX = (localSize.width - renderW) / 2;
    const offsetY = (localSize.height - renderH) / 2;

    const u = (localX - offsetX) / renderW;
    const v = (localY - offsetY) / renderH;
    return {
      u: Math.min(1, Math.max(0, u)),
      v: Math.min(1, Math.max(0, v)),
    };
  };

  const tapPoint = useRef<{ u: number; v: number } | null>(null);

  /**
   * 手势会话状态。
   *
   * 只用 scale 这一套识别器：Flutter 明确禁止 pan + scale 同时挂载
   * （scale 是 pan 的超集，会直接抛 "Incorrect GestureDetector arguments"）。
   * 因此单指拖动和双指缩放都在 scale 回调里按 pointerCount 分流。
   */
  const gesture = useRef<{
    startU: number;
    startV: number;
    lastU: number;
    lastV: number;
    startX: number;
    startY: number;
    pointerCount: number;
    scale: number;
    time: number;
    dragging: boolean;
  } | null>(null);

  const lastMoveAt = useRef(0);

  const handleTapDown = (e: any) => {
    const p = toNormalized(e.dx, e.dy);
    if (p) tapPoint.current = p;
  };

  const handleTap = () => {
    const p = tapPoint.current;
    if (p) ControlService.sendClick(p.u, p.v);
  };

  const handleLongPress = () => {
    const p = tapPoint.current;
    if (p) ControlService.sendLongPress(p.u, p.v, 800);
  };

  const handleScaleStart = (e: any) => {
    const p = toNormalized(e.focalX, e.focalY);
    if (!p) return;
    gesture.current = {
      startU: p.u,
      startV: p.v,
      lastU: p.u,
      lastV: p.v,
      startX: e.focalX,
      startY: e.focalY,
      pointerCount: e.pointerCount ?? 1,
      scale: 1,
      time: Date.now(),
      dragging: false,
    };
    lastMoveAt.current = 0;
  };

  const handleScaleUpdate = (e: any) => {
    const g = gesture.current;
    if (!g) return;

    if (typeof e.scale === "number") g.scale = e.scale;
    const count = e.pointerCount ?? 1;
    if (count > g.pointerCount) g.pointerCount = count;

    // 双指：交给 onScaleEnd 一次性发 zoom，不做实时跟随
    if (count >= 2) return;

    const p = toNormalized(e.focalX, e.focalY);
    if (!p) return;
    g.lastU = p.u;
    g.lastV = p.v;

    if (!g.dragging) {
      // 位移超过 8px 才认定为拖拽，否则把这次手势留给 tap
      const dx = Math.abs(e.focalX - g.startX);
      const dy = Math.abs(e.focalY - g.startY);
      if (dx < 8 && dy < 8) return;
      g.dragging = true;
      ControlService.sendDragStart(g.startU, g.startV);
    }

    // 40ms 节流：拖拽坐标要走网络，发太密只会让接收端队列积压
    const now = Date.now();
    if (now - lastMoveAt.current < 40) return;
    lastMoveAt.current = now;

    ControlService.sendDragMove(p.u, p.v);
  };

  const handleScaleEnd = () => {
    const g = gesture.current;
    gesture.current = null;
    if (!g) return;

    // 双指缩放：一次性成型。continueStroke 要求前后 stroke 数量一致，
    // 无法在拖拽中途加手指，所以只能等手势结束再发一次 zoom。
    if (g.pointerCount >= 2) {
      if (Math.abs(g.scale - 1) < 0.15) return;
      const startSpan = 0.2;
      const endSpan = Math.min(0.9, Math.max(0.03, startSpan * g.scale));
      const duration = Math.min(800, Math.max(120, Date.now() - g.time));
      ControlService.sendPinch(g.startU, g.startV, startSpan, endSpan, duration);
      return;
    }

    if (g.dragging) {
      ControlService.sendDragEnd(g.lastU, g.lastV);
    }
    // 未拖动则什么都不做：点击由 onTap 负责
  };

  const handleBack = () => ControlService.sendBack();
  const handleHome = () => ControlService.sendHome();
  const handleRecent = () => ControlService.sendRecent();

  if (error) {
    return (
      <Scaffold backgroundColor={C.bg}>
        <Column
          mainAxisAlignment="center"
          crossAxisAlignment="center"
          padding={32}
        >
          <Container
            width={64}
            height={64}
            decoration={{ color: "#F871F81F", borderRadius: 22 }}
            alignment="center"
          >
            <Icon name="link_off" size={28} color={C.danger} />
          </Container>
          <SizedBox height={18} />
          <Text
            text={error}
            fontSize={16}
            fontWeight="w800"
            color={C.ink}
          />
          <SizedBox height={6} />
          <Text
            text="会话已结束，请返回重新连接"
            fontSize={12}
            color={C.inkSoft}
          />
          <GestureDetector onTap={() => navigator.pop()}>
            <Container
              margin={{ top: 26 }}
              padding={{ left: 28, right: 28, top: 13, bottom: 13 }}
              decoration={{ color: C.accent, borderRadius: 14 }}
            >
              <Text text="返回首页" fontSize={14} fontWeight="w800" color="#FFFFFF" />
            </Container>
          </GestureDetector>
        </Column>
      </Scaffold>
    );
  }

  return (
    <Scaffold backgroundColor={C.bg}>
      <Stack>
        {/* 画面区：全屏，不留 AppBar 遮挡 */}
        <Positioned left={0} right={0} top={0} bottom={0}>
          <VisibilityDetector
            onVisibilityChanged={(info) => {
              if (
                info.size.width !== localSize.width ||
                info.size.height !== localSize.height
              ) {
                setLocalSize(info.size);
              }
            }}
          >
            <GestureDetector
              onTapDown={(e: any) => handleTapDown(e)}
              onTap={() => handleTap()}
              onLongPress={() => handleLongPress()}
              onScaleStart={(e: any) => handleScaleStart(e)}
              onScaleUpdate={(e: any) => handleScaleUpdate(e)}
              onScaleEnd={() => handleScaleEnd()}
            >
              <Container
                alignment="center"
                width={localSize.width || 300}
                height={localSize.height || 600}
                color="transparent"
              >
                {activePrimary ? (
                  <VideoStage
                    activePrimary={activePrimary}
                    secondaryIds={secondaryIds}
                    onSelectPrimary={setPrimaryId}
                  />
                ) : (
                  <Column mainAxisAlignment="center" crossAxisAlignment="center">
                    <SizedBox width={26} height={26}>
                      <CircularProgressIndicator color={C.accent} />
                    </SizedBox>
                    <SizedBox height={18} />
                    <Text
                      text="正在接收画面"
                      fontSize={13}
                      fontWeight="w600"
                      color={C.inkSoft}
                    />
                    <SizedBox height={6} />
                    <Text
                      text="画面就绪后可直接点击操作"
                      fontSize={11}
                      color="#4A5872"
                    />
                  </Column>
                )}
              </Container>
            </GestureDetector>
          </VisibilityDetector>
        </Positioned>

        {/* 顶部悬浮信息条 */}
        {showControls && (
          <Positioned left={0} right={0} top={0}>
            <Container
              padding={{ left: 14, right: 14, top: 30, bottom: 12 }}
              decoration={deco({
                gradient: {
                  type: "linear",
                  colors: ["#080C16E6", "#080C1600"],
                  begin: "topCenter",
                  end: "bottomCenter",
                },
              })}
            >
              <Row mainAxisAlignment="spaceBetween" crossAxisAlignment="center">
                <Row crossAxisAlignment="center">
                  <GestureDetector onTap={() => navigator.pop()}>
                    <Container
                      width={34}
                      height={34}
                      decoration={{ color: C.chip, borderRadius: 12 }}
                      alignment="center"
                    >
                      <Icon name="arrow_back" size={18} color={C.ink} />
                    </Container>
                  </GestureDetector>
                  <SizedBox width={10} />
                  <Column crossAxisAlignment="start">
                    <Text
                      text={device?.name || "远程设备"}
                      fontSize={13}
                      fontWeight="w800"
                      color={C.ink}
                      maxLines={1}
                    />
                    <SizedBox height={3} />
                    <Row crossAxisAlignment="center">
                      <Container
                        width={5}
                        height={5}
                        decoration={{
                          color: activePrimary ? C.ok : C.inkSoft,
                          borderRadius: 3,
                        }}
                      />
                      <SizedBox width={5} />
                      <Text
                        text={activePrimary ? "P2P 直连中" : "等待画面"}
                        fontSize={10}
                        fontWeight="w600"
                        color={C.inkSoft}
                      />
                    </Row>
                  </Column>
                </Row>
                <FpsBadge enabled={showControls} />
              </Row>
            </Container>
          </Positioned>
        )}

        {/* 底部控制条 */}
        {showControls && (
          <Positioned left={14} right={14} bottom={26}>
            <Column>
              <Container
                padding={{ left: 6, right: 6, top: 4, bottom: 4 }}
                decoration={{
                  color: C.panel,
                  borderRadius: 24,
                  border: { width: 1, color: C.panelLine },
                  boxShadow: {
                    color: "#00000066",
                    blurRadius: 20,
                    offset: { dx: 0, dy: 8 },
                  },
                }}
              >
                <Row>
                  <DockItem icon="arrow_back" label="返回" onTap={handleBack} />
                  <DockItem icon="home" label="主页" onTap={handleHome} />
                  <DockItem icon="apps" label="多任务" onTap={handleRecent} />
                  <DockItem
                    icon="visibility_off"
                    label="隐藏"
                    onTap={() => setShowControls(false)}
                  />
                </Row>
              </Container>
            </Column>
          </Positioned>
        )}

        {/* 收起态：右下角唤回 */}
        {!showControls && (
          <Positioned bottom={30} right={16}>
            <GestureDetector onTap={() => setShowControls(true)}>
              <Container
                width={46}
                height={46}
                decoration={{
                  color: C.accent,
                  borderRadius: 23,
                  boxShadow: {
                    color: "#00000066",
                    blurRadius: 14,
                    offset: { dx: 0, dy: 6 },
                  },
                }}
                alignment="center"
              >
                <Icon name="settings" size={20} color="#FFFFFF" />
              </Container>
            </GestureDetector>
          </Positioned>
        )}
      </Stack>
    </Scaffold>
  );
}
