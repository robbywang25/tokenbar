# TokenBar 行为规格

本文是展示、采集和本机状态兼容规则的统一说明；入门与 JSON 示例见 [README](../README.md)，数据边界见 [PRIVACY](../PRIVACY.md)。以下对应本仓库实现，不表示上游接口或分发包的验收结果。

## 1. 读数、身份与时效

1. 账号以来源提供的可信邮箱为主标题，不用个人姓名替代。没有可信邮箱显示“邮箱待确认”；同一来源可保留上次邮箱，悬停说明。来源、已识别身份或身份代次改变时不沿用旧标签。
2. 共享类型 `FreshnessLevel { fresh, stale }` 在一处计算显示时效，`isFresh` 仅为兼容入口。`fresh` 要求状态为 `connected`、存在 `lastSuccessAt`，距现在不足 120 秒，且不在未来超过 60 秒。显式提供的来源采集时间及每项 API 用量指标观测时间须满足同一限制；任一可见窗口已到重置时刻也变为 `stale`。满 120 秒在主程序和 Widget 同时过期；`stale`、`awaitingClientRefresh`、失败/退避保留的读数及菜单历史缓存均为 `stale`。过期的 `connected` 状态仍显示“待更新”；重新读取不重写来源时间。
3. Reserve 不展示，不参与可见窗口时效、菜单选择、提醒或紧急程度。百分比、tokens、requests、消息数和 credits 保持单位边界；缺失与未知不变为零。Gemini API 已用 requests/tokens 独立展示统计区间，不表示剩余额度。
4. 直连或共享来源发生暂时不可用、限流时可保留此前额度，并保留失败状态与原始时间。`awaitingClientRefresh` 保留旧读数和首次等待时刻，连续等待满 24 小时升级为 `needsAuth`；明确的无效授权也要求重新登录。
5. 采集记录保留来源的套餐名称和倍率。面板和小组件按[当前 Codex 用量标准](https://help.openai.com/en/articles/9793128-about-chatgpt-pro-tiers)展示已确认的 Pro 套餐。Pro 100、200、500 分别显示 Pro 10x、20x、50x。点数、不限量、重置卡与百分比窗口各自展示。重置卡到期后从可用数扣除并隐藏过期明细；官网核验、历史报告和本人确认记录不计入原生余额或 Widget。

显示统一使用 `~数值` 与 secondary 灰色，包括菜单标题/悬停、账号卡片的紧凑/展开布局、Widget 和未来重置日历事项；不限量为 `~∞`，从未读到的值仍为 `—`。悬停、详情或时间行使用“上次 HH:mm”，非今天使用“上次 M/d HH:mm”，取读取、来源及 API 指标中最早的真实观测时刻，不用检查/快照写入时刻。一小时宽限仅用于内部排序，不引入第三个显示等级或额外标记。

实现：`Shared/FreshnessLevel.swift`、`Models.swift`、`AccountIdentity.swift`、`SubscriptionPlanLabel.swift`、`ResetCardAvailability.swift`、`ReportedResetCards.swift`、`Store/RefreshScheduler.swift`。

## 2. 供应商目录与展示顺序

1. `Shared/providers.json` 是应用与小组件共用的目录，集中定义供应商与账号权重、别名、前缀及品牌图标、Coding 分类、紧急程度窗口覆盖和默认账号编号。SwiftPM 加载资源 bundle；独立 app/widget 构建将其复制到各自 Resources。目录缺失或无效会报错，不使用另一份静默回退表。
2. 默认供应商权重为 OpenAI 100、Anthropic 200、xAI 300、Cursor 400、TodayAI 500、Google 600、Antigravity 650、其他 900；默认账号权重为 10000。具体槽位权重以目录的 `accountWeights` 为准，不在文档复制第二份名单。
3. 来源可提供 `displayOrder: {version: 1, providerKey, providerWeight, accountWeight}`。`providerKey` 须为目录已知且与解析供应商匹配的键，权重须为 0…1000000 的整数；错误版本、布尔或小数等回退默认值。同组供应商权重冲突时整组回退默认权重。
4. 先按供应商组权重，再按组内账号权重排序；同权重按稳定 ID 的 UTF-8 字节序，ID 相同保留输入顺序。来源 ID 去掉 `god:` 前缀后用于供应商识别、默认槽位权重及稳定顺序比较。排序不改变账号身份、采集时间、历史或菜单选择；Widget 另遵守第 6 节的优先层级。

实现：`Shared/ProviderCatalog.swift`、`Shared/AccountDisplayOrder.swift`、`AccountOrdering.swift`、`scripts/build-app.sh`。

## 3. 采集、退避与刷新队列

1. 默认轮询间隔为 10 秒，可选 15、30、60、120 秒，沿用已有合法偏好。全局时效时钟约每 15 秒更新。面板和独立窗口都不可见时，直连来源（Codex、Claude、Grok、SSH）按「设定间隔与 60 秒取较大者」轮询，God 和 JSON 来源保持设定间隔。重新可见时按来源检查上次轮询和退避期限。屏幕休眠、系统睡眠、会话切出分别记录，全部恢复后才重新轮询并恢复 God 定时同步。无连接到期、全部退避或全部停用时保留原「上次检查」时间。
2. 账号和共享来源分别记录内存健康状态，键绑定 UUID 与连接配置签名。普通失败按 20、40、80、160、320、600 秒指数退避；登录或等待客户端续期状态使用 600 秒。成功且无重试指示的 `connected`/`stale` 清除退避。健康状态不持久化。
3. `Retry-After` 与来源 `retryAt` 会延长到至少指定期限，可超过 10 分钟；显式限流/重试指示即使附在旧读数上仍有效。HTTP `Retry-After` 支持秒数或 HTTP 日期，God 额度请求的 429/503 也传递该期限。
4. 自动轮询和唤醒遵守退避；手动刷新可跳过临时延迟。`invalidConfiguration` 为永久配置错误，无重试期限，自动和手动均不重复尝试未改动连接；修改连接后使用新健康键，并保留原配置错误说明而非替换成倒计时。
5. 共享来源每轮读取一次目录，传输失败只记来源健康，不重复计入所有子账号；目录成功但缺少某个已有账号时，对该账号单独退避。God 刷新钩子同样受来源是否可采集与退避限制。
6. 刷新执行中收到请求时合并为后续一轮：任一请求要求完整刷新就不只读历史，任一请求要求跳过退避就保留该要求。新一轮执行中仍可继续合并下一轮请求。配置修订、授权修订和资料代次检查阻止过时异步结果覆盖当前状态。

实现：`Store/RefreshScheduler.swift`、`Store/RefreshBackoff.swift`、`Providers/ProviderReaders.swift`、`GodHTTP.swift`、`GodWorkspace.swift`。

## 4. 菜单栏、品牌图标与历史数值

1. 未保存菜单选择时，默认选首个启用账号的常规百分比窗口；显式空选择表示全部不选。菜单按统一账号顺序展开，不人为限制标题宽度或指标数量。同一账号连续多个指标只加一次 Agent 标识。
2. “显示 Agent 前缀”默认开启：优先用目录指定且已编译的品牌图标，没有图标的供应商显示文字。关闭后仅显示数值。现有 glyph 为 OpenAI、Claude、Anthropic、Google Gemini、Antigravity；Antigravity 使用 antigravity.google 的官方标识（Google 商标，仅作小型服务识别，不属于 CC0），AG CLI 保持独立文字标识，Gemini 仍用 Google Gemini。Grok/xAI、Cursor、TodayAI 和未匹配品牌图标的自定义来源使用文字。
3. SVG 源文件随应用打包，构建工具生成内嵌路径，在本机绘制；菜单图标和数字整段作为 template image 由 AppKit 着色。悬停保留完整服务名称、准确点数、历史读取时刻及当前状态。不存在对外图标请求。SVG viewBox 按各自尺寸解析，图形按实际边界等比例缩放到一致字高。图标保留目录 `preserveNumber` 规则下的账号序号，紧贴图标右侧；无编号时只显示图标。连续指标按账号、完整前缀和图标分组，编号不同的账号不合并；无障碍标题与悬停继续保留完整服务名称。
4. 新鲜读数直接展示；否则在同一来源及兼容身份、邮箱、历史代次下，从当前可保留读数与菜单缓存选观测时间较新的值，按统一 `stale` 样式加 `~` 并置灰。菜单模板图像以数值透明度保留 secondary 对比度，品牌与选中态仍由 AppKit 着色。从未成功读取的指标显示 `—`；不限点数显示 `∞`，历史为 `~∞`；点数可压缩为 `44.7k`。
5. 余量标签按展示精度向下取整。菜单保留整数，面板、提醒和桌面小组件最多一位小数。19.99% 分别显示 19% 和 19.9%，不会与低于 20% 的提示矛盾。小于 0.01 的正点数和其他数值余额在两位小数的详情中显示「<0.01」。保留原始读数用于着色、提醒、排序、历史记录和 CSV。
6. 菜单缓存只保留可见的有效百分比、不限量和点数。选取历史值和写缓存都按最早的可信观测时刻比较。已声明但缺失的来源时间或超出容差的任一观测不能覆盖缓存。无效数据、重复身份、未配置、不支持和授权隔离阻断回退。来源或已确认身份改变不沿用旧值。百分比在 0 和 1 之间显示「<1%」，真实零值为「0%」。不限量窗口可主动固定，优先于其附带的数值。
7. 菜单历史可跨重启保留，没有 Widget 的一小时排序期限；它不提供实时提醒或 Widget 当前额度。菜单选择与停用或暂时缺失账号的选择均保留在资料偏好中；是否显示只由当前可见指标决定。
8. 菜单栏“组合”为 `{id: UUID, name: String, selection: [菜单指标 ID]}` 列表，无需重排。升级首次缺少组合文件时，在账号及缓存加载后，从当前有效菜单选择建立“工作”“生活”，启用“工作”；显式空选择照旧为空。已保存的空组合列表不再次初始化，允许零个组合。
9. 面板头部导航置顶，账号页下方提供组合菜单切换及“管理组合…”（支持新建、放弃未保存修改，以及无需切换直接重命名或确认删除任意组合）；右击状态项列出组合、活动勾选、“在独立窗口打开”与“退出 TokenBar”，左击继续开关弹窗。面板支持一键固定（失焦不收起）及独立可缩放窗口打开；尺寸按当前状态栏图标所在屏幕计算。选择组合替换菜单选择；后续固定/取消指标不自动覆盖组合。当前选择与活动组合的选择集合不同则显示“工作 • 已修改”及“保存到工作”，一键覆盖。切换组合丢弃未保存编辑；删除活动组合保留当前选择并取消活动组合。
10. 组合及活动 ID 保存在各资料独立的 `menu-presets.json`（schema 1、最多 1 MiB、100 个组合、每组合 1950 项、名称最多 80 字），沿用有界读取、不跟随符号链接、0700/0600 及原子写入。损坏/超限/未知 schema 不重新初始化或覆盖，显示独立保存问题。缺失或停用账号的指标 ID 留在组合内，只隐藏显示，不清理。

11. 自动选择模式下，停用账号导致默认指标暂时消失，不产生组合的未保存编辑。显式取消全部固定仍可保存为空组合。

实现见 `DashboardAccountToolbar.swift`、`Store/MenuBarPresenter.swift`、`Store/BrandLogo.swift`、`Store/MenuPresets.swift`、`Store/MenuPresetsSync.swift`、`MenuReadingCache.swift`。

## 5. 紧急程度与用量分析

1. 紧急程度只使用常规 `default`、非不限量、有百分比和真实起止的窗口。有效周期为 1 秒至 366 天，当前须处于周期内；先选最长有效周期，包括余量为零的周期，长期池耗尽不回退短期池。Cursor 按目录只选 `api`，不回退 `auto`。
2. `日均需用 = 剩余百分比 × 86400 ÷ 距重置秒数`；`正常日均 = 100 × 86400 ÷ 完整周期秒数`。两者比值 ≥2 为“紧急”，≥1.5 为“优先”，其余为“正常”。零余量、旧读数或无效周期不显示实时紧急度。同周期候选依次比较等级、日均需用、更早重置和原顺序。
3. 独立窗口历史支持 1 小时、24 小时、7 天。上游历史保持原始范围，直连账号可按下文规则选用本机样本。缺口与重置处保持断线。图表指针、点选和滑块查看真实采样，缺口不补点。对比读数仅在两个账号时间戳一致时并排展示。
4. 双账号比较要求同产品、同窗口语义；逐窗口 CSV 中未知消耗为空，不合计不同窗口或单位。仅近期连续样本足够且与当前读数一致时预测速度；数据过期停止预测，真实周期起止才支持使用节奏。God 与兼容 mirror 读已有历史，切换范围不额外调用直连 provider。
5. 关注、“需处理”和 Coding 筛选仅改变视图，不停用采集。趋势、API 用量、核验报告与本地筛选/关注/分析选择不扩展 God 同步记录。

6. 用量复盘的分享摘要只处理所选窗口与有效对照，使用固定标签和数值。窗口之间不合计，不补齐采样缺口。占比沿用向下显示，消耗沿用面板精度并标出近似值。演示、历史与无记录分别显示。
7. 复制前再次检查当前资料、账号来源、身份、窗口、范围及观测值。发生变化时不写入旧预览。只把摘要作为纯文本写入本机剪贴板并加临时标记，不保存到设置或同步记录。CSV 继续单独导出完整字段。

实现：`Shared/QuotaUrgency.swift`、`WidgetSnapshotProjection.swift`、`QuotaUsageTrend.swift`、`QuotaComparison.swift`、`QuotaInsights.swift`、`Store/StoreInsights.swift`。

### 本机趋势记录

- 默认关闭，设置和文件按资料隔离。仅处理启用的 Codex、Claude 直连账号，要求 verified 身份和可信的新鲜观测。窗口 ID 须唯一，只记录普通可见的百分比，不接纳不限量、Reserve、无稳定模型的附加池和已有来源历史的窗口。
- 原始读数、采集缓存和云记录保持不变。账号卡片和分析页通过 `presentationReading` 取得显示副本。演示使用独立的合成曲线，图表和 CSV 默认文件名明确标注。
- 主键使用账号 UUID、连接签名、已核实身份、历史代次和窗口语义。邮箱暂缺时保留稳定身份下的样本，已核实邮箱冲突或身份变化时隔离。读取失败、停用、跨重置、余量增加、间隔超过 180 秒时断线。只累加连续段上的消耗与覆盖时长，覆盖不足不预测。
- 最近 2 小时每分钟、此前 24 小时内每 10 分钟、更早每小时保留各段最后一个真实样本。最多保留 7 天、256 条窗口序列。批量检查点间隔 5 分钟，资料切换、进入演示、正常退出和关闭开关会尝试写回。存储上限 16 MiB，损坏文件保持只读。
- 覆盖测试见 `LocalQuotaHistoryTests`、`DemoTrendTests`、`QuotaAnalysisLayoutTests`。

## 6. Widget

1. 仅启用且允许进入 Widget 的账号参与；`hidden` 排除，已退订默认排除但 `pinned` 可保留。主程序先对全部候选按紧急度排名，再按 `pinned → normal → low` 层级保留最多 8 个，快照同时记录真实候选总数，「另 N 个」按总数计算。小、中、大尺寸最终显示 1、3、6 个账号。
2. 小尺寸按紧急程度选账号：真实观测距今不足一小时的一层在前，无可信时刻的居中，满一小时的在后；同层按等级、日均需用、更早重置、原顺序。短暂过期时按真实观测时刻冻结排序参考，重读同一旧来源不延长宽限。实时标签仍须新鲜。
3. 中、大尺寸按 `pinned → normal → low` 层级，再按供应商/账号显示顺序排列，不按紧急程度重新穿插供应商。
4. 每账号最多 3 个展示指标，可用点数保留位置，不被三个窗口挤掉；重置卡独立显示，已知 0 保留，不占指标槽。各窗口显示自身重置日期时分，使用 Mac 当前时区；点数不借用窗口重置时间。
5. 百分比条为十格，末格按比例填充；主界面与 Widget 统一采用 ≥50% 绿色、20% 至不足 50% 橙色、不足 20% 红色，旧数据灰色、数值加 `~`，时间行显示统一“上次 HH:mm / 上次 M/d HH:mm”。0% 为空条，未知、不限量和点数不画条。
6. 主程序向 App Group 写最小快照，扩展不读凭据、不联网、不执行 SSH。快照上限 128 KiB，解码最多 30 个账号；时效截止取读取/来源/API 指标观测时间加 120 秒及可见窗口重置的最早边界。可选 `valueObservedAt` 保存最早真实观测时刻；旧 App Group 快照缺少它时回退既有 `observedAt`，schemaVersion 保持 1，不改变持久化读数。时间线处理时效、紧急度、排序宽限和重置卡到期；常规下次读快照请求为 15 分钟，实际由 WidgetKit 调度，采集新数据需要主程序运行。

7. 紧急度决定哪些账号能进入快照。中、大号组件同权重账号沿用原来的优先顺序。排序宽限也纳入最早 API 指标时间。旧值观测时间修正或任一账号有效期缩短时，即使数值未变也更新快照。

实现见 `WidgetSnapshotProjection.swift`、`WidgetSnapshotPublisher.swift`、`Shared/WidgetSnapshot.swift`、`Shared/WidgetQuotaProgress.swift`、`WidgetExtension/TokenBarWidget.swift`、`WidgetExtension/TokenBarWidgetView.swift`。

## 7. 重置日历与历史

月历、未来清单和历史事项中显示 Grok Build 全名，保留账号序号，菜单栏仍使用紧凑前缀 Grok。Grok Bot 独立显示。

「未来清单」按当前日历时区分组，按实际重置时刻升序跨月排列，继承 Coding 和 5 小时过滤。清单只含未来事件，切回月历仍沿用月历自己的隐藏过期偏好。过期读数仅提供带 ~ 的历史重置时间，不给出实时倒计时。

1. 日历仅列来源实际观测到的绝对重置时刻，所选时区决定日期和时分，不预测下一周期。未来旧数据在重置时间前加 `~` 并置灰，详情/悬停显示真实“上次”观测时间；旧日历历史没有观测时间时不编造时间。已到达日期置灰为“已过期”，不因过去日期加 `~`，也不显示 stale 时间行；灰色由过去日期语义驱动，保留“已过期”文字与未来 `~` 明确区分；缺少日期的账号/窗口独立计数。Reserve、点数、重置卡到期不生成额度重置事项；`calendarEligible=false`，或未声明 `calendarEligible` 的 API 账号也不生成事项。
2. 月历采用 Gregorian、周一开头的 42 格，按日历加天/月以跨越夏令时；支持切月、回今天和时区选择。同一天事项全部列出，日历页加宽，返回账号页恢复紧凑宽度。
   日历菜单提供“5 小时重置”和“隐藏已过期”：默认显示 5 小时、保留已过期，状态按当前资料保存在本机。两个开关共同筛选月历、当日列表和计数；隐藏已过期使用 `resetsAt > now`，不受显示时区影响。5 小时按有效起止时间声明的周期优先识别，其次按准确 ID 或完整的 5 小时标签识别；未分类窗口保留，不从服务商或模糊名称推测。新历史记录保留可选起始时间，旧记录缺失时只按明确标签识别；日历筛选不影响额度分析中的重置标记。
3. 已到达的观测日期归档，刷新失败、进入新周期或重启不删除过去记录。未来计划在到达前被更正，或新的有效读数不再报告该窗口时移除旧计划；不凭周期生成未观测日期。
4. 来源、已核实身份、邮箱摘要或 `resetHistoryIdentity` 不匹配时，旧记录留在持久化 quarantine 中但不进日历；移除账号清理对应历史。历史独立存于 `reset-calendar-history.json`，上限 16 MiB，不自动按时间清除。
5. JSON 的 `resetHistory` 仅导入有效且已到达的日期，`resetHistoryIdentity` 为可选随机 UUID，供实际账号变更时隔离历史。历史不改变当前余额、时效、菜单、Widget 或提醒；演示模式不读写真实历史。

实现：`ResetCalendar.swift`、`ResetCalendarHistory.swift`、`ResetCalendarView.swift`、`Providers/SnapshotProvider.swift`。

## 8. NoticeCenter 与提醒

收件箱按所选日历时区分日，支持余量不足、新周期、重置卡、需登录四类筛选。展示过滤不改变提醒投递开关或回执。设置页和收件箱通过同一编辑器校验低余额阈值与重置卡到期提醒时间。

1. `NoticeCenter` 统一投递五类菜单栏提示：`useBeforeReset`（余量可用且临近重置）、`lowBalance`、`newCycle`、`resetCardExpiry`、`needsLogin`。本机提醒收件记录与是否弹出提示分别处理，不用系统通知中心或外部消息。
2. 总开关和各类别开关共同控制投递。全新偏好默认总开关及 `useBeforeReset` 开启，其他四类关闭；旧偏好迁移沿用原临期提醒/被动提示设置。所有类别遵守静默时段，默认 22:00–08:00，使用所选日历时区（local 为系统时区）；首尾相同表示不静默。
3. 临期余量提示要求新鲜读数、真实周期至少一天、已过至少 `min(一天, 周期/4)`。设置可选重置前 1、2、6、12、24 小时提醒，剩余至少 10%–80%（步长 10%）；时间与余量均包含阈值边界（包括剩余正好 10%），使用绝对时间差，不受日历时区或夏令时影响。默认及旧设置迁移保持 24 小时、20%，保留原开关和静默时段；账号卡片的“即将重置”标签使用相同阈值。未达到临期阈值时，实际消耗比匀速应消耗少超过 10 个百分点才显示“使用偏慢”；这项消耗速度条件不限制临期余量提示。修改阈值不重置同一周期的投递回执。浮层约 6 秒，遵守系统减少动态效果设置，不抢焦点。
4. 其他四类仅投递最近 60 秒生成且仍可操作的事件；低余额默认阈值 20%/10%，新周期须确认，重置卡默认提前 24 小时进入提醒范围。启动已有观察不作为新事件重放。
5. 去重回执统一在 `notice-receipts.json`，键为账号/窗口/周期/类别的摘要；仅原子写入成功才交付提示。回执保留至周期或当前时刻的较晚者再加 45 天，上限 4096 条/1 MiB。停用不清除有效回执；读取失败不投递。迁移旧临期偏好/回执与 insight 已提醒记录，避免重复提示。
6. 统一提醒偏好属于可选 God 开关同步；收件筛选、关注等仍为本机偏好，兼容旧云端提醒键。

7. 新周期须由真实观测越过上一个重置时刻来确认。弹出低余额或新周期提醒前，重新检查窗口、周期和百分比。低余额和新周期检查每个账号最多 64 个可见窗口。观察记录上限 2048 条，先为有读数的启用账号预留登录状态。去重记录上限 4096 条，额度不足时保留已有回执，提示部分提醒可能延后，避免每轮重复生成相同提醒。账号配置缺失或读取不完整时，不把账号缺项当作主动删除来清空提醒历史。

实现见 `Store/NoticeCenter.swift`、`QuotaInsights.swift`、`Store/StoreInsights.swift`、`ExpiryNoticeController.swift`、`Store/StoreCloudSync.swift`。

## 9. 账号、来源订阅与启停

1. 新接入验证成功后保留配置，每账号独立 UUID；解码旧配置时缺失 `enabled` 默认为启用。停用保留配置、读数、重置/insight 历史及菜单选择，从账号总览、菜单、日历、分析与 Widget 投影隐藏，并停止该账号采集和提醒；设置保留恢复入口。
2. 共享来源只要仍开启自动发现或有可采集的启用子账号，仍可能读整份目录；停用子账号不会更新其读数或来源元数据。关闭自动发现仍刷新启用的已有账号。恢复账号先尝试其 OAuth 恢复记录，再刷新；不伪造新的观测时间。
3. 本地/HTTPS/SSH 多账号来源每轮发现新增账号，沿用已有 UUID、菜单选择与历史。旧手动连接不在升级时自动扩大订阅范围。目录缺项或整轮失败不删除已有账号；移除自动发现账号记录排除 ID，用户可恢复；断开来源清理其账号及专用 Bearer。
4. 目录支持 `accounts` 和可选 `additionalAccounts`，合计最多 1000 个唯一稳定 ID、2 MiB，每账号最多 64 窗口。单行余额错误不阻止正常行更新；无效目录/重复 ID 拒绝整轮目录更新。空槽位与没有独立额度的占位项不自动发现，已接入账号临时失效仍保留。
5. HTTPS 仅访问指定端点，不允许用户信息、查询参数、片段或重定向；Bearer 存 Keychain。SSH 使用已有别名、严格主机校验和非交互模式，只读指定绝对路径；可选 `sudo -n` 要求事先授权，不修改远端权限。读取最多 20 秒、2 MiB，同来源 5 秒内共享结果。

6. ⌘1、⌘2、⌘3 分别打开账号、日历、分析。账号卡片按内容宽度自适应 1 至 3 列，服务商可收起，搜索和切换筛选自动展开。当分析页打开时，即使刷新短暂移除原窗口，返回后也会尽量恢复原列表位置。⌘F 打开当前窗口的账号搜索。按空白分词，每个词都须匹配显示邮箱、服务名、套餐或服务商组名之一，忽略大小写。搜索与 Coding 限制先于「全部、关注、需处理」计数。清除搜索保留筛选。首次接入、全部停用、无可显示的来源账号和账号文件读取失败分别展示。

实现见 `DashboardAccountList.swift`、`DashboardAccountToolbar.swift`、`Store/AccountRegistry.swift`、`Models.swift`、`SnapshotSource.swift`、`Providers/SnapshotProvider.swift`、`Providers/ProviderReaders.swift`。

## 10. 持久化、隔离与旧数据兼容

1. `PersistenceStore` 使用类型化文件描述、读取上限和 schema 校验；目录 0700、文件 0600，不跟随状态文件符号链接，拒绝非普通文件，临时文件加原子 rename 写入。
2. 不可读、损坏、超限或未知 schema 文件在当前 store 生命周期内标为不可写/不可删，原文件原地保留；这不是把文件搬到另一个目录。重建 store 才重新尝试读取。保存前仍检查实际目标；编码字节相同跳过写入。
3. `reading-cache.json` 为 schemaVersion 1 的合并缓存，按 UUID 与来源签名绑定当前读数、菜单历史和记忆邮箱。首次缺失时合并 `readings.json`、`menu-readings.json`、`account-emails.json`；保留三个旧文件供降级。任一旧输入不可读就阻止写入合并缓存，避免提交部分迁移；来源变更使绑定元数据失效。
4. `accounts.json` 不可读时拒绝账号变更和云端导出，不把暂时的空列表解释为删除；重置历史等读取失败也不静默覆盖。独立 `AppIssue` 可同时存在，仪表盘最多显示三个问题，修复一个问题不清除其他问题。
5. 保留既有账号 JSON 格式、UserDefaults 键和旧偏好/回执读取兼容；正常保存的合并读数不重复嵌入独立 resetHistory。

实现：`Persistence/PersistenceStore.swift`、`Persistence/ReadingCache.swift`、`Persistence/AppIssue.swift`、`Store/StorePersistence.swift`。

## 11. God 单 store、资料与同步

1. `GodWorkspace` 在应用生命周期保留同一个 `AppStore`。登录/切换/退出时同步切换私有目录、UserDefaults suite、云钩子、缓存和 NoticeCenter；先完成同步持久化，停旧 timer，再加载目标资料。代次检查拒绝旧刷新或连接完成，Widget 订阅保持同一 store，完成切换后发布新快照。
2. 本机模式与 `GodProfiles/<工作台及账号摘要>/` 相互隔离，保留原目录布局、偏好、菜单选择、账号启停与历史。退出返回原本机模式；云资料缓存留待下次登录，不自动删除工作台历史。
3. God 额度与同步副本直接经内存 `CloudQuotaSource` 目录送入 store，不再写再读 relay 文件。保留 God/同步来源两个稳定 UUID 与旧连接签名。缺少 `cloud-sources.json` 时，通过有界、不跟随符号链接的读取导入旧 `god-quotas.json`、`synced-quotas.json` 和描述配置；成功后用独立云来源设置记录迁移，原文件与旧描述保留。导入不完整不写成功记录。
4. 同步账号资料、最近读数原始时间、到期重置历史、刷新间隔及日历时区。凭据、SSH 主机、文件路径、系统登录项不上云；其他设备仅有同步副本的本地来源显示历史，需当地接入才能采集。授权明确拒绝会隔离 God 当前读数与趋势缓存，成功授权读取后恢复，不删除独立本机来源或历史档案。
5. 开关同步默认开启，包含名称前缀、统一提醒与账号启停。工作、生活和自定义组合、活动 ID、当前菜单选择只存于本机当前资料。旧版的 `s:menuPresets` 和 `s:menuQuotaSelection` 不参与上传、回放、冲突合并和重试。首次登录可将这台 Mac 上原有的本地选择带入新建的机主资料，不跨账号搬移。保留每账号开关及旧版 `enabledAccounts` 兼容机制，保留开关编辑意图、重启后重试与关闭同步时撤销待发开关的规则。
6. 同步按记录提交本机变化，版本冲突合并重试，历史按身份代次去重；仅 `checkedAt` 推进而观测余额与开关未变的读数不触发冗余同步提交。本机 journal 保留已见版本与未提交记录，旧 journal 仍可解码。演示模式退出后保留当前云资料来源，关注/收件筛选等本机选择不随账号同步。

7. 登录资料已有同步日志但账号文件缺失时，目录重建前先移除日志中可能触发隐式删除的本地账号比较基准，保留已排队的显式编辑。跨设备副本保留来源采集时间。工作台拒绝同步格式时保留待提交记录并展示兼容性提示。
8. 命令行演示启动延后资料读取和会话恢复。演示期间禁止真实接入、登录项变更和同步。进入和退出演示重建面板草稿，退出重新加载当前资料，沿用原持久化隔离状态。

9. 「同步账号开关、名称前缀与提醒」还包括低余额阈值和重置卡提前小时数。旧版统一记录缺少这两个字段时保留本机值。关注、界面筛选、已读时间和本机趋势设置不会一起发送。
10. 单次同步最多 200 条，按约 32 KiB 分批，设置优先。相关设置和单条大历史可以超过该目标。服务器若随版本冲突返回有效的最新文档，直接用于下一次合并。只有回读的记录与发送内容相同才确认成功。收到超时、缺项或不完整的回执时保留队列。设置页分开展示同步、额度刷新和登录状态，并显示待提交条数和重试时间。

实现见 `GodWorkspace.swift`、`GodSyncModels.swift`、`Store/StoreProfile.swift`、`Store/StoreCloudSync.swift`、`Cloud/CloudQuotaSource.swift`、`AppStore.swift`。

## 12. OAuth credential refresh safety (B2)

1. TokenBar refreshes Claude/Codex OAuth credentials itself only after actual access-token expiry or a usage HTTP 401. Unknown expiry does not trigger a speculative exchange. A newer official-client access token satisfies a rejected usage request without another exchange.

2. Before exchanging a rotating refresh token, TokenBar proves write-back: files undergo a real atomic replacement with identical bytes; Keychain items undergo a checked no-op update. File replacement requires a writable parent directory, regular non-symlink destination, current ownership, and preservation of owner, group, mode, ACL and extended attributes using descriptor-based `fcopyfile(COPYFILE_STAT | COPYFILE_ACL | COPYFILE_XATTR)`. It verifies bytes/owner/group/mode/ACL before and after rename. Failure declines refresh with `awaitingClientRefresh`.

3. TokenBar first saves and reads back a prepared recovery journal in its own non-interactive, device-local Keychain service `wang.robby.tokenbar.oauth-recovery`. The account is `SHA256(canonical credential location):provider`. Once the endpoint returns, the journal retains the complete new credential blob and raw response before official-client write-back. Successful write-back deletes the journal. Failed writes, reads, metadata preservation or cleanup leave it available for later refreshes and the startup recovery pass; usable recovered access tokens serve usage reads meanwhile. Pending journals always suppress another exchange, even on 401. Malformed returned credentials are retained but never installed over the official credential. Definitive authentication rejection attempts to clear the prepared journal; cleanup failure leaves it pending and suppresses another exchange. Uncertain transport failure leaves it blocked pending official-client refresh.

4. Recovery re-reads the official credential. A refresh token different from both the old and returned tokens wins, regardless of journal-cleanup failure. Metadata-only official edits are merged without discarding the returned grant. Single-flight refreshes use canonical location plus provider/section; a separate location queue serializes writers, and each section re-evaluates after a peer's write. Startup only retries journals and never invokes a token endpoint. `AppStore` starts this pass only with normal application timers, keeping isolated test stores free of real Keychain operations.

5. Startup recovery only processes Claude/Codex credential locations owned by currently enabled accounts. Disabled accounts' recovery records remain untouched; explicitly removing the last account referencing a credential location deletes its recovery record. Local or remote re-enabling retries recovery for the affected location before quota refresh.

6. Residual races remain: the official clients expose no shared compare-and-swap, so an official write can still occur between the final file inode/mtime/bytes or Keychain-data comparison and replacement. The repository/docs establish no Claude lockfile contract, so TokenBar invents none. Preflight and the durable journal reduce loss but cannot guarantee persistence if Keychain becomes unavailable after the endpoint returns. TokenBar retains that response in memory and retries saving on subsequent reads; if the process is lost before a successful save, the durable prepared journal blocks another exchange and waits for the official client. Likewise a response lost in transit cannot be reconstructed. Recovery never logs tokens, payloads, account emails or credential paths.

## 13. Account and identity compatibility (B2)

1. Persisted accounts decode leniently. Connection validation runs when used: one malformed path cannot empty the account list. Invalid entries remain removable and display `invalidConfiguration` with `连接配置无效，请重新接入或移除。`.

2. OAuth/snapshot identity keys explicitly distinguish `verified` account identifiers from `locationFallback` identifiers. Legacy unprefixed hashes are ambiguous and are never migrated across an identity mismatch. Reset-calendar history from a mismatched identity or source is retained in persisted quarantine entries and excluded from calendar results; new account history starts separately. Existing history without quarantine decodes unchanged. Sync history epochs hash the complete namespaced identity so legacy ambiguous hashes cannot regain compatibility through sync. Shared Grok CLI default logins use `grok:default-login` across executable paths; the current ACP billing schema supplies no established stable account identifier.
