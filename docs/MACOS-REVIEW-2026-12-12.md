# TokenBar macOS 迭代记录 · 2026-12-12

审查基线为 `codex/tokenbar-macos` 的 `5893fcc`。按问题最先出现的环节划分，每项只记一次。优先级依次考虑数据丢失、错误判断和操作成本。以下均指客户端源码与本地合成测试，实际部署另行验证。

## 本轮修改

| 环节 | 修复前的触发条件和影响 | 当前行为与回归入口 |
| --- | --- | --- |
| 1. 资料与接入 | 演示复用了真实资料的初始化、筛选和刷新设置。启动时已有机会读取账号和恢复凭据，退出后选项也可能残留。 | [AppStore](../Sources/TokenBar/AppStore.swift) 将命令行演示提前到资料读取之前，退出才恢复。演示期间禁止接入、登录项变更和同步。覆盖 [AppStoreTests](../Tests/TokenBarTests/AppStoreTests.swift) 和 [GodSyncTests](../Tests/TokenBarTests/GodSyncTests.swift)。 |
| 2. 采集调度 | 打开面板绕过临时退避。系统、屏幕和会话共用一个开关，只恢复其中一项就能发起请求。实际无请求的轮次也会更新页脚。 | [RefreshScheduler](../Sources/TokenBar/Store/RefreshScheduler.swift) 统一面板与独立窗口的按需检查，三种暂停条件分别解除，工作台定时同步复用同一状态。覆盖 [休眠、过期任务与退避](../Tests/TokenBarTests/RefreshPolicyRegressionTests.swift)。 |
| 3. 读数与菜单缓存 | 源数据先报 0%，后来读到更早采集的 90%，原实现用后一次请求时间选中 90%。正余量可能四舍五入成 0%，不限量窗口缺少固定入口。 | [菜单缓存](../Sources/TokenBar/MenuReadingCache.swift) 与 [展示](../Sources/TokenBar/Store/MenuBarPresenter.swift) 按可信观测排序，区分 `0%`、`<1%`、`∞`、`—`，过期保留 `~`。覆盖 [MenuRetentionTests](../Tests/TokenBarTests/MenuRetentionTests.swift)。 |
| 4. 账号操作 | 多账号只能跳服务商。全部停用、接入来源暂无账号和首次使用走同一空页面。自动选择变化还可能提示覆盖组合。 | [搜索和组合工具栏](../Sources/TokenBar/DashboardAccountToolbar.swift) 单独管理窗口草稿，[列表](../Sources/TokenBar/DashboardAccountList.swift) 共用卡片标签，搜索、筛选、服务商计数一致。停用可恢复，显式空选择可保存。覆盖 [原生窗口测试](../Tests/TokenBarTests/DashboardLayoutTests.swift) 和 [组合测试](../Tests/TokenBarTests/MenuPresetsTests.swift)。 |
| 5. 周期与提醒 | 重置前样本能提前确认新周期。投递前窗口改成不限量仍会弹出旧提示。125 个账号各 16 窗口能超出观察记录上限，账号文件异常时可能清空历史。 | [QuotaInsights](../Sources/TokenBar/QuotaInsights.swift) 复核来源时刻和窗口语义，为登录状态留位。[StoreInsights](../Sources/TokenBar/Store/StoreInsights.swift) 保留异常资料的历史，临时保存失败后重试。覆盖 [NoticeRegressionTests](../Tests/TokenBarTests/NoticeRegressionTests.swift)。 |
| 6. 桌面组件 | 数值相同会漏掉旧观测修正和单个账号提前过期。紧急度改变还会打乱中大组件同权重账号顺序。 | [快照发布](../Sources/TokenBar/WidgetSnapshotPublisher.swift) 逐账号比较有效期，[投影](../Sources/TokenBar/WidgetSnapshotProjection.swift) 分开处理入选和排列。排序宽限计入 API 观测。覆盖 [WidgetRegressionTests](../Tests/TokenBarTests/WidgetRegressionTests.swift)。 |
| 7. 跨设备同步 | 有日志但缺少账号文件时，首次刷新可重建文件，旧本地账号随即被推断为主动删除。副本把读取时间当成采集时间。格式拒绝被报为连接失败。 | [GodWorkspace](../Sources/TokenBar/GodWorkspace.swift) 在目录重建前保护本地账号基准。[同步日志](../Sources/TokenBar/GodSyncModels.swift) 保留显式编辑与来源时间。明确的格式拒绝保留队列并提示兼容性。覆盖 [模拟重启、主动删除与重试](../Tests/TokenBarTests/GodSyncTests.swift)。 |

