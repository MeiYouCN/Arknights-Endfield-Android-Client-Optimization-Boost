# Endfield Optimizer · 终末地性能优化套件

> 《明日方舟：终末地》Android 端（已 root）的绑核 / 锁频优化模块 + 游戏内渲染分辨率接管模块。

<p>
<img src="https://img.shields.io/badge/Magisk-20.4%2B-00AF9C?logo=magisk" alt="Magisk">
<img src="https://img.shields.io/badge/KernelSU-supported-6C7BFF" alt="KernelSU">
<img src="https://img.shields.io/badge/APatch-supported-8A2BE2" alt="APatch">
<img src="https://img.shields.io/badge/LSPosed-93%2B-3DDC84" alt="LSPosed">
<img src="https://img.shields.io/badge/Android-12%2B-3DDC84" alt="Android">
<img src="https://img.shields.io/badge/ABI-arm64--v8a-blue" alt="ABI">
</p>

---

## 这是什么

两个互相配合的模块，解决同一件事：**让终末地在手机上跑得更稳、更清晰，但不牺牲系统层的其他 App**。

| 组件 | 形态 | 做的事 |
| --- | --- | --- |
| **Endfield Optimizer** | Magisk / KernelSU / APatch 模块 | 把 Unity 主线程绑到主核、渲染线程绑到次主核，配置 1 时锁最高频 + GPU 动态调频；WebUI 实时看频率、温度、渲染状态 |
| **Endfield RenderRes** | LSPosed 模块（APK） | 在游戏进程内把「玩家镜头」的窗口缓冲区几何改成 2K，GPU 按 2K 渲染，SurfaceFlinger 负责缩放到屏幕 |

> 关键点：**不改系统分辨率、不改 DPI**。改屏幕分辨率会让桌面、所有 App 一起变糊变卡；这里只改游戏进程自己的 Surface 缓冲区尺寸，游戏外一切照旧。

---

## 为什么不用「改分辨率」那套

| 做法 | 影响范围 | 结果 |
| --- | --- | --- |
| `wm size` / 改 `ro.sf.lcd_density` | 全系统 | 桌面、通知栏、其他 App 全部跟着变，UI 错位，恢复麻烦 |
| 游戏内画质选项 | 游戏自己 | 很多版本没有独立的渲染分辨率档位，或者和 UI 缩放耦合 |
| **本项目的 `ANativeWindow_setBuffersGeometry`** | 仅游戏进程 | 只有游戏的 Surface 变大，UI 覆盖层、录屏、其他 App 不受影响 |

---

## 架构

```mermaid
flowchart LR
    subgraph Root["Endfield Optimizer（root 模块）"]
        S[service.sh 轮询 3s] --> P[绑核 taskset]
        S --> F[锁频 / GPU 动态]
        S --> T[WebUI 遥测]
        S --> C["/data/local/tmp/endfield_profile.json"]
    end

    C -->|enabled / mode / w / h| L

    subgraph Game["终末地进程（LSPosed 注入）"]
        L[RenderRes Engine 每 2s 读配置] --> N[libendfield_renderres.so]
        N --> HOOK["hook: setBuffersGeometry<br/>eglCreateWindowSurface<br/>vkCreateAndroidSurfaceKHR"]
        HOOK --> BUF[Surface 缓冲区 = 3200×1440]
        BUF --> SF[SurfaceFlinger 缩放到 1080×2400]
    end

    Game --> ST["&lt;pkg&gt;/files/endfield_lsp_status.json"]
    ST -->|回读状态| T
```

两个模块通过文件解耦：root 侧写参数、LSP 侧读参数并回写运行状态，WebUI 同时展示两边。

---

## 一、Endfield Optimizer（root 模块）

### 两种配置

| | 配置 1 · 性能 | 配置 2 · 均衡 |
| --- | --- | --- |
| CPU 绑核 | UnityMain → 主核，UnityGfxDeviceW* → 次主核 | 同样绑核 |
| CPU 频率 | governor 切 `performance`，锁到最高频 | 不干预，交给设备调度 |
| GPU 频率 | 动态区间 `300MHz ~ 最高档` | 不干预 |
| 线程优先级 | 主线程 / 渲染线程 `nice -20` | 不干预 |
| 渲染分辨率 | 通知 RenderRes 提到 2K | 关闭修改，走原生分辨率 |
| 发热 | 明显 | 温和 |

切换方式：KernelSU / APatch 模块页的「执行」按钮（`action.sh`），或在 WebUI 里点。

### v1.1.2 → v1.2.0 修掉的问题

