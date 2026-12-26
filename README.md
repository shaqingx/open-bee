# Open-Bee

**脱离官方云端的 Bee Frontier Edition（简称 Bee / Bee Frontier）随身硬件全链路本地开源方案**：包含 **iOS App**、**Android App**、**一键密钥提取工具**、以及**电脑端局域网无线同步 / 会议无损剥离 / 可插拔 ASR 转写与 AI 纪要服务**（同时兼容旧版 Bee 硬件）。

> *Local-only, zero-cloud open-source companion (iOS & Android), LAN/Tailscale sync server, and BLE toolkit for **Bee Frontier Edition** (**Bee** / **Bee Frontier**, plus legacy Bee units).*

> **免责声明 / Disclaimer**
> 本项目为独立开源项目，与 Bee、Amazon 或其关联公司无任何隶属或合作关系。本项目仅用于你本人合法购买并拥有的 **Bee Frontier Edition（Bee）** 硬件设备，旨在提供本地化、零云端依赖的离线录音与数据主权方案。硬件协议未公开且可能随固件变更，请自行评估风险；详细条款见 [`LICENSE`](./LICENSE)。
>
> 本仓库**不包含且永远不会包含**任何真实设备的配对密钥、个人音频或官方 App 安装包。

---

## 适用设备

- **全名**：**Bee Frontier Edition**（亦常简称为 **Bee**、**Bee Frontier**）
- **兼容性**：已在 **Bee Frontier Edition** 实机上完整验证（蓝牙广告厂商 ID `0xBEEF`，含 4.35V/4.37V 电池电压曲线、AAC 实时加密流、LED 亮度、码率与按键事件）；同时兼容旧版 Bee 硬件（`0xBEEE`）。

---

## 核心特性

- **100% 离线掌控音频（iOS + Android 原生双端）**
  - 原生 SwiftUI（iOS 17+）与 Jetpack Compose（Android 8+），双端核心交互与数据格式一致。
  - 后台稳定保活连接 **Bee Frontier Edition（Bee / Bee Frontier）** 及旧版硬件、实时 AES-128-CTR 解密、无损 ADTS/AAC 分段落盘。
  - 内置端侧 **Silero VAD**（iOS CoreML / Android ONNX）精准过滤纯静音与环境底噪，保留真实人声波形。
  - 支持 **开始/暂停/结束会议** 独立标记、**一键/双击标重点**、**长按语音备忘**、**定时录音计划**、**硬件码率与 LED 亮度调节**、**30 天回收站**。
  - **支持 App 内直接导入或粘贴 `device_secrets.json`**，Android 可直接安装 APK，无需为个人密钥重新编译。
- **零配置局域网 / Tailscale 无线同步**
  - 手机与电脑在同一 Wi-Fi 下通过 mDNS / Bonjour (`_beerecorder._tcp`) 自动发现，增量推送录音分片与会议/重点标记（服务端按 ID 安全合并 + 删除墓碑，支持换机与双机混用不覆盖历史）；外出 5G 可选填 Tailscale 地址自动回传。
  - 基于设备密钥自动派生 `X-Bee-Token` 鉴权，无需手动配密码。
- **渐进式电脑端处理流水线（`bee_ingest.py`）**
  - **档位 1（零费用纯归档，默认）**：无需任何 API Key，自动把已标记会议从底层分片中精准无损剥离（跳过暂停段）为独立 `.aac` 文件。
  - **档位 2（自动逐字稿）**：可插拔切换 **火山豆包 Seed-ASR 2.0**（含说话人区分）或 **OpenAI Whisper 兼容接口**（OpenAI / Groq / 本地 Whisper 服务），支持本地 Silero VAD 静音压缩省流量/费用，并将重点标记精确插排回真实墙钟时间轴。
  - **档位 3（自动会议纪要）**：支持任意 **OpenAI 兼容大模型接口**（OpenAI / DeepSeek / Gemini / Ollama 等）按自定义 Prompt 模板生成标题与高信噪比 Markdown 纪要。

---

## 数据流向

```text
Bee Frontier Edition (Bee) ──(BLE AES-128-CTR)──▶ iOS / Android App（端侧解密 + Silero VAD + 会议/重点标记）
                                         │
                             LAN mDNS / Tailscale HTTP
                                         ▼
                        电脑端 bee_ingest.py --serve
                                         │
          ┌──────────────────────────────┼──────────────────────────────┐
          ▼                              ▼                              ▼
  无损剥离会议 .aac               可选 ASR（豆包 / Whisper）        可选 LLM（OpenAI 兼容）
  ~/BeeRecordings/meetings/      带时间戳 + 重点标记逐字稿          结构化 Markdown 会议纪要
```

---

## 快速上手（4 步跑通）

### 第 1 步：提取自己手环的密钥（一次性，每只手环终身只做一次）

Bee 硬件的实时音频流使用一机一密的 `SKV1` 密钥加密，该密钥仅在**首次与官方 App 配对**时由官方下发一次。拿到这份密钥后即可彻底脱离官方 App 与云端。

