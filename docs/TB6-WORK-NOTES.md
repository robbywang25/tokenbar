# 26-12-10【TokenBar】第六轮分析投影与 God 日志加载

- 范围：仅侦察报告第 3、4 项；在 iter/tb6-20261210 工作区交付，不提交、不推送、不改版本和 ReleaseNotes。
- 已读 README；根目录无 AGENTS.md / CLAUDE.md；遵循会话给定规则。外部知识库不在本轮允许写入范围内，任务记录保留于本文件。
- 第 3 项已核实：QuotaAnalysisView 的 rows、selected、comparisonCandidates、comparison 与 windowPicker 反复构造行；plot 另取 calendarModel。使用本次 body 的只读投影，不建立跨更新缓存。
- 第 4 项已核实：GodWorkspace 为 @MainActor，activate 同步执行 resourceValues、Data(contentsOf:)、JSONDecoder.decode 与 remote.validate，最大文件 64 MiB。将完整加载步骤移至后台，恢复前校验 epoch。
- 测试顺序：先补测试，保留同步行为取得运行期失败，再修复并验证；仅使用临时目录、合成账号与拦截的测试 HTTP，不调用线上服务。
- 状态：进行中。第 3 项由独立 worker 负责分析文件和布局测试；主会话负责 God 与本记录。

## 红测证据

- 第 3 项：在保持原有计算属性行为、仅加入构造观察点后运行千账号 × 3 窗口回归。一次 body 构造 rows 26 次（移除所选读数后为 15 次），期望 1 次而失败。修复前 XCTest measure 10 轮均值 1.483 秒、RSD 2.959%；日志 /tmp/tokenbar-tb6-analysis-red.log。
- 第 4 项：提取文件加载接口后仍保持同步调用，运行 `swift test --disable-sandbox --filter GodSyncTests.testJournalLoadingRunsOffMainAndAllowsMainActorWork`。测试实际运行失败，2 个断言分别证明仍在主线程、加载期间 main actor 探针等待超时；日志 /tmp/tokenbar-tb6-god-red.log。

## 实现边界

- 第 4 项：GodSyncJournalLoader 封装文件类型/符号链接/64 MiB 校验、读取、解码、remote.validate；返回 Sendable 值快照。GodWorkspace 用 detached task 调用，恢复前检查取消、epoch、当前用户及会话；等待期间暂停旧定时器与编辑同步，并阻止开关写入旧档案。错误仍保留原日志，暂停日志写入。
- 第 4 项测试覆盖正常/不存在/损坏/非法 schema/超限/目录/符号链接、损坏档案激活与保留原文件、main actor 响应、加载中退出、旧结果晚于新账号返回。首轮绿测夹具出现 URL 尾斜杠比较和资源大小缓存断言问题，修正测试后重跑。

## 验证进展

- 第 4 项：`swift test --disable-sandbox --skip-build --filter GodSyncTests`（TTY）实际完成：26 tests，0 failures，12.285 秒。独立旧档案竞态测试也通过（0.092 秒）。
- 第 3 项：千账号 body 构造次数、选择/对比/事件标记的单项回归已通过；独立 measure 修复后均值 0.094 秒，对照修复前 1.483 秒约减少 93.7%。此数只代表 body 构造，不代表完整绘制或真实用户体验。完整布局组连跑出现未定位停滞，正在排查，不将该轮记为通过。
- `swift build --disable-sandbox` 已通过（0.42 秒）；`git diff --check` 已通过。
- 运行环境：SwiftPM 用户级配置/安全/缓存目录不可写会产生警告，不影响本轮已完成构建；未修改这些目录或系统设置。

