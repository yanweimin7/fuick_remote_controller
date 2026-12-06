import React, { useState, useEffect, useRef } from "react";
import {
  Column,
  Container,
  Text,
  TextField,
  Row,
  Icon,
  SizedBox,
  Expanded,
  GestureDetector,
  SingleChildScrollView,
  SafeArea,
  Scaffold,
  CircularProgressIndicator,
  Stack,
  Positioned,
  useNavigator,
  DialogService,
} from "fuickjs";
import {
  NetworkService,
  type DiscoveredPeer,
} from "../services/network_service";
import { ControlService } from "../services/control_service";
import { SystemUiService } from "../services/system_ui_service";
import { WebRTCService } from "../services/webrtc_service";

/**
 * 版式：**两段式**，不是三张卡片堆叠。
 *
 *   上半屏   身份区（本机 ID）—— 留白多、字号大，是页面唯一的重心
 *   下半屏   操作面板（连接其他设备）—— 白底、上圆角、向上投影，像一张抽屉
 *
 * 中间用 Expanded 吃掉剩余空间，让两块各自成区，而不是被等距卡片切碎。
 * 键盘弹出时 Expanded 收缩、身份区内部滚动，操作面板始终贴着键盘上沿。
 *
 * 排版约束（踩过的坑，勿改回）：
 * 1. `margin` 只在 Container 上生效 —— Text / Row / Column 的解析器只处理
 *    `padding`，写给它们的 margin 会被静默丢弃。纵向间距一律用 SizedBox。
 * 2. Container 多子节点会被自动包进 Column（默认居中），需要显式
 *    `crossAxisAlignment="stretch"`。
 * 3. BoxDecoration 支持 gradient，但 TS 类型没声明，需要 deco() 收口。
 */
const C = {
  bg: "#F5F6FA",
  surface: "#FFFFFF",
  ink: "#0B1020",
  ink2: "#4A5468",
  muted: "#8B93A7",
  faint: "#B6BDCC",
  hair: "#E7E9F2",
  field: "#F4F5FA",
  accent: "#4F46E5",
  ok: "#12B76A",
  warn: "#F59E0B",
  danger: "#EF4444",
};

const deco = (d: Record<string, any>) => d as any;

/** 采集源选项。value 需与 Dart 侧 MediaSourceType.wireId 一致 */
const SOURCE_OPTIONS = [
  { value: "screen", label: "屏幕", icon: "screen_share" },
  { value: "camera", label: "摄像头", icon: "videocam" },
  { value: "screen,camera", label: "双画面", icon: "picture_in_picture_alt" },
];

/** 6 位数字拆成 3+3，更好认也更好念 */
function formatId(id: string): string {
  if (/^\d{6}$/.test(id)) return `${id.slice(0, 3)} ${id.slice(3)}`;
  return id;
}

function statusTone(status: string): string {
  if (/失败|错误|无效|拒绝|不可用/.test(status)) return C.danger;
  if (status === "准备连接" || status === "就绪" || status === "被控制中") {
    return C.ok;
  }
  return C.warn;
}

/** 顶栏状态：圆点 + 一行小字，不做描边胶囊（页面会变吵） */
function StatusInline({ status }: { status: string }) {
  return (
    <Row crossAxisAlignment="center">
      <Container
        width={6}
        height={6}
        decoration={{ color: statusTone(status), borderRadius: 3 }}
      />
      <SizedBox width={6} />
      <Text
        text={status}
        fontSize={11}
        fontWeight="w600"
        color={C.ink2}
        maxLines={1}
      />
    </Row>
  );
}

