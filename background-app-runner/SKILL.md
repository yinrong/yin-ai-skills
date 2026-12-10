---
name: background-app-runner
description: 无焦点后台应用调度助手：按适用性与资源效率顺位（Windows Sandbox/Hyper-V 远程模式 → 持久化 Web/UIA 旁路 → Android 后台自动化体系 → VMware 轻量虚拟机远程模式）在隔离桌面或后台会话中运行应用，不抢占用户键鼠焦点并强制持久化登录 session。触发场景：后台运行软件、不抢焦点控制应用、无头操作桌面软件、隔离运行 App、多开自动执行。
metadata:
  author: yinrong
  version: "1.0.0"
  source: ~/yin-ai-skills/background-app-runner/
  tags: [windows-mcp, automation, background, sandbox, vm, android, playwright, uia, 无焦点, 后台控制]
---

# background-app-runner：无焦点后台应用调度

**核心结论**：`windows-mcp` 基于系统全局模拟输入（`SendInput`）与桌面画面抓取，在同一个 Windows 会话里无法做到零开销静默后台操作。每次接到应用运行需求时，先运行宿主机环境探针，再严格按照「适用性门控 + 4 级顺位」依次尝试，遇版本不支持或风控硬拦截立即降级到下一顺位，并全程保护已登录的持久化 session。

## 先排除 4 个必踩坑的假方案

禁止在以下方案上浪费时间，它们无法在 Windows 上实现不抢焦点的后台自动化：

1. **Windows 原生虚拟桌面（`Win+Ctrl+D`）**：所有虚拟桌面共享唯一的前景焦点与鼠标光标，AI 一旦点击就会立刻抢走用户的输入焦点。
2. **扩展虚拟副屏（如 Parsec VDD、IddSampleDriver）**：副屏只是同一会话桌面的延伸，用户在前台打字时，AI 在副屏点击依然会打断输入。
3. **Win32 后台隐藏桌面（`CreateDesktop` + `SendInput`）**：Windows 安全隔离禁止向非激活桌面注入 `SendInput` 键鼠事件，常规截屏接口也会直接黑屏。
4. **Sandboxie**：仅隔离文件系统与注册表修改，不隔离图形界面、窗口站与键鼠输入焦点。

---

## Step 0：环境探针与任务画像

### 1. 运行只读环境探针

执行下方脚本，1 秒内获取宿主机系统版本、内存与 4 个顺位的就绪状态 JSON：

```powershell
powershell -ExecutionPolicy Bypass -File "<skill-dir>/scripts/probe_env.ps1"
```

若本机配置了远程 `windows-mcp` 服务、手机桥接工具目录、容器多开目录或模拟器工具，可通过环境变量传入：

- `WINDOWS_MCP_REMOTE_URL`：远程 `windows-mcp` 地址（如 `http://127.0.0.1:8000/mcp`）
- `PHONE_BRIDGE_DIR`：真机虚拟屏桥接工具目录
- `ANDROID_FARM_DIR`：容器多开工具目录
- `MUMU_MANAGER_EXE`：`MuMuManager.exe` 可执行文件路径

### 2. 判定目标应用 3 个维度

- **应用形态**：Web 网页、传统 Win32 / WPF 桌面软件、现代自绘桌面软件（Electron、Chromium 套壳、加密控件），或 Android 移动端 App。
- **Session 持久化需求**：是一次性匿名任务，还是需要长期保留 Cookie、登录态与本地缓存。
- **风控等级**：低风控普通工具、中风控办公协作应用（如飞书），或强风控金融社交交易应用（如微信、闲鱼、银行、券商）。

---

## 4 级顺位尝试流程（严格顺序执行）

严格按 **方案 2 → 方案 3 → Android 后台自动化 → 方案 1** 依次评估与执行。每一级先过「适用性门控」，不适用则秒级跳过，不强行试错。

### 第 1 顺位（方案 2）：Windows Sandbox / Hyper-V 动态内存 + `windows-mcp` 远程模式

