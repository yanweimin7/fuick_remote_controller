package com.anylink.app

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Context
import android.content.res.Resources
import android.graphics.Path
import android.graphics.PointF
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.util.DisplayMetrics
import android.util.Log
import android.view.Display
import android.view.Surface
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/**
 * 远程控制无障碍服务：手势注入的唯一执行点。
 *
 * 线程模型：
 * - tap / swipe / longPress / pinch 无状态，调用方（MethodChannel 主线程）直接执行。
 *   单次 dispatchGesture 只是一次提交，耗时在百微秒级，不必切线程。
 * - 拖拽是**有状态会话**（continueStroke 必须串行、且只能在上一段结束后续接），
 *   因此独占一个 HandlerThread，所有状态只在该线程读写。
 *
 * 并发保护：拖拽进行中拒绝其他手势 —— 系统同一时刻只允许一个 gesture 生效，
 * 并发 dispatch 会 cancel 掉拖拽会话，表现为「拖着拖着突然松手」。
 */
class RemoteControlAccessibilityService : AccessibilityService() {

    companion object {
        private const val TAG = "RemoteControlAccessibility"

        /** 拖拽每段时长。太短增加调度开销，太长手感发黏 */
        private const val DRAG_SEGMENT_MS = 40L

        /** 拖拽无新坐标多久后强制收尾。网络断了不释放会让触摸点永久按住 */
        private const val DRAG_IDLE_TIMEOUT_MS = 3000L

        var instance: RemoteControlAccessibilityService? = null
    }

    private var workerThread: HandlerThread? = null
    private var worker: Handler? = null

    // ---- 拖拽会话状态（仅 worker 线程访问）----
    private var dragStroke: GestureDescription.StrokeDescription? = null
    private var dragPending: PointF? = null
    private var dragBusy = false
    private var dragEnding = false
    private var lastX = 0f
    private var lastY = 0f

    /** 供无状态手势判断是否该拒绝。跨线程读，用 volatile */
    @Volatile
    private var dragActive = false

    // ---- API 24/25 的降级路径（仅 worker 线程访问）----
    // StrokeDescription(Path, start, duration, willContinue) 是 API 26 才有的构造，
    // 旧版本调用会抛 NoSuchMethodError（Error 而非 Exception）。此时无法维持
    // 「按住不放」状态，实时拖拽做不了，退化为松手时补一整段 swipe。
    private var legacyDrag = false
    private var legacyStartX = 0f
    private var legacyStartY = 0f