export default function AnyLinkHomePage() {
  const navigator = useNavigator();
  const [targetId, setTargetId] = useState("");
  const [myId, setMyId] = useState("------");
  const [status, setStatus] = useState("初始化中");
  const [isConnecting, setIsConnecting] = useState(false);
  const [remoteConnected, setRemoteConnected] = useState(false);
  const [copied, setCopied] = useState(false);
  // 'screen' | 'camera' | 'screen,camera'
  const [captureMode, setCaptureMode] = useState("screen");

  // 局域网发现结果
  const [peers, setPeers] = useState<DiscoveredPeer[]>([]);
  // P2P（设备 ID 会合）与局域网（mDNS 自动发现）分开展示
  const [activeTab, setActiveTab] = useState<"p2p" | "lan">("p2p");
  const [connectingPeerId, setConnectingPeerId] = useState<string | null>(null);

  // 被控端：等待用户确认的授权请求
  const [pendingRequest, setPendingRequest] = useState<{
    sourceId?: string;
    captureMode?: string;
  } | null>(null);
  // 被控端：正在控制本机的设备 ID
  const [controlledBy, setControlledBy] = useState<string | null>(null);
  // 被控端：无障碍是否已连接可注入。未开启时对方只能看、不能操作
  const [accessibilityReady, setAccessibilityReady] = useState(true);
  const accessibilityReadyRef = useRef(true);

  // Android：一次性 adb 配对授权后，连接被控时自动开启无障碍
  const [autoEnableSupported, setAutoEnableSupported] = useState(false);
  const [autoEnableGranted, setAutoEnableGranted] = useState(false);
  const [showAdbSetup, setShowAdbSetup] = useState(false);
  const [pairPort, setPairPort] = useState("");
  const [pairCode, setPairCode] = useState("");
  const [pairBusy, setPairBusy] = useState(false);
  const [pairMessage, setPairMessage] = useState("");
  // 弹框是否已展示。用 ref 而非 state：连点/重复 offer 时 state 还没提交，
  // 用 ref 才能立刻把后续请求挡掉，避免弹框叠着弹框。
  const dialogShownRef = useRef(false);
  const copyTimerRef = useRef<any>(null);

  const requestModeLabel = (mode?: string): string => {
    if (mode === "camera") return "摄像头";
    if (mode === "screen,camera") return "屏幕与摄像头";
    return "屏幕画面";
  };

  useEffect(() => {
    // 首页浅色底，状态栏图标用深色（控制页返回时也会重置一次）
    SystemUiService.setDark(false);

    initSignaling();
    loadHistory();

    // 自动开启无障碍：是否支持（Android 11+）与是否已授权；其他平台降级为 false。
    ControlService.isAutoEnableSupported()
      .then((supported) => {
        setAutoEnableSupported(supported);
        if (!supported) return;
        ControlService.isSecureSettingsGranted()
          .then(setAutoEnableGranted)
          .catch(() => {});
      })
      .catch(() => setAutoEnableSupported(false));

    // 局域网设备列表：先拉快照，再监听增量。
    const removePeersListener = NetworkService.onPeersChanged(setPeers);
    NetworkService.getPeers()
      .then(setPeers)
      .catch((e) => console.error("getPeers failed:", e));

    // 被控端：有人连上 / 断开
    const removeClientListener = ControlService.onClientConnected((data) => {
      console.log("[controlee] onClientConnected", JSON.stringify(data));
      if (data.status === "connected") {
        setRemoteConnected(true);
        setControlledBy(data?.client?.deviceId ?? null);
        setStatus("正在被远程控制");
        // 之前授权过就自动开启，不等用户再点；未授权时保留黄色引导。
        ControlService.tryEnableAccessibility()
          .then((ok) => {
            if (ok) console.log("[controlee] 已自动开启无障碍");
          })
          .catch((e) =>
            console.error("[controlee] 自动开启无障碍失败:", e)
          );
      } else if (data.status === "disconnected") {
        setRemoteConnected(false);
        setControlledBy(null);
        setStatus("准备连接");
        accessibilityReadyRef.current = true;
        setAccessibilityReady(true);
      }
    });

    // 被控端：收到控制请求 → 弹框询问用户
    const removeRequestListener = ControlService.onControlRequest((data) => {
      if (dialogShownRef.current) {
        console.log("[controlee] 弹框已在展示，忽略重复请求", data);
        return;
      }
      setPendingRequest(data);
    });

    // 主叫端：被拒
    const removeRejectedListener = ControlService.onControlRejected(() => {
      setIsConnecting(false);
      setStatus("对方拒绝了连接请求");
    });

    // 被控端：主叫在授权前取消（拨号超时 / 主动退出）
    const removeCancelledListener = ControlService.onControlCancelled(() => {
      setPendingRequest(null);
      setStatus("请求已取消");
      try {
        DialogService.dismiss(false);
      } catch (e) {
        console.error("dismiss control request dialog failed:", e);
      }
    });

    return () => {
      removeClientListener();
      removeRequestListener();
      removeRejectedListener();
      removeCancelledListener();
      removePeersListener();
      if (copyTimerRef.current) clearTimeout(copyTimerRef.current);
      NetworkService.disconnectSignaling();
    };
  }, []);

  // 弹框由 pendingRequest 驱动，单独一个 effect 处理异步交互。
  // 不能塞进上面的初始化 effect：那里的 cleanup 会在 state 变化时重跑，
  // 正在 await 的 showModal 会被取消。
  useEffect(() => {
    if (!pendingRequest) return;

    let cancelled = false;

    (async () => {
      dialogShownRef.current = true;
      try {
        const allow = await DialogService.showModal({
          title: "远程控制请求",
          content: `设备 ${pendingRequest.sourceId ?? "未知"} 请求控制本机，`
            + `将共享${requestModeLabel(pendingRequest.captureMode)}。是否允许？`,
          showCancel: true,
          cancelText: "拒绝",
          confirmText: "允许",
        });
        if (cancelled) return;
        await ControlService.respondControlRequest(allow === true);
      } catch (e) {
        console.error("respondControlRequest failed:", e);
      } finally {
        dialogShownRef.current = false;
        if (!cancelled) {
          setPendingRequest(null);
          // 先回"准备连接"：拒绝即定局；允许则等 onClientConnected 切被控态
          setStatus("准备连接");
        }
      }
    })();

    return () => {
      cancelled = true;
    };
  }, [pendingRequest]);

  const initSignaling = async () => {
    setStatus("连接中");
    // 设备 ID 是本地身份（也是本机 MQTT topic 的名字），与云端连通性无关。
    // 必须先取：若挂在 connectSignaling 成功之后，broker 不可达时 ID 会永远
    // 停在"加载中..."，用户既拿不到要分享的 ID，也看不出是网络问题。
    try {
      const id = await NetworkService.getDeviceId();
      if (id) setMyId(id);
    } catch (e) {
      console.error("getDeviceId failed:", e);
    }

    const connected = await NetworkService.connectSignaling("controller");
    setStatus(connected ? "准备连接" : "云端不可用");

    NetworkService.getPeers()
      .then(setPeers)
      .catch((e) => console.error("getPeers failed:", e));
  };

  const loadHistory = async () => {
    const lastId = (globalThis as any).localStorage.getItem("lastTargetId");
    if (lastId) setTargetId(lastId);
  };

  const handleCopy = async () => {
    const ok = await ControlService.copyToClipboard(myId);
    if (!ok) return;
    setCopied(true);
    if (copyTimerRef.current) clearTimeout(copyTimerRef.current);
    copyTimerRef.current = setTimeout(() => setCopied(false), 1600);
  };

  const handleConnect = async () => {
    if (!targetId || targetId.length < 6) {
      setStatus("ID 无效");
      return;
    }

    setIsConnecting(true);
    setStatus(`连接 ${targetId} 中`);

    (globalThis as any).localStorage.setItem("lastTargetId", targetId);

    try {
      const success = await NetworkService.connectToDevice(targetId, captureMode);

      if (success) {
        navigator.push("/controller/control", {
          device: { ip: "P2P", name: `设备 ${targetId}`, id: targetId },
          captureMode,
        });
        setIsConnecting(false);
        setStatus("就绪");
      } else {
        setStatus("连接请求失败");
        setIsConnecting(false);
      }
    } catch (e) {
      console.error("Connect error:", e);
      setStatus("连接错误");
      setIsConnecting(false);
    }
  };

  /** 局域网直连：直接带 host/port 连接，不经过任何服务器。 */
  const handleConnectPeer = async (peer: DiscoveredPeer) => {
    if (!peer.host || !peer.port || isConnecting) return;

    setIsConnecting(true);
    setConnectingPeerId(peer.id);
    setStatus(`连接 ${peer.name ?? peer.id} 中`);

    try {
      const success = await NetworkService.connectToPeer(peer, captureMode);
      if (success) {
        navigator.push("/controller/control", {
          device: {
            ip: peer.host,
            name: peer.name ?? `设备 ${peer.id}`,
            id: peer.id,
          },
          captureMode,
        });
        setStatus("就绪");
      } else {
        setStatus("局域网连接失败");
      }
    } catch (e) {
      console.error("connect peer error:", e);
      setStatus("连接错误");
    } finally {
      setIsConnecting(false);
      setConnectingPeerId(null);
    }
  };

  /** 连接期间轮询无障碍状态：未开启时持续引导，开启后立即撤掉提示。 */
  useEffect(() => {
    if (!remoteConnected) return;
    let cancelled = false;
    const check = async () => {
      try {
        const ready = await ControlService.isAccessibilityReady();
        if (cancelled) return;
        if (ready !== accessibilityReadyRef.current) {
          accessibilityReadyRef.current = ready;
          setAccessibilityReady(ready);
          // 刚开启：重新上报屏幕度量，控制端坐标立刻可用
          if (ready) ControlService.refreshScreenInfo();
        }
      } catch (e) {
        console.error("isAccessibilityReady failed:", e);
      }
    };
    check();
    const timer = setInterval(check, 2000);
    return () => {
      cancelled = true;
      clearInterval(timer);
    };
  }, [remoteConnected]);

  const handleOpenAccessibility = async () => {
    const ok = await ControlService.openAccessibilitySettings();
    if (!ok) setStatus("请到系统设置开启无障碍");
  };

  const handlePairAndGrant = async () => {
    const port = parseInt(pairPort.trim(), 10);
    const code = pairCode.trim();
    if (!port || !/^\d{6}$/.test(code)) {
      setPairMessage("请输入正确的端口和 6 位配对码");
      return;
    }
    setPairBusy(true);
    setPairMessage("正在配对并授权，请稍候…");
    try {
      const res = await ControlService.pairAndGrantAccessibility(port, code);
      if (res.success) {
        setAutoEnableGranted(true);
        setPairMessage("授权成功，无障碍已自动开启");
        setPairCode("");
      } else {
        setPairMessage(
          res.message || "配对失败，请确认无线调试已开启、配对码未过期"
        );
      }
    } catch (e) {
      console.error("pairAndGrant failed:", e);
      setPairMessage("配对失败，请确认无线调试已开启");
    } finally {
      setPairBusy(false);
    }
  };

  const handleOpenDeveloperSettings = () => {
    ControlService.openDeveloperSettings().catch(() => {});
  };

  const handleStopSharing = async () => {
    await WebRTCService.stopCall();
    await ControlService.disconnect();
    setRemoteConnected(false);
    setStatus("准备连接");
  };

  const pillStatus = remoteConnected
    ? "被控制中"
    : pendingRequest
      ? "待确认"
      : status;
  const canConnect = targetId.length >= 6;
  const nearbyPeers = peers.filter((p) => p.id !== myId && p.host && p.port);

  return (
    <Scaffold backgroundColor={C.bg}>
      {/* 没有 AppBar，必须自己避让状态栏 */}
      <SafeArea bottom={false}>
        <Stack>
        <Column crossAxisAlignment="stretch">
          {/* ── 顶栏 ── */}
          <Row
            mainAxisAlignment="spaceBetween"
            crossAxisAlignment="center"
            padding={{ left: 22, right: 22, top: 16, bottom: 6 }}
          >
            <Text text="AnyLink" fontSize={19} fontWeight="w900" color={C.ink} />
            <StatusInline status={pillStatus} />
          </Row>

          {/* 被控中 / 待确认：紧贴顶栏的窄带，不打断下面布局 */}
          {remoteConnected ? (
            <Container
              margin={{ left: 16, right: 16, top: 8 }}
              padding={{ left: 14, right: 10, top: 10, bottom: 10 }}
              decoration={{
                color: "#FEF2F2",
                borderRadius: 14,
                border: { width: 1, color: "#FECACA" },
              }}
            >
              <Row crossAxisAlignment="center">
                <Icon name="visibility" size={15} color={C.danger} />
                <SizedBox width={8} />
                <Expanded>
                  <Column crossAxisAlignment="start">
                    <Text
                      text="正在被远程控制"
                      fontSize={13}
                      fontWeight="w800"
                      color="#991B1B"
                    />
                    <SizedBox height={1} />
                    <Text
                      text={
                        controlledBy
                          ? `控制端 ${controlledBy}`
                          : "对方正在查看并操作本机"
                      }
                      fontSize={10}
                      color="#B91C1C"
                      maxLines={1}
                    />
                  </Column>
                </Expanded>
                <GestureDetector onTap={handleStopSharing}>
                  <Container
                    padding={{ left: 12, right: 12, top: 7, bottom: 7 }}
                    decoration={{ color: C.danger, borderRadius: 10 }}
                  >
                    <Text
                      text="结束"
                      fontSize={11}
                      fontWeight="w800"
                      color="#FFFFFF"
                    />
                  </Container>
                </GestureDetector>
              </Row>
            </Container>
          ) : pendingRequest ? (
            <Container
              margin={{ left: 16, right: 16, top: 8 }}
              padding={{ left: 14, right: 14, top: 10, bottom: 10 }}
              decoration={{
                color: "#FFFBEB",
                borderRadius: 14,
                border: { width: 1, color: "#FDE68A" },
              }}
            >
              <Row crossAxisAlignment="center">
                <Icon name="hourglass_empty" size={15} color={C.warn} />
                <SizedBox width={8} />
                <Text
                  text={`设备 ${pendingRequest.sourceId ?? "未知"} 请求控制本机`}
                  fontSize={11}
                  color="#92400E"
                  maxLines={1}
                />
              </Row>
            </Container>
          ) : null}

          {/* 被控中但无障碍未开启：对方只能看、点不动，必须明确引导 */}
          {remoteConnected && !accessibilityReady ? (
            <Container
              margin={{ left: 16, right: 16, top: 8 }}
              padding={{ left: 14, right: 10, top: 10, bottom: 10 }}
              decoration={{
                color: "#FFFBEB",
                borderRadius: 14,
                border: { width: 1, color: "#FDE68A" },
              }}
            >
              <Row crossAxisAlignment="center">
                <Icon name="accessibility" size={15} color={C.warn} />
                <SizedBox width={8} />
                <Expanded>
                  <Column crossAxisAlignment="start">
                    <Text
                      text="未开启无障碍，对方无法操作本机"
                      fontSize={12}
                      fontWeight="w800"
                      color="#92400E"
                    />
                    <SizedBox height={2} />
                    <Text
                      text="画面可以查看，但点击/滑动不会生效"
                      fontSize={10}
                      color="#B45309"
                      maxLines={2}
                    />
                  </Column>
                </Expanded>
                <GestureDetector onTap={handleOpenAccessibility}>
                  <Container
                    padding={{ left: 12, right: 12, top: 7, bottom: 7 }}
                    decoration={{ color: C.warn, borderRadius: 10 }}
                  >
                    <Text
                      text="去开启"
                      fontSize={11}
                      fontWeight="w800"
                      color="#FFFFFF"
                    />
                  </Container>
                </GestureDetector>
              </Row>
            </Container>
          ) : null}

          {/* ── 身份区 ──
              远程协助类界面的惯例：巨大的 ID 直接放在浅底上、四周大量留白。
              不加卡片、不加描边 —— 数字本身就是唯一的重心。
              上区被压缩时（键盘弹出）由 SingleChildScrollView 接管滚动。 */}
          <Expanded>
            <Column mainAxisAlignment="center" crossAxisAlignment="stretch">
              <SingleChildScrollView>
                <Column crossAxisAlignment="stretch" padding={{ left: 26, right: 26 }}>
                  <Text
                    text="本机 ID"
                    fontSize={12}
                    fontWeight="w700"
                    color="#7C8598"
                    textAlign="center"
                  />
                  <SizedBox height={12} />
                  <Text
                    text={formatId(myId)}
                    fontSize={54}
                    fontWeight="w900"
                    color={C.ink}
                    textAlign="center"
                    maxLines={1}
                  />

                  <SizedBox height={22} />
                  <Row mainAxisAlignment="center">
                    <GestureDetector onTap={handleCopy}>
                      <Container
                        padding={{ left: 14, right: 16, top: 9, bottom: 9 }}
                        decoration={{
                          color: copied ? "#E8F7EF" : C.surface,
                          borderRadius: 20,
                          border: {
                            width: 1,
                            color: copied ? "#A7E3C4" : C.hair,
                          },
                        }}
                      >
                        <Row crossAxisAlignment="center">
                          <Icon
                            name={copied ? "check_circle" : "content_copy"}
                            size={15}
                            color={copied ? C.ok : C.ink2}
                          />
                          <SizedBox width={7} />
                          <Text
                            text={copied ? "已复制" : "复制 ID"}
                            fontSize={12}
                            fontWeight="w700"
                            color={copied ? "#0E7A4A" : C.ink2}
                          />
                        </Row>
                      </Container>
                    </GestureDetector>
                  </Row>

                  <SizedBox height={20} />
                  <Text
                    text="让对方输入这串数字来请求控制，你确认后才开始共享"
                    fontSize={12}
                    color={C.muted}
                    textAlign="center"
                  />

                  <SizedBox height={26} />
                  <Row mainAxisAlignment="center">
                    <Icon name="verified_user" size={12} color={C.faint} />
                    <SizedBox width={6} />
                    <Text
                      text="点对点直连，画面不经服务器中转"
                      fontSize={11}
                      color={C.faint}
                    />
                  </Row>

                  {autoEnableSupported ? (
                    <Column crossAxisAlignment="center">
                      <SizedBox height={12} />
                      <GestureDetector
                        onTap={() => {
                          setPairMessage("");
                          setShowAdbSetup(true);
                        }}
                      >
                        <Row mainAxisAlignment="center" crossAxisAlignment="center">
                          <Icon
                            name={autoEnableGranted ? "check_circle" : "accessibility"}
                            size={12}
                            color={autoEnableGranted ? C.ok : C.accent}
                          />
                          <SizedBox width={6} />
                          <Text
                            text={
                              autoEnableGranted
                                ? "无障碍会自动开启"
                                : "自动开启无障碍"
                            }
                            fontSize={11}
                            fontWeight="w700"
                            color={autoEnableGranted ? C.ok : C.accent}
                          />
                        </Row>
                      </GestureDetector>
                    </Column>
                  ) : null}
                </Column>
              </SingleChildScrollView>
            </Column>
          </Expanded>

          {/* ── 操作面板：白色抽屉，贴底 ── */}
          <Container
            padding={{ left: 20, right: 20, top: 20, bottom: 26 }}
            decoration={deco({
              color: C.surface,
              borderRadius: { topLeft: 26, topRight: 26 },
              boxShadow: {
                color: "#0B102014",
                blurRadius: 24,
                offset: { dx: 0, dy: -8 },
              },
            })}
          >
            <Column crossAxisAlignment="stretch">
              {/* 抽屉把手：一条小横杠，让这块读起来是"面板"而不是"卡片" */}
              <Row mainAxisAlignment="center">
                <Container
                  width={36}
                  height={4}
                  decoration={{ color: "#E1E4EE", borderRadius: 2 }}
                />
              </Row>
              <SizedBox height={16} />

              <Row mainAxisAlignment="spaceBetween" crossAxisAlignment="center">
                <Text
                  text="连接其他设备"
                  fontSize={15}
                  fontWeight="w800"
                  color={C.ink}
                />
              </Row>

              <SizedBox height={12} />

              {/* 两种直连方式分开展示：
                  - P2P：输入设备 ID，由信令会合后打洞直连；
                  - 局域网：mDNS 自动发现同网设备，点一下就直连。 */}
              <Row>
                {[
                  { value: "p2p", label: "P2P 直连", icon: "cloud_done" },
                  { value: "lan", label: "局域网直连", icon: "wifi" },
                ].map((tab, index) => {
                  const selected = activeTab === tab.value;
                  return (
                    <Expanded key={tab.value}>
                      <Container margin={{ right: index === 0 ? 8 : 0 }}>
                        <GestureDetector
                          onTap={() =>
                            setActiveTab(tab.value as "p2p" | "lan")
                          }
                        >
                          <Container
                            padding={{ top: 10, bottom: 10 }}
                            decoration={{
                              color: selected ? "#EEF0FF" : C.field,
                              borderRadius: 13,
                              border: {
                                width: 1,
                                color: selected ? "#C7CBFF" : C.hair,
                              },
                            }}
                          >
                            <Row
                              mainAxisAlignment="center"
                              crossAxisAlignment="center"
                            >
                              <Icon
                                name={tab.icon}
                                size={15}
                                color={selected ? C.accent : C.muted}
                              />
                              <SizedBox width={6} />
                              <Text
                                text={tab.label}
                                fontSize={12}
                                fontWeight="w800"
                                color={selected ? C.accent : C.ink2}
                              />
                            </Row>
                          </Container>
                        </GestureDetector>
                      </Container>
                    </Expanded>
                  );
                })}
              </Row>

              <SizedBox height={14} />

              {/* 局域网：mDNS 发现到就能点，完全不走服务器。 */}
              {activeTab === "lan" && nearbyPeers.length === 0 ? (
                <Container
                  padding={{ left: 14, right: 14, top: 14, bottom: 14 }}
                  decoration={{ color: C.field, borderRadius: 13 }}
                >
                  <Column crossAxisAlignment="start">
                    <Text
                      text="正在搜索同一 Wi-Fi 下的设备…"
                      fontSize={12}
                      fontWeight="w700"
                      color={C.ink2}
                    />
                    <SizedBox height={4} />
                    <Text
                      text="没发现设备时，请确认两端连接同一个网络"
                      fontSize={10}
                      color={C.muted}
                    />
                  </Column>
                </Container>
              ) : null}

              {activeTab === "lan" && nearbyPeers.length > 0 ? (
                <Column crossAxisAlignment="stretch">
                  <Row mainAxisAlignment="spaceBetween" crossAxisAlignment="center">
                    <Text
                      text="附近设备"
                      fontSize={11}
                      fontWeight="w700"
                      color={C.muted}
                    />
                    <Text
                      text={`${nearbyPeers.length} 台`}
                      fontSize={10}
                      fontWeight="w700"
                      color={C.ok}
                    />
                  </Row>
                  <SizedBox height={8} />
                  <SingleChildScrollView scrollDirection="horizontal">
                    <Row>
                      {nearbyPeers.map((peer) => {
                        const busy = connectingPeerId === peer.id;
                        return (
                          <Container key={peer.id} margin={{ right: 8 }}>
                            <GestureDetector
                              onTap={
                                isConnecting
                                  ? () => {}
                                  : () => handleConnectPeer(peer)
                              }
                            >
                              <Container
                                width={156}
                                padding={{
                                  left: 12,
                                  right: 10,
                                  top: 10,
                                  bottom: 10,
                                }}
                                decoration={{
                                  color: C.field,
                                  borderRadius: 13,
                                  border: { width: 1, color: C.hair },
                                }}
                              >
                                <Row crossAxisAlignment="center">
                                  <Icon
                                    name={
                                      peer.platform === "ios" ||
                                      peer.platform === "macos"
                                        ? "computer"
                                        : "phone_android"
                                    }
                                    size={17}
                                    color={C.accent}
                                  />
                                  <SizedBox width={8} />
                                  <Expanded>
                                    <Column crossAxisAlignment="start">
                                      <Text
                                        text={peer.name ?? peer.id}
                                        fontSize={12}
                                        fontWeight="w800"
                                        color={C.ink}
                                        maxLines={1}
                                      />
                                      <SizedBox height={1} />
                                      <Text
                                        text={
                                          busy
                                            ? "连接中..."
                                            : `${peer.platform ?? "unknown"} · ${peer.id}`
                                        }
                                        fontSize={9}
                                        color={C.muted}
                                        maxLines={1}
                                      />
                                    </Column>
                                  </Expanded>
                                  {busy ? (
                                    <SizedBox width={12} height={12}>
                                      <CircularProgressIndicator color={C.accent} />
                                    </SizedBox>
                                  ) : (
                                    <Icon
                                      name="keyboard_arrow_right"
                                      size={16}
                                      color={C.faint}
                                    />
                                  )}
                                </Row>
                              </Container>
                            </GestureDetector>
                          </Container>
                        );
                      })}
                    </Row>
                  </SingleChildScrollView>
                  <SizedBox height={12} />
                </Column>
              ) : null}

              {/* P2P：输入 6 位设备 ID，由信令会合后直连 */}
              {activeTab === "p2p" ? (
                <Row crossAxisAlignment="center">
                  <Expanded>
                    <Container
                      padding={{ left: 14, right: 14, top: 6, bottom: 6 }}
                      decoration={{ color: C.field, borderRadius: 14 }}
                    >
                      <TextField
                        text={targetId}
                        hintText="对方设备 ID"
                        onChanged={setTargetId}
                        keyboardType="number"
                        maxLines={1}
                        border="none"
                      />
                    </Container>
                  </Expanded>
                  <SizedBox width={10} />
                  <GestureDetector onTap={isConnecting ? () => {} : handleConnect}>
                    <Container
                      width={76}
                      height={50}
                      alignment="center"
                      decoration={{
                        color: canConnect && !isConnecting
                          ? C.accent
                          : "#C9CEDC",
                        borderRadius: 14,
                      }}
                    >
                      {isConnecting ? (
                        <SizedBox width={18} height={18}>
                          <CircularProgressIndicator color="#FFFFFF" />
                        </SizedBox>
                      ) : (
                        <Text
                          text="连接"
                          fontSize={14}
                          fontWeight="w800"
                          color="#FFFFFF"
                        />
                      )}
                    </Container>
                  </GestureDetector>
                </Row>
              ) : null}

              <SizedBox height={18} />

              {/* 采集源：三选一，选中态用实心主色，避免"浅色看不出选中" */}
              <Row>
                {SOURCE_OPTIONS.map((option, index) => {
                  const selected = captureMode === option.value;
                  return (
                    <Expanded key={option.value}>
                      <Container
                        margin={{
                          right: index === SOURCE_OPTIONS.length - 1 ? 0 : 8,
                        }}
                      >
                        <GestureDetector
                          onTap={() => setCaptureMode(option.value)}
                        >
                          <Container
                            padding={{ top: 10, bottom: 10 }}
                            decoration={{
                              color: selected ? C.accent : C.field,
                              borderRadius: 13,
                              border: {
                                width: 1,
                                color: selected ? C.accent : C.hair,
                              },
                            }}
                          >
                            <Column crossAxisAlignment="center">
                              <Icon
                                name={option.icon}
                                size={17}
                                color={selected ? "#FFFFFF" : C.muted}
                              />
                              <SizedBox height={5} />
                              <Text
                                text={option.label}
                                fontSize={11}
                                fontWeight="w700"
                                color={selected ? "#FFFFFF" : C.ink2}
                              />
                            </Column>
                          </Container>
                        </GestureDetector>
                      </Container>
                    </Expanded>
                  );
                })}
              </Row>

              <SizedBox height={14} />
              <Text
                text="连接后对方需在本机确认，才会开始共享画面"
                fontSize={10}
                color="#9AA3B5"
              />
            </Column>
          </Container>
        </Column>

        {/* 一次性配对授权：用系统无线调试弹窗里的端口 + 配对码换取自动开启能力 */}
        {showAdbSetup ? (
          <Positioned left={0} right={0} top={0} bottom={0}>
            <Container
              padding={{ left: 18, right: 18, top: 76, bottom: 24 }}
              decoration={{ color: "#0B102066" }}
            >
              <Container
                padding={{ left: 18, right: 18, top: 16, bottom: 16 }}
                decoration={deco({
                  color: C.surface,
                  borderRadius: 20,
                  boxShadow: {
                    color: "#0B102026",
                    blurRadius: 30,
                    offset: { dx: 0, dy: 12 },
                  },
                })}
              >
                <Column crossAxisAlignment="stretch">
                  <Row mainAxisAlignment="spaceBetween" crossAxisAlignment="center">
                    <Text
                      text="自动开启无障碍"
                      fontSize={16}
                      fontWeight="w900"
                      color={C.ink}
                    />
                    <GestureDetector onTap={() => setShowAdbSetup(false)}>
                      <Icon name="close" size={18} color={C.muted} />
                    </GestureDetector>
                  </Row>

                  <SizedBox height={10} />
                  <Text
                    text="建议用分屏同时显示本页和设置页（弹窗一关配对码就失效）。打开 设置 → 开发者选项 → 无线调试 →「使用配对码配对设备」，把弹窗里的端口和 6 位配对码填到下面。"
                    fontSize={11}
                    color={C.ink2}
                  />

                  <SizedBox height={12} />
                  <Container
                    padding={{ left: 14, right: 14, top: 4, bottom: 4 }}
                    decoration={{ color: C.field, borderRadius: 12 }}
                  >
                    <TextField
                      text={pairPort}
                      hintText="配对端口，如 37123"
                      keyboardType="number"
                      maxLines={1}
                      border="none"
                      onChanged={setPairPort}
                    />
                  </Container>

                  <SizedBox height={8} />
                  <Container
                    padding={{ left: 14, right: 14, top: 4, bottom: 4 }}
                    decoration={{ color: C.field, borderRadius: 12 }}
                  >
                    <TextField
                      text={pairCode}
                      hintText="6 位配对码"
                      keyboardType="number"
                      maxLines={1}
                      border="none"
                      onChanged={setPairCode}
                    />
                  </Container>

                  <SizedBox height={12} />
                  <GestureDetector onTap={pairBusy ? () => {} : handlePairAndGrant}>
                    <Container
                      height={44}
                      alignment="center"
                      decoration={{
                        color: pairBusy ? "#C9CEDC" : C.accent,
                        borderRadius: 12,
                      }}
                    >
                      {pairBusy ? (
                        <SizedBox width={16} height={16}>
                          <CircularProgressIndicator color="#FFFFFF" />
                        </SizedBox>
                      ) : (
                        <Text
                          text="配对并授权"
                          fontSize={13}
                          fontWeight="w800"
                          color="#FFFFFF"
                        />
                      )}
                    </Container>
                  </GestureDetector>

                  {pairMessage ? (
                    <Column crossAxisAlignment="stretch">
                      <SizedBox height={10} />
                      <Text
                        text={pairMessage}
                        fontSize={11}
                        color={
                          pairMessage.indexOf("成功") >= 0 ? C.ok : C.warn
                        }
                      />
                    </Column>
                  ) : null}

                  <SizedBox height={10} />
                  <GestureDetector onTap={handleOpenDeveloperSettings}>
                    <Text
                      text="先去打开开发者选项 / 无线调试"
                      fontSize={11}
                      color={C.accent}
                      textAlign="center"
                    />
                  </GestureDetector>
                </Column>
              </Container>
            </Container>
          </Positioned>
        ) : null}
        </Stack>
      </SafeArea>
    </Scaffold>
  );
}