- **适用性门控**：
  - 宿主机必须是 **Windows 10 或 11 专业版 / 企业版 / 教育版**，且已开启 Windows Sandbox 或 Hyper-V。若探针显示为家庭版（Home），直接跳过进入第 2 顺位。
  - 目标必须确实需要完整 Windows 桌面隔离环境。若任务仅需操作网页端，启动 1.5 GB 沙盒跑浏览器性价比过低，按适用性直接跳过进入第 2 顺位。
- **路径 2A：Windows Sandbox（轻量一次性 / 挂载持久化目录）**
  - 启动约 10 秒，空闲内存约 1 到 1.5 GB。配置模板见 `templates/sandbox-windows-mcp.wsb`。
  - **持久化 session 规范**：Sandbox 关闭即清空内部系统盘，必须用 `<MappedFolder>` 挂载宿主机固定可写目录，将绿色便携应用配置或浏览器 `userDataDir` 存入该映射目录，确保重启沙盒后登录态不丢失。
  - 在 `<LogonCommand>` 中启动无状态远程 `windows-mcp`：
    ```powershell
    windows-mcp serve --transport streamable-http --host 0.0.0.0 --port 8000 --auth-key $env:WINDOWS_MCP_AUTH_KEY --stateless-http
    ```
- **路径 2B：Hyper-V 动态内存（完整桌面长期持久化）**
  - 为客户机开启 Dynamic Memory（动态内存），空闲时自动将内存退还给宿主机。
  - 登录所有目标应用后拍摄一个基线检查点，保存持久化登录态。
  - 彻底关闭客户机自动锁屏与休眠；若依赖最小化 RDP 维持图形界面渲染，在宿主机客户端设置注册表 `RemoteDesktop_SuppressWhenMinimized = 2`。

---

### 第 2 顺位（方案 3，强制持久化 session）：按应用类型分流的原生零焦点旁路

- **适用性门控**：目标应用拥有可用的 Web 入口，或属于标准 Win32 / WPF 桌面软件（非加密控件、非网页强风控拦截）。

- **路径 3A：Web 无焦点控制（严格顺位：`3A-1` 内置 browser → `3A-2` 持久化 Playwright / CDP）**
  - **3A-1（交互式 Agent 网页任务首选）：内置 browser**，天然隔离且绝不抢占宿主机桌面焦点，支持扫码或人机校验时由人工在界面中途接管，且基础反爬风险低于裸无头浏览器。
  - **3A-2（定时无人值守、高频批量、多账号并发或客户端无内置浏览器时）：持久化 Playwright / CDP**，内存仅需数百 MB 且执行速度毫秒级，必须使用固定 `userDataDir` 的 `launch_persistent_context`（例如 `$env:LOCALAPPDATA\ai-browser-profiles\<app-name>`）。严禁拉起或操作用户日常桌面 Chrome Profile，防止抢夺前台焦点。
  - **持久化 session 铁律**：严禁每次任务新建临时无痕目录，否则会反复触发二次验证或风控踢出。任务结束时只关闭新增标签页或隔离进程，绝不删除 Profile 目录、Cookie 库与 `storage_state.json`。
  - **降级边界**：若无头模式一打开即触发平台风控拦截（如提示「非法访问」），或登录后强制弹出滑块、活体人脸扫脸二维码，立即判定本顺位不适用，直接进入第 3 顺位。

- **路径 3B：传统 Win32 / WPF 无焦点控制（UIA Pattern / 窗口消息）**
  - 绕开 `windows-mcp` 的 `SendInput`，使用脚本调用 Microsoft UI Automation（Windows 原生无障碍接口）的无焦点控制模式，或向指定句柄 `HWND` 发送 `PostMessage` / `SendMessage`：
    - 点击按钮用 `InvokePattern.Invoke()`
    - 填写文本用 `ValuePattern.SetValue()`
    - 切换选项用 `TogglePattern` / `SelectionItemPattern`
  - **持久化 session 铁律**：优先附着并复用用户已打开并登录的现成应用进程，避免重复冷启动与重新登录。
  - **约束与降级边界**：目标窗口可以放在工作窗口背后被遮挡，但**绝不能最小化**，因为 Windows 会停止更新最小化窗口的控件树。对 Electron、Chromium 套壳、纯自绘界面和 `SafeEdit` 加密密码框基本失效，探针探测不到可交互控件树时直接进入第 3 顺位。

