# WinMouse — 把 Windows 鼠标手感搬到 macOS

一个菜单栏小工具，把三个知名鼠标工具的核心功能"缝合"为一体：

| 功能 | 来源灵感 | 实现 |
|---|---|---|
| 指针跟手（Windows 曲线/线性增益） | LinearMouse | 把**从你自己的 Windows 注册表导出的真实加速曲线**写进 macOS 原生指针加速，光标由系统直接按这条曲线走 |
| 滚轮增强 | Mos / Mac Mouse Fix | 平滑滚动（每格固定距离 + 跟随屏幕刷新的动画）、快速连滚加速、⇧ 横向 / ⌥ 精细、速度倍率、方向反转（只影响鼠标滚轮，触控板不动） |
| 侧键映射 | Mac Mouse Fix | X1/X2 → 后退/前进（⌘[ / ⌘]），可开关 |

## 原理

```
移动: Windows 五点曲线(读自注册表) → 拟合成 macOS 参数曲线 → 写入鼠标的 HID 服务
      鼠标硬件 → WindowServer 指针过滤器: 每次上报 floor(|dx,dy|) 计数查曲线 → 光标位移(系统自己算, 不看时间, 与 Windows 一致)
      CGEventTap(只监听) → 读原始计数, 供实时监测/诊断录制

鼠标硬件 → macOS → CGEventTap 拦截
        ├─ 滚轮: 平滑开 → 吞掉离散事件, 原始格数 × 每格距离(× 加速) → DisplayLink 逐帧发连续像素滚动
        │        平滑关 → 行/像素增量缩放(带余量) + 可选反转 → 放行
        └─ 侧键: X1/X2 → 吞掉原事件, 发送 ⌘[ / ⌘]
```

- **Windows 曲线模式**（EPP 开 · 默认手感）：现代 Windows 实际公式 `增益 = (Y/X) × 96/420`，其中 `X = 每次上报计数 / 3.5`（与时间无关，因此换算成手速时与回报率有关）。100% 缩放下：慢速 ×0.57，每报约 7.9 计数（X≈2.26，1000Hz 鼠标即 7.9 counts/ms）处 ×1.0，末点 ×2.54，再往外按末段斜率外推、趋近 ×2.69（公式经 MarkC 逆向实测验证）。曲线控制点为注册表实测值：

  | 点 | X (每报计数/3.5) | Y (输出) | 实际像素增益（100% 缩放） |
  |---|---|---|---|
  | 1 | 0 | 0 | ×0.57（慢速段） |
  | 2 | 0.43 | 1.07 | ×0.57 |
  | 3 | 1.25 | 4.14 | ×0.76 |
  | 4 | 3.86 | 18.98 | ×1.13 |
  | 5 | 40.0 | 443.75 | ×2.54 |

- **原生曲线**：光标位置由 WindowServer 里的指针过滤器（IOHIDFamily 开源的 `IOHIDPointerScrollFilter`）计算，而且在任何事件 tap 之前就算好了——
  在 tap 里改位移字段甚至改 `location` 都不会让光标多走一点（实测光标 100% 跟随系统自己的加速，改 location 还会来回抖动、触发"晃动鼠标以定位"把光标放大）。
  所以 WinMouse 不再改事件，而是把曲线交给系统执行：该过滤器允许按设备指定一条"用户参数曲线"（`UserPointerAccelCurvesKey`），形式为
  `c1·s + c2·s² + c3·s³ + c4·s⁴`、超过切点后按切线直线延长，输入 `s` 是每次上报的计数（按设备分辨率归一）。
  Windows 曲线本身是"凸折线 + 末段直线"，正好用这个形式拟合：常用手速（每报 1–120 计数）最大误差约 5%，20 计数以上几乎精确（`Core/NativeCurve.swift`）。
  写入后系统"跟踪速度"滑块不再影响速度，灵敏度完全由 WinMouse 决定；若系统设置里关了"指针加速"（线性缩放，此时系统不用曲线），接管期间会临时打开，退出时还原。
  写入的曲线不会随进程退出自动撤销，WinMouse 在暂停、退出、被 kill（SIGTERM/SIGINT）时都会先恢复系统默认；万一崩溃，重新打开 WinMouse 或拔插鼠标即可复原。