    private val dragTimeout = Runnable { requestDragEnd(lastX, lastY) }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        ensureWorker()
        Log.i(TAG, "accessibility service connected")
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) = Unit

    override fun onInterrupt() = Unit

    override fun onDestroy() {
        instance = null
        worker?.removeCallbacksAndMessages(null)
        workerThread?.quitSafely()
        workerThread = null
        worker = null
        super.onDestroy()
    }

    // ==================== 屏幕度量 ====================

    /**
     * 当前屏幕真实像素与旋转角。
     *
     * 不能用 Flutter 的 physicalSize：分屏 / 折叠屏下那是窗口尺寸，而
     * dispatchGesture 用的是屏幕绝对坐标，两者不一致会导致系统性偏移。
     */
    fun screenMetrics(): Map<String, Int> {
        // 必须用 Display.getRealMetrics：AccessibilityService 没有 Activity，
        // 在部分 ROM（如 HarmonyOS）上 currentWindowMetrics 返回的是应用窗口
        // 或去掉系统栏后的 bounds（实测 1219x1858，而真机是 1220x2700），
        // 坐标会被系统性压缩，点击位置整体偏上。dispatchGesture 用的是显示
        // 绝对坐标，所以这里要拿完整物理屏幕尺寸。
        // 不能用 `display` 属性：AccessibilityService 的 Context 不是 visual
        // Context，取 display 会抛 UnsupportedOperationException（HarmonyOS 实测）。
        // DisplayManager 可以跨 Context 拿到默认显示，且不受悬浮窗/分屏的
        // 窗口尺寸影响。
        val displayManager =
            getSystemService(Context.DISPLAY_SERVICE) as DisplayManager
        val targetDisplay = displayManager.getDisplay(Display.DEFAULT_DISPLAY)

        val dm = DisplayMetrics()
        @Suppress("DEPRECATION")
        targetDisplay?.getRealMetrics(dm)

        // 悬浮窗 / 分屏下，进程级的 resources 可能被兼容缩放（实测 1219x1858，
        // 而物理屏是 1220x2700）。System 资源与 DisplayManager 的 realMetrics
        // 才是 dispatchGesture 使用的绝对坐标范围。
        val systemMetrics = Resources.getSystem().displayMetrics
        val width = dm.widthPixels.takeIf { it > 0 }
            ?: systemMetrics.widthPixels.takeIf { it > 0 }
            ?: resources.displayMetrics.widthPixels
        val height = dm.heightPixels.takeIf { it > 0 }
            ?: systemMetrics.heightPixels.takeIf { it > 0 }
            ?: resources.displayMetrics.heightPixels
        val rotation = targetDisplay?.rotation ?: Surface.ROTATION_0
        Log.i(TAG, "screenMetrics: system=${systemMetrics.widthPixels}x${systemMetrics.heightPixels} "
            + "display=${dm.widthPixels}x${dm.heightPixels} -> ${width}x${height}")

        return mapOf(
            "width" to width,
            "height" to height,
            "rotation" to rotation * 90,
        )
    }

    // ==================== 无状态手势 ====================

    fun performClick(x: Float, y: Float): Boolean {
        if (!canInject()) return false
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false

        val path = Path().apply { moveTo(x, y) }
        return dispatchGesture(
            GestureDescription.Builder()
                .addStroke(GestureDescription.StrokeDescription(path, 0, 60))
                .build(),
            null,
            null,
        )
    }

    fun performSwipe(
        startX: Float,
        startY: Float,
        endX: Float,
        endY: Float,
        duration: Int,
    ): Boolean {
        if (!canInject()) return false
        return dispatchSwipe(startX, startY, endX, endY, duration)
    }

    /** 不做并发检查的底层滑动，供拖拽降级路径复用 */
    private fun dispatchSwipe(
        startX: Float,
        startY: Float,
        endX: Float,
        endY: Float,
        duration: Int,
    ): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false

        val path = Path().apply {
            moveTo(startX, startY)
            lineTo(endX, endY)
        }
        return dispatchGesture(
            GestureDescription.Builder()
                .addStroke(
                    GestureDescription.StrokeDescription(
                        path, 0, duration.coerceAtLeast(1).toLong()
                    )
                )
                .build(),
            null,
            null,
        )
    }

    /**
     * 长按。
     *
     * 不要再传 willContinue=true —— 旧实现这么写却从不调用 continueStroke，
     * 该手势在系统侧永久处于「未完成」状态，会占用唯一的手势槽位，之后所有
     * dispatchGesture 被排队或丢弃，表现为「长按一次之后点什么都没反应」。
     */
    fun performLongPress(x: Float, y: Float, duration: Int): Boolean {
        if (!canInject()) return false
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false

        val path = Path().apply { moveTo(x, y) }
        return dispatchGesture(
            GestureDescription.Builder()
                .addStroke(
                    GestureDescription.StrokeDescription(
                        path, 0, duration.coerceAtLeast(1).toLong()
                    )
                )
                .build(),
            null,
            null,
        )
    }

    /**
     * 双指缩放（一次性）。
     *
     * 只能是「已确定起止跨度」的一次性手势，做不到实时跟随手指：continueStroke
     * 要求新手势包含上一手势的全部 stroke 且数量完全一致，无法中途加手指。
     */
    fun performPinch(
        centerX: Float,
        centerY: Float,
        startSpan: Float,
        endSpan: Float,
        duration: Int,
    ): Boolean {
        if (!canInject()) return false
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false

        val halfStart = startSpan / 2f
        val halfEnd = endSpan / 2f

        val finger1 = Path().apply {
            moveTo(centerX, centerY - halfStart)
            lineTo(centerX, centerY - halfEnd)
        }
        val finger2 = Path().apply {
            moveTo(centerX, centerY + halfStart)
            lineTo(centerX, centerY + halfEnd)
        }

        val dur = duration.coerceAtLeast(1).toLong()
        return dispatchGesture(
            GestureDescription.Builder()
                .addStroke(GestureDescription.StrokeDescription(finger1, 0, dur))
                .addStroke(GestureDescription.StrokeDescription(finger2, 0, dur))
                .build(),
            null,
            null,
        )
    }

    // ==================== 拖拽会话 ====================

    fun dragStart(x: Float, y: Float) {
        dragActive = true
        postDrag { startDragInternal(x, y) }
    }

    fun dragMove(x: Float, y: Float) {
        postDrag { moveDragInternal(x, y) }
    }

    fun dragEnd(x: Float, y: Float) {
        postDrag { requestDragEnd(x, y) }
    }

    private fun postDrag(block: () -> Unit) {
        val w = ensureWorker()
        if (w == null) {
            Log.w(TAG, "worker 未就绪，丢弃拖拽指令")
            dragActive = false
            return
        }
        w.post {
            try {
                block()
            } catch (t: Throwable) {
                // 必须兜 Throwable：NoSuchMethodError 这类 Error 不会被 catch(Exception)
                // 捕获，漏掉就会打死注入线程，之后所有手势全部失效。
                Log.e(TAG, "拖拽执行异常，已重置会话", t)
                resetDragState()
                dragActive = false
            }
        }
    }

    /** 注入线程可能因未捕获异常退出，这里做存活检查并在需要时重建 */
    private fun ensureWorker(): Handler? {
        val thread = workerThread
        if (thread == null || !thread.isAlive) {
            Log.w(TAG, "注入线程不可用，重建")
            workerThread = HandlerThread("anylink-inject").also { it.start() }
            worker = Handler(workerThread!!.looper)
        }
        return worker
    }

    private fun startDragInternal(x: Float, y: Float) {
        resetDragState()

        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            // API 24/25 没有 willContinue 构造，无法维持按下状态。
            // 退化：记录起点，松手时补一整段滑动 —— 不跟手，但功能不缺失。
            legacyDrag = true
            legacyStartX = x
            legacyStartY = y
            lastX = x
            lastY = y
            Log.i(TAG, "API ${Build.VERSION.SDK_INT} 不支持连续手势，拖拽退化为整段滑动")
            scheduleTimeout()
            return
        }

        lastX = x
        lastY = y

        val path = Path().apply { moveTo(x, y) }
        // willContinue=true：手指保持按下，后续用 continueStroke 续接轨迹
        val stroke = GestureDescription.StrokeDescription(path, 0, DRAG_SEGMENT_MS, true)
        dragStroke = stroke
        dragBusy = true

        val accepted = dispatchGesture(
            GestureDescription.Builder().addStroke(stroke).build(),
            gestureCallback(),
            worker,
        )

        if (!accepted) {
            Log.w(TAG, "dragStart 被系统拒绝")
            resetDragState()
            dragActive = false
            return
        }
        scheduleTimeout()
    }

    private fun moveDragInternal(x: Float, y: Float) {
        if (legacyDrag) {
            lastX = x
            lastY = y
            scheduleTimeout()
            return
        }
        if (dragStroke == null) return
        dragPending = PointF(x, y)
        scheduleTimeout()
        flushDrag()
    }

    private fun requestDragEnd(x: Float, y: Float) {
        if (legacyDrag) {
            legacyDrag = false
            worker?.removeCallbacks(dragTimeout)
            val accepted = dispatchSwipe(legacyStartX, legacyStartY, x, y, 300)
            Log.i(TAG, "legacy 拖拽补发 swipe accepted=$accepted")
            resetDragState()
            dragActive = false
            return
        }

        if (dragStroke == null && !dragBusy) {
            resetDragState()
            dragActive = false
            return
        }
        dragPending = PointF(x, y)
        dragEnding = true
        worker?.removeCallbacks(dragTimeout)
        flushDrag()
    }

    /**
     * 把待处理的移动补成一段 stroke。
     *
     * continueStroke 的硬性约束（官方文档未写明，来自实测）：新手势必须包含
     * 上一手势的全部 stroke、数量完全一致、且路径从上一段终点开始。因此这里
     * 每次只续一条，不增不减。
     */
    private fun flushDrag() {
        if (dragBusy) return

        val stroke = dragStroke ?: return
        val target = dragPending
        if (target == null) {
            if (dragEnding) finishDrag()
            return
        }
        dragPending = null
        dragBusy = true

        val path = Path().apply {
            moveTo(lastX, lastY)
            lineTo(target.x, target.y)
        }
        lastX = target.x
        lastY = target.y

        val willContinue = !dragEnding
        val duration = if (willContinue) DRAG_SEGMENT_MS else 0L
        val next = stroke.continueStroke(path, 0, duration, willContinue)
        dragStroke = if (willContinue) next else null

        val accepted = dispatchGesture(
            GestureDescription.Builder().addStroke(next).build(),
            gestureCallback(),
            worker,
        )
        if (!accepted) {
            Log.w(TAG, "continueStroke 被系统拒绝，强制收尾")
            resetDragState()
            dragActive = false
        }
    }

    private fun finishDrag() {
        resetDragState()
        dragActive = false
    }

    private fun gestureCallback() = object : GestureResultCallback() {
        override fun onCompleted(gestureDescription: GestureDescription?) {
            dragBusy = false
            if (dragEnding && dragStroke == null) {
                finishDrag()
            } else if (dragPending != null || dragEnding) {
                flushDrag()
            }
        }

        override fun onCancelled(gestureDescription: GestureDescription?) {
            Log.w(TAG, "拖拽被系统取消（来电 / 切换窗口 / 其他手势介入）")
            resetDragState()
            dragActive = false
        }
    }

    private fun scheduleTimeout() {
        val w = worker ?: return
        w.removeCallbacks(dragTimeout)
        w.postDelayed(dragTimeout, DRAG_IDLE_TIMEOUT_MS)
    }

    private fun resetDragState() {
        dragStroke = null
        dragPending = null
        dragBusy = false
        dragEnding = false
        legacyDrag = false
        worker?.removeCallbacks(dragTimeout)
    }

    /** 拖拽进行中禁止并发手势 */
    private fun canInject(): Boolean = !dragActive

    // ==================== 文本 ====================

    fun inputText(text: String): Boolean {
        val rootNode = rootInActiveWindow ?: return false
        val focusedNode =
            rootNode.findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return false

        val arguments = Bundle()
        arguments.putCharSequence(
            AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
            text,
        )
        return focusedNode.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, arguments)
    }
}
