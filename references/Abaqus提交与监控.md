# Windows Abaqus 提交与监控

用于本地安装的 Abaqus/Standard 与 Abaqus/Explicit。AI 整理参数、检查、归档与跟踪，用户决定工程和计算资源取舍。远程调度、集群、特殊导入、加密输入或其他求解器要使用对应环境的接口。先核对项目中已经验证的作业入口，保留有效封装与串行操作约定。

## 1　先估计算需求，再匹配执行机

### 先看问题和证据

1. 识别本次目标、允许的计算范围与预算。记录求解器版本、分析类型、有效自由度、单元阶次、非对称性、接触和约束、矩阵求解方式、预计增量或模态数、输出变量与帧数、重启动频率。Standard 直接法关注矩阵填充、重复分解和临时读写。显式动力学关注控制稳定时间步的局部单元、物理时长、接触搜索与输出量。
2. **可靠同类实测优先。** 从同类任务的回执、终态与[历史成本](批量比较与成本估算.md)取可比区间，列出版本、规模、算法、工况、目标、执行机和实际并行差异。优先用同一输入或影响可解释的近似版本。只完成部分目标的成本可作下界，不能当满载样本。已有同源有效检查表可直接看，无需重跑。
3. 若缺少可靠实测，先用模型规模、输出计划和求解过程粗估。用户已确认**包含实际执行的整体方案**后，AI 可在预算和项目权限内自行决定是否做单独 Data Check，无需再次询问。适合用它澄清 Standard 内存与临时盘风险、输入处理或连接问题。理由、预计代价与取舍记入本轮。已有充分证据、检查不能消除关键不确定性或成本不合算时跳过。只草拟方案、咨询、仅提交一次、明确禁止检查等限制优先，不附加原生操作。只要求 Data Check 时到检查结果为止。
4. 先列计算需求、来源、上下限和未知项，再读执行机。检查的时间、空间和许可也计入累计预算。执行授权覆盖范围内由 AI 选择和复核具体设置。相关原生操作一次只做一项，前项确实结束后再进入下一项。

### 再查硬件与实际余量

1. 从交接、当前作业索引和[原始回执](作业记录与成功台账.md)定位作业，核对原生进程、实际目录和日志。分清查进度、已在运行、上次停止、首次提交。没有启动证据时先查清，不重复提交。
2. 检查启动器绝对路径、版本、可用许可证、编译链、执行位置、进程和外部依赖。已有可信版本记录可复用。许可服务进程存在不能单独证明有足够令牌。不要为了读取资源自动启动 CAE 或 Data Check。
3. PowerShell 中将 `$scripts` 设为本技能的 `scripts` 绝对目录。执行 `. (Join-Path $scripts 'Abaqus.Common.ps1')` 后用 `Get-FeaResourceSnapshot` 读取物理核心、逻辑处理器、负载、内存、显示适配器和可能的原生进程。负载变化时重复采样。适配器或进程名只能供排查，另核版本、项目进程、其他会话及调度器。
4. 按[历史成本估算](批量比较与成本估算.md)明确可比样本、耗时范围、工作目录预计新增量、临时目录预计峰值和各卷余量。磁盘按 GiB 计，1 GiB = 2³⁰ 字节。输出增长与临时文件同卷时相加，余量只计一次。不同盘符可能映射同卷，挂载点、配额与共享存储需另验。估计未知时不要承诺一定够用。
5. **默认中档**。从能容纳需求、有合理余量并满足工期的配置中，选有实际加速收益、仍能兼顾交互和其他工作的组合。逐项说明决定配置的瓶颈。按[自适应资源分配](自适应资源分配.md)选择核数和内存预算，区分当前可用、预留、输入处理设置与进程采样峰值。

| 资源 | 决定中档的证据与限制 |
|---|---|
| CPU、许可与并行 | 结合可用物理核、其他任务、许可上限、线程安全和同类并行收益。小问题或串行耗时高时少用核，收益趋缓后不继续加核。保留约定的交互资源。只有证据支持时才使用超线程、混合并行或更多核。 |
| 内存 | 以最低需求、减少 I/O 的参考量和可比峰值为依据。为系统波动、其他用户、求解器额外开销留量。内存吃紧且临时盘充足时，可在最低需求以上选较低值并监测 I/O。若最低需求加余量仍超出可用内存，先换时间或已获准的机器。 |
| GPU | 对适用的 Standard 直接求解器查兼容 GPU、驱动、实际空闲设备、显存、许可和可比加速效果。显示卡数量不能表示可用计算设备数。无获益依据时 Standard 默认不启用，Explicit 省略该选项。 |
| 工作盘与 scratch | 计入隔离副本、日志、结果和重启动文件。临时盘按同时占用峰值和速度选择，减少 I/O 的内存估计与配置之差不能直接换算为 scratch 字节数。检查后重新读可用空间。 |
| 时间与成本 | 给墙钟范围、剩余窗口和不确定性，累计前轮、检查、排队、编译和后处理成本。高风险按可信上界核预算，未知时列首次观察点与止损条件。无依据不按核数线性缩放时间。 |

