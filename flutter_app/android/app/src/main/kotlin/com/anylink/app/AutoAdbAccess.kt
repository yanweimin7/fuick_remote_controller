package com.anylink.app

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import android.util.Base64
import android.util.Log
import io.github.muntashirakon.adb.AbsAdbConnectionManager
import java.io.File
import java.io.IOException
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.cert.Certificate
import java.security.cert.CertificateFactory
import java.security.spec.PKCS8EncodedKeySpec
import java.util.Date
import java.util.concurrent.TimeUnit

/**
 * 通过本机无线调试（adbd）完成一次性授权，之后直接写 Secure Settings 自动开启无障碍。
 *
 * 流程：用户在系统「使用配对码配对设备」里拿到端口和 6 位码 → [pairAndGrant]
 * 用 LibADB 与本机 adbd 配对 → shell 执行 `pm grant WRITE_SECURE_SETTINGS`
 * → 写入无障碍开关。授权在卸载前一直有效，后续无需再开无线调试。
 *
 * 注意：这是 shell 级能力，仅用于用户显式开启的「自动配置」功能。
 */
object AutoAdbAccess {
    private const val TAG = "AutoAdbAccess"
    private const val SECURE_SETTINGS_PERMISSION = "android.permission.WRITE_SECURE_SETTINGS"
    private const val KEY_FILE = "adb_remote_key.pk8"
    private const val CERT_FILE = "adb_remote_cert.pem"
    private const val DEVICE_NAME = "AnyLink"

    @Volatile
    private var manager: AdbManager? = null

    /** 无线调试配对需要 Android 11+ */
    fun isSupported(): Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R

    /** 是否已拿到「自动开启无障碍」所需的权限 */
    fun hasGrant(context: Context): Boolean = try {
        context.checkSelfPermission(SECURE_SETTINGS_PERMISSION) ==
            PackageManager.PERMISSION_GRANTED
    } catch (e: Exception) {
        false
    }

    fun isWirelessDebuggingEnabled(context: Context): Boolean = try {
        Settings.Global.getInt(context.contentResolver, "adb_wifi_enabled", 0) == 1
    } catch (e: Exception) {
        false
    }

    /**
     * 用配对码与本机 adbd 配对，并执行 pm grant 授权。
     * 必须在后台线程调用。
     */
    fun pairAndGrant(context: Context, port: Int, code: String): Map<String, Any> {
        if (!isSupported()) return fail("需要 Android 11 及以上系统")
        if (port <= 0 || code.isBlank()) return fail("端口或配对码无效")

        val appContext = context.applicationContext
        val mgr = synchronized(this) {
            manager ?: AdbManager(appContext).also { manager = it }
        }

        return try {
            mgr.disconnectQuietly()
            mgr.setTimeout(20, TimeUnit.SECONDS)

            if (!mgr.pair("127.0.0.1", port, code.trim())) {
                return fail("配对失败，请确认配对码未过期")
            }

            // 配对成功后 adbd 才启动 TLS 连接服务；端口通过 mDNS 自动发现。
            if (!mgr.connectTls(appContext, 15_000)) {
                return fail("配对成功，但连接本机调试端口失败")
            }

            val output = execShell(
                mgr,
                "pm grant ${appContext.packageName} $SECURE_SETTINGS_PERMISSION",
            )
            if (output.contains("Exception") || output.contains("Error")) {
                return fail("授权失败：$output")
            }

            val granted = hasGrant(appContext)
            val enabled = granted && enableAccessibility(appContext)
            Log.i(TAG, "pairAndGrant granted=$granted enabled=$enabled output=$output")
            mapOf(
                "success" to granted,
                "granted" to granted,
                "enabled" to enabled,
                "message" to if (granted) "授权成功" else "授权未生效，请重试",
            )
        } catch (e: Throwable) {
            Log.e(TAG, "pairAndGrant failed", e)
            fail(e.message ?: e.javaClass.simpleName)
        } finally {
            mgr.disconnectQuietly()
        }
    }

    /**
     * 已授权时开启无障碍。写的是系统安全设置，服务绑定由系统异步完成。
     * @return 是否成功写入设置
     */
    fun enableAccessibility(context: Context): Boolean {
        if (!hasGrant(context)) return false
        return try {
            val resolver = context.contentResolver
            val component =
                "${context.packageName}/${RemoteControlAccessibilityService::class.java.name}"

            // 合并而不是覆盖：用户可能还启用了别的无障碍服务。
            val existing = Settings.Secure.getString(
                resolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
            )
            val services = LinkedHashSet<String>()
            existing
                ?.split(':')
                ?.map { it.trim() }
                ?.filter { it.isNotEmpty() }
                ?.let { services.addAll(it) }
            services.add(component)

            val listOk = Settings.Secure.putString(
                resolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                services.joinToString(":"),
            )
            val switchOk = Settings.Secure.putInt(
                resolver,
                Settings.Secure.ACCESSIBILITY_ENABLED,
                1,
            )
            Log.i(TAG, "enableAccessibility listOk=$listOk switchOk=$switchOk")
            listOk && switchOk
        } catch (e: Exception) {
            Log.e(TAG, "enableAccessibility failed", e)
            false
        }
    }

    // ==================== 内部实现 ====================

