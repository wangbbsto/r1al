package com.real.tsl

import android.Manifest
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.content.pm.PackageManager
import android.os.Build
import android.os.ParcelUuid
import android.content.Intent
import android.net.Uri
import android.util.Log
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileOutputStream
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.UUID

/**
 * 强制升级模式（救砖）外设广播：模拟官方小程序 forceBoot（FFKJ-BOOT / serviceUuid 62B5）。
 *
 * 平台差异说明：微信小程序可用 BLE Peripheral API 自定义广播设备名 "FFKJ-BOOT"；
 * Android 原生 BluetoothLeAdvertiser 只能广播系统蓝牙名称（setIncludeDeviceName），
 * 关键触发条件是 serviceUuid 62B5（官方错误映射 f() 同样以 62b5 为识别依据）。
 * 模块检测到 62B5 广播即强制重启进入升级模式。
 */
class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "real_tsl/peripheral"
        private const val TAG = "R1alPeripheral"
        private val SERVICE_62B5 = UUID.fromString("000062b5-0000-1000-8000-00805f9b34fb")
    }

    private var channel: MethodChannel? = null
    @Volatile private var advertising = false
    private var advertiser: BluetoothLeAdvertiser? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        bindChannel(flutterEngine)
    }

    // 双路径注册：部分机型/构建形态下 configureFlutterEngine 未回调（R8 内联或
    // engine 复用），onCreate 里再兜一次。bindChannel 幂等，重复调用直接返回。
    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        flutterEngine?.let { bindChannel(it) }
    }

    override fun onPostResume() {
        super.onPostResume()
        flutterEngine?.let { bindChannel(it) }
    }

    private fun bindChannel(engine: FlutterEngine) {
        if (channel != null) return
        channel = MethodChannel(
            engine.dartExecutor.binaryMessenger,
            CHANNEL
        ).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> startAdvertising(result)
                    "stop" -> stopAdvertising(result)
                    "isActive" -> result.success(advertising)
                    // 自检：Dart 侧探针，能拿到 true 说明通道已注册
                    "ping" -> result.success(true)
                    "share" -> shareFirmware(call.argument("name"), call.argument("bytes"), result)
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onDestroy() {
        stopAdvertisingLocked()
        channel?.setMethodCallHandler(null)
        channel = null
        super.onDestroy()
    }

    /** Android 12+ 需要运行时权限 BLUETOOTH_ADVERTISE；旧版本定位权限已由 BLE 中心模式请求。 */
    private fun ensureAdvertisePermission(): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null
        return if (checkSelfPermission(Manifest.permission.BLUETOOTH_ADVERTISE) ==
            PackageManager.PERMISSION_GRANTED
        ) null else "advertise"
    }

    private fun startAdvertising(result: MethodChannel.Result) {
        if (advertising) {
            result.success(true)
            return
        }
        val permErr = ensureAdvertisePermission()
        if (permErr != null) {
            result.error("advertise", "请允许本应用使用「附近设备」权限（广播）", null)
            return
        }
        val adapter: BluetoothAdapter = try {
            getSystemService(BluetoothManager::class.java).adapter
        } catch (e: Exception) {
            result.error("not_available", "请先开启手机蓝牙", null)
            return
        } ?: run {
            result.error("not_available", "请先开启手机蓝牙", null)
            return
        }
        if (!adapter.isEnabled) {
            result.error("not_available", "请先开启手机蓝牙", null)
            return
        }
        val leAdvertiser = adapter.bluetoothLeAdvertiser
        if (leAdvertiser == null) {
            result.error("peripheral", "当前系统不支持外设广播模式", null)
            return
        }
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
            .setConnectable(false) // 官方 connected:false：只广播不建连接
            .build()
        val data = AdvertiseData.Builder()
            .setIncludeDeviceName(true) // Android 平台限制：广播系统蓝牙名称
            .addServiceUuid(ParcelUuid(SERVICE_62B5))
            .build()
        try {
            leAdvertiser.startAdvertising(
                settings, data,
                object : AdvertiseCallback() {
                    override fun onStartSuccess(settingsInEffect: AdvertiseSettings) {
                        advertising = true
                        advertiser = leAdvertiser
                        Log.i(TAG, "FFKJ-BOOT 广播已开启（62B5）")
                        runOnUiThread { result.success(true) }
                    }

                    override fun onStartFailure(errorCode: Int) {
                        Log.w(TAG, "广播启动失败 code=$errorCode")
                        runOnUiThread {
                            result.error(mapError(errorCode), mapErrorMsg(errorCode), null)
                        }
                    }
                },
            )
        } catch (e: Exception) {
            result.error("internal", "蓝牙适配器未就绪，请稍后重试", null)
        }
    }

    private fun stopAdvertising(result: MethodChannel.Result) {
        stopAdvertisingLocked()
        result.success(true)
    }

    private fun stopAdvertisingLocked() {
        val a = advertiser
        advertiser = null
        if (advertising) {
            advertising = false
            try {
                a?.stopAdvertising(object : AdvertiseCallback() {})
            } catch (e: Exception) {
                Log.w(TAG, "停止广播异常: ${e.message}")
            }
        }
    }

    /** 发送固件（官方微信 shareFile 替代：Android ACTION_SEND 系统分享） */
    private fun shareFirmware(name: String?, bytes: ByteArray?, result: MethodChannel.Result) {
        if (bytes == null || bytes.isEmpty()) {
            result.error("empty", "固件数据为空", null)
            return
        }
        try {
            val dir = File(cacheDir, "share")
            dir.mkdirs()
            val safe = (name ?: "TSL.bin").replace(Regex("[\\/:*?\"<>|]"), "_")
            val f = File(dir, safe)
            FileOutputStream(f).use { it.write(bytes) }
            val uri: Uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", f)
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = "application/octet-stream"
                putExtra(Intent.EXTRA_STREAM, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(Intent.createChooser(intent, "发送固件"))
            result.success(true)
        } catch (e: Exception) {
            result.error("share", "分享失败: ${e.message}", null)
        }
    }

    /** 官方 f() 错误映射：62b5/peripheral→不支持；not available/10001→开蓝牙；10004/location→权限；already→适配器未就绪 */
    private fun mapError(code: Int): String = when (code) {
        AdvertiseCallback.ADVERTISE_FAILED_FEATURE_UNSUPPORTED -> "peripheral"
        AdvertiseCallback.ADVERTISE_FAILED_TOO_MANY_ADVERTISERS -> "peripheral"
        AdvertiseCallback.ADVERTISE_FAILED_ALREADY_STARTED -> "already"
        else -> "internal"
    }

    private fun mapErrorMsg(code: Int): String = when (code) {
        AdvertiseCallback.ADVERTISE_FAILED_FEATURE_UNSUPPORTED -> "当前系统不支持外设广播模式"
        AdvertiseCallback.ADVERTISE_FAILED_TOO_MANY_ADVERTISERS -> "当前系统不支持外设广播模式"
        AdvertiseCallback.ADVERTISE_FAILED_ALREADY_STARTED -> "蓝牙适配器未就绪，请稍后重试"
        else -> "开启强制升级模式失败"
    }
}