向用户简报本题预计需求、证据、所选中档、可用余量、主要风险与观察点。明确指定的资源和限制优先。若约定内可调整，由 AI 调整后复核。只有预算无法覆盖、工程目标或授权边界会变时，才集中说明影响和需决定的取舍。

## 2　计划与提交分两次调用

以下路径和数值仅演示接口。使用真实参数前核对目标目录、版本、原件保护、物理设置及审批。每轮使用独立工作目录，保留输入相对路径。`-PlanOnly` 只读，不启动求解器、不写文件。发现非法路径、输入不完整或不支持的语法会抛出错误。资源冲突等可返回 `Ready = False`。

```powershell
$submit = Join-Path $scripts 'Submit-Abaqus.ps1'
$watch = Join-Path $scripts 'Watch-Abaqus.ps1'
$job = @{
    InputPath = 'D:\Study\case01\run01\Plate01.inp'
    JobName = 'Plate01'
    Abaqus = 'D:\SIMULIA\Commands\abaqus.bat'
    Solver = 'Standard'
    Cpus = 4
    MemoryMB = 8192
    ParallelMode = 'Threads'
    StandardParallel = 'All'
    Gpus = 0
    Scratch = 'E:\scratch\plate01_r1'
    WorkGiB = 3
    ScratchGiB = 12
    ReserveGiB = 5
    MinimumAvailableMiB = 10240
    MemoryReserveMiB = 2048
    EstimatedWallMinutes = 90
    RemainingBudgetMinutes = 120
}
$plan = & $submit @job -PlanOnly
$plan | ConvertTo-Json -Depth 12
```

检查 `Phase`、`Plan.Files`、`Plan.Arguments`、`Resources`、`Blockers`、`Warnings`。将 `PlanSha256`、确认的范围和 AI 选值依据保存在独立项目记录。`Ready` 只反映自动检查范围，不能代替工程审查或用户授权。未指定名称时将预览返回的 `Job` 固定下来，用户指定的名称照用。

预览和执行是两次脚本调用。同一已确认范围内由 AI 核对并保存指纹，不重复向用户确认。条件变化时根据影响重新评估和复核预览，不直接替换先前指纹。

```powershell
if (-not $plan.Ready) { throw ($plan.Blockers -join ' ') }
$job.JobName = $plan.Job
$reviewed = $plan.PlanSha256
$receipt = & $submit @job -ExpectedPlanSha256 $reviewed
$receipt | ConvertTo-Json -Depth 8
```

正式算在主输入旁运行，以保留引用关系。默认以隐藏的交互启动器记录控制台，观察约 2 秒后返回。回执的 `LauncherPID` 属于启动包装进程。首次响应可能只说明已启动，继续查原生证据。旧项目已经在外层完成核对并明确传递 `InputPath、JobName、Cpus、MemoryMB、Abaqus` 五项时保留直接调用兼容入口，标记 `ComparedToReview=False`。该路径只核对本次调用中的变动。新流程使用两阶段入口，旧封装迁移前先在独立副本验证。

### 内存与预算参数

- Abaqus 的 `memory="… mb"` 中 1 mb 等于 1 MiB。`MemoryMB` 为输入处理及 Standard 分析的设置上限，不保证进程总占用或 Explicit 分析阶段峰值。`MinimumAvailableMiB` 是启动前可用内存下限。新流程另要求当时可用量覆盖 `MemoryMB + MemoryReserveMiB`，后者是预留量，按本题填。旧五参数调用也检查可用量与默认中档上限。新版计划指纹包含资源档位，旧预览重新生成后再核对。
- Standard 正式算可传 `-EstimatedMinimumMB` 和 `-EstimatedMinimizeIoMB`。低于前者会拦截，低于后者会提示评估临时盘和工期。缺少可靠数字时省略并说明风险。`-EstimatedWallMinutes` 给本轮预算核对采用的墙钟分钟数，`-RemainingBudgetMinutes` 给当前剩余分钟，两者都有时超预算拦截。累计成本由作业记录核算。单次观察不发停止信号，授权的持续保护见下文。