---

### 第 3 顺位（Android 后台自动化体系）：有 Android 端时的零焦点路线

- **适用性门控**：目标应用有 Android 客户端，且核心操作可在移动端完成。**必须先按风控等级分流，严禁把强风控 App 放入本地模拟器或容器。**

- **子路线 A（中低风控首选）：本机隐藏窗口模拟器（MuMu 12 安卓 15 + ADB）**
  - 适用范围：普通工具与中低风控 App（实测飞书等办公应用可在隐藏窗口内跑通登录、加好友与发消息）。
  - 关键设置：固定分辨率 `1080x1920`（480 DPI）并关闭 Root，用 `MuMuManager.exe` 保持隐藏窗口后台运行，走 ADB 与 `uiautomator2`（安卓无障碍自动化库）控制。
  - **持久化 session**：登录状态保存在模拟器实例磁盘中；任务结束后执行实例 `shutdown` 释放内存即可，禁止重置或删除实例磁盘。
  - **红线**：严禁用于微信、闲鱼、银行或交易类强风控 App。实测微信在模拟器登录后约 30 分钟会被踢下线并提示「账号状态异常」（存在封号风险），闲鱼会直接弹出滑块验证。

- **子路线 B（轻量多开场景）：WSL2 + Docker + Redroid 容器多开**
  - 适用范围：需要低开销并发多开的轻量工具或兼容 x86_64 环境的常规 App。
  - **持久化 session**：应用 `/data` 分区持久化在 WSL2 ext4 数据卷中，停机时只移除容器而不带 `--purge` 清理参数，即可在温启动时保留完整登录态。
  - **硬件踩坑红线**：在 AMD x86_64 宿主机下，依赖 `libndk_translation`（ARM 指令转译层）运行大厂复杂商业 ARM App 极易崩溃或死锁（如微信发生 ANR 崩溃、闲鱼出现 `ptrace_stop` 死锁与 `UnsatisfiedLinkError`）。一旦出现此类错误，立刻放弃转译路线并切换至子路线 C。

- **子路线 C（强风控唯一合规无焦点方案）：真机隔离虚拟屏（`scrcpy` Virtual Display + 双开空间 `--user 999`）**
  - 适用范围：微信、闲鱼、银行、支付等强风控 App。
  - 核心机制：通过无线 ADB 与 `scrcpy` 在真实手机上创建隔离的虚拟显示屏幕（`display_id > 1`），需要账号隔离时配合系统双开空间（`--user 999`）。PC 键鼠焦点 0 干扰，手机主屏（`Display #0`）也完全不被打断。
  - **持久化 session**：账号长期登录在真机硬件环境内，基本不触发异常设备风控，且可通过桥接服务后台静默读取短信验证码。
  - 操作纪律：
    1. 前置检查手机是否同网段在线、无线 ADB 是否可达，以及是否被本地代理虚拟网卡（如 `tun` 模式）劫持了局域网路由。
    2. 中文输入必须使用剪贴板配合 `input -d <display_id> keycombination 113 50`（Ctrl+V），严禁切换手机当前输入法。
    3. 一旦出现滑块、短信风控或人脸弹窗，立即停止自动化并交由人工处理。

---

### 第 4 顺位（方案 1，万能兜底）：VMware 轻量精简虚拟机 + `windows-mcp` 远程模式

