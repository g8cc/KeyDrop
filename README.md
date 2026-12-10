# KeyDrop

贴 key 即用的 AI API 配置分发工具(macOS 应用,保留菜单栏快捷入口)。

粘贴任意来源的 API key 内容,自动解析、测试、并写入各 AI 工具的配置,让中转站 / 共享 key 开箱即用。

## 功能

- **一键导入**:粘贴 key 内容(多行文本 / JSON / curl / zip / base64 / keyhub 格式),自动解析 URL、key、模型
- **真实测试**:导入前自动请求 `/models` 与 `/chat/completions` 验证 key 与模型可用性,拒绝死 key 与错误模型名(大小写敏感)
- **模型选择**:网关返回模型列表时弹出勾选,也可手动输入(同样逐一验证)
- **客户端限制处理**:先用通用 API 请求探测，渠道明确要求 Codex/CLI 时自动兼容重试；仅实际模型响应计为可用，额度不足和上游错误分别记录，仍受客户端限制时标注“key 状态未知”
- **多目标写入**:
  - **cc-switch**(Claude Code / Codex / opencode):写入 cc-switch 数据库并激活,opencode 直接合并配置文件
  - **Magpie**:勾选顶栏 Magpie 即可导入，自动识别本机安装；使用官方 CLI 写入并读回核验。支持重复导入、编辑 key / 模型、刷新、账本重放及删除。远程连接可在齿轮设置中填写 Web 管理链接（含 `?k=`，与模型网关地址不同）
  - **Grok Build**:纯 Grok 模型自动写入 `~/.grok/config.toml`;混合其他家族时仍走 OpenCode
  - **CPA**(cliproxy-api):写入 config.yaml
    - 多 key 逐一认证探测,明确失效的 401/403 key 自动剔除;网络/限流错误不会误删
    - **CPA 常驻入口**:每次成功写入 CPA 后,自动把 CPA 固定端点(`http://127.0.0.1:8317/v1` + CPA 客户端 key)同步到**所有装了的通用工具**:cc-switch 的 opencode / pi / openclaw / hermes + DeepSeek Harness,模型列表取 config 里条目的**精选列表**(不是 CPA 聚合全量);不抢激活、幂等更新、**用户手写的同端点配置绝不覆盖**(只维护 KeyDrop 自己的托管行)。Claude Code / Codex 对反向代理封杀严格,**不放 CPA**(历史误建条目自动清理)。以后导新 key 进 CPA,各工具无需再配置,直接选新模型(菜单栏「CPA 常驻入口同步 cc-switch」可关,或 `KeyDrop cpa-sync` 手动刷新)
  - **DeepSeek Harness**:所选模型含 deepseek 时同步写入 `~/.dsh/settings.yaml` 与 `.credentials.yaml`
  - **Clash**:代理订阅直接合并
- **健康扫描**:自动定时检测 key 状态(ok / dead),与 cc-switch 对账
  - cc-switch 中已删除且 key 失效 → 自动标记删除
  - cc-switch 中已删除但 key 可用 → 标记可手动重新导入(一键恢复)
- **刷新模型**:重新测试端点，更新模型列表并同步已导入的目标（含 Magpie）
- **编辑修复**:模型名 / 名称写错了可用 `edit` 命令修正,自动重新验证并同步
- **删除还原**:删除条目时自动从各目标移除并还原被热激活覆盖的 provider
- **生图渠道**:独立的 `image-add` 链路,把 OpenAI 兼容生图 key 注册成 **一个** MCP
  工具(`generate_image`)供 claude code / codex / opencode 的 agent 调用
  - 检测到 CPA(CLIProxyAPI)在跑时:key + 模型自动写入 CPA 独立生图条目
    (`openai-compatibility` 下 `<host>-image`,模型打 `image: true`),渠道指向
    CPA 常驻端点 —— 多家生图 key 都导进同一个 CPA,多 key 轮询、失效剔除、
    热重载全由 CPA 接管;agent 调用时传 `model` 参数即可跨渠道路由,工具侧
    永远只有一个 `keydrop-image` MCP。`--no-cpa` 可强制直连
  - 生图模型走文本链路(`--add`)时只会被"封存"进模型列表,永远不当激活模型
    (`preferredChatModel` 兜底),不污染编码工具

## 安装

### 方式一:直接构建

需要 Xcode 命令行工具(macOS 14+):

```bash
swift build -c release
cp .build/release/KeyDrop /Applications/KeyDrop.app  # 或直接运行 .build/release/KeyDrop
```

### 方式二:打包分发(make release 一条命令出 zip + dmg)

```bash
make release      # 出 dist/KeyDrop-vX.Y.Z.zip(已装用户的自动更新) + .dmg(新用户拖动安装)
gh release create vX.Y.Z dist/KeyDrop-vX.Y.Z.zip dist/KeyDrop-vX.Y.Z.dmg --title "vX.Y.Z" --notes "..."
```