### 可选的隔离 Data Check

此例和正式算共用源输入。两者实际运行时分开，先完成检查、复核结论和正式算资源，再生成正式算预览。独立调整检查自己的内存、磁盘和时间估计。示例数字只为说明接口。

```powershell
$dc = $job.Clone()
$dc.Remove('EstimatedMinimumMB')
$dc.Remove('EstimatedMinimizeIoMB')
$dc.DataCheck = $true
$dc.JobName = 'Plate01_DC01'
$dc.DataCheckDirectory = 'D:\Study\case01\dc01'
$dc.Scratch = 'E:\scratch\plate01_dc01'
$dc.WorkGiB = 1
$dc.ScratchGiB = 2
$dc.EstimatedWallMinutes = 5
$dcPlan = & $submit @dc -PlanOnly
$dcPlan | ConvertTo-Json -Depth 12
```

`DataCheckDirectory` 使用尚不存在、父目录已在的绝对路径，与输入目录分开。`Scratch` 指向独立空目录。作业名区别于正式算和输入文件。检查预览不写文件。`WorkGiB` 填预计新增输出，不含复制的输入。工具另计 `StagedInputBytes`，复制后复查资源。实际执行才在新目录按相对路径复制并复核已登记的输入、引用、局部环境及用户代码。启动器及用户级环境继续使用原可信位置。脚本拒绝向上引用、绝对输入引用、目录外附属文件和重启检查。动态环境、代码外部读写及未声明依赖须单独审查，隔离目录不提供代码沙箱。

```powershell
# 复核并归档本次检查计划后
if (-not $dcPlan.Ready) { throw ($dcPlan.Blockers -join ' ') }
$dcReceipt = & $submit @dc -ExpectedPlanSha256 $dcPlan.PlanSha256
$dcObs = & $watch -Journal $dcReceipt.Journal -CheckInputs
$dcObs | ConvertTo-Json -Depth 10
```

- `Phase=DataCheck` 只发送 `datacheck`。`DataCheckCompleted` 需要本轮正常启动器退出码、对应原生完成行、非空 .dat 且锁已释放。仍要回查完整错误与警告。`DataCheckFailed`、`DataCheckLaunchFailed` 进入诊断，其他检查状态继续核对。即使检查写出 ODB，也不读取为正式结果、不登记已接受增量或数值成功。脚本不会接着算，不自动调用 `continue`。
- Standard 完整检查的 `MemoryEstimate` 提供 .dat 表及行号。已知来源的同类旧表也可直接用 `Read-FeaMemoryEstimate -DatPath $path`。核对原表、输入和引用指纹、版本、并行与工况，确认无漂移或错误后再用。`MinimumMemoryRequiredMB` 是最低内存估计，`MemoryToMinimizeIoMB` 是减少临时读写的参考值。两者均为分析阶段估计，无法证明峰值、耗时、物理正确性或输入处理阶段内存。
- 解析针对英文 `MEMORY ESTIMATE` 带 `MB` 或 `MBYTES` 单位的四列表。`Available` 时单进程多表逐列取最大并保存各行，可向上取整用于正式算预览。多进程、截断、单位不明或无表时回看原件，未核实前不合计、不以零补缺。Explicit 不套用 Standard 内存表。检查耗时与正式算墙钟分开。
- 检查结束后核对原生进程、控制文件和日志，扣减累计预算，再对正式算单独 `-PlanOnly`。检查的目录、指纹、预留和回执均独立。检查重试用新目录，原失败资料保留。

## 3　选项、输入与适用边界

