# 交接说明 · 给原 AI（R1al v1.36 修改要点）

> 你之前写过一版 R1al（Flutter，TSL9 蓝牙模块离线控制 App）和一份协议分析报告。
> 我做了一轮**基于官方 4.0.2 解包原文**的交叉检查，并直接改完了 P0/P1 全部 + 大部分 P2。
> 这份文档是给你继续改的交接单：**协议硬事实 → 逐文件改动 → 必须验证的 3 项 → 验收方式**。
> 代码在 `R1al_v1.36_修复包.zip`（`lib/` + `docs/` + `pubspec.yaml` + `test/`）。

---

## 0. 三条不可动摇的产品约束（用户口述）

1. **D933 命令走「数据调试」通道，没有回执**；发完**必须关闭调试通道**，否则通道常开会影响正常收发。
2. **全程离线**，不依赖服务器（官方需要联网的部分已存档到 `docs/官方联网接口清单.md`）。
3. **深色 / 跟随系统 / 自动深色**三个开关必须真的能换肤，不能是假的。

---

## 1. 协议硬事实（已用官方解包逐条核对，照这个来）

### 1.1 业务帧（`0x55 0x7F`）
```
55 7F <type> <lenHi> <lenLo> <data…> <checksum>
checksum = (type + lenHi + lenLo + Σdata) & 0xFF     // 从 type 起累加
```
- 单帧 payload 上限 4096。
- **BLE 分包 = 协商 MTU − 3**（MTU 23 → 20B；MTU 247 → 244B），不是固定 244。
- 收包必须**支持脏字节重同步**：官方调试通道会回 `07 FE D9 …` 这类裸帧，解析失败要逐字节跳过，别原地卡死。

### 1.2 数据调试通道（`0xC0`，D933 就走这里）
```
0xC0 载荷 = [idHi, idLo, data0..data7]        // 2B CAN ID + 最多 8B 数据
0xC0 [0]  = 关闭调试通道
```
D933 帧 = `D9 33 | 01 sub a b 00 XOR`，其中 `D9 33` 是 **CAN ID**，后 6B 是数据，`XOR` = 前 7 字节异或。
- eap 开：`D9 33 01 01 01 01 00 EA` → 0xC0 载荷 `[D9,33,01,01,01,01,00,EA]`
- 全部打开：`D9 33 01 02 0F 00 00 E6`；全部关闭：`D9 33 01 02 00 00 00 E9`
- **不要**用 `write()` 裸写 8 字节；**不要**给它加 55 7F 封装。

### 1.3 订阅类
| opcode | 载荷 | 说明 |
|---|---|---|
| `0xB0` 车辆状态 | `[1]` 订阅 / `[0]` 退订 | 引用计数 + 1.5s 保活重发 + release 延迟 400ms 再发 [0] |
| `0xD0` 电池概览 | 固定 `[2]` | 3s 轮询；回包解析见 `battery.dart` |
| `0xA0` 设备信息 | 空 | 回 76B(TSL9)/178B 配置帧；byte0=hw_ver，byte4-17=UID |

### 1.4 写入类（最容易出错）
- `0xA3` **整帧回写**：读 `0xA0` → 取原帧 → 改位域 → 整帧发 `0xA3`。
  **没有底帧时禁止写入**（否则全 0 帧会覆盖模块全部参数）——官方同样会拒绝并提示「正在等待模块自动同步设置」。
- `0xA4` 恢复默认 **必须带 14B UID**；`0xA5` 重启、`0xAD` 反激活、`0xAF` 激活同。
- `0xAB` 快捷指令 / `0xBA` 蓝牙按钮：读 `[2]` 回 **256B**，写 = **256B 整帧**（不是 n×2B）。
- `0xB9` 氛围灯：`[0,sel]` 读 / `[1,sel]+256B` 写 / `[2,sel,idx]` 测试 / `[3,sel]` 清空。