- **纯线性模式**（EPP 关 · 游戏手感）：固定增益，纯 1:1 映射。
- **平滑滚动**：滚轮每一格固定滚 100pt × 速度倍率（≈ Windows 上 Chrome/Edge 默认的 3 行），格数读 IOHIDEvent 里 macOS 滚轮加速之前的原始值，
  不再出现"慢滚一格几乎不动、快滚一下飞出去"。每个轴是一个临界阻尼弹簧在追目标位置：起步柔和加速、收尾减速、不回弹，
  逐帧用精确解推进（跟随光标所在显示器的刷新率，60/120Hz 一致）。动画进行中来了新的一格，只把目标往后延、当前速度保留，
  所以连续滚动是一股稳定的流，而不是每格重新起步的一顿一顿（每秒 10 格时，两格之间的最低速度约为最高的 45%，旧的一阶指数动画只有 13%）。
  反向滚动立即刹车。**平滑度**滑块设单格动画时长（120–400ms，默认 250ms）：越长越顺滑、跟手越慢。可选加速：10 格/秒以内保持线性，更快时每格距离逐步放大到最多 ×4。
  合成的是不带手势阶段的连续滚动事件，应用按像素精确滚动，但不会触发边缘回弹或 Safari/Chrome 的横滑返回。
  修饰键：⇧ 横向（⇧ + 下滚 = 右滚，同 Windows）、⌥ 精细（每格 ×0.2、不加速）；按住 ⌘/⌃ 时原样放行，应用自己的缩放和系统辅助缩放照常工作。
- **低延迟**：指针移动完全由系统处理，WinMouse 不在光标路径上；读取移动数据用的是只监听的 tap，系统不等它返回。
  滚轮/侧键的 tap 运行在专用事件线程（`userInteractive` QoS），与 UI 主线程完全隔离——设置窗口动画、菜单、权限轮询都不会阻塞鼠标事件。

## 构建与打包（在 Mac 上）

```bash
cd WinMouse
./scripts/make_app.sh     # 编译 release 并打包成 build/WinMouse.app（含临时签名）
open build/WinMouse.app
```

要求：macOS 13+，Xcode Command Line Tools（`xcode-select --install`）。
直接 `swift run` 也能跑，但只有 .app 形态开机自启才生效、辅助功能授权身份才稳定。

推送或打 tag 后 GitHub Actions（`.github/workflows/build.yml`）会自动构建通用二进制并产出
`WinMouse-macOS-universal.zip`（打 tag 时额外发布到 Releases）。tag 构建的版本号取 tag，
分支构建为 `默认版本+短SHA`。

## 自动更新

- 菜单栏 → **检查更新…**，或设置窗口 → **关于** → **检查更新…**（两处共用同一流程）；
  启动后与每 24 小时也会静默检查一次，发现新版本后菜单项与按钮变为 **下载并安装 vX.Y.Z…**、
  "关于"标签出现红点，确认后自动下载、原地替换 .app 并重启。
- 发布新版本：改 `Info.plist` 版本号 → 推送 `main` → 打 `vX.Y` tag 并推送，CI 自动构建并发布 Release。
- 更新源为 GitHub Releases 的 `WinMouse-macOS-universal.zip`，按版本号数字段比较
  （`v1.10` > `v1.2`）。
- 仓库为私有时匿名 API 不可用，自动回退本机 `gh` CLI（`brew install gh && gh auth login`）；
- 辅助功能授权锚定签名身份：CI 默认 ad-hoc 签名，每次更新后需重新勾选授权。
  一次性配置后可消除——本地导出证书并写入 secrets，CI 即用与本地相同的自签证书签名：

  ```bash
  scripts/export_cert.sh                                  # 导出证书（make_cert.sh 创建的那张）
  gh secret set WINMOUSE_DEV_P12 < build/winmouse-dev.p12.b64
  gh secret set WINMOUSE_DEV_PASSWORD -b 'winmouse-dev'
  ```