| 情形 | 用法及核查 |
|---|---|
| 输入、工作目录与环境 | 明确传入可信的 .inp 与启动器。建议使用短、本地、可写的目录，已验证的相对引用布局保持原样。作业名以 ASCII 字母开头，其后仅字母、数字、下划线或短横线。路径中不要含命令解释器特殊字符。长路径、非 ASCII 文件名和空格先核对具体版本。 |
| Scratch | `-Scratch` 传已存在的独立目录。启动时检查写权限。优先明确指定，尤其在环境文件动态计算路径时。未传时识别用户或当前目录中简单的 scratch 字面量，再按 Windows TEMP 预估。新提交把所得路径显式传给执行程序，旧封装沿用求解器设置。发现结果不符就复核 .com 和日志。 |
| 多核 | `-ParallelMode Threads`、`MPI` 或 `Hybrid` 对应 `threads_per_mpi_process` 为总 CPU 数、1 或能整除 CPU 数的中间值。混合方式另传 `-ThreadsPerMpiProcess`。`-MpMode` 是脚本别名。省略时留给求解器。只支持本机资源检查，跨节点请单独适配。 |
| Standard | `-StandardParallel All` 或 `Solver`。`-Gpus 0` 关闭，正整数用于有相应硬件、驱动及许可支持的 Standard 直接求解器，不能推定一定加速。 |
| Explicit | 指定 `-Solver Explicit`，省略 StandardParallel 与 Gpus，可用 `-ExplicitParallel Domain -Domains 8` 等。域数为 CPU 数的整数倍。Windows 不使用 Loop。重启动沿用原域划分，省略 Domains 并复核能否分配。 |
| 用户子程序 | `-UserSubroutine` 指向审查过的 Fortran、C、C++ 源文件或适用对象文件。检查编译、链接、精度、ABI 和外部库，附属文件用 `-ExtraInput`。只哈希不编译，不能证明可执行性。 |
| 重启动 | 新作业使用含 `*RESTART, READ` 的控制输入，`-OldJob` 给不同的原作业路径前缀，不带扩展名。确认原轮次、版本、可用步与增量、用户子程序和数据集。参见[故障与续算](故障诊断与续算.md)。不自动执行 recover、continue、导入、转换或重写旧文件。 |
| 其他引用 | `-ExtraInput @('thermal.odb','properties.dat')` 为额外文件加签。相对路径以作业工作目录为基准。`FILE=` 需逐项核查实际扩展名并显式列入所有匹配候选。`LIBRARY=`、加密引用、复杂参数替换和特殊导入走单独核查。 |

**检查能力的边界。** 内置检查扫描常见完整关键字、`*INCLUDE` 嵌套、带引号路径、续行、常用 `INPUT=` 与部分明显的过程冲突。优先用完整拼写，避免含混缩写。重复引用、加密数据、无法确认的编码、参数化路径及引入库需人工或专用接口核对。不能将结构扫描等同于 Abaqus 输入处理。大型输入、旧 ODB 和引用文件会逐个读盘计算 SHA-256，安排相应时间。

已存在的用户目录及作业目录 `abaqus_v6.env` 会登记指纹，不执行其中的 Python。求解器启动时可能执行环境及用户代码，须事先审查来源。站点环境、启动器再调用的程序、动态导入和编译链需单独记录，必要时通过 ExtraInput 纳入。不要改写用户全局或站点配置。核查实际生成的 .com、.log、.msg 等，再记录最终资源和求解方法。

## 4　观察与异常处理

```powershell
# 读取一次，可以让另一位 AI 从原 Journal 路径接手
& $watch -Journal $receipt.Journal -CheckInputs
# 示例：每分钟一次，最多 10 次，保存每次观测
& $watch -Journal $receipt.Journal -Samples 10 -IntervalSeconds 60 -Persist
# 已有作业没有本工具的回执时，指定原工作目录与实际临时目录
& $watch -WorkingDirectory 'D:\Study\case01\run01' -JobName 'Plate01' -Scratch 'E:\scratch\plate01_r1'
```