dmg 即标准的拖动安装:打开后把 KeyDrop.app 拖进旁边的 Applications。三个注意:
① 首次打开被 Gatekeeper 拦时,右键 → 打开(或 `xattr -dr com.apple.quarantine /Applications/KeyDrop.app`);
② 不要在下载目录里直接运行没拖动的 app——App Translocation 会让自动更新静默失效;
③ 只保留一份安装。`/Applications` 和 `~/Applications` 各装一份时,自动更新与 `make app`
可能分别写进不同那份,本机版本号会分叉(1.4.48 与 1.4.52 同时存在的真实事故)。

### 首次运行说明

**被 Gatekeeper 拦截("无法验证开发者")**:本项目没有付费开发者证书,首次打开请右键 →「打开」,
或到 系统设置 → 隐私与安全性 → 点「仍要打开」;命令行方式:`xattr -cr /Applications/KeyDrop.app`。

**"文稿"授权弹窗**:KeyDrop 本身只读写家目录(`~/.keydrop`、`~/.cc-switch` 等),不碰受保护目录;
只有当你的 CPA 配置放在 `~/Documents` 下时才会触发授权。重新构建(ad-hoc 签名)会让系统"忘记"
之前的授权,两种解法任选:

1. (可选,仅源码构建者需要)钥匙串访问 → 证书助理 → 创建证书:名称 `KeyDropLocal`、
   证书类型「代码签名」,有效期建议 3650 天(make-app.sh 检测到即自动使用;签名恒定后,
   授权一次永久记住;证书只在本机有效,无任何密码存储);
2. 或者把 CPA 配置目录移出 `~/Documents`,并同步修改 KeyDrop 里的 CPA 配置路径。

## 使用

启动后打开普通 macOS 窗口,支持 Dock / ⌘Tab、最小化、缩放与全屏,并记住窗口位置和大小。关闭窗口后应用继续运行,点击 Dock 图标、菜单栏 K 或按 ⌘⇧K 可再次打开。粘贴 key 内容点击导入即可。也可用命令行:

```bash
# 导入(自动测试)
KeyDrop --add "https://api.example.com/v1
sk-xxxx..."

# 强制导入(跳过测试)
KeyDrop --add <内容> --force

# 限定 DSH 客户端的凭据（粘贴中需包含地址、key 和完整模型 ID）
KeyDrop --add <内容> --dsh-only
# 界面对应「仅导入 DSH」。写入后请在 DSH 内发起对话验证。

# 模型列表
KeyDrop list

# 刷新模型(重新测试端点并同步所有目标)
KeyDrop refresh <ID前缀>

# 编辑修正(模型名大小写写错时)
KeyDrop edit <ID前缀> --model Qwen3.8-27B
KeyDrop edit <ID前缀> --name 新名称 --no-verify

# 删除(自动从所有目标移除)
KeyDrop delete <ID前缀>

# 重新导入 cc-switch(provider 被删但 key 仍可用时)
KeyDrop reimport <ID前缀>

# 生图:导入生图 key(自动探测 /images/generations;有 CPA 则写 CPA 并指向其端点)
KeyDrop image-add sk-xxxx https://api.example.com/v1 --model gpt-image-1

# 生图:命令行直出(图片存 ~/.keydrop/images/,返回文件路径)
KeyDrop image "一只赛博朋克猫" --size 1024x1024
# 之后在 claude code / codex / opencode 对话里直接说「画一张…」即可
```

### 支持的粘贴格式

导入会显示拉取订阅、解析、验证、选择模型和写入等实际阶段。写入前可点「取消导入」停止请求并保留输入，选择模型时也可直接取消。开始写入后，应用会处理完本轮配置和账本。

| 格式 | 示例 |
|---|---|
| 多行文本 | `https://api.example.com/v1` + `sk-xxxx` + 模型名 |
| JSON | `{"base_url":"...","api_key":"...","model":"..."}` |
| curl | `curl https://... -H "Authorization: Bearer sk-..."` |
| 环境变量 | `ANTHROPIC_BASE_URL=... ANTHROPIC_AUTH_TOKEN=...` |
| keyhub | `OpenAI:https://...` + `APIKEY <token>` |
| zip / base64 | 解压后按上述规则解析 |

## Provider 列表与验证状态

- 默认显示全部 Provider，按「已验证可用」「部分通过 / 异常」「已禁用探测」「待验证」「额度耗尽」「探测失败」分组，组内最近导入在前。额度耗尽、探测失败默认折叠。成功导入（含部分成功）、更新和重复凭据提示都会清空旧搜索/状态筛选，展开所属分组、滚动到对应记录并短暂高亮。
- 搜索框旁可按「已验证可用」「部分通过 / 异常」「待验证」「已禁用探测」「额度耗尽」「探测失败」筛选；「显示全部」恢复完整列表。每条记录继续显示真实状态和具体原因，列表位置不代表可用性。
- 状态筛选旁的 ⓘ 可查看六类状态的判定依据。分类取当前配置的可用性实测；「待验证」表示证据不足，不等于确认不能使用；真伪鉴定只评估模型能力，不更新可用性分类。图片、音频、视频等专用模型保留配置，但需对应接口验证。