## 应用界面

- **菜单栏**：🖱️ 图标（未授权时 ⚠️），快捷开关启用状态、切换曲线模式、开机自启、打开设置、检查更新、退出
- **设置窗口**（菜单栏 → 设置…），分页式：
  - **指针**：运行状态（未授权时显示授权按钮）、启用开关、曲线模式（Windows 曲线 / 纯线性）、指针灵敏度（对数滑块）、DPI 与 400dpi 锚定、**实时曲线图**（横轴"每次上报计数"对数轴、拐点、最近一次移动红点）、**实时监测**（每报计数、速度、曲线/总增益、原生曲线应用状态与拟合误差、系统近期实测增益）、校准提示
  - **滚轮与按键**：滚轮速度倍率、方向反转、平滑滚动（平滑度 / 加速 / 修饰键开关）、滚轮实时监测（格数来源、加速倍率、本格距离）、侧键 X1/X2 → 前进/后退
  - **关于**：使用步骤、辅助功能授权按钮、开机自启、曲线数据来源说明

## 首次运行（重要）

1. 启动 WinMouse.app，指针曲线立即生效（写入系统原生加速不需要任何权限）。系统里的"指针加速""跟踪速度"不用动，接管期间它们不起作用，退出后恢复原样。
2. 首次会请求**辅助功能**权限（滚轮、侧键与实时监测需要）：系统设置 → 隐私与安全性 → 辅助功能，勾选 WinMouse（`swift run` 方式则授权给终端）。
3. 菜单栏图标说明：🖱️ 正常工作；⚠️ 未获权限（点击菜单"授权辅助功能…"）。

## 校准（做到和你的 Windows 位移一致）

1. 同一只鼠标，两台电脑 DPI 设成相同值，Windows 滑块保持默认 6/11。
   注意：用 Windows 驱动软件设置的 DPI 在 Mac 上不生效，鼠标会用自己存的档位（实测有 800 → 1200 的情况）。
   拿不准时用鼠标上的 DPI 键切到与 Windows 相同的档位，或量一下：把尺子放在鼠标**旁边**（鼠标压在尺子上传感器读不到），
   菜单"录制移动数据"后沿尺子平移 10 cm，DPI ≈ 计数 / 3.937。DPI 与回报率都一致时，灵敏度 ×1.00 就是 Windows 默认手感。
2. Windows 上匀速移动鼠标一段距离，记住光标行程。
3. Mac 上打开 WinMouse → 设置…，选好鼠标 DPI，微调"灵敏度"，直到同样手上距离光标行程一致。
4. 先用中速校准，再分别验证慢速与快速甩动（曲线形状已内置，无需调）。

> 从旧版本升级：旧版在事件 tap 里改位移，实际上光标一直走的是 macOS 自己的加速（关了"指针加速"时是"跟踪速度"的纯线性缩放），
> 之前校准出的灵敏度并没有真正作用到光标上。改成原生曲线后请按上面步骤重新校准一次。

## 文件结构

