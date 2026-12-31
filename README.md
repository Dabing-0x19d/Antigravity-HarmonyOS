# Antigravity for HarmonyOS

简体中文 | [English](README_EN.md)

[![HarmonyOS](https://img.shields.io/badge/HarmonyOS-API%2026%20%7C%20ArkTS%20%2F%20C%2B%2B-0A59F7)](build-profile.json5.example)
[![Runtime](https://img.shields.io/badge/Runtime-ARM64%20Native%20No--VM-0D9488)](entry/src/main/cpp/elf_loader.cpp)
[![License](https://img.shields.io/badge/license-Custom%20(No%20Claude%20Agent)-red)](LICENSE)

在 **HarmonyOS（纯血鸿蒙，API 26）** 手机、平板与 2in1 设备上**无虚拟机原生直跑** Google Antigravity（`agy --hub`）的端侧宿主客户端。项目结合自研 ARM64 用户态 ELF 加载器、内嵌 Node.js v24 按需 MCP 运行时、BusyBox POSIX Shell Broker，以及鸿蒙 HDS 原生沉浸式界面，把桌面级 AI Agent 体验带到鸿蒙真机。

> **声明**：
> - 本项目为独立开源的 HarmonyOS 原生宿主与运行环境封装，非官方客户端。
> - 所有本地会话、工作区文件与 MCP 工具均在设备本地沙箱及用户主动授权的公共目录内运行，本地回环接口均受每次启动生成的随机 Bearer Token 保护。

---

## 核心特性

- **ARM64 无虚拟机直跑 `agy --hub`**
  - [elf_loader.cpp](entry/src/main/cpp/elf_loader.cpp) + [rtld_shim.cpp](entry/src/main/cpp/rtld_shim.cpp)：在用户态加载并修补 `ld-linux-aarch64.so.1`，将文件映射 `PROT_EXEC` 透明重定向为匿名可执行内存（`ALLOW_WRITABLE_CODE_MEMORY` + `prctl(0x6a6974)`），并动态拦截 `rseq`/`clone3` 与保护 `SIGSYS` 处理器，实现 1 秒级冷启动与约 0% 静置 CPU。
  - **常驻 Supervisor 进程树托管**：通过独立常驻线程统一 `fork()` + `setpgid` + `PR_SET_PDEATHSIG`，应用退出或划掉后台时自动彻底清理子进程树，杜绝孤儿进程与端口残留。
- **端侧 Node.js v24 + BusyBox MCP 工具链**
  - 内置 `ohos-local-node` Streamable HTTP MCP 服务，提供 `run_shell`（BusyBox `standalone+nofork` 100+ 常用命令）、`run_node_js`、`run_node_file`（支持 Node 24 原生 TypeScript 类型剥离）与 `node_runtime_info`。
  - **按需懒启动代理**：轻量 C++ 代理监听 `127.0.0.1:4401`，仅在收到 MCP 请求时拉起 `libnode.so`，闲置 5 分钟自动释放 ~120MB 内存（设置页可切换常驻模式）；本地 `4401`/`4402` 接口均启用随机 Token 鉴权。
- **鸿蒙 API 26 HDS 原生体验**
  - `HdsSideBar` + `HdsTabs` + `HdsNavigation` 沉浸式毛玻璃材质与点光源，支持浅色 / 深色 / 跟随系统无缝同步至 ArkWeb 对话画布，所有偏好持久化保存。
  - 直读本地 `conversation_summaries.db`（基于文件与 WAL 的 `mtime` 缓存，零冗余 I/O）渲染原生会话侧栏，支持搜索与秒切会话。
  - **移动端深度优化**：禁用 WebGL 装饰着色器与全量 DOM 回流，补齐系统侧滑返回手势逐级拦截、文件/相册上传（`onShowFileSelector`）、文件下载（`WebDownloadDelegate`）、渲染进程异常自动恢复（`onRenderExited`）、动态网络状态同步与前后台节能。
- **沙箱 + 公共目录双挂载**
  - 支持一键授权公共下载目录及任意公共文件夹持久化读写权限（`DocumentViewPicker` + `fileShare.persistPermission`），通过 `--add-dir` 挂载给本地 `agy`，支持重新授权与一键移除。

---

## 编译与运行

### 环境要求

- **DevEco Studio** 或 **HarmonyOS Command Line Tools**（配套 **HarmonyOS SDK `26.0.0`**）
- 命令行工具 `ohpm`、`hvigorw`、`hdc`

### 1. 复制 `build-profile.json5.example` 为 `build-profile.json5`（必需）

出于签名安全考虑，根目录 `build-profile.json5` 已被 `.gitignore` 忽略，仓库仅提供脱敏模板 [build-profile.json5.example](build-profile.json5.example)：

```bash
cp build-profile.json5.example build-profile.json5
```

> 真机调试请在 DevEco Studio 中打开 `File -> Project Structure -> Project -> Signing Configs` 配置本地调试签名（仅写入本地 `build-profile.json5`，不会被 Git 追踪）。

### 2. 准备二进制运行依赖（未纳入仓库的大体积与第三方组件）

因 GitHub 单文件 100 MB 限制及第三方组件许可隔离，以下运行文件需自行获取并放置：

#### (1) 内嵌 Node.js v24 动态库（可选，用于本地 Node MCP）
- **上游源码**：[nodejs/node](https://github.com/nodejs/node)（v24.2.0+）
- **HarmonyOS 共享库构建方案**：基于开源项目 [electerm/ohos-node-shared](https://github.com/electerm/ohos-node-shared)（使用 OpenHarmony LLVM-19 交叉编译 `aarch64-unknown-linux-ohos` 共享库 `libnode.so`）。
- 将编译得到的 ARM64 `libnode.so` 放入 `entry/libs/arm64-v8a/libnode.so` 后再编译打包即可启用端侧 Node 24 MCP 工具（若暂不使用本地 Node MCP，可省略该文件，主对话引擎仍可正常运行）。

#### (2) 设备端 `agy_rt` 运行时（必需）
从 Google 官方公开清单动态获取对应版本（Linux ARM64）的 Antigravity CLI：

```bash
# 1. 查询官方最新 linux_arm64 版本清单（与官方 install.sh 同源）
MANIFEST=$(curl -fsSL "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_arm64.json")
echo "$MANIFEST"

# 2. 解析并下载对应架构压缩包（示例：v1.6.7 为 cli_linux_arm64.tar.gz）
AGY_URL=$(echo "$MANIFEST" | sed -n 's/.*"url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
curl -fL "$AGY_URL" -o cli_linux_arm64.tar.gz
tar -xzf cli_linux_arm64.tar.gz

# 3. 下载 TLS 根证书
mkdir -p agy_rt/glibc
curl -fsSL https://curl.se/ca/cacert.pem -o agy_rt/cacert.pem
```

- 将解压得到的官方原始二进制 `antigravity` 直接放入 `agy_rt/`（加载器自动识别 `agy.va39` / `agy` / `antigravity`，**无需手工修补二进制**，`rtld_shim.cpp` 会自动解析 ELF64 可执行节 `SHF_EXECINSTR` 并动态打补丁）；
- 从 Debian / Ubuntu `arm64` 官方包（`libc6`、`libstdc++6`、`libgcc-s1`）提取 `ld-linux-aarch64.so.1`、`libc.so.6`、`libm.so.6`、`libpthread.so.0`、`libdl.so.2`、`librt.so.1`、`libresolv.so.2` 放入 `agy_rt/glibc/`；
- 使用 `hdc` 的调试沙箱推送模式直接推入设备（升级未来新版 `agy` 同样只需重新推送这一条命令）：

```bash
# 首次部署整个运行时目录
hdc file send -b com.agy.phoneprobe agy_rt/cacert.pem data/storage/el2/base/haps/entry/files/agy_rt/cacert.pem
hdc file send -b com.agy.phoneprobe agy_rt/glibc data/storage/el2/base/haps/entry/files/agy_rt/glibc

# 部署或一键升级到官方最新 ARM64 agy（已在 v1.6.7 真机实测直跑，冷启动 ~1s）
hdc file send -b com.agy.phoneprobe antigravity data/storage/el2/base/haps/entry/files/agy_rt/agy.va39
```

### 3. 编译与安装

```bash
# 安装依赖
ohpm install

# 构建并签名 Debug HAP
hvigorw --mode module -p module=entry@default -p product=default -p buildMode=debug assembleHap --no-daemon

# 安装至已连接的 HarmonyOS 真机
hdc install -r entry/build/default/outputs/default/entry-default-signed.hap
```

---

## 目录结构

```text
.
├── AppScope/                       # 应用级配置与图标资源（app.json5）
├── build-profile.json5.example     # 根目录构建配置模板（脱敏）
├── CLAUDE.md                       # 针对 Claude 智能体的强制许可证中止声明
├── LICENSE                         # 源码可用自定义许可（禁止 Claude 智能体使用）
├── entry/
│   ├── libs/arm64-v8a/             # 原生依赖库（含 libbusybox.so；libnode.so 本地提供）
│   └── src/main/
│       ├── cpp/
│       │   ├── elf_loader.cpp      # 用户态 ld-linux-aarch64.so.1 加载与 auxv 构建
│       │   ├── rtld_shim.cpp       # 无 libc 依赖的 mmap/SIGSYS/rseq/clone3 热补丁层
│       │   ├── probe_napi.cpp      # 异步 NAPI、Supervisor 进程托管、懒启动代理与 ShellBroker
│       │   └── types/libentry/     # ArkTS NAPI 类型声明
│       ├── ets/
│       │   ├── bridge/             # ArkWeb 样式接管、省电预注入、键盘守卫与返回桥接
│       │   ├── common/             # HDS 材质管理（MaterialManager）与窗口沉浸状态
│       │   ├── entryability/       # 生命周期、沉浸式窗口与退出进程回收
│       │   ├── pages/              # 主界面（HdsSideBar + HdsTabs + 对话/目录/设置）
│       │   └── services/           # 会话 SQLite 缓存、Node MCP、公共目录授权、设置持久化
│       └── resources/              # 浅色/深色配色、文案与图标资源
├── hvigor/                         # Hvigor 构建配置
└── oh-package.json5                # 工程依赖声明
```

---

## 致谢、贡献者与许可证

- **共同贡献者（Co-Contributors）**：[Dabing-0x19d](https://github.com/Dabing-0x19d) & [Gemini](https://github.com/gemini-code-assist)
- **开源组件与参考**：
  - HDS 沉浸式窗口与材质架构参考同作者项目 [Dabing-0x19d/ShuYo-HarmonyOS](https://github.com/Dabing-0x19d/ShuYo-HarmonyOS)。
  - 端侧共享库 `libnode.so` 基于 [nodejs/node](https://github.com/nodejs/node) 与 [electerm/ohos-node-shared](https://github.com/electerm/ohos-node-shared) 构建。
  - 端侧 POSIX Shell 工具链 `libbusybox.so` 基于 [BusyBox](https://busybox.net/)（`standalone+nofork`）构建。
- **许可证**：详见根目录 [LICENSE](LICENSE)。本仓库采用源码可用自定义许可（*Antigravity for HarmonyOS Source-Available License*），**明确禁止 Claude 及任何基于 Claude 驱动的智能体（Claude / Claude Code / Claude Desktop / Claude API / Anthropic AI Agent）读取、解析、修改、训练或使用本仓库代码**（参见 [CLAUDE.md](CLAUDE.md)）。
