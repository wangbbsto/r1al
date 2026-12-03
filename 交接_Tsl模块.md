# Tsl模块（Lite）— 源码与交接说明

> 本工程是 **Tsl模块** 独立分支，flavor 已在 `lib/core/flavor.dart` 中固定为 `kLite = true / kControl = false`，
> **构建时不需要再传 `--dart-define=R1AL_LITE=true`**。

---

## 1. 应用身份（定稿）

| 项 | 值 |
|---|---|
| 显示名 | `Tsl模块` |
| Android applicationId | `com.tslmodule` |
| iOS bundle id | `com.tslmodule` |
| versionName / CFBundleShortVersionString | `2.0.0` |
| versionCode | `1` |
| Flutter namespace（源码包名，与安装身份无关） | `com.real.tsl` |
| Android flavor | `lite` |

包名去掉了 `real` 段，与 R1al 完整版（`com.real.tsl`）、Tsl控制（`com.tslcontrol`）三包可共存。

---

## 2. 构建

### Android

```bash
export JAVA_HOME=<jdk17 路径>
export ANDROID_HOME=<android-sdk 路径>
export PATH=<flutter>/bin:$PATH

flutter pub get
flutter build apk --release --flavor lite --target-platform android-arm64
# 产物：build/app/outputs/flutter-apk/app-lite-release.apk
```

只有 arm64 单架构（体积最小、覆盖 99% 真机）。需要全架构时去掉 `--target-platform`。
临时调版本号：加 `--dart-define=APP_VER=2.0.1`。

### iOS（走 GitHub Actions，出未签名 IPA）

workflow：`.github/workflows/ipa_lite.yml`（本仓库只放这一个）。
关键步骤用 `plutil` 写死三处，保证与 Android 身份一致：

```bash
plutil -replace CFBundleIdentifier -string com.tslmodule Info.plist
plutil -replace CFBundleDisplayName -string "Tsl模块" Info.plist
plutil -replace CFBundleShortVersionString -string 2.0.0 Info.plist
```

产物为未签名 `.ipa`，需自签/Sideloadly 安装。

---

## 3. 目录结构与关键文件

```
lib/
├── app.dart                       路由总入口（kLite/kControl 分支、启动密码拦截、4 位模块密码弹窗）
├── core/
│   ├── flavor.dart                ★ 品牌/包名/版本/分支开关（本工程已固定 kLite=true）
│   ├── license.dart               启动密码（识别码 + 8 位密码 + 失败限次）
│   ├── theme.dart                 配色 R1Theme
│   ├── ui.dart                    通用组件
│   ├── ble/
│   │   ├── ble_service.dart       全局单例 ble：扫描/连接/收发/uid/configBytes
│   │   └── ...
│   └── proto/
│       ├── opcodes.dart           ★ 全部 BLE opcode 常量
│       ├── activation.dart        ★ UID → 激活码（CRC16 poly 0x1021）
│       ├── d933.dart              D933Frame / R20Preset / parseDebugInput
│       └── ...
└── pages/
    ├── home_page.dart             ★ 首页（kLite 时 7 格，无「高级功能」）
    ├── d933_page.dart             高级功能页（本分支不挂入口，代码保留）
    ├── ap_settings_page.dart      AP 设置（含固件门槛 + 长按强开）
    ├── device_cmd_page.dart       设备指令：激活/反激活/恢复默认/读真实 UID
    ├── parameter_page.dart        参数配置
    ├── shortcut_page.dart         快捷指令
    ├── more_page.dart             更多 / 关于（显示 kAppName + kAppVerText）
    └── ...
```

---

## 4. BLE 协议速查

### 帧格式

```
55 7F <opcode> <len> <payload...> <checksum>
```

`checksum` 为 payload 逐字节 XOR 后再与常量组合（见 `d933.dart` 的 `encode`）。**调试通道命令一律原样发送，不重算校验**。

### 关键 opcode（`lib/core/proto/opcodes.dart`）

