import CoreBluetooth
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // 强制升级模式（救砖）：手机作外设广播 62B5 + FFKJ-BOOT。
    // 与安卓不同，iOS 的 LocalNameKey 只作用于这一次广播，不改系统蓝牙名。
    // registrar(forPlugin:) 在新版 Flutter 里是可选返回；旧版是非可选。
    // 用 if let 解包既能在新 API 下编译，也不会在旧 API 下多一条警告。
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PeripheralBridge") {
      PeripheralBridge.register(with: registrar)
    } else {
      NSLog("PeripheralBridge: registrar 不可用，救砖广播通道未注册")
    }
  }
}

// MARK: - 强制升级模式（救砖）外设广播

final class PeripheralBridge: NSObject, FlutterPlugin, CBPeripheralManagerDelegate {
  private static let channelName = "real_tsl/peripheral"
  private static let advName = "FFKJ-BOOT"
  private static let serviceUUID = CBUUID(string: "62B5")

  private var manager: CBPeripheralManager?
  private var advertising = false
  private var pendingStart: FlutterResult?
  private var startTimeout: DispatchWorkItem?

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: registrar.messenger())
    let instance = PeripheralBridge()
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "ping":
      result(true)
    case "start":
      start(result)
    case "stop":
      stop()
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func start(_ result: @escaping FlutterResult) {
    if advertising {
      result(true)
      return
    }
    if manager == nil {
      manager = CBPeripheralManager(delegate: self, queue: nil)
    }
    guard let mgr = manager else {
      result(FlutterError(code: "peripheral", message: "外设管理器初始化失败", details: nil))
      return
    }
    switch mgr.state {
    case .poweredOn:
      advertise(result)
    case .unauthorized:
      result(FlutterError(code: "location",
                          message: "请到系统设置里允许本应用使用「蓝牙」后重试",
                          details: nil))
    case .unsupported:
      result(FlutterError(code: "peripheral",
                          message: "当前设备不支持外设广播模式",
                          details: nil))
    case .poweredOff:
      result(FlutterError(code: "not_available",
                          message: "请先开启手机蓝牙",
                          details: nil))
    default:
      // .unknown：蓝牙栈还没就绪，挂起等待状态回调（最多 3 秒）
      pendingStart = result
      let timeout = DispatchWorkItem { [weak self] in
        guard let self = self, let pending = self.pendingStart else { return }
        self.pendingStart = nil
        pending(FlutterError(code: "already",
                             message: "蓝牙适配器未就绪，请稍后重试",
                             details: nil))
      }
      startTimeout = timeout
      DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
    }
  }

  private func advertise(_ result: @escaping FlutterResult) {
    guard let manager = manager else {
      result(FlutterError(code: "peripheral", message: "外设管理器初始化失败", details: nil))
      return
    }
    manager.stopAdvertising()
    manager.startAdvertising([
      CBAdvertisementDataLocalNameKey: Self.advName,
      CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
    ])
    // startAdvertising 是异步的，成败在 peripheralManagerDidStartAdvertising 里给结果
    pendingStart = result
    let timeout = DispatchWorkItem { [weak self] in
      guard let self = self, let pending = self.pendingStart else { return }
      self.pendingStart = nil
      pending(FlutterError(code: "already",
                           message: "广播启动超时，请确认蓝牙已开启后重试",
                           details: nil))
    }
    startTimeout = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
  }

  private func stop() {
    startTimeout?.cancel()
    startTimeout = nil
    if pendingStart != nil {
      // 挂起的 start 直接被 stop 取消：回 true，避免 UI 卡在 busy
      let pending = pendingStart
      pendingStart = nil
      pending?(true)
    }
    advertising = false
    manager?.stopAdvertising()
  }

  // MARK: - CBPeripheralManagerDelegate

  func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
    guard pendingStart != nil, peripheral.state == .poweredOn else { return }
    let pending = pendingStart
    pendingStart = nil
    startTimeout?.cancel()
    startTimeout = nil
    if let pending = pending {
      advertise(pending)
    }
  }

  func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
    startTimeout?.cancel()
    startTimeout = nil
    let pending = pendingStart
    pendingStart = nil
    if let error = error {
      advertising = false
      pending?(FlutterError(code: "peripheral",
                            message: "广播启动失败：\(error.localizedDescription)",
                            details: nil))
      return
    }
    advertising = true
    pending?(true)
  }
}
