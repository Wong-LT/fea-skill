# 有限元分析经验库

[返回技能首页](../../README.md) · [结构化索引](../../knowledge/index.json)

从正在判断的工程量选择专题。每条包含适用条件、检查步骤、数值观察与边界，适合用于设计下一组对照或复核已有结果。

| 专题 | 先回答的问题 | 条目 |
|---|---|---:|
| [悬臂梁](cantilever.md) | 自由端挠度接近理论值，能否同时相信支座力矩和外力功？ | 4 |
| [开孔平板](perforated-plate.md) | 同一个孔壁峰值，为什么会得到不同的应力集中系数？ | 5 |
| [圆柱线接触与文献复现](line-contact.md) | 反力平衡时，为什么压力曲线仍可能与原文不符？ | 4 |
| [胀紧套轴毂连接](locking-assembly.md) | 预紧达到目标，扭矩为何仍传不过去？ | 12 |
| [机器人跌落](drop-impact.md) | 第一次着地后，何时可以结束计算？ | 10 |

## 怎么理解证据

- **B 级**　有理论、独立数值复算或明确的守恒对照。只覆盖对应的物理量和比较范围。
- **C 级**　有单个数值工程案例或故障恢复的观察。迁移到新材料、几何或程序版本时需重新核实。

共 35 条经验与 3 项配套依据。条目只陈述可复用方法和有范围的观察。未对具体产品给出强度、寿命、允许载荷或跌落等级。

## 配套依据

- [八节点面的一致载荷校验](../../knowledge/benchmarks/bench-quadratic-face-weights.json)
- [圆柱线接触的论文测点](../../knowledge/literature/lit-contact-subsurface.json)
- [ABS 试样的静态参考和使用限制](../../knowledge/materials/mat-abs-reference-static.json)

## 读取数据

可直接阅读上方专题，或按 [JSON 索引](../../knowledge/index.json) 中的路径读取条目。路径以仓库的 `knowledge/` 为基准，`sha256` 对应单条 UTF-8 文件原始字节。复用时同时阅读 `applies`、`limits` 和 `grade_basis`。公开库不保存个人项目的执行记录。