- 单次查询默认只读。`-CheckInputs` 重验已登记文件，可能耗时。`-Persist` 只在本轮 Journal 写独立快照。采用有限批次轮询，用户要求持续监控时继续下一批直至指定停止条件。脚本退出和达到样本上限均不能用作作业完成证明。
- 已有检查缺少 Journal 时，目录查询加 `-DataCheck`。单靠目录无法确认退出码。若阶段不明，先查原命令，不能根据 ODB 或完成行推断为正式算。
- 观察执行机 CPU 和内存、工作卷和临时卷余量、原生进程及步进日志。`-WarnBelowMemoryMiB` 新计划沿用 `MemoryReserveMiB`，旧计划沿用原可用内存下限。`-WarnBelowGiB` 默认取磁盘预留值，`-WarnWithinMinutes` 默认 10 分钟。至少两次采样才有卷净变化趋势，其他程序也会用盘。`LauncherAgeMinutes` 仅为仍在运行的启动包装进程的墙钟，核实实际计算时间和累计预算需查同轮原生记录。
- `AwaitingSolverEvidence` 表示待响应，`SolverStatusAvailable` 表示有步进记录。`LastStatusLine` 为末条数值记录，`LastAcceptedStandardLine` 仅尝试识别日志尾部标准格式的已接受行。出现 U、切回、其他过程或读取区间不足时回查完整原始记录。
- `Finalizing`、`SolverEndReported`、`FailureReported` 仍需查启动器、后处理与文件锁。`ExitedUnverified`、`FinishedUnverified` 或缺回执均待核实。`Failed` 或 `LaunchFailed` 先定位原因。`Completed` 是作业级结束信号，仍要独立打开同轮结果，核对实际达到的目标，单独判断工程结论。
- 预留记录 `.fea-runs/input-<主输入SHA256>.json` 阻止在同目录用同一主输入重复执行。`.fea-runs/<Job>/` 保存 plan、pending、started、receipt、启动包装器、退出码及可选观测。启动阶段异常时可能只有前几项。不要删除标记强行重试。先核实原进程、工作目录与日志，经授权重试在新目录分轮。项目索引与台账由 AI 根据实际证据更新，脚本不会覆盖项目已有索引。
- 本机互斥、原生进程筛查与启动器检查用于防止相邻提交冲突，无法覆盖全部自定义别名、远端节点、权限不可见的用户会话或外部程序。人工和其他入口的作业仍需统一协调。

## 本地持续保护和模型复核

先加载 `. "$skill/scripts/Abaqus.Common.ps1"`。新作业可先用 `Get-FeaNextJobName -Directory $project` 取得项目内下一个编号，再创建同名工作目录。预览未传名称时可用 `-NumberingRoot` 指定编号范围，默认在输入目录查重。预览不预订号码，提交用审核过的原名。重试另用空目录。资源上限内可以按实耗调整后续作业核心数和内存，重新预览并留痕。

Windows PowerShell 7.2 以上在本轮提交返回后，使用[本地保护](../scripts/Guard-Abaqus.ps1)与[阈值判断](../scripts/ResourcePolicy.ps1)。从外部保存的批准计划取得签名。启动、预警或无推进时约 2 秒采样，稳定期默认 5 秒，可调。出现压力时缩短至 1 秒。按任务长度、进度与风险设定模型复核间隔。模型读取实时日志和保护记录，结合最新尝试、进度、CPU 和写盘判断停滞。长时间无输出仅触发复核。模型复核频率与本地采样分开。预计不足 5 分钟可每 15～30 秒复核，5～30 分钟每 1～3 分钟，30 分钟～3 小时每 3～10 分钟，3～24 小时每 10～30 分钟，更长可每 30～60 分钟。仅作起点，临近关键阶段、异常或结束时提前复核。

```powershell
$policy = @{
    Journal = $receipt.Journal
    ExpectedPlanSha256 = $reviewed
    ReviewSeconds = 300
    StableSeconds = 5
    HoldSeconds = 30
}
& "$skill/scripts/Guard-Abaqus.ps1" @policy
```

以上仅连续记录。对已明确委托的正式求解，按获准阈值向参数表加入 `MaxGroupMiB`、`MinFreeMiB`、`MinDiskGiB`、`MaxWorkGiB`、`MaxScratchGiB` 或 `BudgetSeconds`，再按授权加 `AllowControlledStop = $true`。零值禁用相应条件。目录限额仅用于专属目录，避免工作目录与临时目录重叠计量。时间限额取本轮和剩余总预算中较紧者，自启动器创建时计，提前预留保持时间和 StopMarginSeconds。不是硬实时限制。核对绝对路径、已批准策略和日志可写性。后台运行时确认保护进程存活并读取 guard 日志，启动失败或无监控证据要报告并接管检查。

