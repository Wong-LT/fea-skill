<img src="docs/images/nailong.png" alt="Nailong in a kung fu stance in front of a campus hall" width="168" align="right">

# fea-skill

[中文](#中文) · [English](#english)

## 中文

`fea-skill` 面向工程师和做毕业设计的学生。只给一句话、图纸或已有结果即可开始。AI 代填任务书，提出可核对的模型与资源方案，在授权范围内实施并生成可复算的分析报告。适用于结构静力与接触、模态、瞬态响应、传热和热应力分析。

**怎么开始**　“帮我分析这块支架在 200 N 时是否超出位移限值。我有装配图，先给方案。” 把图纸和实际夹持条件交给 AI，其余设置由 AI 代拟。计划核对与正式提交分别记录，可以一次确认。

**按实际目标验证**　告诉 AI 要做什么决定，以及已知工况和精度要求。AI 会针对关键指标选择必要的验证，预判关键时段，说明证据不足的部分。完整报告默认支持本科毕设，章节可按实际需要调整。见[结果有效性与执行边界](references/结果有效性与执行边界.md)。

**继续研究**　新作业默认依次命名为 JOB001、JOB002，沿用已有名称或用户指定名称。保留原始设计意图，在副本修复可核实的明显错误。后续实测可用于偏差诊断、标定与模型修正，单独核对独立验证数据。大文件原位索引，默认不打包。

**公共知识库默认离线。** 检索、查看和校验只读取本地缓存或随包快照，不自动检查新版或弹出提醒。需要新资料时可请 AI “手动更新公共知识库”。本次更新只下载公共数据，不改变离线设置。技能程序单独手动更新。

[手动更新方法](references/知识库与收录.md) · [五题经验](https://github.com/Wong-LT/fea-skill/blob/main/docs/experience/README.md) · [四类资料](https://github.com/Wong-LT/fea-skill/blob/main/knowledge/index.json)

**按进度取用**　完整项目从问题、物理模型和验证方案开始，经过离散与输入核对、求解、取值和验证，交付统一报告。已有模型、网格、INP 或 ODB 时可直接处理当前阶段。只查进度、诊断或提图时不重复建模或提交。见[任务入口](SKILL.md)。

工具选择由工程师按环节指定。简单几何和小型验证算例默认在 Abaqus 中建模，复杂结构或多零件装配默认推荐 SOLIDWORKS，其余未指定环节默认用 Abaqus。例如，已有 AutoCAD 图纸可作为几何输入，也可指定 HyperMesh 划网。

项目文件记录对象、工况和报告要回答的问题。按这套设计，有限元分析各环节依据同一份输入设置模型、网格和求解输出，再从计算结果中提取各项指标，形成分析报告。求解前，工程师可核对建模选择、输出请求和计划交付的原生图件。给出直接答案后，Abaqus 报告优先展示从 ODB 导出的原生云图和变形动画，再用曲线和统计解释结果。

完整分析交付统一的可编辑 Word 报告。首页保留小奶龙，中文字体与字号参照 GB/T 7713.3—2014 附录 E。正文覆盖直接结果、实际工况、原生云图及适用的动画、建模依据、精度与独立对照、复算证据、局限和展望。可用作本科毕业设计仿真章节的基础，进阶研究可继续增加参数研究或试验。实际工作需按院校要求和现有证据核对。[结果报告模板](assets/FEA结果报告模板.docx) · [图表与排版约定](references/工程结果报告与Word排版.md)

### 文献如何进入方案

每个项目的预览都呈现“问题 → 检索 → 适用性比较 → 建模选择 → 验证”。AI 从已有资料和可靠来源查找依据，说明材料、工况及边界条件与当前项目的关系，再给出拟采用的方法与验证计划。依据摘要保留原文链接或 DOI、实际阅读范围和待补信息，便于工程师核对。常规分析可以复用适用的已知依据，复杂问题按缺口深入检索。

优先本领域有代表性的高水平研究、可靠的一手数据及适用标准。JCR 分区、学科声誉与论文奖项用于发现和排序。检验论文的原始方法、数据一致性和适用条件。低分区、出处存疑或关键证据加严复算，查更正、撤稿与独立印证，记录采用理由或未决项。详见[文献核查](references/文献筛选与建模依据.md)与[物理校核](references/工程校核与方案比较.md)。

### 默认后台计算

[自适应资源分配](references/自适应资源分配.md)按实测速率、核时和机器余量推荐核数。Standard 结合减少写盘所需内存和进程开销选取预算，平台比较另计排队和收尾时间。内存预算低档 30%、中档 60%（默认）、高档 80%，按启动前实际余量收紧。[Standard 核数预测](references/自适应资源分配.md#standard-原生估算与核数预测)结合原生估算和同平台计时，列出候选核数的用时、核时及实测或预测标记。支持[超算回执离线比较](scripts/Get-FeaCorePlan.ps1)。性能历史只在本机保存。已中止作业的可比区间也可用于推荐核数，区间测速与整轮验收分别记录。确认包含计算的整体方案后，AI 自主决定是否需要隔离 Data Check。只要求提交一次或明确禁止检查时，不附加检查。

**确认的是使用边界。** 方案写明允许执行的范围、累计费用、时间、预留空间和异常处理条件。可在独立副本简化非关键几何、进行同工况网格对照和全程复核。重算不设次数上限，每次都要有明确依据和预算。只有约定异常条件命中且复核作业归属时，才能自主受控停止。关键物理变更和超预算另行确认。

Windows 本机通过[提交脚本](scripts/Submit-Abaqus.ps1)的 `-PlanOnly` 读取输入与依赖并生成计划指纹。核对方案并获准后才提交。支持工作目录环境文件、临时目录、并行选项、子程序和常见重启动。运行中用[观察脚本](scripts/Watch-Abaqus.ps1)查询启动器、日志、资源和告警。需要持续值守时使用[本地资源保护](scripts/Guard-Abaqus.ps1)。按授权设置持续阈值，同轮身份复验通过后方可发出一次受控停止请求。参数与边界见[提交与监控](references/Abaqus提交与监控.md)。

**提交 job 默认采用无窗口后台计算。** Windows 用户可以在任务管理器中查看对应求解进程的运行情况、CPU 和内存占用。具体分析步、增量和完成状态可从作业日志查看，提交后会给出作业与日志位置。

**需要打开软件界面或实时可视化时，请单独说明。** 例如“这次请打开界面查看变形”。报告所需的原生云图和动画仍按任务要求导出。

### 作业记录与中断续接

AI 按项目或版本维护作业记录。新项目按需用 `CURRENT_JOB.json` 定位当前任务，`records/<作业名>/` 保存各轮输入依据、回执和报告。达到约定目标并经原生结果确认正常完成后，才写入 `records.md`。工程指标是否达标另列。已有项目沿用原目录。[归档与验收示例](references/作业记录与成功台账.md)

对已有项目说“继续”，AI 根据确认方案、当前进程与同轮日志识别阶段。[故障诊断与续算](references/故障诊断与续算.md)区分运行、停止、部分完成和可恢复状态。运行中的 job 继续跟踪，达到目标后转结果核查。求解中止时列首个相关异常、最后接受位置及续算条件。

### 两种输入方式

1. **有现成项目书**　把文件、路径或正文交给 AI，也可以附上图纸和材料表。AI 先读资料，代填标准任务书，只追问会改变建模或判断的缺项。
2. **没有项目书**　从分析对象和工程目标谈起，已有描述可直接用于任务书。例如，知道材料牌号后，AI 可查取所需物性，列出建议值和来源，交工程师一次核对。

两种方式生成同一格式的项目文件。第一部分用工程语言概述需求，第二部分把条件、假设和输出要求整理成结构化记录。

下面是 Codex 中的一种调用方式。其他智能体可通过各自的技能加载方式使用同一套说明和模板。

> 用 $fea-skill 帮我规划一块带孔板的拉伸分析。我想看满载时孔边的应力分布，以及测点 P 在整个加载过程中的位移曲线。

这两个问题需要不同的数据。技能会在预览中分别列出满载时要保存的应力场，以及 P 点位移历程的方向和采样频率。它还会说明孔周拟用什么单元、哪里需要加密、怎样检查峰值对网格的敏感性。工程师可以直接修改其中一项，也可以一次确认整份方案。

完整项目求解前提供两份可编辑文档，由 AI 代填。

- **有限元分析项目任务书**整理分析目的、对象、工况和判据。材料牌号已知时，AI 可查找相关物性，列出来源、单位和适用条件，并标明哪些取值待确认。[Markdown 模板](assets/FEA项目任务书.md) · [Word 模板](assets/FEA项目任务书.docx)
- **求解前方案预览**列出建模假设、单元类型、网格、场与历史输出、验证计划、资源预算和授权范围。每个报告指标都关联到实际需要保存的数据。[Word 模板](assets/仿真方案预览.docx) · [Markdown 模板](assets/仿真方案预览.md) · [单元与输出示例](references/单元与输出设置.md)

工程师可以直接说“先比较哪种方案更硬”或“判断位移是否超限”。AI 据此拟定各指标的首轮精度。在确认的预算内，AI 自主完成网格对照和必要的补算。报告直接给出结论、已完成的精度验证、耗时及仍影响判断的局限。

[网格经验](https://github.com/Wong-LT/fea-skill/blob/main/knowledge/experience/mesh/abaqus_cae经验.md)包含局部加密、粗细过渡、共享界面、扫掠和反复缺块案例。[比较和成本工具](references/批量比较与成本估算.md)用 Python 标准库辅助复算相邻级变化、独立参照偏差、参数敏感性及历史资源范围。算术核对不能替代对真实模型和结果的判断。

### 经验积累与公开贡献

- [网格分级与迭代](references/网格分级与迭代.md)给出可调整的尺寸和加密参考值。初始网格按区域选粗、中、细。在有代表性且经济的部分载荷下做[双网格对照](references/部分载荷网格自适应.md)，用[离线算法](scripts/adaptive_mesh.py)判断局部加密、保持或回粗并协调过渡，再做全载复核。
- [公开知识库](https://github.com/Wong-LT/fea-skill/blob/main/knowledge/index.json)提供文献、材料、仿真经验与验证算例。另设独立私有库。AI 会[检索与收录](references/知识库与收录.md)，默认将新资料留在本地私有库。项目过程、独立经验和入库日志采用[三层记录](references/私有经验归档.md)，新结论关联来源，修订保留旧版。公共库只收审核后的提炼稿。
- 完整任务结束后可自愿投稿。AI 先提炼和脱敏，再给出实际公开稿。未经明确同意不发送。公开 Issue 在提交时即可见，审核决定是否收录。维护者可用 GitHub 邮件通知接收 Gmail 提醒。见[操作与隐私边界](references/社区投稿与审核.md)。

## English

`fea-skill` helps engineers and students turn a description, drawing, existing model or result file into a finite element analysis plan. It supports structures, contact, modal and transient response, heat transfer and thermal stress.

**Getting started**　“Will this bracket stay below the displacement limit at 200 N? I have an assembly drawing. Prepare the plan first.” Supply the actual support conditions. The agent proposes the technical settings and records the scope approved for execution.

**Verification follows the decision.** Describe the intended use, operating conditions and accuracy needs. The agent selects checks for the relevant quantities, identifies evidence gaps and adapts the report to the task. See [scope and evidence](references/结果有效性与执行边界.md).

**The public library is offline by default.** Searches, record views and integrity checks use verified local data without checking for updates or displaying update prompts. Request a [one-time data update](references/知识库与收录.md) when needed. It leaves offline mode in place. Software updates remain manual.

[Five case studies in Chinese](https://github.com/Wong-LT/fea-skill/blob/main/docs/experience/README.md) · [Public index](https://github.com/Wong-LT/fea-skill/blob/main/knowledge/index.json)

A full study proceeds from the engineering question and idealization to discretization, input review, solving, verification and reporting. For an existing study, use the relevant [task entry](SKILL.md) for model changes, meshing, submission, status checks, recovery, extraction or comparison. A progress query requires no new solve.

Engineers can choose tools for individual stages. Simple geometry and small verification models default to Abaqus modeling. Complex structures and multi-part assemblies default to SOLIDWORKS. The other stages default to Abaqus unless specified. Existing AutoCAD drawings can serve as geometry inputs, and HyperMesh can be selected for meshing.

The project file defines the model scope, operating conditions, and questions the report should answer. In this design, the FEA workflow uses the same specification to build and mesh the model, run the analysis, and extract the requested results for the report. Before the run, engineers can review the model choices, output requests, and planned native figures. After the direct answers, Abaqus reports present native contour plots and deformation animations exported from the ODB. Derived curves and statistics follow where they help explain the results.

The [editable report](assets/FEA结果报告模板.docx) retains its cover mascot and Chinese typography based on Appendix E of GB/T 7713.3-2014. It connects direct answers and native results to modeling decisions, independent checks, uncertainty, cost, limitations and a reproducible record. It is designed to support an undergraduate simulation chapter. Authors can extend the same report for advanced studies and must check their institution’s requirements. See the [report guide](references/工程结果报告与Word排版.md).

### How evidence informs the plan

Every project preview follows “question → research → applicability comparison → modeling choice → validation.” The agent reviews existing material and reliable sources, compares their materials, operating conditions, and boundaries with the current problem, and proposes methods and validation steps. The evidence summary includes source links or DOIs, the content actually reviewed, and remaining gaps. Routine analyses can reuse applicable evidence; complex problems call for further research where it affects the decision.

Prioritize leading domain research, primary data and applicable standards. Journal quartiles and academic reputation inform discovery and screening. Assess the actual methods, data and applicability of each source. Apply extra scrutiny to lower-ranked or disputed sources and decision-critical evidence. Check corrections, retractions and independent support. See [evidence selection](references/文献筛选与建模依据.md) and [engineering checks](references/工程校核与方案比较.md).

### Background calculation by default

Estimate demand before fitting the run to the available machine. Reuse comparable measurements first. Once the user has approved an execution plan, the assistant can decide whether to run an isolated Data Check within the agreed scope. A plan-only request, an explicit prohibition or authorization for a single submission takes priority.

The [adaptive resource guide](references/自适应资源分配.md) explains how host load and measured speedups from comparable runs guide the next CPU allocation. Low, Medium (default), and High cap the job memory budget at 30%, 60%, and 80% of physical RAM, subject to available headroom. CPU choices balance throughput and core-hours. Standard estimates account for process overhead and memory needed to reduce disk I/O. Platform comparisons separate solver time from waiting and other overhead. [Standard CPU planning](scripts/Get-FeaCorePlan.ps1) combines native estimates with measured throughput and reports elapsed time and core-hours for each candidate. It distinguishes measurements from projections and can compare cluster records offline. Performance history stays on the local machine. Matching solver intervals from unfinished runs can guide CPU selection. Full-run success and cost estimates still require verified completion. The assistant can simplify noncritical geometry in a copy and refine the mesh based on the initial solution. Retries require evidence, a specific improvement and sufficient budget. Controlled termination requires a pre-agreed trigger and verified job identity.

On Windows, use [Submit-Abaqus.ps1](scripts/Submit-Abaqus.ps1) with `-PlanOnly` to review dependencies and record a plan fingerprint before authorized execution. [Watch-Abaqus.ps1](scripts/Watch-Abaqus.ps1) tracks evidence, available resources and warnings. The optional [local resource guard](scripts/Guard-Abaqus.ps1) checks sustained limits and verifies job identity before an authorized stop. See the [launch guide](references/Abaqus提交与监控.md) for supported interfaces and limitations.

**Jobs are submitted for background calculation without opening a window.** On Windows, Task Manager shows the solver process and its CPU and memory usage. Solver logs provide the analysis step, increment, and completion status. The submission response identifies the job and its log location.

**Explicitly request a visible interface or live visualization when needed.** For example, “Open the interface so I can inspect the deformation.” Native contour plots and animations requested for the report are still exported as planned.

### Job records and resuming work

The agent follows the project’s existing layout. In new projects, `CURRENT_JOB.json` points to the current job and `records/<job>/` holds the input references, receipts, and reports for each attempt. A run enters `records.md` once solver logs and results confirm normal termination and the agreed target. Engineering acceptance is recorded separately. [Job records and example](references/作业记录与成功台账.md)

On resumption, check current processes and attempt-specific evidence. Follow a running job, verify completed results or assess the saved restart point and cost of recovery. See [failure diagnosis](references/故障诊断与续算.md).

### Two ways to provide input

1. **Start from an existing brief.** Share a file, its path, or the text, along with any relevant drawings or material sheets. The AI reads these first, fills in the standard specification, and asks only about gaps that could change a modeling decision or conclusion.
2. **Start with a guided interview.** Describe what you want to analyze and what you need to find out. The agent follows up on gaps that affect the analysis. For example, give it the material grade and it can look up relevant properties, cite its sources, and present the proposed values for review.

Both routes produce the same project file. The first part summarizes the engineering request in plain language. The second records conditions, assumptions, and output requests in a structured format.

In Codex, you can invoke the skill as shown below. Other agents can use the same instructions and templates through their own skill loaders.

> Use $fea-skill to plan a tensile analysis of a plate with a hole. I need the stress distribution around the hole at full load and the displacement history at point P throughout loading.

Those questions call for different output requests. The preview identifies the stress field to save at full load and the displacement component and sampling frequency to use at P. It also explains the proposed element type, where to refine the mesh, and how to check whether the peak stress changes with refinement. You can revise an individual setting or confirm the plan as a whole.

The full workflow provides two editable planning documents before the solve. The templates and reference notes are in Chinese.

- **FEA project specification.** Records the objective, geometry, operating conditions, and acceptance criteria. When a material grade is known, the skill can look up relevant properties and record their sources, units, and applicable conditions for review. [Markdown template](assets/FEA项目任务书.md) · [Word template](assets/FEA项目任务书.docx)
- **Pre-solve plan.** Links engineering questions to model decisions, variables, validation criteria and resource estimates. [Word](assets/仿真方案预览.docx) · [Markdown](assets/仿真方案预览.md) · [Abaqus and Ansys Mechanical examples](references/单元与输出设置.md)

An engineer can ask which design is stiffer or whether displacement exceeds a limit. The skill uses that intent to propose an initial accuracy target for each quantity of interest. Within the approved scope and budget, the agent compares two meshes at a representative partial load when this saves work. The [mesh planner](scripts/adaptive_mesh.py) identifies regions to refine, retain or coarsen and grades the transitions. The agent checks the adjusted mesh at the same load and over the full loading history. The report gives the decision, verification evidence, cost and remaining limitations.

The [mesh notes](https://github.com/Wong-LT/fea-skill/blob/main/knowledge/experience/mesh/abaqus_cae经验.md) cover local refinement, transitions, shared interfaces and sweep meshing. The [study and cost utility](references/批量比较与成本估算.md) checks arithmetic for comparable results and historical usage. Engineering acceptance requires independent assessment of the underlying evidence.

### Knowledge and community

Use [local refinement guidance](references/网格分级与迭代.md) and compare quantities of interest. The [public collection](https://github.com/Wong-LT/fea-skill/blob/main/knowledge/index.json) covers literature, materials, engineering experience and reference problems. The [private library](references/知识库与收录.md) lives outside the package. [Project notebooks, individual findings and intake logs](references/私有经验归档.md) stay in the private library. The public collection contains reviewed summaries only. No content is shared unless the user explicitly approves a specific anonymized public draft. The project asks once after full delivery. Public issues are visible on submission. Maintainer review controls inclusion in the collection. See [contributions and notifications](references/社区投稿与审核.md).