```
WinMouse/
├── Package.swift
├── Info.plist                # .app 包配置（LSUIElement 菜单栏应用、bundle id、版本）
├── scripts/
│   ├── make_app.sh           # 一键打包 build/WinMouse.app（写入版本号；优先用自签证书签名）
│   ├── make_cert.sh          # 创建自签代码签名证书（每台机器一次，重编译不丢授权）
│   ├── export_cert.sh        # 导出证书为 base64 → 配置 GitHub secrets（CI 同证书签名）
│   ├── read_curve.ps1        # 在 Windows 上重新导出注册表曲线（如有改动）
│   └── verify_curve.ps1      # 打印增益表，验证曲线数学与 Swift 实现一致
├── reference/                # 参考用开源实现克隆（已被 .gitignore 排除）
└── Sources/WinMouse/
    ├── main.swift            # 入口，菜单栏应用
    ├── AppDelegate.swift     # 菜单栏、权限轮询、登录项
    ├── Core/                 # 鼠标逻辑
    │   ├── EventTap.swift        # CGEventTap（专用事件线程）：滚轮 + 侧键映射；移动只读（实时监测）
    │   ├── NativeCurve.swift     # 把 Windows 曲线拟合成 macOS 参数曲线（多项式 + 切线延长）
    │   ├── PointerAccel.swift    # 把曲线写进各鼠标的系统指针加速，暂停/退出时恢复
    │   ├── MoveRecorder.swift    # 诊断：录制逐事件移动数据（原始计数、系统增量、光标位置）
    │   ├── SmoothScroll.swift    # 平滑滚动：临界阻尼弹簧动画、DisplayLink 逐帧发连续滚动、加速、反向刹车
    │   ├── MouseDevices.swift    # 鼠标设备枚举 + 读 IOHIDEvent 原始计数（指针/滚轮）
    │   ├── TransferFunction.swift# Windows 五点曲线（实测常量）+ 线性模式
    │   ├── Updater.swift         # 自动更新：检查 GitHub Releases（私有仓库回退 gh）→ 下载 → 替换 .app → 重启
    │   └── Settings.swift        # UserDefaults 持久化
    └── UI/                   # 设置界面
        ├── SettingsWindow.swift  # 设置窗口：三页 + 实时监测
        └── CurveGraphView.swift  # 归一化增益曲线图（对数速度轴 + 当前速度红点）
```

Windows 侧曲线若被改动（驱动、加速补丁），在 Windows 上运行 `scripts/read_curve.ps1`，把输出的 raw 值按 16.16 定点换算后替换 `Core/TransferFunction.swift` 里的 `curveX / curveY` 即可。

## 已知限制

- 原生曲线用到两个未公开但长期稳定的接口：`IOHIDEventSystemClientCreateWithType`（Monitor 类型客户端；系统公开的"简单客户端"无权写曲线键）和 `UserPointerAccelCurvesKey`。系统若改掉它们，设置页会显示"原生曲线未生效"。
- 曲线只写给真实鼠标：IOKit 枚举到的外接鼠标设备（GenericDesktop/Mouse，排除内置触控板）及其下的 HID 服务。DriverKit 鼠标（如 USB 游戏鼠标）的事件由设备下两层的 AppleUserHIDEventService 发出，所以沿 IOService 树往上找到鼠标设备即算。触控板、绘图板不受影响。滚轮模块本就只处理离散滚动，触控板连续滚动不受影响。
- 实时监测读的原始计数来自 IOHIDEvent 的未公开接口（`CGEventCopyIOHIDEvent` / `IOHIDEventGetFloatValue` 等，LinearMouse 也在用同类接口）；取不到时只是没有监测数据，不影响曲线。
- 平滑滚动发出的是像素级连续滚动。极少数只认"行"增量的应用（部分游戏、个别按格缩放的应用）可能滚得不对：按住 ⌘/⌃ 滚动会原样放行，或在设置里关掉平滑滚动。暂无按应用排除的设置。
- 滚轮格数同样来自 IOHIDEvent 原始值；取不到时按"每个事件 1 格"计，设置页滚轮"实时"一栏会标橙。
- 游戏 raw input 直接读设备、不经过系统指针加速，不受影响（与 Windows 行为一致）。
- 曲线直接吃每次上报的原始计数（与真实 Windows 一致：系统不识别鼠标 DPI），高 DPI 鼠标会更早进入加速段；校准只需两台电脑 DPI 设成相同值。若更想要"400dpi 设计基准"手感（拐点按手速固定），可在设置里勾选锚定并选对 DPI。
- 系统曲线按设备分辨率（`HIDPointerResolution`，多数鼠标未声明，按 400 计）归一，WinMouse 拟合时用同一个值，不影响结果。

## 参考与致谢

- 微软《Pointer Ballistics for Windows XP》（曲线算法官方描述，现代 Windows 沿用）
- [LinearMouse](https://github.com/linearmouse/linearmouse)、[Mac Mouse Fix](https://github.com/noah-nuebling/mac-mouse-fix)、[Mos](https://github.com/Caldis/Mos) — 同类开源实现，进阶功能（按设备过滤、滚轮、按键）可参考它们的源码