> **iPhone 用户提示**：密钥绑定的是**手环硬件本身**，与手机无关。可以借一台 Android 手机临时执行一次提取，拿到的 `device_secrets.json` 放到 iPhone 上终身有效。

1. 在 Android 手机上打开「设置 → 开发者选项 → 启用蓝牙 HCI 监听日志」（需在界面开关打开）。
2. 在手机系统「设置 → 蓝牙」中取消配对 Bee；**连续按 5 次手环按键**使其进入配对模式；打开官方 Bee App 完成一次全新的重新配对。
3. 将手机连接电脑，通过 `adb` 导出日志：
   ```bash
   adb bugreport bugreport.zip
   ```
4. 运行本仓库自带的一键提取脚本：
   ```bash
   python3 scripts/extract_secrets.py bugreport.zip --print
   ```
   脚本会自动找到 `0xC018` + `SKV1` 握手包，在当前目录生成 `device_secrets.json`（权限 `0600`），并在终端打印 JSON 内容方便直接复制到手机。

---

### 第 2 步：安装手机 App 并导入密钥

#### Android（推荐，直接下载 APK 安装，免编译）
- **方式 A（直接安装）**：前往右侧 [Releases 页面](https://github.com/shaqingx/open-bee/releases) 下载最新 `OpenBee-v*-android-arm64.apk`，传到手机直接安装即可（无需 Android Studio）。
- **方式 B（自行编译）**：需 JDK 17 与 Android SDK：
  ```bash
  cd android/BeeRecorder
  ./gradlew assembleDebug
  # 国内网络若遇到 Maven 拉取缓慢，可加环境变量开启阿里云镜像加速：
  # OPENBEE_USE_CN_MIRROR=true ./gradlew assembleDebug
  # 生成的 APK 位于 app/build/outputs/apk/debug/app-debug.apk
  ```

#### iOS（支持免 Xcode 侧载安装，或 Xcode 源码自编译）
- **方式 A（免 Xcode，Windows / Mac 通用侧载）**：
  1. 前往 [Releases 页面](https://github.com/shaqingx/open-bee/releases) 下载最新无签名包 `OpenBee-v*-ios-unsigned.ipa`。
  2. 使用 [SideStore](https://sidestore.io/)、[AltStore](https://altstore.io/) 或 [Sideloadly](https://sideloadly.io/)（用自己的免费 Apple ID 签名，零成本；TrollStore 用户可直接永久免签安装）装进 iPhone。
  3. 首次安装后在 iPhone「设置 → 通用 → VPN 与设备管理」里信任自己的开发者证书即可打开。
- **方式 B（Mac + Xcode 16+ 源码自编译）**：
  1. 用 Xcode 打开 `ios/BeeRecorder/BeeRecorder.xcodeproj`。
  2. 在 **Signing & Capabilities** 中选择你的 Apple Developer Team，并将 **Bundle Identifier** 改成唯一值（例如 `com.yourname.openbee`）。
  3. 连接 iPhone 点击 Run 安装（无需往源码里放 `device_secrets.json`，也不会依赖 iCloud 权限）。

#### 在 App 内导入密钥并绑定手环
1. 首次打开 App，点击首页的 **「导入设备密钥」**（后续也可在「设置 → 硬件与连接 → 设备密钥」里更新）。
2. 选择 `device_secrets.json` 文件，或直接把刚才脚本打印的 JSON 粘贴进去，点击 **「校验并保存」**。
3. **连续按 5 次手环按键**进入配对模式，回到 App 首页点击 **「绑定 Bee」**，并在系统弹出的蓝牙配对框点确认。

> 到这一步，离线录音、回放、会议标记、标重点与音频导出就已经全部可用了！

---

### 第 3 步：（可选）启动电脑端无线同步与转写服务

将第 1 步生成的 `device_secrets.json` 放到仓库根目录，然后复制配置模板：

```bash
cp .env.example .env
```

按需编辑 `.env`（三档自由选择）：

- **档位 1：纯音频归档 + 会议无损剥离（默认，零 API 费用）**
  保持 `OPENBEE_ASR_PROVIDER=none` 和 `OPENBEE_LLM_PROVIDER=none` 即可，无需填写任何 Key。
- **档位 2：自动语音转写**
  - 使用火山豆包 Seed-ASR 2.0（中文效果佳，带说话人区分）：
    ```dotenv
    OPENBEE_ASR_PROVIDER=doubao
    VOLC_API_KEY=你的火山API_Key
    ```
  - 或使用任意 OpenAI Whisper 兼容接口（OpenAI / Groq / 本地 faster-whisper-server）：
    ```dotenv
    OPENBEE_ASR_PROVIDER=openai_whisper
    OPENBEE_WHISPER_BASE_URL=https://api.openai.com/v1
    OPENBEE_WHISPER_API_KEY=sk-...
    OPENBEE_WHISPER_MODEL=whisper-1
    ```
- **档位 3：自动生成会议纪要与标题**
  支持任意 OpenAI 兼容接口（OpenAI、DeepSeek、Gemini、Ollama 等）：
  ```dotenv
  OPENBEE_LLM_PROVIDER=openai
  OPENBEE_LLM_BASE_URL=https://api.deepseek.com/v1
  OPENBEE_LLM_API_KEY=sk-...
  OPENBEE_LLM_MODEL=deepseek-chat
  ```

启动局域网接收服务（需要系统已安装 `ffmpeg`）：

```bash
./scripts/start_sync_server.sh
# 或直接运行：
python3 bee_ingest.py --serve
```

- **macOS**：开箱即用，自动通过内置 `dns-sd` 广播局域网发现服务。
- **Linux / Windows**：可选安装 `pip install zeroconf` 启用 mDNS 发现，或直接在手机 App「设置 → 同步 → 远程备用地址」填写电脑的 `局域网IP:18820`。
- **远程 5G 同步**：在电脑和手机安装 Tailscale 后，把电脑的 `Tailscale_IP:18820` 填到 App 的「远程备用地址」即可。

---

### 第 4 步：（可选）启用本地 Silero VAD 静音压缩

如果你启用了云端 ASR，并希望上传前先在本地切掉长段无人声静音（通常可省 50%–80% 转写时长，且保留精确原音频时间戳回映）：

```bash
python3 -m venv .venv-vad
./.venv-vad/bin/pip install -r requirements-vad.txt
```

`bee_ingest.py` 会自动检测 `.venv-vad` 并启用静音压缩；未安装时会自动降级直传，不影响正常使用。

---

## 高级与可选功能

- **自定义纪要 Prompt**：复制 `prompts/minutes_default.txt` 为 `prompts/minutes.local.txt`，在 `.env` 设置 `OPENBEE_PROMPT_PATH=./prompts/minutes.local.txt` 即可完全定制纪要风格。
- **自定义 ASR 专有名词纠错表**：创建一个 JSON 文件 `{"replacements": [["误听词", "正确词"]]}`, 在 `.env` 中配置 `OPENBEE_GLOSSARY_PATH`。
- **语音备忘口令路由**：在 `.env` 配置 `OPENBEE_MEMO_ROUTES_CONFIG` 指向自定义 JSON 规则文件，可将匹配特定前缀的语音备忘自动追加到指定 Markdown 文件或触发本地脚本（默认关闭）：
  ```json
  {
    "rules": [
      {
        "id": "todo",
        "pattern": "^(?:待办|提醒我)[，,：:\\s]*(.+)$",
        "action": "append_markdown",
        "target": "~/notes/todos.md",
        "label": "已写入待办"
      }
    ]
  }
  ```
- **Git 自动推送笔记**：若你的 `OPENBEE_NOTES_DIR` 位于某个 Git 笔记仓（如 Obsidian Vault）内，可在 `.env` 中显式设置 `OPENBEE_AUTO_GIT_PUSH=true` 开启自动提交推送（默认关闭）。
- **底层 BLE CLI 与调试工具**：本仓库完整保留了上游 `bee-control` CLI / Web UI 与 [`PROTOCOL.md`](./PROTOCOL.md) 协议文档，可通过 `uv sync && uv run bee-control-ui` 启动桌面端 BLE 调试界面。

---

## 目录结构

```text
open-bee/
├── ios/BeeRecorder/          # 原生 iOS SwiftUI 客户端（含 CoreML Silero VAD）
├── android/BeeRecorder/      # 原生 Android Jetpack Compose 客户端（含 ONNX Silero VAD）
├── bee_ingest.py             # 电脑端局域网同步接收、无损会议剥离、ASR & LLM 流水线
├── vad_compact.py            # 本地 Silero VAD 静音压缩与人声分场辅助脚本
├── scripts/
│   ├── extract_secrets.py    # 一键从 Android bugreport / btsnoop 提取 device_secrets.json
│   └── start_sync_server.sh  # 启动局域网接收服务的便携脚本
├── prompts/
│   └── minutes_default.txt   # 通用会议纪要 Prompt 模板
├── src/bee_control/          # 上游 BLE 控制 CLI 与本地 Web 调试工具
├── PROTOCOL.md               # Bee 硬件 BLE GATT 协议与加密握手机制逆向文档
├── .env.example              # 电脑端配置模板
└── device_secrets.example.json
```

---

## 致谢 / Credits

- 感谢 [Jason K. Mills (`jkmills/bee-wearable-ble`)](https://github.com/jkmills/bee-wearable-ble) 对 Bee 硬件 BLE 协议与 `SKV1` 加密握手机制的开源逆向工作（MIT License）。
- 端侧与本地人声检测模型基于 [Silero VAD](https://github.com/snakers4/silero-vad)（MIT License）。

---

## License

MIT License — 详见 [`LICENSE`](./LICENSE)。