记录进程树采样工作集、宿主余量、工作目录、临时区与卷余量。采样最大值不能保证捕捉瞬时峰值。Explicit 输入参数只适用于输入处理，正式分析按 STA 各步近似用量和实测工作集另报。Standard 的内存两列为不同用途的估计。每轮将规模、接触、资源参数、瓶颈和实际耗时与异常对应起来，按[性能回填步骤](自适应资源分配.md#观察和回填)将可比数据写入本机性能记录。

## 5　异常时的受控停止

**预先约定决定能否停止。** 在整体方案中说明允许自主停止的对象、触发条件、阈值、持续时长或复核次数、保留量与处置。可约定某卷即将耗尽且趋势经复核、持续内存压力已威胁系统、达到硬预算，或经证据确认继续计算已偏离约定目标。条件明确命中时，AI 可自主停止本次受托作业，无需再问。单次告警、耗时超预期、短暂无输出、切回或仅问进度均不足以授权。无事先约定或超出约定时先报告并请求决定。

1. 从独立项目记录取得本轮已复核的 `$reviewed`、原 Journal 和允许条件。核对实际输入与版本、机器、作业名、目录、轮次、启动时间、进程、最新日志与现场风险。先保存触发证据、最后接受点、最新尝试、剩余预算、可用保存点及停止代价。终止后不能用 `resume` 恢复。
2. 本地新正式作业可做以下预演。`-ReviewStop` 强制重查输入，只允许单次采样。`-Persist` 另存本轮观测，不加时只读。预演核对计划摘要、启动器 PID 及创建时间、.cid 的时间和本机端点、唯一监听进程与启动器的父子关系。`IdentityMatched` 只说明脚本核对项目符合，权限与异常条件由 AI 依据实际授权和记录判断。预演不会发送命令。

```powershell
$before = & $watch -Journal $receipt.Journal -ReviewStop -ExpectedPlanSha256 $reviewed -Persist
$before.StopReview | ConvertTo-Json -Depth 6
```

3. 机器、版本、归属、条件、进程关系和本轮控制端点都确定，且没有其他原生操作干扰时，发令前立即二次核对。以下是**实际控制示例**。仅在 AI 已逐项核实上面要求，记录了依据并据此设置两个布尔值后适用。无匹配、权限不足、仅有同名锁或 PID、远端调度、已结束或正在收尾时，停止这条操作，查负责该作业的官方调度入口。不得猜端口、删除锁、按进程名或 PID 强杀。

```powershell
if ($authorizedForThisAttempt -ne $true -or $triggerVerified -ne $true) { throw 'No approved trigger' }
$now = & $watch -Journal $receipt.Journal -ReviewStop -ExpectedPlanSha256 $reviewed
if (-not $before.StopReview.IdentityMatched -or -not $now.StopReview.IdentityMatched -or
    $before.StopReview.ControlSha256 -ne $now.StopReview.ControlSha256 -or
    $before.StopReview.ListenerPID -ne $now.StopReview.ListenerPID) { throw 'Reconcile control target' }
Push-Location -LiteralPath $now.WorkingDirectory -ErrorAction Stop
try {
    & $now.StopReview.Preview.Launcher terminate "job=$($now.Job)"
    $requestExit = $LASTEXITCODE
} finally { Pop-Location }
```

4. 仅向原工作目录中核实的本轮作业发一次官方请求。记录发令时间、操作人、依据、命令与操作回执，先标为“已请求停止”。命令返回和观察脚本退出都不能证明作业已停。持续检查启动器、求解器、日志、锁和输出，分别确认主动终止、自然结束或状态未明。状态未明不得重复发令、清理或重提。确认停止后按[故障诊断与续算](故障诊断与续算.md)决定是否继续，及时告知用户已接受范围、损失和安排。

## 6　版本依据

按实装版本核对。接口依据包括 Abaqus 2025 的[执行参数](https://docs.software.vt.edu/abaqusv2025/English/SIMACAEEXCRefMap/simaexc-c-analysisproc.htm)、[环境文件](https://docs.software.vt.edu/abaqusv2025/English/SIMACAEEXCRefMap/simaexc-c-envfile.htm)、[输入语法](https://docs.software.vt.edu/abaqusv2025/English/SIMACAEMODRefMap/simamod-c-inputsyntax.htm)、[内存与磁盘](https://docs.software.vt.edu/abaqusv2025/English/SIMACAEEXCRefMap/simaexc-c-memory.htm)、[作业控制](https://docs.software.vt.edu/abaqusv2025/English/SIMACAEEXCRefMap/simaexc-c-suspend.htm)和 [Explicit 并行限制](https://docs.software.vt.edu/abaqusv2025/English/SIMACAEEXCRefMap/simaexc-c-parallelexecution.htm)。四列英文表样式可对照 [Texas A&M HPRC 示例](https://hprc.tamu.edu/kb/Software/Abaqus/)。脚本仅覆盖常用接口。超出时先验证独立方案，说明偏离原因、方法、证据和限制。