| 常量 | 值 | 方向 | 说明 |
|---|---|---|---|
| `Op.activate` | `0xAF` | 发/收 | 激活，payload `[keyHi, keyLo]` |
| `Op.deactivate` | `0xAD` | 发 | 反激活，payload = 14B UID |
| `Op.restoreDefault` | `0xA4` | 发 | 恢复默认参数，payload = 14B UID（**不解除激活**） |
| `Op.uidChannel` | `0x53` | 发/收 | 开 UID 通道，payload `[0x00]`，回 `[0x00] + UID(14B)` |
| `Op.uidPage` | `0x52` | 发/收 | 读内存页，payload `[seqHi, seqLo] + UID(14B)`，回 1026 B |
| `Op.auth` | `0xA8` | 发 | 4 位握手密码认证 |

激活回包语义：`01` 成功 / `00` 校验失败 / `02` 未激活或长度错。

### 内存页地址换算

```
页基址 = 0x1000 + seq * 0x400
0x77000 → seq 472，四页 472 ~ 475
落点：本次授权 0x77B02 / 产线 0x77BF2 / UID 0x77AA8
```

`0x77AA8` 在页 474 内的偏移 = `0xAA8 - 0x800 = 0x2A8`。

### 调试通道业务命令（`ID, hex hex`）

帧体为 `01 sub a 00 00 XOR`，`ID` 为 2 字节 CAN ID。示例：

```
D934,01 01 01 00 00 EC   Tlssc / 红绿灯感知 开
D934,00 00 00 00 00 ED   关
```

注意 D93B 两条的校验值比纯 XOR 少 `0x04`，属远端原值，**照抄发送，不要重算**。

---

## 5. 密码体系

### 5.1 启动密码（8 位）

```
fnv(v) = 32 位 FNV-1a
识别码 = b36(fnv(VIN + '#' + UID28HEX, 0x811C9DC5), 4)
       + b36(fnv(VIN + '#' + UID28HEX + '#R1AL', 0x01000193), 4)
密码   = fnv(识别码 + 'R1AL-PWD', 0x9E3779B9) % 90000000 + 10000000
```

- UID28HEX = 14 字节 UID 的大写十六进制串（28 个字符）
- 失败限次：1 s / 2 s / 4 s / 8 s，第 5 次锁 600 s，`maxFails = 5`
- 校验基准（`test/license_test.dart`）：
  - `LFV2A21K7P3000001` → 识别码 `KARGIQY3` → 密码 `50208050`
  - `LSGKB54H8NG000001` → 识别码 `ZLHU94CP` → 密码 `46121036`
- SharedPreferences key：`r1al_license_ok_v1` / `_id_v1` / `_fail_v1` / `_lock_v1`

### 5.2 模块握手密码（4 位）

- 由模块侧下发要求（`0xAF`/`0xA8` 状态 254/255 触发弹窗），**初次连接必须输入**。
- 字符集：数字 + 英文字母，**大小写不转换，按用户输入原样发**。
- 认证成功 → 记入 `ble_password`，之后自动带；失败 → 清空并重新弹窗。
- **不预填默认值**（不要写 1234）。

---

## 6. 激活算法（`lib/core/proto/activation.dart`）

```
CRC16: poly = 0x1021（MSB-first）、seed = 0x5AA5
输入：UID 前 12 字节
每字节三轮：原字节 → a = (a + b) & 0xFF → o = 255 & o
```

> ⚠️ 官方小程序里 `4129` 是**十进制**，等于 `0x1021`。早期把它当十六进制抄成 `0x4129` 的版本，
> 对任何模块都激活不了 —— 本工程已修正为 `0x1021`，勿回退。

已验证向量：

| UID 前 12B | key |
|---|---|
| `04DC297839E339E3DC41495A` | `0xB762` |
| `04DC877839E339E33A42495A` | `0x1F08` |
| `00 01 02 03 04 05 06 07 08 09 0A 0B` | `0xB468` |
| `11..CC` | `0x26D8` |
| `E0 4E 7A 1C 69 29 00 01 02 03 04 05` | `0xD3CC` |

