# 26-12-10【TokenBar】第七轮提醒缺值与小组件写入诊断

- 范围：仅侦察报告第 1、2 项；分支 iter/tb7-20261210。只写本 worktree；不提交、不推送、不联网调用线上接口、不修改版本或 ReleaseNotes，不触碰排除文件。
- 约定：已读根目录 README；本 checkout 根目录无 AGENTS.md / CLAUDE.md，遵循会话提供的 AGENTS.md。外部知识库不在允许写入范围内，任务记录留在本文件。
- 第 1 项属实：Store/StoreInsights.swift 的共享 message formatter 原为 String(threshold ?? 0)；QuotaInsightPreferences.normalized 仅接受 1–99；既有 NoticeCenter 测试也把缺值的预期写为 0%。
- 第 2 项属实：WidgetSnapshotPublisher 将写入抛错压为 succeeded=false 后提前返回；Diagnostics 原仅包含 widgetReloads、widgetDeferred 和 widgetMaxDelay，无写入失败计数。

## 修复前回归

- 先仅修改测试，保持生产源代码不变。默认 swift test 在 SwiftPM sandbox-exec 阶段返回 Operation not permitted，未执行测试；改用 --disable-sandbox，并将 Swift/Clang/SwiftPM 缓存指向 /tmp。
- 新增诊断测试的局部 report 函数最初缺少 @MainActor，编译报错；补上隔离标注后重新运行，不把编译错误当红测。
- 实际红测命令：CLANG_MODULE_CACHE_PATH=/tmp/tokenbar-tb7-clang-cache SWIFTPM_MODULECACHE_OVERRIDE=/tmp/tokenbar-tb7-swift-cache swift test --disable-sandbox --cache-path /tmp/tokenbar-tb7-package-cache --filter 'NoticeCenterTests.testSharedInsightFormatterHandlesAllKindsAndMissingValues|DiagnosticsTests.testFailedWidgetWritesAccumulateInReportWithoutReloadingAndRecoverOnRetry'
- 结果：2 tests，9 failures，0 unexpected；2026-12-10 15:47:28 +0800。文案测试 6 个断言失败，证明缺阈值仍显示低于 0%；诊断测试 3 个断言失败，证明连续两次失败与成功重试后都无 write_failures 字段。日志 /tmp/tokenbar-tb7-red.log。

## 实现与边界

- 第 1 项：仅把缺阈值文案改成 —，不改提醒判断、阈值校验或持久化。测试同时验证缺值与 10/20 正常阈值、零余量和所有其他事件类型的文案。
- 第 2 项：现有 NSLock 保护的 Diagnostics 增加 widgetWriteFailures；脱敏报告的 widget 行增加 write_failures。仅进程内存计数，不保存异常文本、不新增 UI 或持久化。
- 新增测试通过既有 write 闭包注入连续两次带合成私有标识的异常，检查计数逐次增加、报告包含相同计数、无异常标识、失败不 reload/deferral，随后成功重试只 reload 一次且同一成功快照可去重。
- 首次绿测：NoticeCenterTests、QuotaInsightsTests、DiagnosticsTests、WidgetPublisherCadenceTests、CampaignWidgetBugTests，61 tests，0 failures，30.974 秒。日志 /tmp/tokenbar-tb7-focused.log。
- 随后审查将失败计数直接放在写入 catch 中，避免 publisher 在写盘后释放时丢失已发生的失败；其余成功/失败分支保持原状。下一步对最终实现运行全量测试。

## 最终验证与交接

- 状态：已完成两项实现与回归验证，改动留在工作区。
- 最终命令：CLANG_MODULE_CACHE_PATH=/tmp/tokenbar-tb7-clang-cache SWIFTPM_MODULECACHE_OVERRIDE=/tmp/tokenbar-tb7-swift-cache swift test --disable-sandbox --cache-path /tmp/tokenbar-tb7-package-cache
- 最终结果：exit 0；662 tests，11 tests skipped，0 failures，101.531 秒。11 项跳过均为既有 opt-in PerformanceBaselineTests，本轮未开启性能基准。最终 catch 计数实现已包含于本次全量测试。日志 /tmp/tokenbar-tb7-full.log。
- git diff --check 已通过；最终审查只有本轮 3 个生产文件、2 个测试文件与本记录，没有排除文件、版本、ReleaseNotes、凭据、构建产物或日志进入交付。
- 未实测：真实 App Group 写盘故障、签名 App 或桌面 Widget UI；写盘故障通过已有 write 闭包注入合成异常验证。没有调用线上接口、操作 App 沙盒域或发版。
- Conductor commit 1: Show an unknown threshold for incomplete low-quota notices.
- Conductor commit 2: Count widget snapshot write failures in the existing diagnostic report.
- Conductor: Keep commits local to the intended integration workflow; no commit or push was performed here. Include this work note with the chosen handoff commit.