    private fun execShell(mgr: AbsAdbConnectionManager, command: String): String {
        mgr.openStream("shell:$command").use { stream ->
            val input = stream.openInputStream()
            val buffer = ByteArray(4096)
            val output = StringBuilder()
            try {
                while (true) {
                    val read = input.read(buffer)
                    if (read <= 0) break
                    output.append(String(buffer, 0, read))
                    if (output.length > 8192) break
                }
            } catch (e: IOException) {
                // adbd 在命令结束时关闭流，AdbStream.read 会抛异常，视为正常 EOF。
            }
            return output.toString().trim()
        }
    }

    private fun fail(message: String): Map<String, Any> =
        mapOf("success" to false, "granted" to false, "enabled" to false, "message" to message)

    private class AdbManager(context: Context) : AbsAdbConnectionManager() {
        private val privateKey: PrivateKey
        private val certificate: Certificate

        init {
            setApi(Build.VERSION.SDK_INT)
            setTimeout(20, TimeUnit.SECONDS)

            val keyFile = File(context.filesDir, KEY_FILE)
            val certFile = File(context.filesDir, CERT_FILE)
            val storedKey = readPrivateKey(keyFile)
            val storedCert = readCertificate(certFile)

            if (storedKey != null && storedCert != null) {
                privateKey = storedKey
                certificate = storedCert
            } else {
                val generated = generateKeyAndCert()
                privateKey = generated.first
                certificate = generated.second
                keyFile.writeBytes(privateKey.encoded)
                certFile.writeText(toPem(certificate))
                Log.i(TAG, "generated new ADB key pair")
            }
        }

        override fun getPrivateKey(): PrivateKey = privateKey

        override fun getCertificate(): Certificate = certificate

        override fun getDeviceName(): String = DEVICE_NAME

        fun disconnectQuietly() {
            try {
                disconnect()
            } catch (e: Exception) {
                // 连接本来就可能不存在
            }
        }
    }

    private fun readPrivateKey(file: File): PrivateKey? {
        if (!file.exists()) return null
        return try {
            KeyFactory.getInstance("RSA")
                .generatePrivate(PKCS8EncodedKeySpec(file.readBytes()))
        } catch (e: Exception) {
            Log.w(TAG, "readPrivateKey failed, regenerating", e)
            null
        }
    }

    private fun readCertificate(file: File): Certificate? {
        if (!file.exists()) return null
        return try {
            file.inputStream().use {
                CertificateFactory.getInstance("X.509").generateCertificate(it)
            }
        } catch (e: Exception) {
            Log.w(TAG, "readCertificate failed, regenerating", e)
            null
        }
    }

    private fun toPem(certificate: Certificate): String =
        "-----BEGIN CERTIFICATE-----\n" +
            Base64.encodeToString(certificate.encoded, Base64.NO_WRAP) +
            "\n-----END CERTIFICATE-----\n"

    /**
     * 自签证书：LibADB 的 TLS 握手需要一个与本机密钥匹配的证书。
     * 该证书只在本机 adbd 配对中使用，不参与对外通信。
     */
    private fun generateKeyAndCert(): Pair<PrivateKey, Certificate> {
        val generator = KeyPairGenerator.getInstance("RSA")
        generator.initialize(2048, SecureRandom())
        val keyPair = generator.generateKeyPair()
        val privateKey = keyPair.private
        val publicKey = keyPair.public

        val algorithm = "SHA512withRSA"
        val subject = "CN=$DEVICE_NAME"
        val notBefore = Date()
        val notAfter = Date(System.currentTimeMillis() + 10L * 365 * 24 * 3600 * 1000)

        val extensions = android.sun.security.x509.CertificateExtensions()
        extensions.set(
            "SubjectKeyIdentifier",
            android.sun.security.x509.SubjectKeyIdentifierExtension(
                android.sun.security.x509.KeyIdentifier(publicKey).identifier,
            ),
        )
        extensions.set(
            "PrivateKeyUsage",
            android.sun.security.x509.PrivateKeyUsageExtension(notBefore, notAfter),
        )

        val name = android.sun.security.x509.X500Name(subject)
        val info = android.sun.security.x509.X509CertInfo()
        info.set(
            "version",
            android.sun.security.x509.CertificateVersion(2),
        )
        info.set(
            "serialNumber",
            android.sun.security.x509.CertificateSerialNumber(
                (System.currentTimeMillis() / 1000).toInt() and Int.MAX_VALUE,
            ),
        )
        info.set(
            "algorithmID",
            android.sun.security.x509.CertificateAlgorithmId(
                android.sun.security.x509.AlgorithmId.get(algorithm),
            ),
        )
        info.set(
            "subject",
            android.sun.security.x509.CertificateSubjectName(name),
        )
        info.set(
            "key",
            android.sun.security.x509.CertificateX509Key(publicKey),
        )
        info.set(
            "validity",
            android.sun.security.x509.CertificateValidity(notBefore, notAfter),
        )
        info.set(
            "issuer",
            android.sun.security.x509.CertificateIssuerName(name),
        )
        info.set("extensions", extensions)

        val cert = android.sun.security.x509.X509CertImpl(info)
        cert.sign(privateKey, algorithm)
        return privateKey to (cert as Certificate)
    }
}