- **适用性门控**：前 3 顺位均不适用时启用，例如宿主机为 Windows 11 家庭版、目标为纯 Windows 现代桌面软件且无可用 Web / Android 替代端，或需要长期保留复杂 Windows 桌面软件的独立登录态。
- **轻量化与持久化配置**：
  - 宿主机安装 VMware Workstation Pro（对个人免费，直接支持 Windows 11 家庭版），用无头命令纯后台运行，不占桌面窗口：
    ```powershell
    vmrun -T ws start "<path-to-vm>.vmx" nogui
    ```
  - 客户机安装精简版 **Windows 10 IoT Enterprise LTSC 2021**，关闭搜索索引、桌面动画与后台无关服务，空闲内存可压到 **1.2 到 1.8 GB**（建议分配 3 到 4 GB 内存、2 到 4 核）。
  - **持久化 session**：所有应用完成首次登录后拍摄基线快照；平时任务结束优先使用 `vmrun -T ws suspend "<path-to-vm>.vmx"` 挂起虚拟机，既保留内存现场和登录态又可秒级唤醒。
- **远程 `windows-mcp` 启动命令**：
  ```powershell
  windows-mcp serve --transport streamable-http --host 0.0.0.0 --port 8000 --auth-key $env:WINDOWS_MCP_AUTH_KEY --stateless-http
  ```
  加上 `--stateless-http` 后，虚拟机挂起恢复或服务重启时，宿主机客户端无需重新握手。
- **必配避坑项**：
  1. **彻底关闭锁屏与休眠**：客户机一旦锁屏进入安全桌面，所有截屏和点击会立刻全部失效。
  2. **解决虚拟显卡截屏黑屏**：若遇到截屏返回全黑，在客户机设置环境变量 `WINDOWS_MCP_SCREENSHOT_BACKEND=mss` 或 `pillow`。
  3. **慎用 RDP Wrapper 强开多会话补丁**：修改 `termsrv.dll` 的方案每次系统更新都容易失效，且最小化会停渲染，不建议做主力方案。

---

## 决策速查表

| 顺位 | 方案 | 最适用目标 | 额外内存 | Session 持久化方式 | 快速跳过条件 |
|------|------|------------|----------|--------------------|--------------|
| 1 | 方案 2（Sandbox / Hyper-V） | 需完整隔离的 Windows 软件 | 1 到 2.5 GB | `<MappedFolder>` 挂载或 Hyper-V 检查点 | 家庭版系统，或纯网页轻量任务 |
| 2 | 方案 3（内置 browser → 持久化 Playwright / UIA） | Web 端、标准 Win32 / WPF 软件 | 0 到 500 MB | 内置持久化、固定 `userDataDir`、复用现成进程 | 网页强风控、自绘/Electron/加密控件 |
| 3 | Android 后台（模拟器 / 容器 / 真机屏） | 有移动端的各类 App | 0.5 到 2 GB | 实例磁盘、ext4 数据卷、真机系统 | 纯桌面软件，或强风控禁入模拟器 |
| 4 | 方案 1（VMware LTSC + 远程 MCP） | 家庭版下的现代 Windows 桌面软件 | 3 到 4 GB | 基线快照 + `vmrun suspend` 挂起 | 前 3 顺位已能低成本稳定解决 |

---

## 安全与停止红线

1. **严禁绕过人机校验**：不得自动拖拽滑块、破解图形 CAPTCHA 或对抗活体人脸验证，遇到后立即停机报给人工。
2. **严禁擅自发验证码**：未收到用户明确指令（如「发验证码」）前，不得触发任何平台的短信验证码发送动作。
3. **两败即降级，不原地死循环**：同一顺位内遇到硬拦截或连续 2 次探测失败时，立即按顺位降级；若第 4 顺位仍被风控或物理条件阻断，停下来将已验证事实一次性汇报给人。
4. **收尾保留持久化现场**：清理临时进程、标签页或挂起实例时，严禁顺手删除用于持久化 session 的 Profile 目录、容器数据卷或虚拟机快照。