- 每个 provider 可独立禁用探测：点击行内暂停按钮，或在编辑窗口取消「允许探测此 provider」。其他 provider 继续正常探测；重新开启本身不会立即发送请求。
- 新 provider 不允许探测时，导入前取消导入按钮同行的「允许探测」；CLI 使用 `--no-probe`。跳过首次验证，并持久化禁用设置。模型需手动填写，不会自动获取模型列表。
- 禁用覆盖定时/批量巡检、cc-switch 对账探测、手动重测、模型目录、协议/余额检查、真伪鉴定、凭据池轮换及 CPA 转发探测；关闭时取消本进程正在等待的探测，已经发出的请求无法撤回。正常客户端使用与配置同步不受此开关限制。
- 禁用条目标记为「已禁用探测」，可通过状态筛选查看，保留历史采样，不计入当前已验证可用；编辑模型、轮换 key 可直接保存，重复导入和订阅同步不会自动解除本机禁用。
- CLI：`KeyDrop probe-off <ID>` 禁用，`KeyDrop probe-on <ID>` 重新允许；设置跟随加密账本导出/迁移保存。

- 行内「可用性重测」(↻) 验证所选上游模型及适用的 CPA 转发链路；「真伪鉴定」(认证章) 只评估模型能力。
- 上游模型与 CPA 分开计数。配置了 CPA 的记录，需要适用的所选模型在两条路径均有成功实测后，才进入「已验证可用」。
- 「待验证」表示尚缺少模型、凭据或转发链路证据。CPA 徽章的悬停说明会列出未验证原因，例如 CPA 服务未启动、管理 API 不可达或客户端 Key 缺失；恢复后点 ↻ 重测。
- 凭据池按完整所选模型集统计每把 key 的通过、失败和未验证数量；只通过部分模型时仍明确显示「部分模型通过」。没有任何成功实测证据且认证失败时进入「探测失败」；仅缺少实测时进入「待验证」；只有部分成员通过时显示「部分凭据通过」。
- 「部分通过 / 异常」筛选包含部分模型/凭据通过、CPA 链路失败、目标同步失败或最近探测失败待复测等情况；每条记录显示具体原因，筛选结果不代表全部可用。
- 未配置模型时仍显示凭据结果，并解释模型列表尚未获取的原因；认证拒绝不再被空模型区隐藏。
- 当前状态筛选与 CPA 徽章都按当前配置的逐模型结果判断；历史采样保留，历史成功不能替代当前验证。

## 配置

- 数据目录:`~/.keydrop/`(历史记录、偏好)
- 日志:`~/.keydrop/logs/`
- 测试与写入支持本地代理(界面可填,或 `--proxy http://127.0.0.1:7890`)

环境变量(测试 / CI 用):

| 变量 | 说明 |
|---|---|
| `KEYDROP_HOME` | 数据目录(默认 `~/.keydrop`) |
| `KEYDROP_CC_DB` | cc-switch 数据库路径 |
| `KEYDROP_CC_SETTINGS` | cc-switch switch settings 路径 |
| `KEYDROP_CLAUDE_SETTINGS` / `KEYDROP_CODEX_CONFIG` / `KEYDROP_OPENCODE_CONFIG` | 各工具配置文件路径 |
| `KEYDROP_DSH_SETTINGS` / `KEYDROP_DSH_CREDENTIALS` | DeepSeek Harness 配置路径 |
| `KEYDROP_GROK_CONFIG` / `GROK_HOME` | Grok Build 配置路径覆盖 / 配置目录 |
| `KEYDROP_PROXY` | 默认代理 |

## 开发验证

```bash
make test                         # 全量核心回归,使用隔离临时目录与本机 HTTP mock
bash Scripts/test-app.sh           # AppKit 窗口与 UI 状态回归
bash Scripts/test-panel-layout.sh /tmp/keydrop-panel-layout # 完整主面板离屏截图和导入定位回归
bash Scripts/benchmark.sh          # release 模式历史裁剪基准,校验前后结果一致
bash Scripts/benchmark-scroll.sh --check # 134 个模拟 Provider 的原生离屏滚动 CPU 回归（不访问真实服务）
bash Scripts/benchmark-performance.sh --check # 模型搜索、写锁争用与批量压实基准（仅模拟账本）
KEYDROP_TEST_FILTER=History .build/debug/KeyDropTestRunner  # 按套件名筛选
```

## 隐私

所有 key 仅存于本机(`~/.keydrop/history.json`,权限 600),不上传任何数据。健康扫描仅向目标网关发测试请求。

## License

MIT
