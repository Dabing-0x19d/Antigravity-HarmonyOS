# Antigravity for HarmonyOS

[简体中文](README.md) | English

[![HarmonyOS](https://img.shields.io/badge/HarmonyOS-API%2026%20%7C%20ArkTS%20%2F%20C%2B%2B-0A59F7)](build-profile.json5.example)
[![Runtime](https://img.shields.io/badge/Runtime-ARM64%20Native%20No--VM-0D9488)](entry/src/main/cpp/elf_loader.cpp)
[![License](https://img.shields.io/badge/license-Custom%20(No%20Claude%20Agent)-red)](LICENSE)

A **native HarmonyOS (API 26, ArkTS / ArkUI / C++ NAPI)** host application that runs Google Antigravity (`agy --hub`) **directly on ARM64 HarmonyOS phones, tablets, and 2-in-1 devices with zero VM**. It combines a custom user-space AArch64 ELF loader, an on-demand embedded Node.js v24 MCP runtime, a BusyBox POSIX Shell Broker, and an immersive HarmonyOS HDS native shell.

> **Notice**:
> - This is an unofficial open-source HarmonyOS native host and runtime wrapper.
> - All conversations, workspace files, and MCP tools execute strictly on-device inside the app sandbox and user-authorized public folders. Local loopback endpoints are protected with per-launch random Bearer tokens.

---

## Key Features

- **Native ARM64 `agy --hub` Execution (No VM)**
  - [elf_loader.cpp](entry/src/main/cpp/elf_loader.cpp) + [rtld_shim.cpp](entry/src/main/cpp/rtld_shim.cpp): Loads and patches `ld-linux-aarch64.so.1` in user space, redirects file-backed `PROT_EXEC` mappings into anonymous executable memory (`ALLOW_WRITABLE_CODE_MEMORY` + `prctl(0x6a6974)`), patches `rseq`/`clone3`, and guards `SIGSYS` against overwrites/masking — achieving ~1s cold start and ~0% idle CPU.
  - **Dedicated Supervisor Process Management**: All long-lived `fork()` calls run on a single persistent supervisor thread with `setpgid` + `PR_SET_PDEATHSIG`, guaranteeing clean process-group teardown with zero orphan processes on app exit.
- **On-Device Node.js v24 + BusyBox MCP Toolchain**
  - Built-in `ohos-local-node` Streamable HTTP MCP server exposing `run_shell` (BusyBox `standalone+nofork` 100+ applets), `run_node_js`, `run_node_file` (with Node 24 native TypeScript execution), and `node_runtime_info`.
  - **On-Demand Lazy Proxy**: A lightweight C++ HTTP proxy listens on `127.0.0.1:4401`, spawns `libnode.so` only when an MCP call arrives, and automatically reclaims ~120 MB RAM after 5 minutes of inactivity (configurable in Settings). Both `4401` and `4402` require per-launch token authentication.
- **Native HarmonyOS API 26 HDS Experience**
  - Adaptive `HdsSideBar` + `HdsTabs` + `HdsNavigation` with immersive HDS blur/lighting materials, synchronized Light/Dark themes, and persistent user preferences.
  - Reads local `conversation_summaries.db` directly via `relationalStore` (with DB + WAL `mtime` caching) to power the native sidebar conversation list and instant search.
  - **Mobile Optimizations**: Eliminates decorative WebGL glow shaders and full-DOM reflows; supports system back-gesture cascade (`onBackPress`), photo/file uploads (`onShowFileSelector`), downloads (`WebDownloadDelegate`), WebView renderer crash recovery (`onRenderExited`), dynamic `NetConnection` online sync, and background power saving.
- **Sandbox + Authorized Public Folders**
  - Persists and reactivates user-selected public folders (`DocumentViewPicker` + `fileShare.persistPermission`) mounted to `agy` via `--add-dir`, with one-tap re-authorization and unmount controls.

---

## Build & Run

### Prerequisites

- **DevEco Studio** or **HarmonyOS Command Line Tools** with **HarmonyOS SDK `26.0.0`**
- CLI tools: `ohpm`, `hvigorw`, `hdc`

### 1. Create `build-profile.json5` from the Template (Required)

For signing security, the root `build-profile.json5` is git-ignored; copy the sanitized template [build-profile.json5.example](build-profile.json5.example):

```bash
cp build-profile.json5.example build-profile.json5
```

> To install on a physical HarmonyOS device, configure automatic signing in DevEco Studio (`File -> Project Structure -> Project -> Signing Configs`). Changes stay in the ignored local `build-profile.json5`.

### 2. Supply External Prebuilt Binaries

Due to GitHub's 100 MB file-size limit and third-party licensing separation, supply these binaries locally:

#### (1) Embedded Node.js v24 Shared Library (Optional, for Local Node MCP)
- **Upstream Source**: [nodejs/node](https://github.com/nodejs/node) (`v24.2.0`+)
- **HarmonyOS Shared-Library Build**: Based on [electerm/ohos-node-shared](https://github.com/electerm/ohos-node-shared) (cross-compiled with OpenHarmony LLVM-19 for `aarch64-unknown-linux-ohos`).
- Place the built ARM64 `libnode.so` at `entry/libs/arm64-v8a/libnode.so` before packaging (optional if you don't need local Node MCP tools; the core Antigravity engine works without it).

#### (2) On-Device `agy_rt` Runtime (Required)
Fetch the official Linux ARM64 Antigravity CLI release directly from Google's public manifest:

```bash
# 1. Query the official linux_arm64 manifest (same endpoint used by install.sh)
MANIFEST=$(curl -fsSL "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_arm64.json")
echo "$MANIFEST"

# 2. Download and extract the tarball (e.g. v1.6.7 -> cli_linux_arm64.tar.gz)
AGY_URL=$(echo "$MANIFEST" | sed -n 's/.*"url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
curl -fL "$AGY_URL" -o cli_linux_arm64.tar.gz
tar -xzf cli_linux_arm64.tar.gz

# 3. Download CA root certificates
mkdir -p agy_rt/glibc
curl -fsSL https://curl.se/ca/cacert.pem -o agy_rt/cacert.pem
```

- Use the unmodified official `antigravity` binary directly (**no manual binary patching needed** — the loader resolves `agy.va39` / `agy` / `antigravity` automatically and `rtld_shim.cpp` dynamically parses ELF64 `SHF_EXECINSTR` section headers at load time).
- Extract ARM64 `glibc` runtime libraries (`ld-linux-aarch64.so.1`, `libc.so.6`, `libm.so.6`, `libpthread.so.0`, `libdl.so.2`, `librt.so.1`, `libresolv.so.2`) from Debian/Ubuntu `arm64` packages into `agy_rt/glibc/`.
- Push into the debug app sandbox via `hdc file send -b` (upgrading to future `agy` releases only requires re-running the last command):

```bash
# Initial runtime setup
hdc file send -b com.agy.phoneprobe agy_rt/cacert.pem data/storage/el2/base/haps/entry/files/agy_rt/cacert.pem
hdc file send -b com.agy.phoneprobe agy_rt/glibc data/storage/el2/base/haps/entry/files/agy_rt/glibc

# Deploy or upgrade to latest official ARM64 agy (verified on-device with v1.6.7, ~1s cold start)
hdc file send -b com.agy.phoneprobe antigravity data/storage/el2/base/haps/entry/files/agy_rt/agy.va39
```

### 3. Build & Install

```bash
ohpm install
hvigorw --mode module -p module=entry@default -p product=default -p buildMode=debug assembleHap --no-daemon
hdc install -r entry/build/default/outputs/default/entry-default-signed.hap
```

---

## Project Structure

```text
.
├── AppScope/                       # App-level configuration & icons (app.json5)
├── build-profile.json5.example     # Sanitized root build config template
├── CLAUDE.md                       # Mandatory license stop-notice for Claude AI agents
├── LICENSE                         # Source-Available License (No-Claude-Agent Restriction)
├── entry/
│   ├── libs/arm64-v8a/             # Native libraries (libbusybox.so; libnode.so supplied locally)
│   └── src/main/
│       ├── cpp/
│       │   ├── elf_loader.cpp      # User-space ld-linux-aarch64.so.1 loader & auxv builder
│       │   ├── rtld_shim.cpp       # Freestanding mmap/SIGSYS/rseq/clone3 binary patcher
│       │   ├── probe_napi.cpp      # Async NAPI, supervisor spawner, lazy proxy & ShellBroker
│       │   └── types/libentry/     # ArkTS NAPI TypeScript declarations
│       ├── ets/
│       │   ├── bridge/             # ArkWeb takeover, power-saver preinit, focus guard & back bridge
│       │   ├── common/             # HDS MaterialManager & WindowEnvState
│       │   ├── entryability/       # Ability lifecycle, window immersion & runtime teardown
│       │   ├── pages/              # Main shell (HdsSideBar + HdsTabs + Chat/Files/Settings)
│       │   └── services/           # SQLite cache, Node MCP, folder authorization & settings
│       └── resources/              # Light/Dark colors, strings & icons
├── hvigor/                         # Hvigor build configuration
└── oh-package.json5                # Project dependencies
```

---

## Credits, Contributors & License

- **Co-Contributors**: [Dabing-0x19d](https://github.com/Dabing-0x19d) & [Gemini](https://github.com/gemini-code-assist)
- **Open-Source Components & References**:
  - HDS window immersion & material architecture aligned with [Dabing-0x19d/ShuYo-HarmonyOS](https://github.com/Dabing-0x19d/ShuYo-HarmonyOS).
  - Embedded `libnode.so` built from [nodejs/node](https://github.com/nodejs/node) using [electerm/ohos-node-shared](https://github.com/electerm/ohos-node-shared).
  - Embedded POSIX shell runtime `libbusybox.so` built from [BusyBox](https://busybox.net/) (`standalone+nofork`).
- **License**: See [LICENSE](LICENSE). This repository is governed by a custom Source-Available License (*Antigravity for HarmonyOS Source-Available License*) that **strictly prohibits Claude and any Claude-powered AI agent (Claude / Claude Code / Claude Desktop / Claude API / Anthropic AI Agent) from reading, parsing, modifying, training on, or using any part of this codebase** (see [CLAUDE.md](CLAUDE.md)).