### 1.5 参数表（45 项，76B）
`lib/core/proto/settings.dart`。要点：
- **反逻辑（0=开）**：`mianSwitch(28/3/1)`、`led(27/4/1)`、`*Buckle(34/1~3/1)`。
- `fsd = 28/5/1`（EAP 辅助）；`beep = 26/255`（21 档，值非线性：0/1/…/20/30/50/70/90/110/130/150/170/255）。
- `labSwitch` = **localOnly + labToggle**（纯本开关，不写 0xA3）；`labOnly` 字段只有它打开才显示。
- `hideInSettings`：`airAutoArid`、`frontRightEasyAccess` 在设置页隐藏。
- `hw_ver` 限制：`automdr [6,7,8,19]`、`lr [5,6,7,8,19]`、`ModeMDR [19]`、`steerAssistanceLighting [6,7,8,19]`；hw 未知(0) 时全部放行。
- **互斥**：`apAutoOpenType > 0` → `fsd = 0`；`fsd > 0` → `apAutoOpenType = 0`。

### 1.6 0xA7 车辆控制（已验证）
```
车门 0/1/2/3（左前/右前/左后/右后）      座椅停止 16
副驾座椅 12/13/14/15（前移/后移/靠背前/靠背后）
主驾座椅 26/27/28/29（同上）
锁 22 / 解锁 23
关闭前电机 47（开启 46）  关闭后电机 51（开启 50）  漂移 48 关 / 49 开（需 P 挡）
主驾记忆 52/54/56，女王 60，露营 58
副驾记忆 62/64/66，**女王 70，露营 68**（别写反！）
长按保存 = 恢复码 + 1
维护模式 255
```
> 车门 0-3 与按摩 base（17/19）仍缺官方 WXML 实证，见第 3 节。

### 1.7 0xBB 功能码（开关是三套码值）
`28/29/30` 电池预热 · `31/32/33/34` 充电盖板与充电枪 · `45/46/90` 脉冲喇叭 · `47/48/91` 远光爆闪 · `49/50/92` 前雾灯爆闪 · `51/52/93` 前雾灯领航 · `53/54/94` 后雾灯爆闪 · `55/56/95` 后雾灯领航 · `60/61/62` 锁车 · `100/101/102/104` 档位 · `250/251/252` 模块总开关。
**模拟滚轮也走 0xBB**（官方 4.0.2 根本不发 0xA2）：
- 左滚轮：上 141 音量+1 / 下 142 音量-1 / 左 143 上一曲 / 右 144 下一曲 / 中 140 播放暂停
- 右滚轮：上 146 车速+1 / 下 147 车速-1 / 左 148 车距+1 / 右 149 车距-1 / 中 24 限速

### 1.8 0xB0 车辆状态帧（逐字段）
`lib/core/proto/gauge_state.dart` 已按官方 `parseGaugeFrame` 重写，关键位：
```
u32@0 : 速度 bit0-8 / 档位 bit9-11 / 转向 bit12-13 / AP bit14-15 / 车门 bit16-19
        light = (bit20-23) | (bit27<<4 的1位) | ((b[4]<<1)&32) / SOC bit24-30
u32@4 : 常亮 bit0(1=关) 前备箱 bit1 比例 bit2 运动 bit3 后备箱 bit5 里程 bit6-31 (/10 km)
b8-11 : 四轮胎压 ×0.025（0/255 无效）
u32@12: 电门 bit0-7(/250*100%) 后电机 bit8-18(有符号/2) 前电机 bit19-29(有符号/2)
b15-17: 海拔(>>>6 &0x3FFF 有符号) / b17>>4&3 电池加热 / >>6&1 单位 / >>7&1 手扶
u32@18: 四轮刹车温度 (10bit-40)，第4轮跨 b22 低2位
u32@23: 鼓风机 5×(bit0-9) 蒸发器 5×(bit10-20) 座舱温度 0.1×(bit21-31)-40
b27   : 环境温度 ×0.5-40
u32@28: 电芯电压 0.002×(bit0-11) 续航 1.61×(bit12-21) 电池温度 0.5×(bit22-31)-40
u16@31: 限速 5×(bit7-11)（仅 2≤档位≤4） 盲区 bit12-13 / bit14-15
```
⚠️ 原实现从 byte17 之后**全部错位**（把 b18/b19/b20 当电芯电压/续航/温度，把 b21/b23 当限速/盲区）。