- 第 3 项完整布局组已在主构建目录 TTY 重跑通过：`swift test --disable-sandbox --filter QuotaAnalysisLayoutTests`，5 tests，0 failures，8.588 秒；阶段诊断确认全部执行至末尾，之前停滞未在本次复现。最新 measure 均值 0.091 秒、RSD 5.132%，相对红测 1.483 秒约减少 93.9%。临时阶段标记将在最终验证前移除。
- 大数据直接评估 body 的测试会产生 SwiftUI “State outside installed View” 提示：此处刻意测量初始选择下的 body 值构造；动态状态交互和完整绘制耗时未由该 measure 覆盖。原有真实 NSHostingView 宽窄布局回归已同时通过。

## 报告准确性与交接

- 第 3 项的重复行构造属实；原 calendarModel 在图表路径本来就只构造一次，并非多次。新快照统一重用已经排序的启用账号与身份标签来构造事件，并向图表传递同一份事件；没有增加跨 body 的缓存。
- 内部测试接点：QuotaAnalysisView 的 projectionDidBuild 默认 nil；GodWorkspace 的 journalLoader 为同步、Sendable 的窄函数，由 detached task 调用。生产调用方无需传参。
- 未实测：真实 God 登录/账号切换、真实千账号 UI 完整绘制、签名 App/设备/发布。所有新增数据均为合成，HTTP 使用既有 URLProtocol 测试后端。
- 建议 conductor 按功能拆分提交：`Build quota analysis rows and calendar events once per render`；`Load God sync journals off the main actor and reject stale profile results`。本轮遵守不 commit/push 约定，commit 留空。

- 最终串行 `swift test --disable-sandbox` 已尝试，既有 Diagnostics 延迟刷新测试通过（30.050 秒）后停在 EmailIdentityTests 的 testEmailRemainsIdentifiableDuringFailureWithoutMakingQuotaFresh；无断言输出，主会话主动中断。对自己启动的 xctest PID 95693 采样被沙箱拒绝，未提权或改系统设置。该既有用例单独重跑通过：1 test，0 failures，0.119 秒。继续使用 `swift test --disable-sandbox --parallel --num-workers 2` 隔离测试进程进行全量验证，不修改既有用例或排除文件。

## 最终状态：实现完成，整体验证阻塞（partial）

- 第 3、4 项的运行期红测均已确认，修复后分别通过 5 项与 26 项过滤测试。第 3 项独立 scratch 再次整组通过（5 tests，0 failures，8.560 秒；measure 0.091 秒，RSD 1.973%）。主会话也独立通过对应布局组。临时 PHASE 诊断已全部移除。
- 全量串行与 SwiftPM 两进程方案均未完成，均主动中断，不计为通过；两进程方案在构建通过后长期不返回用例进度。
- 备用 `/tmp/tokenbar-tb6-run-suites.py` 按源码中的 69 个 XCTest 类逐组启动独立 xctest，给自己启动的子进程设置 120 秒超时：前 8 类共 85 个测试通过、0 断言失败；第 9 类 CloudQuotaSourceTests 超时，脚本退出 1。摘要 `/tmp/tokenbar-tb6-suite-results.json`；未把未执行的其余测试记作通过。该脚本仅在 /tmp，不属于源码交付。
- 默认串行停滞处的既有 EmailIdentity 单项在随后单跑通过；无法据此确定全量停滞原因，也没有修改任何排除文件或无关测试。测试进程采样权限被沙箱拒绝。
- 已通过的 `swift build --disable-sandbox` 与 `git diff --check` 仍有效；末次额外构建复核等待后中断，未产生新的通过凭据。该额外尝试前后没有产品源代码变动。
- 仅按 PID 清理自己启动的已知进程时，系统返回进程已不存在；未按名字终止任何进程。所有本轮测试命令均已结束或中断。
- 未识别的 xctest help 参数曾自动回显进程环境，该输出没有写入仓库、工作记录或测试摘要；后续备用脚本只保留测试结果证据，避免保存任意诊断输出。
- Conductor: Run the complete test suite in the normal integration environment and investigate the runner stalls before integration. Keep the two feature commits separate using the suggested imperative messages above.