## 待处理项与验收条件

后续 0.7.0 开发版已完成 Codex 和 Claude 的可选本机采样，并改用已挂载的分析视图做回归测试。0.7.1 补齐了 64 窗口提醒覆盖、跨设备提醒规则、同步回执校验及冲突合并。以下表格保留 0.6.4 审查时的判断。新行为见 [规格](SPEC.md#本机趋势记录)。

| 优先级 | 缺口及证据 | 验收条件 |
| --- | --- | --- |
| 高 | 工作台兼容性。模拟客户端导出的记录交给服务端仓库的 `validateRecord`，校验器拒绝 `s:menuPresets`、`s:menuBarNoticePreferences` 和包含 `enabled` 的账号记录。身份键的来源标记也与旧版纯摘要格式不同。线上部署版本未知。 | 用工作台实际版本跑一次合成往返测试，覆盖账号启停、组合、提醒和身份代次，整批写入后再读内容一致。保留拒绝时的待提交数据。不要用丢弃字段的方式换取成功。 |
| 中 | 账号较多时的提醒覆盖。输入允许每账号 64 个窗口，低余额和新周期只检查前 16 个可见窗口。观察历史总量仍有 2,048 条上限。 | 合成第 17 和第 64 个窗口跨阈值，验证覆盖规则和事件去重，测量 1,000 账号下主线程耗时和存储体积后决定扩容方案。 |
| 中 | 持久化开销。30 个直连账号、每账号 512 点、每 10 秒推进观测时间的前台模型，每小时整份读数缓存写入 360 次，与组件合计约 359 MB 逻辑载荷。该模型不能代表实际磁盘写入或耗电。 | 对比相同输入下的写入字节数。优先把长历史与短读数分开编码，覆盖旧缓存迁移、中途退出和恢复，不能延长时效或丢失最近的已验证读数。 |
| 中 | 直接接入账号的历史依赖来源是否提供趋势。缺少历史时只能显示未提供。 | 在本机选择性记录观测，按账号身份、窗口语义及周期分开。缺口和重置保持断线，提供保留期限和清除入口，数据不足时不做耗尽预测。 |
| 低 | 分析视图的两个千账号测试直接访问未挂载的 SwiftUI `body`，基线及本轮均出现 `@State` 警告。 | 将纯投影耗时和已挂载窗口的交互断言拆开，保留每次渲染只构建一次投影的检查。 |

## 复验

基线 Swift 用例 772 项，其中默认跳过 16 项。新增 28 项后，启用两组性能测试开关，全量 800 项通过，零跳过。另有 15 项打包与构建脚本测试通过。主程序与扩展的双架构、签名、共享目录标识和服务商目录均已比对。

这次本机 Debug 合成测量共 21 轮。30 账号的列表模型构建耗时中位数为 0.662 ms，小组件快照投影为 4.416 ms。30 账号各 512 个历史点、数据完全不变时，刷新中位数为 29.240 ms，计量范围内写入为零。以上数字不代表实际联网延迟。

```sh
TOKENBAR_PERF=1 TOKENBAR_HISTORY_PERF=1 swift test
python3 -B -m unittest discover -s scripts/tests
TOKENBAR_DASHBOARD_PREVIEW_DIR="$PWD/dist/preview" swift test --filter 'testSearchFieldFilters|testAccountCanBeDisabledFromDetails'
TOKENBAR_SIGN_IDENTITY='Apple Development' TOKENBAR_VERSION=0.6.4 TOKENBAR_BUILD_NUMBER=37 scripts/build-app.sh --universal --with-widget
```

窗口测试只使用合成数据。开发包需使用本机的 Apple Development 签名。日常账号接入、真实系统睡眠、WidgetKit 实际投递与分发公证仍需要独立验收。