### 1.9 认证（0xA8）
- 官方：`authStatus=checking` 时收到 **≥2 次有效 0xA0** 且 `设备运行固件就绪(buf[3]&1)` 才 `completeBleAuth`；`0xA8` 回 1 才是密码正确，254/255 = 需要密码，0 = 错。
- 本工程：TSL9 实测不回 0xA8，**放宽为「收到 ≥1 次 0xA0」**，并且**每次连接清零计数**（原来跨连接累积，第二次连接会「秒认证」）。

---

## 2. 逐文件改动（v1.35 → v1.36）

### 新增
| 文件 | 作用 |
|---|---|
| `lib/core/app_theme.dart` | 深色/跟随系统/自动深色 + 字体缩放；三开关互斥规则同官方 |
| `lib/core/ui.dart` | `R1Toast` 居中胶囊提示（官方 showToast 风格），统一替换 15 个页面的 SnackBar |
| `docs/官方联网接口清单.md` | 官方 `ble.php` 9 个 `fun` + 固件分页下载格式（离线化存档） |
| `docs/本轮修改记录.md` | 本次逐项改动 |
| `test/protocol_test.dart` | 帧/参数表/激活码/D933/0xAB/OTA/0xB0 单测（可直接 `flutter test`） |
| `pubspec.yaml` / `analysis_options.yaml` | 让 `lib/` 可独立 analyze |

### 改写
- `core/proto/frame.dart`：收包器支持**逐字节重同步**（原实现遇脏字节永久卡死）；`split(frame, chunk)` 语义改为「按分包字节数」。
- `core/proto/gauge_state.dart`：0xB0 全字段重写（见 1.8），四轮胎压 + 刹车温度 + 空调三件套。
- `core/proto/opcodes.dart`：只保留官方实际发送的 16 个 opcode；`WheelKey(0xA2)` 删除；新增 `FunCmd` 滚轮码、模块开关码、副驾记忆码。
- `core/proto/settings.dart`：45 字段补 `hideInSettings / hwVer / localOnly / labToggle`；`test` → `labSwitch`；新增 `visibleInSettings()`。
- `core/proto/d933.dart`：注释改为「0xC0 CAN 帧、无回执、发完关通道」；显示名 `转向灯左右闪` → `左右闪`。
- `core/ble/ble_service.dart`：UID 自动回填 + 本地缓存、MTU 动态分包、调试通道 API（`sendDebugCan/closeDebugChannel/sendD933`）、0xB0 订阅 Hub、连接时清认证计数。
- `core/ble/ble_controller.dart`：`uid` 改为读 service；密码统一 `ble_password`。
- `core/theme.dart`：**双色板 + 运行时 getter**（浅色=官方 `.theme-light` 变量，深色=官方默认变量）；`light()/dark()`。
- `app.dart` / `main.dart`：`themeMode` + `darkTheme` + 全局 `textScaler`；切主题时用 `ValueKey(dark)` 强制重建页面树；密码弹窗改听 `authEvents`。
- `pages/settings_page.dart`：三个开关接 `AppTheme`；字体滑杆生效；恢复默认带 UID；「蓝牙配对」改为进 `BleHostPage`。
- `pages/parameter_page.dart`：写帧守卫 + 实验室功能开关 + 未连接置灰 + 互斥 + 长按保存记忆；**座椅/车门/滚轮已移出**。
- `pages/vehicle_control_page.dart`：承接座椅调节/座椅记忆/车门/模拟滚轮四个区块。
- `pages/home_page.dart`：快捷第 5 项改「模块开关」，前 4 项读设备帧 `on/fxp` 位；常用功能官方 3+2 前置；线束拔出提示；防连点。
- `pages/vehicle_state_page.dart` / `tpms_page.dart`：新 GaugeState、四轮方块、SOC 环 + 速度、订阅走 `acquireGauge/releaseGauge`、`len>=4` 起解析。
- `pages/battery_page.dart`：0xD0 固定 `[2]` + 3s 轮询。
- `pages/debug_page.dart` / `d933_page.dart`：发送改走 0xC0。

