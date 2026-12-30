# TokenBar · by Robby

TokenBar 把多个 AI Agent 账号的额度放到 macOS 菜单栏和桌面小组件。点击即可查看剩余比例、重置时间和数据更新时间；没有 Dock 图标，也不需要常驻主窗口。

[下载安装包](https://github.com/robbywang25/tokenbar/releases) · [问题反馈](https://github.com/robbywang25/tokenbar/issues) · [行为规格](docs/SPEC.md)

这是围绕个人审美与工作流制作的独立实现：紧凑的账号列表、明确的数据时效，以及本地、HTTPS 和 SSH JSON 来源。它与 [Arnie016/TokenBar](https://github.com/Arnie016/TokenBar) 无关联；同类工具也可参考 [CodexBar](https://github.com/steipete/CodexBar) 和 [QuotaBar](https://github.com/QuotaBar/QuotaBar)。

## 能看到什么

- ⌘1、⌘2、⌘3 在账号、日历、分析之间切换。账号卡片把余量和重置时间放在同一行。点击窗口查看趋势，返回时恢复原来的列表位置。独立窗口可按宽度排成一至三列。
- 账号按服务商分组，点组名可收起或展开。按 ⌘F 或点击放大镜，可组合搜索邮箱、服务商和套餐，例如输入「Codex 20x」。搜索只影响当前窗口，保留关注、需处理与 Coding 筛选。全部关闭后可直接进入「管理已关闭账号」。
- 菜单栏可固定百分比窗口、不限量窗口和点数。剩余比例按显示精度向下取整，19.99% 在菜单栏显示「19%」，面板显示「19.9%」。菜单栏剩余不足 1% 时显示「<1%」，用完显示「0%」，不限量显示「∞」。旧读数带「~」，没有可信读数显示「—」。
- 面板底部显示上次检查时间。打开面板会检查到期且允许重试的来源，按 ⌘R 可手动刷新。每个账号的额度时效仍取决于来源观测时间。
- 重置日历可在「月历」和「未来清单」之间切换，支持 9 个常用时区。清单按所选时区跨月列出仍未到期的重置。日历中的 Grok Build 使用全名。
- 分析页提供 1 小时、24 小时、7 天趋势、双账号比较和 CSV 导出。分别显示剩余比例、已观测消耗、有效时长和覆盖率。
- 对于身份已核实的 Codex 和 Claude 直连账号，可在「设置 → 通用 → 本机趋势记录」开启本地采样。默认关闭。仅记录已有的成功读数，不增加请求，采样不足时保留空白。关闭后暂停记录，原有样本可以单独清除。
- 提醒记录可按余量不足、新周期、重置卡或需登录筛选。提醒中心和设置共用同一套阈值编辑器。
- 小、中、大桌面小组件显示 1、3、6 个账号，与面板统一使用余量色彩等级（≥50% 绿、20%–50% 橙、<20% 红），保留实际采集时间；旧数据统一显示灰色 `~数值`，时间行显示“上次 HH:mm”（非今天为“上次 M/d HH:mm”）。
- 默认每 10 秒刷新（屏幕休眠期间自动暂停轮询），失败后退避重试；菜单栏提醒可按类别、阈值、时区和静默时段集中设置，点击浮层提示直接打开详情。

百分比、tokens、requests、消息数和 credits 分别展示，不相加为“总 tokens”；缺失数据不估算成余额。时效、排序、提醒与迁移细则统一见 [SPEC](docs/SPEC.md)。

## 分享用量复盘

打开「分析」，选中一个额度窗口和时段。需要对照时，再选同产品、同类窗口的另一个账号。在「用量复盘」点「导出 CSV」右侧的箭头，选择「预览分享摘要」。核对内容后点「复制摘要」。

- 摘要列出已观测消耗、覆盖率和采样时效，不包含账号、邮箱、产品名、模型、原始窗口名称或精确时间。演示资料会标明「演示数据」。
- 两个窗口独立计算。覆盖不完整时保留已观测值，缺失显示为「—」。真实零和不足 0.1 个百分点分开显示。
- 复制使用本机纯文本剪贴板，带临时内容标记。其他本机应用仍可能读取剪贴板，请自行检查适合分享的内容。
- 直接点击「导出 CSV」仍然导出当前时段的全部账号与窗口，包含账号显示名和实际采样时间。

## 安装

需要 macOS 14 或更高版本。从 [GitHub Releases](https://github.com/robbywang25/tokenbar/releases) 下载 DMG，将 TokenBar 拖入 Applications，打开后接入自己的账号。包含 WidgetKit 扩展的签名版本可在桌面右键“编辑小组件”中添加 TokenBar。签名、公证和分发验收见 [发布说明](RELEASE.md)。

## 接入自己的账号

首次启动为空列表。点击“添加账号”，可一键扫描接入本机已登录的 Codex、Claude Code 或 Grok 客户端，也可单独选择来源并“验证并添加”。每个连接使用独立 UUID；同一已识别身份的重复接入会被拒绝，缺少稳定身份的来源仍有去重限制。

| 来源 | 接入方式 | 范围与限制 |
| --- | --- | --- |
| Codex | 已登录客户端的本地凭据 JSON | 默认 `~/.codex/auth.json`，可指定其他账号文件；普通 API key 不等同于订阅额度权限。 |
| Claude Code | 已有 Keychain 条目或凭据 JSON | 选择现有登录对应的 service 或文件；后台读取不反复弹出授权窗口。 |
| Grok Build | 已安装并登录的 Grok CLI | 明确选择 CLI 路径，使用 ACP 初始化和只读账单查询，不创建或切换登录。 |
| 通用 JSON | 本地文件、HTTPS 或 SSH 远程文件 | HTTPS 的可选 Bearer 存入 Keychain；SSH 复用已有配置、密钥与信任记录。 |

Claude/Codex 在令牌实际过期或额度接口返回 401 后可由 TokenBar 安全续期；无法安全写回时等待官方客户端，必要时重新登录。TokenBar 不提供跨服务商的通用登录流程。移除账号保留官方登录；停用保留配置和历史，停止该账号采集并隐藏展示。

多账号 JSON 来源可开启“自动加入此来源的新账号”。已有 UUID、菜单选择和历史保留；目录缺项或失败不会删除账号，手动移除会记住排除项。关闭自动加入仍刷新已有账号，断开来源才清理其账号和专用 Bearer。SSH 填已有主机别名与远程绝对路径，使用严格主机校验、非交互 `cat`；仅在已有授权时可选 `sudo -n` 读取。

## 通用数据源格式

支持单账号对象或多账号文档。多账号来源未开启自动加入时需指定准确 ID；省略 ID 时必须只有一个账号。

```json
{
  "schemaVersion": 1,
  "collectedAt": "2026-10-09T00:00:00Z",
  "accounts": [{
    "id": "example-personal",
    "serviceLabel": "Example Agent",
    "status": "connected",
    "lastSuccessAt": "2026-10-09T00:00:00Z",
    "profile": { "email": "personal@example.com" },
    "identity": { "provider": "example", "accountID": "stable-account-id" },
    "windows": [{ "id": "five-hour", "label": "5 小时", "remainingPercent": 62.5, "unit": "percent", "resetsAt": "2026-10-09T05:00:00Z", "quotaGroup": "default" }],
    "credits": { "remaining": 12.5, "unlimited": false },
    "resetCredits": { "available": 0, "cards": [] }
  }]
}
```

数值和时间仅为示例。生产者必须保留真实采集时间；缺少可信时间、超过两分钟、未来超过一分钟或窗口已重置时不标为实时。`status` 支持 `connected`、`stale`、`needs_auth`、`unavailable`、`not_configured`、`unsupported`。

每个窗口提供 `remainingPercent`（0–100）、非负 `remaining` 或 `unlimited: true`；可附 `limit`（不小于 remaining）。`unit` 支持 `percent`、`tokens`、`requests`、`messages`、`credits`、`USD`；`startsAt`/`resetsAt` 为 ISO 8601，`model` 可选。`quotaGroup` 支持 `default`、`reserve`、`code-review`、`additional`。

`identity` 可选，使用服务商和稳定账号 ID，不放令牌。`subscription.planName` 可选，数值 `planMultiplier` 支持 5、10、20、25、50，Codex 另按套餐核对；不读取账单价格。可选 `displayOrder`、`additionalAccounts`、`resetHistory` 及目录规则见 [SPEC](docs/SPEC.md)。文档上限 2 MiB、合计 1,000 个唯一稳定 ID、每账号 64 个窗口。HTTPS 不允许 URL 用户信息、查询参数、片段或重定向，鉴权使用独立 Bearer 输入框。

## God 同步

设置中填写自己的 God HTTPS 工作台地址，通过设备确认页完成已有 Passkey/双因素登录。工作台需部署匹配的 TokenBar API；每台 Mac 的会话存入本机 Keychain。登录后读取已接入额度，同步账号、最近读数、重置历史、刷新间隔和日历时区；名称前缀、提醒和账号开关可选择同步。不同 God 账号使用独立目录和偏好，退出返回原本机模式。凭据、SSH 配置和文件路径不上传；其他设备的本地来源需另行接入才能直接采集。

“工作”“生活”和自建的菜单栏组合只保存在这台 Mac。你可以在两台 Mac 选用不同组合，单独调整显示哪些指标。切换、重命名或删除组合都不会影响另一台设备。

设置中的 God 工作台会显示待同步条数和下次尝试时间。网络超时后，应用先比对已保存内容再重试。开启「同步账号开关、名称前缀与提醒」后，其他设备确认的账号启停和提醒规则也会应用到此 Mac。在设置的「已关闭账号」中可恢复停用的账号。

## 隐私与支持

搜索词随当前视图保留，不写入偏好或参与同步。演示期间可试用筛选、组合和提醒设置，退出后恢复原资料。添加真实账号前请先退出演示。

没有遥测、广告、分析 SDK 或自动更新器。具体保存字段、OAuth 恢复记录、网络边界与卸载方式见 [隐私说明](PRIVACY.md)。上游兼容接口可能变更；反馈请附 macOS/应用版本、来源类型和脱敏状态，不附凭据、邮箱或原始私有响应。TokenBar 与服务商没有隶属关系。

## 开发与打包

需要 Swift 5.9+ 的 Xcode Command Line Tools，无第三方 Swift 包。默认构建为本机架构、ad-hoc 签名的菜单栏版；产物在 `dist/`。

```sh
xcode-select --install # 尚未安装开发工具时运行
swift test
swift build -c release
scripts/build-app.sh
open dist/TokenBar.app --args --demo --show
scripts/package-release.sh --universal
TOKENBAR_SIGN_IDENTITY='Apple Development' scripts/build-app.sh --universal --with-widget
```

`--arch arm64` / `--arch x86_64` 可单独指定架构。演示数据仅在内存中使用合成值。小组件要求主程序与扩展使用同一真实签名团队；Apple Development 仅供开发，分发仍需 Developer ID、公证及验收，见 [RELEASE.md](RELEASE.md)。

## 许可证

代码使用 [MIT 许可证](LICENSE)。NOTICE：菜单栏品牌 glyph 来自 simple-icons 15.0.0，采用 CC0 1.0；见 [字形来源](Resources/BrandLogos/README.md)。商标归各自权利人所有。
