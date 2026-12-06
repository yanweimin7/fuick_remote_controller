package com.anylink.app

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import android.view.accessibility.AccessibilityManager
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * 无障碍控制插件：Dart ↔ 无障碍服务之间的唯一桥。
 *
 * 这里只做参数搬运与错误归一化，真正的注入逻辑在
 * [RemoteControlAccessibilityService] 里。坐标一律是**屏幕绝对像素**，
 * 归一化坐标的还原由 Dart 侧完成（它才知道自己在哪块屏幕上）。
 */
class AccessibilityControlPlugin(private val context: Context) :
    MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL_NAME = "accessibility_control"
        private const val TAG = "AccessibilityControl"

        /** 服务未连接（用户没开无障碍，或服务刚被系统回收） */
        private const val ERR_NOT_READY = "SERVICE_NOT_RUNNING"

        @JvmStatic
        fun registerWith(engine: FlutterEngine, context: Context) {
            val plugin = AccessibilityControlPlugin(context)
            MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL_NAME)
                .setMethodCallHandler(plugin)
        }
    }

    private val worker = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isAccessibilityEnabled" -> result.success(isAccessibilityEnabled())
            "isAccessibilityReady" -> result.success(isAccessibilityReady())
            "openAccessibilitySettings" -> openAccessibilitySettings(result)
            "getScreenMetrics" -> result.success(currentService()?.screenMetrics())

            "injectClick" -> withService(result) { service ->
                service.performClick(
                    call.doubleArg("x"),
                    call.doubleArg("y"),
                )
            }
            "injectSwipe" -> withService(result) { service ->
                service.performSwipe(
                    call.doubleArg("startX"),
                    call.doubleArg("startY"),
                    call.doubleArg("endX"),
                    call.doubleArg("endY"),
                    call.argument<Int>("duration") ?: 300,
                )
            }
            "injectLongPress" -> withService(result) { service ->
                service.performLongPress(
                    call.doubleArg("x"),
                    call.doubleArg("y"),
                    call.argument<Int>("duration") ?: 1000,
                )
            }
            "injectPinch" -> withService(result) { service ->
                service.performPinch(
                    call.doubleArg("centerX"),
                    call.doubleArg("centerY"),
                    call.doubleArg("startSpan"),
                    call.doubleArg("endSpan"),
                    call.argument<Int>("duration") ?: 300,
                )
            }

            // 拖拽是有状态会话：start → move* → end，中途可被超时自动收尾。
            // 返回 true 只代表「已受理」，不代表系统已执行。
            "injectDragStart" -> withService(result) { service ->
                service.dragStart(call.doubleArg("x"), call.doubleArg("y"))
                true
            }
            "injectDragMove" -> withService(result) { service ->
                service.dragMove(call.doubleArg("x"), call.doubleArg("y"))
                true
            }
            "injectDragEnd" -> withService(result) { service ->
                service.dragEnd(call.doubleArg("x"), call.doubleArg("y"))
                true
            }

            "injectKey" -> withService(result) { service ->
                performGlobalAction(service, call.argument<String>("key") ?: "")
            }
            "injectText" -> withService(result) { service ->
                service.inputText(call.argument<String>("text") ?: "")
            }

            // ---- 自动开启无障碍（一次性 adb 配对授权）----
            "isAutoEnableSupported" -> result.success(AutoAdbAccess.isSupported())
            "isSecureSettingsGranted" -> result.success(AutoAdbAccess.hasGrant(context))
            "isWirelessDebuggingEnabled" ->
                result.success(AutoAdbAccess.isWirelessDebuggingEnabled(context))
            "tryEnableAccessibility" ->
                result.success(AutoAdbAccess.enableAccessibility(context))
            "openDeveloperSettings" -> openDeveloperSettings(result)
            "pairAndGrantAccessibility" -> pairAndGrant(call, result)

            else -> result.notImplemented()
        }
    }

    // ==================== 状态查询 ====================

    private fun currentService(): RemoteControlAccessibilityService? =
        RemoteControlAccessibilityService.instance

    private fun isAccessibilityReady(): Boolean = currentService() != null

    /**
     * 查询「系统设置里是否已启用本服务」。
     *
     * 不能用 `instance != null` 判断：服务崩溃、或 App 刚启动尚未绑定时
     * instance 都是 null，但配置仍然是启用的 —— 用户跑到设置里看到明明开着，
     * App 却说没开，这是体验事故。`instance != null` 只用来问「此刻能否立即注入」。
     */
    private fun isAccessibilityEnabled(): Boolean {
        val manager = context.getSystemService(Context.ACCESSIBILITY_SERVICE)
            as? AccessibilityManager ?: return false

        val services = manager.getEnabledAccessibilityServiceList(
            AccessibilityServiceInfo.FEEDBACK_ALL_MASK
        )
        for (info in services) {
            val serviceInfo = info.resolveInfo?.serviceInfo ?: continue
            if (serviceInfo.packageName == context.packageName) return true
        }
        return false
    }

    private fun pairAndGrant(call: MethodCall, result: MethodChannel.Result) {
        val port = call.argument<Int>("port") ?: 0
        val code = call.argument<String>("code") ?: ""
        if (port <= 0 || code.isBlank()) {
            result.success(
                mapOf(
                    "success" to false,
                    "message" to "请输入配对端口和 6 位配对码",
                )
            )
            return
        }
        worker.execute {
            val response = AutoAdbAccess.pairAndGrant(context, port, code)
            mainHandler.post { result.success(response) }
        }
    }

    private fun openDeveloperSettings(result: MethodChannel.Result) {
        try {
            val intent = Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)
            intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
            context.startActivity(intent)
            result.success(true)
        } catch (e: Exception) {
            Log.e(TAG, "打开开发者选项失败", e)
            result.success(false)
        }
    }

    private fun openAccessibilitySettings(result: MethodChannel.Result) {
        try {
            val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
            intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
            context.startActivity(intent)
            result.success(true)
        } catch (e: Exception) {
            Log.e(TAG, "打开无障碍设置失败", e)
            result.success(false)
        }
    }

    // ==================== 工具 ====================

    private inline fun withService(
        result: MethodChannel.Result,
        block: (RemoteControlAccessibilityService) -> Boolean,
    ) {
        val service = currentService()
        if (service == null) {
            result.error(ERR_NOT_READY, "Accessibility service is not running", null)
            return
        }
        try {
            result.success(block(service))
        } catch (e: Exception) {
            Log.e(TAG, "注入执行失败", e)
            result.error("INJECT_FAILED", e.message, null)
        }
    }

    private fun performGlobalAction(
        service: RemoteControlAccessibilityService,
        key: String,
    ): Boolean = when (key) {
        "back" -> service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
        "home" -> service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_HOME)
        "recent" -> service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_RECENTS)
        "power" -> service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_POWER_DIALOG)
        "notification" ->
            service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_NOTIFICATIONS)
        "quick_settings" ->
            service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_QUICK_SETTINGS)
        else -> false
    }

    private fun MethodCall.doubleArg(key: String): Float =
        (argument<Double>(key) ?: 0.0).toFloat()
}