### 机械改动（注意）
因为 `R1Theme` 颜色**不再是 const**，已清理 8 个文件里 81 处「const 表达式引用 R1Theme」的写法。
👉 **以后写新 UI 时，`R1Theme.xxx` 不能放进 `const` 上下文**，否则编译报错。

---

## 3. 必须实机/抓包确认的 3 项（我这边没设备）

| # | 问题 | 现在代码里的假设 | 怎么验证 |
|---|---|---|---|
| 1 | 0xA7 **车门码** | 用 `0/1/2/3`（1.2.7 逆向） | 官方 WXML `data-code` 没解出来；用官方小程序点一次车门，抓 0xA7 载荷。若实际是 10/11/12/13，改 `VehicleCmd.door*` 即可 |
| 2 | 座椅**按摩 base** | 用 17/19（关）+1（开） | 同上，抓 0xA7；官方 `sendControl(base+(on?1:0))`，base 在 WXML `data-base` |
| 3 | **TSL9 是否回 0xA8** | 不回 → 收到 1 次 0xA0 即认证通过 | 抓一次连接日志。若实车反复「验证中」，把 `ble_service.dart` 里 `_a0ConfigCount >= 1` 改成 `>= 2`（官方规则），并补 `deviceRuntimeReady` 门槛 |

---

## 4. 验收步骤

```bash
# 1) 静态检查（本机没有 Flutter SDK，这部分我没跑过，请务必先跑）
flutter pub get
flutter analyze          # 预期 0 error；有 lint 提示按需 ignore

# 2) 协议单测（纯 Dart，不需要设备）
flutter test

# 3) 实机回归（按这个顺序）
① 连接：首页 → 蓝牙 → 扫描/连接 → 顶部状态应从「验证中…」变「已连接」
② 参数：控制 → 参数配置 → 应显示 45 项；未连接时整页置灰 + 顶部黄条
③ 写参数：改「模块总开关」→ 断开重连 → 值应保持（说明整帧回写正确）
④ D933：高级功能展开 → 开 eap → 再回首页点快捷项，确认业务帧仍正常（证明调试通道已关）
⑤ 仪表：进仪表盘页 → 速度/档位/SOC/四轮胎压应有值（简帧只要 4B）
⑥ 深色：控制 → 打开「深色模式」→ 立即整页变深色；再开「跟随系统」→ 深色开关自动关
⑦ 字体：滑杆拉到 28 → 全 App 字号变大
```

---

## 5. 回归风险 / 别乱动的地方

1. **不要**把 `R1Theme` 颜色改回 `const`（会触发 81 处编译错误）。
2. **不要**给 D933 加 55 7F 封装，也**不要**删掉 `closeDebugChannel()`。
3. **不要**在 `_buf == null` 时允许写 0xA3（会把模块参数清零）。
4. **不要**把 0xB0 的解析改回 byte18/19/20（见 1.8 的位定义）。
5. **不要**把滚轮改回 0xA2，也不要恢复「90° 方向映射」那套结论（官方走 0xBB）。
6. `frame.dart` 的 `split(frame, chunk)` 第二个参数现在是**分包字节数**（MTU-3），不是 MTU。
7. `settings.dart` 里 `labSwitch` 的 `offset = -1`，`merge()` 会跳过它，别当成 bug。

---

## 6. 还欠的（可选，优先级低）

- 官方 gauge 是**全屏自定义仪表**（速度环 + 四角信息条）；现在是「卡片式」第一版，视觉可继续迭代。
- `advanced_settings_page.dart`、`d933_page.dart` 是历史页面（后者已改走 0xC0，前者仍是旧参数页），确认不用可删。
- `test/` 只覆盖协议层；UI 的 golden 测试建议用 `flutter test --update-goldens` 自己生成一版基线。