| 问题 | 旧版表现 | v1.2.0 |
| --- | --- | --- |
| `/proc` 全量扫描每轮都跑 | 游戏没开也每 3 秒 fork 上百个进程读 cmdline，持续耗电 | 只做兜底，时间戳节流，默认 60s（`FULLSCAN_INTERVAL`） |
| 节点路径每轮重复解析 | 每个 CPU 每次遥测都重新遍历 `cpufreq/policy*` | 启动解析一次并缓存 |
| 每 3 秒无条件写 sysfs | 值没变也写，徒增调度抖动 | `write_if_changed`：读回比较，相同跳过 |
| 锁频只写不验 | 部分内核写 `scaling_min_freq` 被 governor 拉回，界面却显示已锁 | 回读校验，结果进 `cpu_locked` / `cpu_lock_failed` |
| governor 不备份 | 退出游戏后调度器还是 performance，续航变差 | 备份 min/max/governor，退出/切配置/卸载时恢复 |
| 配置放模块目录 | Magisk 升级替换目录，用户设置丢失 | 全部迁到 `/data/adb/endfield_optimizer/` |
| GPU 频率表只认一处 | 部分机型缺 `available_frequencies`，下限算不出 | 兼容 kgsl `gpu_available_frequencies`、mali `available_frequencies` |
| 写死 CPU7 | 6 核机 `taskset` 到不存在的核，静默失败 | 核号越界自动回退 |
| 没有日志 | 出问题只能猜 | `logs/service.log`，自动保留最近 200 行 |

### 新增

- `action.sh`：一键切配置。
- `status.json` 新增 `cpu_main` / `cpu_gfx` / `cpu_locked` / `cpu_lock_failed` / `governor` / `gpu_locked` / `lsp`（内嵌 RenderRes 实时状态）。
- 配置项：`CPU_GOVERNOR`、`RENICE_BOOST`、`ENABLE_LSP`、`LSP_MODE`、`LSP_WIDTH`、`LSP_HEIGHT`、`LSP_SCALE`。
- WebUI 新增「2K 渲染」卡片：是否注入、目标分辨率、实际分辨率、hook 点数 / 命中次数、最近错误。
- 向下兼容 v1.1.x 的 `MAIN_CORE_MASK=80` 写法（自动换算成核号）。

### 完整配置项

```ini
PROFILE=1                                  # 1 性能 / 2 均衡
TARGET_PKGS="com.gryphline.endfield.gp com.hypergryph.endfield"
MAIN_CORE=7                                # UnityMain 绑核
GFX_CORE=6                                 # 渲染线程绑核
GPU_MIN_MHZ=300                            # GPU 动态下限，上限自动取最高档
POLL_INTERVAL=3                            # 轮询间隔（秒）
CPU_GOVERNOR=performance                   # 0 = 不改 governor
RENICE_BOOST=1                             # 主/渲染线程 nice -20
FULLSCAN_INTERVAL=60                       # /proc 兜底扫描间隔（秒）
LOG_ENABLED=1
ENABLE_LSP=1                               # 0 = 永不改渲染分辨率
LSP_MODE=height                            # fixed / height / width / scale
LSP_WIDTH=2560
LSP_HEIGHT=1440
LSP_SCALE=1.0
```

配置文件在 `/data/adb/endfield_optimizer/config.conf`，**升级模块不会重置**。

---

## 二、Endfield RenderRes（LSPosed 模块）

### 原理

接管游戏窗口的缓冲区几何，而不是系统分辨率：

1. `ANativeWindow_setBuffersGeometry(w, h, fmt)` —— 主力路径，直接告诉 Surface 新尺寸，GPU 按该尺寸渲染。
2. `eglCreateWindowSurface` / `eglCreatePlatformWindowSurface(EXT)` —— 创建 GL 绘制表面前先定几何（Unity 走 GL 时的主路径）。
3. `vkCreateAndroidSurfaceKHR` —— Unity 走 Vulkan 时，从 `VkAndroidSurfaceCreateInfoKHR.window` 取 ANativeWindow 后设几何，swapchain extent 会跟着变。
4. Java 兜底：`Surface#setBuffersGeometry`、`SurfaceHolder#setFixedSize`（仅 `fixed` 模式）。

### 两种 hook 手段（可同时生效）

| 手段 | 实现 | 优点 | 风险 |
| --- | --- | --- | --- |
| **GOT / PLT 重定位改写**（默认开） | 遍历 `dl_iterate_phdr`，解析 DT_RELA / DT_JMPREL / DT_SYMTAB / DT_STRTAB / DT_STRSZ，替换 `R_AARCH64_JUMP_SLOT` / `R_AARCH64_GLOB_DAT` | 只改数据段，**不碰代码页，不受 BTI / PAC 影响**；每 2s 重扫覆盖延迟加载的 libunity | 只对「通过 GOT 调用」的路径有效 |
| **AArch64 内联 hook**（默认开，安全优先） | 只搬入口 4 条指令（16 字节），trampoline 用直接 `B` 跳回 `target+16` | 覆盖直接调用；避开 BTI 落点检查 | 入口含 ADR/ADRP/B/BL/B.cond/CBZ/TBZ/LDR-literal 等 PC 相对指令时**直接放弃**——宁可这次不生效也不把游戏打崩 |

### 分辨率模式