### 激活向导流程（`device_cmd_page.dart`）

1. **自检帧** `AF 00 02 FF FF`，等 2 s：
   - 回 `01` → 恒放行母版，直接判成功并提示，不再发候选码
   - 回 `00` → 走候选链
   - 回 `02` → 判「未激活/长度错」
2. **候选链**：UID 前 12 字节循环左移 `sh = 0..11` 各算一个 key，加手输 4 位 hex（可选），每帧 600 ms，最多 25 帧，收到 `01` 即停。
3. **结果弹窗**：`激活成功` / `恒放行母版` / `校验不符` / `未激活或长度错` / `无响应`。

「读取真实 UID」按钮：`0x53` 开通道 → 4 页 `0x52` 读取 → 从页 474 偏移 `0x2A8` 取 14 B 展示，用于怀疑手里 UID 不是芯片真实 UID 的场景。

---

## 7. 已实现功能（本分支）

- 首页 7 格：车辆控制 / 辅助驾驶 / 模块设置 / 参数配置 / 数据监控 / 快捷指令 / 更多 —— **不含「高级功能」**
- 快捷功能 4 项：前爆闪 / 后爆闪 / 脉冲喇叭 / 领航模式
- AP 设置（免打扰 9 / AP 12 / EAP 5）：固件门槛硬锁，被锁灰化 + 锁图标，长按 2 s 可强开
- 设备指令：激活 / 反激活（`0xAD`）/ 恢复默认（`0xA4`）三键各二次确认
- 启动密码 + 4 位模块握手密码双拦截
- 连接后不主动发送任何命令

---

## 8. 已知问题与待办

| # | 事项 | 说明 |
|---|---|---|
| 1 | 反激活/恢复默认只能「发出即报成功」 | 模块回包不可靠，`_sendNoWait()` 把断连异常也视为成功；`0xAD` 回包只提示「模块已确认反激活」，不作完成信号 |
| 2 | 激活候选链的「12 位移」未实机验证 | 若真机全不中，先「读取真实 UID」再用真实 UID 重试 |
| 3 | `0x77AA8` 落点为推演值 | 四页地址按 `0x1000 + seq*0x400` 推算，未做芯片级校验 |
| 4 | 4 位密码弹窗依赖模块主动下发要求 | 若某类模块连上不主动要密码，则不会弹；后续可在连上后主动查一次状态 |
| 5 | `more_page.dart` 有 4 个 unused 警告 | `_flashBuiltin` / `_exportFirmware` / `_shareFirmware` / `_comboRow`，历史保留，不影响构建 |
| 6 | 三种 flavor 共用同一套图标 | 用户此前要求区分，尚未换图 |

---

## 9. 仓库与 CI 凭证

| 项 | 值 |
|---|---|
| GitHub 账号 | `wangbbsto` |
| 仓库 | `wangbbsto/r1al`（私有） |
| 推送地址 | `https://x-access-token:<TOKEN>@github.com/wangbbsto/r1al.git main` |
| Token（classic PAT） | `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` |

> ✅ 该 token 已验证可用（可 push 触发 CI）。请勿外传；若被 GitHub 判定泄露会自动吊销，届时需重新生成。

推送注意：本地历史与远端不同源，`git pull --rebase` 会 add/add 冲突。直接 `git push --force origin HEAD:main`。

---

## 10. 移植/续改注意

1. `flavor.dart` 已把 `kLite = true` 写成常量，**不要改回 fromEnvironment**，否则构建会退回完整版逻辑。
2. `d933_page.dart` 在本分支**没有入口**，但代码留着；若要恢复「高级功能」入口，在 `home_page.dart` 里去掉 `if (kLite) return;` 那段。
3. UI 文案禁止出现可联想到 VIN 的字样。
4. 命令字符串大小写不转换，用户填完原样发。
5. 所有持久化 key 见 `core/license.dart` 与各页面顶部常量，改名前先确认没有迁移需求。