| 模式 | 含义 | 1080×2400（20:9）屏的实际结果 |
| --- | --- | --- |
| `fixed` | 固定 `LSP_WIDTH × LSP_HEIGHT` | 2560×1440（16:9 屏才不变形） |
| **`height`（默认）** | 固定短边，宽按窗口比例算 | 3200×1440 |
| `width` | 固定宽，高按比例算 | 2560×约 5690（像素暴涨，慎用） |
| `scale` | 屏幕分辨率 × `LSP_SCALE` | 1000×2222（`LSP_SCALE=0.93`） |

> 默认 `height` 是为了不变形：硬推 16:9 的 2560×1440 在 20:9 屏上会被拉长。

---

## 安装

**前置要求**

- Android 12+，设备已 root（Magisk / KernelSU / APatch），并已装 LSPosed（Zygisk 或 Riru 版均可，API ≥ 93）。
- 处理器为 arm64（32 位进程不支持，hook 是 AArch64 实现）。
- 与《终末地》包名匹配：`com.gryphline.endfield.gp`（国际）/ `com.hypergryph.endfield`（国服）。

**步骤**

1. 刷入 `Endfield_Optimizer_Root_Module_v1.2.0.zip`，重启。
2. 安装 `Endfield_RenderRes_v1.0.0.apk`。
3. LSPosed 里启用 **Endfield RenderRes**，作用域**只勾**《终末地》。
4. **强制停止游戏**后重新启动（LSPosed 需要进程重启才注入）。
5. 打开模块 WebUI（KernelSU 模块页 / `http://127.0.0.1:8080` 视管理器而定），切到「配置 1」。

---

## 验证

```sh
# 1. 渲染状态（LSP 侧回写）
su -c 'cat /data/data/com.gryphline.endfield.gp/files/endfield_lsp_status.json'

# 2. hook 日志
su -c 'logcat -s EndfieldRenderRes'
#   期望：窗口缓冲区已设为 3200x1440 / GOT hook: eglCreateWindowSurface @ ...

# 3. 优化器状态与日志
su -c 'cat /data/adb/endfield_optimizer/status.json'
su -c 'tail -n 50 /data/adb/endfield_optimizer/logs/service.log'
```

WebUI 的「2K 渲染」卡片显示 **已注入**、实际生效宽高非 0、Hook 点 / 命中次数随场景增长，即为生效。
主观上：UI 文字与贴图明显更锐利，帧率下降、温度上升——这是像素数涨了的必然结果。

---

## 从源码构建

### 一键（已配 GitHub Actions）

推到仓库后 `.github/workflows/build-apk.yml` 自动出 APK，在 Actions 的 Artifacts 下载。

### 本地

```bash
# 需要 JDK 17、SDK Platform 34、Build-Tools 34.0.0、NDK 26.3.11579264
export ANDROID_HOME=/path/to/android-sdk
./gradlew assembleRelease
# 产物：app/build/outputs/apk/release/app-release.apk
```

或直接用 Android Studio 打开 `Endfield_RenderRes_LSP/`，Build → Build APK(s)。
当前为 debug 签名（个人使用足够）；要正式分发请自己生成 keystore 并改 `app/build.gradle.kts` 的 `signingConfigs`。

---

## 已知限制

- **只支持 arm64-v8a。**
- **纯 Vulkan 路径不保证**：若游戏自管 swapchain、不调 `vkCreateAndroidSurfaceKHR`，vk hook 会漏；此时 GL 路径与 `setBuffersGeometry` 仍可能生效。
- **入口有 PC 相对指令的目标函数会跳过内联 hook**：这是刻意的安全取舍，GOT hook 会补位。
- **2K 不是白给**：像素数约为 1080p 的 1.8 倍。配置 1（锁最高频 + 2K）是最烫组合，长时游玩建议配散热背夹，或改 `LSP_SCALE=0.85` 折中。
- 尚未在大量机型上验证；不同 SoC 的 `cpufreq/policy*` 布局、GPU 频率节点、governor 支持度差异较大，`resolve_paths()` 已做兼容但难免有漏。

---

## 免责声明

本项目仅用于**单机内容画质与性能调优**的技术研究。

- 进程内注入 + 修改渲染参数属于**被反作弊重点监控**的行为，**封号风险请自行评估**。打排位、活动、联机内容前，建议关闭 RenderRes 并在 WebUI 切到配置 2。
- 修改 CPU/GPU 频率与 governor 会**增加发热与功耗**，长期高温运行有损伤电池与 SoC 的风险。
- 作者不对任何设备损坏、数据丢失、账号封禁负责。刷入即视为你已理解并接受上述风险。

---

## 许可

未指定。建议以 **GPL-3.0** 发布（本项目含内核交互与注入逻辑，开源更利于审计）。
若使用本项目代码，请保留出处。

---

## 致谢

- LSPosed / Xposed 框架与 `de.robv.android.xposed:api`
- 各 root 管理器（Magisk / KernelSU / APatch）的模块规范
- 关于 ARM64 重定位与 BTI 的公开资料
