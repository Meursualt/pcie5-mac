# 控制器接入

以 [pcie_controller](../rtl/pcie_controller.sv) 为顶层，按 [rtl/files.f](../rtl/files.f) 的顺序读入源文件。每个实例实现一个端口、一个功能及 VC0。本地请求使用 TC0，完成包沿用收到的请求类别。构建时选择 `ROOT_PORT=1` 作为主机端，选 0 作为设备端。

| 参数 | 默认值 | 用途 |
| --- | --- | --- |
| LANES / MAX_GEN | 4 / 5 | 可实现的通道数和最高代际。用 Link Control 2 选择目标速率 |
| PIPE_WIDTH / PCLK_MIN_KHZ | 32 / 62500 | 每条通道的并行宽度与 PCLK 下限，合法组合见首页 |
| PCLK_GEN1_KHZ 至 PCLK_GEN4_KHZ | 0 | 对特定代际指定频率。0 表示从支持的频率中选择满足下限的最低值 |
| HANDSHAKE_ALL_RATES | 0 | PHY 要求在 PCLK 频率相同的速率切换时握手则置 1。此时外部时钟电路仍需响应 clock_request |
| MAX_PAYLOAD | 128 | 支持的最大有效载荷，按 2 的幂配置为 128 到 4096 字节 |
| BAR0_BYTES | 4096 | EP 的 64 位预取窗口，取至少 128 的 2 次幂 |
| TAGS / CPL_DEPTH | 8 / 64 | 在途请求数与读返回缓冲容量，见[事务接口](transaction.md) |
| RETRY_DEPTH / RX_DEPTH | 16 / 8 | 重传包与接收队列深度，取 2 次幂。见[流控限制](data-link.md) |
| REQUEST_PRECODE | 0 | 置 1 时请求对端在 Gen5 使用预编码 |
| GEN3_RX_HINTS | 全 0 | RP 对每条物理通道发送的 Gen3 接收预设提示，通道 0 占最低 3 位。值 0~6 依次表示 −6 至 −12 dB |
| ROOT_ID | 0 | RP 的请求者总线、设备与功能号 |
| VENDOR_ID / DEVICE_ID / CLASS_CODE | 1234h / 0005h / FF0000h | 示例标识及 EP 类代码。RP 的类代码固定为 060400h |

## 连接顺序

1. 为控制器和 PHY 提供同一 PCLK。上电时保持 `rst_n` 为 0，外部复位控制保证解除与时钟同步。PHY 通过每通道的 `phy_status` 指示初始化及命令完成。使能 `enable` 后，从 Detect 开始训练。
2. 按物理通道编号连接 `tx_*`、`rx_*`、`m2p`、`p2m`。低位切片属于通道 0。较低字节在链路上先发送。每条消息总线宽 8 位。切频由外部时钟电路配合 `clock_request` 与 `clock_switched` 完成，详情见[物理层](phy.md)。
3. 等待 `dl_active`、`in_l0` 和实际协商的 `gen`、`link_width` 满足系统要求。刚从 Detect 建链时会先到 Gen1。应用使用同一 PCLK 下的 [请求、应答和访存通道](transaction.md)。`errors[3:0]` 从高到低依次表示不支持的请求、致命、非致命和可纠正错误事件，软件可读 Device Status。
4. RP 经本地 CSR 设置总线号、转发窗口、命令寄存器，再经配置事务读设备标识、探测并设置 BAR、使能内存访问和总线主控。示例见 [tb_controller](../sim/tb_controller.sv)。
5. RP 自身的 MSI 送到主机的中断接收器。每个 `root_msi_write` 为高的 PCLK 上升沿，接收器采样 `root_msi_address` 和 `root_msi_data`，连续两拍代表两笔写。设备发往主机的 MSI 则由 `mem_p_*` 接口接收。详见[中断与状态](transaction.md)。
6. 使用 PMCSR 进入 D3hot 时，EP 发送配置写完成，等待信用和确认后请求 L1。RP 以 PM_Request_Ack 响应。L1 保留链路层状态。新请求或 `wake` 触发唤醒。RP 用 `turn_off` 发起关机并等待 `turn_off_ack`，两端完成 L2/L3 Ready 握手后才由平台处理主电源与时钟。

接收应用命令后，RP 必须允许 `mem_rsp_*` 在断链期间继续握手。EP 应随断链取消尚未送出的应答。见[断链时尚未返回的应用应答](transaction.md#断链时尚未返回的应用应答)。

## 主机软件的等待时间

上电、热复位与电源状态切换涉及软件计时。应先等到 `dl_active`，再满足下列等待条件。双端控制器模型提供 `HOST_TIMING=1`，让主机在第一次配置访问前、热复位重新枚举前，以及进入和离开 D3hot 后保留完整的软件等待周期。它在返回 D0 后也选择等满 10 ms。默认场景直接发出后续请求。

| 操作 | 软件时序要求 | 依据 |
| --- | --- | --- |
| RP 最高支持 Gen1 或 Gen2 | 常规复位结束后至少等待 100 ms，再向直接连接的设备发起配置访问 | Base 5.0 §6.6.1 |
| RP 最高支持 Gen3、Gen4 或 Gen5 | 常规复位后，从链路完成训练、进入 DL_Active 起至少等待 100 ms，再发起首次下游配置访问。依据为 RP 的能力上限，即使此次以 Gen1 建链也适用 | §6.6.1 |
| 复位后的设备就绪判断 | 以常规复位结束为起点，至少允许 1 s 的就绪时间。当前 RP 在内部重发收到 CRS 的配置请求，建议按目标系统就绪时间安排首次访问 | §2.3.2、§6.6.1 |
| D0 → D3hot | 写入后至少等待 10 ms 再访问本功能，包括配置空间。桥下游的访问也要等待 | §5.9 表 5-13 |
| D3hot → D0 | 两种角色都通告返回 D0 后立即就绪，软件可以立即访问本功能。桥所引出的逻辑总线上，访问下游功能仍须按常规流程等待 10 ms | 表 7-13、表 7-14、§5.9 |

平台将外部复位保持到电源与参考时钟稳定，确保基本复位解除后 20 ms 内控制器可进入 Detect。上表适用于本设计采用的常规就绪流程。板卡的供电、PERST# 与参考时钟关系还应按实际形态核对。

### 返回 D0 后的首次访问

EP 和 RP 的电源管理能力寄存器 `040h[20]` 均为 1，`044h[3]`（No_Soft_Reset）也为 1。通过 PMCSR 从 D3hot 回到 D0 时，原有配置保留，功能回到 D0active。经基本复位回到 D0 时则需要重新初始化。

[事务层场景](../sim/tb_tl.sv)检查两端实际的电源状态及配置值。EP 在 D3hot 期间保持中断请求且暂缓发送。在写 D0 的成功完成包被接收后的首拍，EP 通过原来的 64 位 BAR 接收对 `0x1_23456004` 的写入，同时按原地址和数据发出 MSI。RP 在本地写 D0 后的首拍读回原 Command。这里检查两次传输间的拍序，下面的主机场景另行检查软件计时。

```powershell
./sim/run.ps1 tl -Parameters @{D0_READY=1}
```

### 主机完整等待的双端场景

Gen1 ×1、32 位 PIPE 的完整等待用例在 62.5 MHz 下运行。上电训练完成与热复位重建链路后各保持 L0 6,250,000 拍，D3hot 进入后在 L1 停留 625,000 拍，返回 D0 后保持 L0 625,000 拍。每拍检查双方的状态、DL_Active 及 PCLK 档位。仿真还完成了每向 16 KiB 连续写入、热复位和禁用后的重新枚举、L1 请求被重训练打断后的恢复与停钟唤醒。软件等待由仿真主机执行。

```powershell
./sim/run.ps1 controller -Parameters @{N=1; G=1; W=32; HOST_TIMING=1; WRITE_COUNT=128; MANAGE=2; PM_RESTART=1; POWER=1}
```

反接的 Gen5 ×2 在 1 GHz 时钟参数下，上电后的 L0 完整等待 100,000,000 拍，进入和退出 D3hot 后分别等待 10,000,000 拍。同时检查逐代均衡、每向 32 KiB 连续写、故障恢复以及对端唤醒。

v0.192.0 还验证了支持 Gen5 的 RP 以 Gen1 ×4 启动。上电和 L2 唤醒后的两次首次配置访问都在 DL_Active 后等待完整的 100 ms。两端各写 512 笔 128 B，外部主机收到 513 次 EP 中断。控制器在第 6,272,007 拍完成 Gen5 ×4 升速，在第 6,272,832 拍回到 Gen1 ×4。进入 D3hot 和返回 D0 后分别等待 10 ms。此组使用当时测试平台的固定 RP 向量。当前测试平台使用[枚举所得的两个向量](peer.md#区分设备和根端口的-msi)。

```powershell
./sim/run.ps1 controller -CompileOnly -Parameters @{N=4; G=5; W=32; HOST_ENUM=1; HOST_TIMING=1; BOOT_SPEED=1; MANAGE=6; REVERSE=1; RP_INVERT=9; EP_INVERT=10; STREAM_MSI=1; WRITE_COUNT=512; STRESS=1; POSTED_BYPASS=1; POWER=1; REMOTE_WAKE=1; TRACE=1}
python sim/host_probe.py
```

### 双端仿真的时钟周期

从 v0.208.0 起，[双端模型](../sim/tb_controller.sv)默认按 RP 已生效的 PCLK 档位产生共享时钟。[热复位与旧应答](#热复位后接收旧的主机应答)场景让两个端口各自换钟。请求切换频率时继续使用原档位，确认后才切换。每次进入 L0 后，RP 和 EP 分别核对实测上升沿间距和本端频率参数。打开 `TRACE=1` 可查看状态变化时的皮秒时间戳。主机整段等待和 L1 定时退出还会分别核对周期总数及经过的仿真时间。两端共用同步数字通道，独立参考时钟、抖动和硬件时序需在目标 PHY 平台验证。

| 速率与宽度 | 每通道 PIPE | 检查结果 |
| --- | --- | --- |
| Gen1 ×1 | 32 位 | 62.5 MHz 下每拍 16,000 ps。两轮枚举各等 100 ms，进入和离开 D3hot 各等 10 ms。两次读到相同的 4 KiB BAR，EP 共送达 35 次 MSI |
| Gen2 ×1 | 16 位 | 从 125 MHz 切至 500 MHz，完成降速、恢复和 L2 远端唤醒 |
| 反接 Gen3 ×4 | 16 位 | 1 GHz 下两段 1 ms 各经过 1,000,000 拍。RP 和 EP 每端的 Posted 和 Non-Posted 更新各 33 次，启用 Extended Synch 后各 8 次 |
| Gen4 ×1 | 32 位 | 500 MHz 下三次裕量采样各经过 10 ms。EP 在 L1 计满 50,000,000 拍即 100 ms 后退出，保持 Gen4 和 D3hot。模拟关机响应超时 1 ms 后复位并重新枚举，主机收到 67 次 MSI |
| 反接 Gen5 ×2 | 8 位 | 从 Gen1 的 500 MHz 至 Gen5 的 4 GHz，核对速率切换、双向写入、损坏包恢复及 L2 远端唤醒 |

```powershell
./sim/run.ps1 controller -CompileOnly -Parameters @{G=1; N=1; W=32; POWER=1; POWER_CYCLE=1; HOST_ENUM=1; HOST_TIMING=1; PM_RESTART=1; WRITE_COUNT=33; STREAM_MSI=1; TRACE=1}
python sim/host_probe.py
./sim/run.ps1 controller -Parameters @{G=3; N=4; W=16; F1=125000; F2=500000; F3=1000000; POWER=0; ALL_RATES=1; REVERSE=1; MANAGE=17; TRACE=1; RP_INVERT=5; EP_INVERT=10}
./sim/run.ps1 controller -CompileOnly -Parameters @{G=4; N=1; W=32; F1=62500; F2=125000; F3=250000; F4=500000; POWER=1; L1_TIMER_PORT=1; POWER_CYCLE=2; MARGIN_DWELL=1; WRITE_COUNT=65; STREAM_MSI=1; HOST_ENUM=1; TRACE=1}
python sim/host_probe.py
```

### 反接链路上的窗口变化和唤醒

在 v0.294.0 对应的 RTL 上，RP 支持 Gen5 ×4，EP 支持 Gen4 ×8，反向接通四条通道，协商到 Gen4 ×4。每通道 16 位。Gen1 和 Gen2 使用 500 MHz，Gen3 和 Gen4 使用 1 GHz。每次切速执行完整握手。均衡往返延迟设为 99 μs，选定通道在前一到两次评估失败后重试。

RP 在第 7,150,001 拍、EP 在第 7,150,003 拍进入 DL_Active，仿真时刻分别为 13.2823495 ms 和 13.2823515 ms。枚举、BAR、读返回边界、双向 DMA、MSI 和接收机裕量均通过。两端在 Non-Posted 头额度用完时仍能发送 Posted 写。RP 暂停应用交付期间，依次改变总线主控、地址窗口、MPS 和电源状态，五笔排队写中三笔按序交付，其余两笔报告 UR。双向各用一个写包和一个完成包传送 256 B。

```powershell
./sim/run.ps1 controller -Parameters @{G=4; RP_MAX=5; EP_MAX=4; N=4; RP_LANES=4; EP_LANES=8; W=16; ALL_RATES=1; F1=500000; F2=500000; F3=1000000; F4=1000000; REVERSE=1; RP_INVERT=5; EP_INVERT=160; EQ_RTT=99000; RETRY_EQ=1; PAYLOAD=256; RP_CPL=32; WINDOW_GUARD=1; POSTED_BYPASS=1; POWER=0; TRACE=1}
```

另一组较早的开发快照以 v0.277.0 为基础，加入均衡计时和 P2 异步接收检测的开发稿。反接 Gen4 ×2、32 位 PIPE 和 500 MHz 下，首次枚举和唤醒后重新枚举各等待 100 ms，进入和退出 D3hot 各等待 10 ms，合计 110,000,000 个等待周期。双向各写 11,136 B，用时分别为 1,838 和 2,097 拍，EP 同时发送 87 份 MSI。D3hot 下完成 32 次 PMCSR 读，随后在进入 P2 前给出一个时钟的本地唤醒脉冲。EP 从物理引脚 1 发送 Beacon，重新枚举并完成 DMA。全程约 224 ms 仿真时间。

```powershell
./sim/run.ps1 controller -Parameters @{G=4; RP_MAX=5; EP_MAX=4; N=2; W=32; POWER=1; EARLY_WAKE=1; REMOTE_WAKE=1; PM_POLL=1; REVERSE=1; RP_INVERT=2; EP_INVERT=1; EQ_RTT=99000; RETRY_EQ=1; ALL_RATES=1; HOST_TIMING=1; POSTED_BYPASS=1; STREAM_MSI=1; WRITE_COUNT=87; TRACE=1}
```

### Gen5 全宽端口的完整等待

对 v0.161.0 的反接 Gen5 ×16 控制器，外部主机在首次下游配置前等满 100 ms。在 1 GHz 的 PCLK 设置下连续推进 100,000,000 拍，每拍都检查两端保持 L0、DL_Active 以及相同的 PCLK 档位。期间继续运行 SKP、流控及链路计时器。等待结束才开始[枚举与双向收发](peer.md#全宽链路等待一亿拍后枚举)。

这里的 100 ms 由控制器时钟周期和速率编码确定。当时的仿真器使用固定的抽象时钟，运行这组用例的实际耗时约 7 小时。测试用例关闭了后续电源管理流程。下方的 L1 计时和停钟测试使用独立场景。

[v0.208.0](https://github.com/Meursualt/pcie5-mac/tree/v0.208.0) 的反接 Gen5 ×16 双端模型还使用实际 PCLK 周期，从进入 DL_Active 到首次配置同时核对 100,000,000 拍与 100,000,000,000 ps。主机执行 71 次 RP 本地访问和 77 次下游 Type 0 访问，分配 4 KiB BAR0，基址为 `0x190000000`。

| 阶段 | 观测结果 |
| --- | --- |
| 双向连续写入 | 每向 2,049 笔，每笔 128 B。RP 到 EP 用 5,763 拍，EP 到 RP 在写入之间交替发送 MSI，共用 9,267 拍。主机含枚举共收到 2,050 次 EP 中断 |
| 两笔并发的 4 KiB 读 | 以 128 B 为边界，共核对 64 份完成数据 |
| 两段 1 ms 的 UpdateFC 计数 | 普通模式，RP 和 EP 的 Posted 与 Non-Posted 各 34 次。启用 Extended Synch 后各 8 次 |
| 软件电源管理 | 在 L1 和返回 L0 后各等待 10,000,000 拍，即 10 ms。三次退出 L1 时两类额度更新都在 1 ns 内启动。最终核对 RP 的 Lane 0 和 EP 的 16 条通道执行 L2 唤醒 |

本次等待共计 122 ms。以下参数配合该标签的双端模型和 `python sim/host_probe.py` 使用。

```powershell
./sim/run.ps1 controller -CompileOnly -Parameters @{N=16; G=5; W=32; REVERSE=1; F1=62500; F2=250000; F3=250000; F4=500000; ALL_RATES=1; POWER=1; HOST_TIMING=1; HOST_ENUM=1; SEQUENTIAL=1; RP_INVERT=42330; EP_INVERT=23205; RETRY_EQ=1; CHECK_HINTS=1; STRESS=1; POSTED_BYPASS=1; STREAM_MSI=1; WRITE_COUNT=2049; MANAGE=17; PM_RESTART=1; TRACE=1}
python sim/host_probe.py
```

### 双端桥电源切换

[控制器用例](../sim/tb_controller.sv)的 `MANAGE=21` 在 Gen1 ×2 上验证[根端口处于 D3hot 时的下游访问](transaction.md#根端口处于-d3hot-时的下游请求)。先枚举、写入并读回 BAR0，依次把 EP 和 RP 置于 D3hot。主机请求读取下级总线配置、写入直连设备配置、读取内存以及读写 I/O。这五笔访问在本地各返回一份 UR。另一笔 Posted 写通过 `req_error` 拒绝。检查 RP 事务层没有提交下游请求，EP 也没有收到这些包。

本地请求会触发一次 L1 唤醒。等链路再次进入 L1 后，先恢复 RP 的 D0，再通过配置写恢复 EP 的 D0。配置内容、BAR0 原有数据和新写读回都正确。按 62.5 MHz PCLK 计，上电的 100 ms 和四次切换各 10 ms 共等待 8,750,000 拍。

```powershell
./sim/run.ps1 controller -Parameters @{G=1; N=2; W=32; MANAGE=21; HOST_TIMING=1}
```

### 写入和读回复的交付顺序

[双端控制器测试](../sim/tb_controller.sv)的 `MANAGE=20` 让 EP 暂停接收两笔来自 RP 的写入。EP 在收到第一笔写后发出两笔读，在收到第二笔写后又发出两笔读。四个地址相隔 128 B，数据从 `5A000000h` 到 `5A000003h`。

第二批读复用 Tag 0 和 1。四份返回数据都已校验时，应用仍在等待第一笔写入。第一笔写握手后只放行前两份，第二笔写握手后再放行后两份。应用逐份核对编号、字节数、地址低位和数据。这里的时间从第一笔 Posted 进入接收队列起算，测试为写入交付留出 4 μs，§2.3.1 的正常接收要求还包括[额度返回](transaction.md#处理对端访问)。

| 链路 | 每通道 PIPE | 四份回复校验完毕 | 两笔写入均已交付 |
| --- | ---: | ---: | ---: |
| Gen3 ×1 | 8 位 | 217.5 ns | 225 ns |
| 反接 Gen5 ×8 | 32 位 | 41.5 ns | 49 ns |

```powershell
./sim/run.ps1 controller -Parameters @{G=3; N=1; W=8; MANAGE=20; RP_INVERT=1; ALL_RATES=1}
./sim/run.ps1 controller -Parameters @{G=5; N=8; W=32; MANAGE=20; REVERSE=1; RP_INVERT=51; EP_INVERT=170; ALL_RATES=1}
```

#### 同一笔读的两段分别等待写入

`MANAGE=20 STRESS=1` 让 EP 读取主机地址 42001000h 起的 256 B。RP 的最大载荷为 128 B。第一段到达后，RP 应用已经读出第二段，暂时保留这份应答。EP 把后 128 B 改写，再让 RP 交出已采样的数据。EP 在两份结果仍留在队列里时复用 Tag 0，重读后 128 B。

RP 在第一段之前、两段之间、新读之前分别向 EP 写入一笔通知。台架逐笔放行通知，每次只应交付一份结果。三份数据依次为首段、保存的旧尾段、改写后的新尾段。前两份应用编号相同，与第三份相差 1。旧尾段的值由主机 RAM 的采样时刻决定。

每组先用 64 B 再用 128 B 的 RCB。EP 对第一笔读分别预留 4 和 2 个槽，对新读分别预留 2 和 1 个槽。两轮线上均按 128 B 分段。下表从第一笔通知在 EP 入队算起，每格依次为三份结果入队、第三笔通知交付的时间，单位 ns。

| 链路 | 每通道位宽 | 64 B 边界 | 128 B 边界 |
| --- | ---: | ---: | ---: |
| Gen1 ×1 | 32 | 2918 / 2960 | 2918 / 2952 |
| Gen2 ×2 | 16 | 870 / 908 | 870 / 908 |
| Gen3 ×8 | 8 | 135.5 / 146 | 137.5 / 148 |
| Gen4 ×16 | 32 | 133 / 154 | 129 / 146 |
| Gen5 ×4 | 32 | 92.5 / 102 | 93.5 / 104 |

```powershell
./sim/run.ps1 controller -Parameters @{G=1; N=1; W=32; MANAGE=20; STRESS=1; PAYLOAD=128; POWER=0; RP_INVERT=1; EP_INVERT=1; F1=250000}
./sim/run.ps1 controller -Parameters @{G=2; N=2; W=16; MANAGE=20; STRESS=1; POWER=0; REVERSE=1; RP_INVERT=2; EP_INVERT=1; ALL_RATES=1}
./sim/run.ps1 controller -Parameters @{G=3; N=8; W=8; MANAGE=20; STRESS=1; POWER=0; REVERSE=1; RP_INVERT=165; EP_INVERT=90; ALL_RATES=1}
./sim/run.ps1 controller -Parameters @{G=4; N=16; W=32; MANAGE=20; STRESS=1; POWER=0; RP_INVERT=21930; EP_INVERT=49980; RP_DELAY=1; ALL_RATES=1}
./sim/run.ps1 controller -Parameters @{N=4; G=5; W=32; MANAGE=20; STRESS=1; POWER=0; PAYLOAD=128}
```

### 两笔读请求同时超时

[v0.221.0 的原场景](https://github.com/Meursualt/pcie5-mac/blob/v0.221.0/docs/integration.md#两笔读请求同时超时)故意让 EP 应用阻塞超过 20 ms。当时连已到达的回复也会等待前一笔写。现在 `MANAGE=20` 按上节检查已到达的回复。两笔请求真正缺少回复时的超时仲裁、迟到包丢弃和 Tag 再分配见[同时超时后的 Tag 复用](transaction.md#同时超时后的-tag-复用)。

## 关机和重新上电

按 Base 5.0 §5.3.3.2.1，平台电源管理器发出关机请求后要设置超时，推荐限值为 1 至 10 ms。`turn_off_ack` 表示关机消息应答，`pclk_stop_ok` 允许停止 PIPE 时钟。正常情况下，平台在观察到所管理的所有链路进入 L2/L3 Ready 后，至少再等 100 ns 才能移除参考时钟和主电源。超时则可直接继续关机。计时应由平台常开电源域承担。

`tb_controller` 在 `POWER=1` 时可用下列方式模拟平台操作。两种关机场景都用基本复位模拟主电源移除和恢复，检查停钟许可、端接、链路状态和配置复位，再从 Gen1 重新训练、枚举、访问 BAR 并发起 DMA。电压斜率和外部复位约束应在平台上验证。

- `POWER_CYCLE=1` 等待关机应答和双端 L2/L3 Ready，按当前 PCLK 向上取整等待 100 ns，再停 PCLK，在时钟停止时拉低复位。反接 Gen5 ×2 完成了两轮逐代训练。Gen2 ×1 采用 8 位 PIPE 和固定 500 MHz PCLK，Gen1 ×1 在 62.5 MHz 下完整计时，两次上电后各等 6,250,000 拍再访问配置空间。
- `POWER_CYCLE=2` 注入故障，让设备端一笔写入的等待时间超过正常工作的 10 μs 限制，确认 PME_Turn_Off 已到达并排在这笔写入之后。主机端确认数据链路层已经应答，但仍未收到 PME_TO_Ack。平台从发出消息起等满 1 ms 后复位。反接 Gen5 ×2 在 L0 等待 1,000,000 拍后完成了重建。
- 默认的 `POWER_CYCLE=0` 保留主电源，仅停止 PCLK，再验证唤醒。

```powershell
./sim/run.ps1 controller -Parameters @{N=1; G=1; W=32; HOST_TIMING=1; POWER_CYCLE=1; WRITE_COUNT=32}
./sim/run.ps1 controller -Parameters @{N=2; G=5; REVERSE=1; SEQUENTIAL=1; POWER_CYCLE=1}
./sim/run.ps1 controller -Parameters @{N=2; G=5; REVERSE=1; SEQUENTIAL=1; POWER_CYCLE=2; WRITE_COUNT=128; RP_INVERT=1; EP_INVERT=2; PM_RESTART=1}
```

额外的完整计时场景也在双端数字模型中运行。表中只统计主机等待时钟，链路训练、包传送和复位另行计时。

| 场景 | 等待段 | PCLK 周期数 | 检查结果 |
| --- | --- | ---: | --- |
| Gen1 ×1、62.5 MHz、管理模式 2 | 首次上电、热复位和断电重启各 100 ms，进出 D3hot 各 10 ms | 20,000,000 | 次级复位仅清除 EP 配置，断电重启后两端恢复默认值，BAR 及 DMA 恢复 |
| Gen5 ×2 反接、1 GHz | 两次上电各 100 ms，进出 D3hot 各 10 ms | 220,000,000 | 每向写入 32 KiB，进入 L2/L3 Ready 后断电重启，重新枚举并完成双向访问 |

### 关机应答与先到的写请求

按 Base 5.0 §5.3.2.3、§5.3.3.2.1，RP 等事务层按 Posted 顺序处理完 `PME_TO_Ack`，并确认发送重放队列已排空，才回应 `PM_Enter_L23`。数据链路层对这个 TLP 的 Ack 可以先到。在应用暂缓接收更早的一笔写时，PM_PME 和关机应答都可能还在队列中。此时接收队列继续工作。

[电源协商功能测试](../sim/tb_pm_fence.sv)连接 Gen5 ×8 的数据链路层、事务层和电源控制，模拟物理层退出 L0 以及收到 EIOS。对端先用 NAK 触发关机消息重放，再让写入、PM_PME、PME_TO_Ack 同时排队。分别检查中途进入 Recovery 后重新协商、连续 3,016 拍请求后放行写入。首次及后续 PM_Request_Ack 都在写入执行一次、Root Status 与中断更新且关机应答生效之后发出。在 EIOS 命中当拍验证发送端有能力接受应答，却已停止发送。功能台刻意将 L0 延长三拍，期间也没有多发确认。

```powershell
./sim/run.ps1 pm_fence -Parameters @{RESTART=1}
./sim/run.ps1 pm_fence -Parameters @{RESTART=0}
```

## 在 D3hot 连续读电源状态

单功能 EP 收到让设备进入 D3hot 的 PMCSR 写请求时，电源状态和写完成包在同一拍生效。完成端一次保存一份响应。EP 先把写完成包交给数据链路层，核对扣除该包后的可用额度和在途请求，再暂停调度新 TLP。之前发出的包仍可重放。最后一个确认到达后，EP 开始发送 PM_Enter_L1。

唤醒回到 L0 且仍处于 D3hot 时，控制器给对端留出两个微秒计时脉冲的请求窗口。读 PMCSR 会得到响应，也会保留已累计的时间。因此连续读取仍允许 EP 在两笔响应之间发起 L1。协商期间积压的包保留在发送端，进入 L1 后可立即触发唤醒。L2/L3 Ready 仍等所有待发 TLP 和关机应答。

`PM_POLL=1` 让 RP 在唤醒后连续发起配置读，逐笔核对响应状态、标识和 PMCSR 值 `0000000Bh`。EP 要在持续轮询时回到 L1。随后主机恢复 D0。反接的 Gen5 ×2 使用每通道 16 位 PIPE，先用重训练打断一次休眠协商。在连续 133 次读取期间 EP 再次进入 L1，后续断电复位、重新枚举、BAR 和 DMA 均通过。这里缩短了软件等待，读取次数取决于仿真时序。

```powershell
./sim/run.ps1 controller -Parameters @{N=2; G=5; W=16; POWER=1; REVERSE=1; RP_INVERT=1; EP_INVERT=2; PM_POLL=1; PM_RESTART=1; POWER_CYCLE=1; ALL_RATES=1; TRACE=1}
```

反接 Gen1 ×4 的场景使用 [v0.271.0](https://github.com/Meursualt/pcie5-mac/tree/v0.271.0) 和 62.5 MHz PCLK。主机先等 6,250,000 拍再枚举，写入 D3hot 后在 L1 等 625,000 拍，回到 D0 后再等 625,000 拍。三段实测分别为 100、10、10 ms。协商中断后恢复，EP 在 6 次 PMCSR 读期间重返 L1。最后完成 L2 唤醒。

```powershell
./sim/run.ps1 controller -Parameters @{N=4; G=1; W=32; POWER=1; REVERSE=1; RP_INVERT=9; EP_INVERT=6; PM_POLL=1; PM_RESTART=1; HOST_TIMING=1; TRACE=1}
```

## 停钟与唤醒

按 Base 5.0 §5.2 和 §5.3.2.1，RP 收到进入请求的当拍停止调度新 TLP。EP 收到 PM_Request_Ack、RP 收到对端 EIOS 的当拍，各自停止发起新 DLLP，发完已经开始的包。协商被 Recovery 打断时，RP 重新等待请求，EP 优先恢复原先的 L1 或 L2/L3 Ready 协商。只有实际完成双向空闲序列交换，才会在后续唤醒时恢复普通业务。

`tb_pm` 分别打断等待链路 ACK、重复进入请求、已确认但尚未收到 EIOS 的阶段。`tb_controller` 的 `PM_RESTART=1` 在 RP 收到第一次请求时发起重训练，在第二次进入请求到达的同一拍排入配置读。Gen1 ×1、反接 Gen2 ×2 和反接 Gen5 ×4 均已检查先进入 L1、再自动唤醒并返回 D3hot 的 PMCSR。

```powershell
./sim/run.ps1 controller -Parameters @{N=4; G=5; W=32; REVERSE=1; PM_RESTART=1; REMOTE_WAKE=1}
```

按 Base 5.0 §3.2、§4.2.6.5、§5.3.2 和 PIPE 5.1 §8.3，发起端送完 EIOSQ 后先关闭发送，接收端在 P0 等待对端的 EIOS。握手后，L1.Idle 使用 P1，保持 PCLK。进入 L2/L3 Ready 后使用 P2，等待平台实际移除电源、复位或恢复链路。准备期间 `link_up`、`dl_active` 和配置保持，业务传输暂停。

将 `pclk_stop_ok` 和 `pclk_wake_req` 接到独立供电、独立时钟的外部时钟管理器。

1. 每条通道完成 P2 的 PhyStatus 握手后，控制器在 PCLK 上升沿置位 `pclk_stop_ok`。外部时钟管理器确认许可、复位已解除且无唤醒请求后，使用无毛刺时钟门控停止 PCLK。
2. `pclk_wake_req` 是异步电平。P2 期间，本地 `wake`、撤销 `enable` 或指定通道的 RxElecIdle 下降会触发请求。RP 监听逻辑 0 号通道，在线缩宽后对应保留的最低物理引脚。EP 监听全部可能成为 0 号通道的引脚，包括当前闲置的通道。依据为 Base 5.0 §4.2.6.8.1 和 PIPE 5.1 §8.12。外部常开逻辑负责捕获唤醒并恢复稳定时钟。请求优先于停钟许可，复位期间也要恢复 PCLK。
3. 保持本地 `wake` 到停钟许可撤销。RP 收到本地请求或 Beacon 后回到 Detect。EP 收到电气空闲退出才回到 Detect。两端各自在进入 Detect 时清除链路状态，经 P0 回到 Gen1。双向空闲时按 P1 路径检测，持续有载波时可选用 [P2 检测](phy.md#p2-异步接收检测)。常开域应维持时钟至控制器撤销停钟许可，并保证进入 Detect 前主电源稳定。

[独立对端的主动唤醒检查](peer.md#有待发请求时主动退出-l1)分别让主机端在没有 NPH 时挂起配置读、设备端在协商中暂存 UR 完成包。检查进入 P1 后，即使对端持续电气空闲，本端仍会主动恢复链路。

### 对端还未进入空闲时中止休眠

按 Base 5.0 §4.2.6.7、§5.2、表 8-7 和 PIPE 5.1 §8.19，MAC 发完表示进入电气空闲的序列（EIOSQ）后，要给 PHY 留出进入空闲和保持空闲的时间。旧版在等待对端期间一收到恢复请求就回到训练。在 Gen1、32 位、250 MHz 下，`TxElecIdle` 可能一次也没被有效采样。

控制器记住单拍的恢复请求。最后一个 EIOSQ 数据字送出后至少等待三格 16 ns 再启动恢复，覆盖最长 16 ns 的命令采样等待、8 ns 建立和 20 ns 最短空闲。Gen3 至 Gen5 若在等待期间报告数据流定界错误，控制器在 P0 保留恢复请求。即使此时收到了对端的 EIOS，也先处理错误，再重新协商。软件写入的重训练命令继续按[休眠握手期间的规则](#休眠握手期间写入重训练命令)处理。

[独立 PIPE 对端](peer.md#休眠确认与接收错误相遇)还覆盖发送 EIOSQ 之前和期间发生的错误。如果接收错误和 PM_Request_Ack 同拍到达，端点结束当前数据流并进入恢复。在高速链路上，只要首个 EIOS 字还未送出，已经寄存的定界错误就可以将它换成 EIEOS。如果 EIOSQ 已起发，则先发完整组。

接收端记住任一活动通道的 EIOS，继续处理对齐队列里的数据和结束标记。慢通道仍有可能送达数据时，控制器等到解帧器给出结果。一条已停止接收的通道若留下无法配对的标记，控制器会检查已识别的坏有序集。仅有孤立标记时允许正常入睡。此时接收有效信号可能比同步后的电气空闲指示更早撤销。

[双端 PHY 场景](../sim/tb_link.sv)在 EP 进入等待的首拍打断休眠，逐字检查 EIOSQ、空闲、恢复前导和两端以原速率返回 L0。下表为 ×1、32 位接口在 PIPE 引脚上观察到的时间。串行侧还需结合目标 PHY 的延迟实测。

| 代际 | PCLK | EIOSQ 有效字 | 空闲时长 |
| --- | ---: | ---: | ---: |
| Gen1 | 62.5 MHz | 1 | 64 ns |
| Gen1 | 250 MHz | 1 | 40 ns |
| Gen2 | 250 MHz | 2 | 48 ns |
| Gen3 | 250 MHz | 4 | 52 ns |
| Gen4 | 500 MHz | 4 | 50 ns |
| Gen5 | 1 GHz | 4 | 49 ns |

Gen1 和 Gen2 在等待时可能遇到一个短暂的恢复请求。请求持续有效时，控制器选择恢复。请求已经撤销、且对端的 EIOS 在等待结束前到达时，控制器接受 EIOS，继续进入 P1。

`ABORT_PM=2` 在 250 MHz 下逐通道检查 EIOSQ，并从 EP 最后一个发送字计时。Gen1 ×2 反序连接在 40 ns 后识别到对端的 EIOS，Gen2 ×2 正序连接在 24 ns 后识别到。此时单拍请求已经撤销，控制器仍记着这次请求。两组的 EP 和 RP 都进入了 P1。使用此对端模型时，Gen1 默认的 62.5 MHz 会让往返时间超出窗口。

```powershell
./sim/run.ps1 link -Parameters @{MAX_GEN=5; PEER_GEN=5; ABORT_PM=1}
./sim/run.ps1 link -Parameters @{N=2; MAX_GEN=1; PEER_GEN=1; FLOOR=250000; REVERSE=1; ABORT_PM=2}
./sim/run.ps1 link -Parameters @{N=2; MAX_GEN=3; PEER_GEN=2; FLOOR=62500; PCLK_GEN2_KHZ=250000; ABORT_PM=2}
```

#### 休眠前的接收错误

Gen1 和 Gen2 在发出本端 EIOS 之前，如果已有待处理的接收错误，LTSSM 优先进入 Recovery。此时解偏斜队列可能还有故障前的有效数据。状态机先停止休眠流程，链路层等到前面的字节交付后再处理错误。EIOSQ 已开始发送时仍遵循上面的完成和等待规则。

[双端 PHY 台架](../sim/tb_link.sv)将一个实际发出的 SKP 提前一个符号并延长一个符号，保留奇数通道的一拍延迟。通道 0 的四个 K.SKP 伴随 `RxStatus=111`，它之前的三个有效空闲字符仍需交付。两种碰撞都检查了故障后的状态转移、剩余字符与 K00、两端保持 P0、恢复前没有发送 EIOS、返回原速以及双向各 96 拍数据。

| `RX_PM` | 错误发生的时机 | EP 下一状态 | 连接 |
| --- | --- | --- | --- |
| 1 | L0 收到休眠请求 | RC_EXIT | Gen1 ×2 正接、Gen2 ×2 反接 |
| 2 | PM_EXIT 完成停发 | RC_LOCK | Gen2 ×4 正接、Gen1 ×4 反接 |

```powershell
./sim/run.ps1 link -Parameters @{MAX_GEN=2; PEER_GEN=2; N=2; REVERSE=1; RX_PM=1}
./sim/run.ps1 link -Parameters @{MAX_GEN=1; PEER_GEN=1; N=4; REVERSE=1; RX_PM=2}
```

#### 休眠入口的状态机证明

[状态机模型](../formal/pm_entry.sv)从 L0 接受休眠握手的那一拍开始。EP 收到确认，RP 至少在一条活动通道上收到 EIOS。保留实际 LTSSM，使用两条 32 位 PIPE 通道。允许 Gen1 至 Gen5 及各自可选的固定 PCLK，通道独立报告训练、EIOS、失锁及电气空闲。发送端按字提交，排空数据可停顿任意拍。封包、解帧和物理通道的实际交互另见[独立 PIPE 对端](peer.md#休眠确认与接收错误相遇)。

模型按时钟周期独立累计空闲纳秒数，核对已发出的 EIOS 字数和首次出现错误的位置。高速链路在起发前可转为 EIEOS。已经开始的 EIOSQ 要先发完，随后等待至少 48 ns 才进入 Recovery.RcvrLock。此前已识别的接收错误、仍在解偏斜队列里的数据、以及收到 EIOS 后的通道失锁分别处理。Gen1 和 Gen2 另核对短暂请求撤销后及时到达的对端 EIOS。低速路径的 `pm_rx_pending` 表示已发现截断，还有旧数据等待交付。高速路径的同名输入也可表示完好的在途数据，单凭这个输入只会推迟入睡。

两种角色的 6 步基础检查和时序归纳均通过。覆盖搜索在 58 步内找到 EP 的 18 个场景和 RP 的 15 个场景，包括 Gen5 在等待期间仅出错一拍、RP 只在第二条通道收到 EIOS。证明检查每一步决策，允许对端或发送端无限期停顿。

单独排除其他错误来源后，两端都覆盖了低速截断与 L0 休眠握手同拍、与 PM_EXIT 排空同拍的情况。Gen1 EP 在 250 MHz 下还覆盖了已进入 PM_EIOS、首个 EIOS 字尚未被接受时到达的截断。该路径在第 2 步到达。对应的[独立对端场景](peer.md#低速休眠确认后紧跟坏-skp)在 PIPE 测得 40 ns 空闲。48 ns 是从最后一个 EIOS 字算起的最短等待时间。40 ns 是从 PHY 采样发送空闲指令算起的实测值。

```powershell
yosys -s formal/pm_entry.ys
foreach ($role in 'ep','rp') {
    $model = "build/pm_entry_${role}.smt2"
    yosys-smtbmc -s bitwuzla --presat -t 6 $model
    yosys-smtbmc -s bitwuzla -i -t 6 $model
    yosys-smtbmc -s bitwuzla -c -t 58 $model
}
```

### 进入 P1 或 P2 时的唤醒

一条通道已经确认电源切换，另一条还在等待时，本地请求或对端活动可能只出现一次。控制器从 L1.Idle 或 L2.Idle 的第一拍起保存已同步的本地请求，单独记住侦听窗口内的远端活动。等全部通道确认后再执行相应动作。离开当前状态或复位时清除记录。依据为 Base 5.0 §4.2.6.7.2、§4.2.6.8.1–2、表 8-7 和 PIPE 5.1 §8.3、§8.10、§8.12。

| 状态 | 远端活动的采样范围 | 全部通道确认后的动作 |
| --- | --- | --- |
| L1.Idle | 任意已配置通道 | 本地或远端唤醒都进入 Recovery.RcvrLock。高于 Gen1 时先满足最短停留时间，设计取 48 ns |
| L2.Idle，RP | 进入状态满 64 ns 后的逻辑通道 0 | 本地或远端唤醒都进入 Detect |
| L2.Idle，EP | 进入状态满 64 ns 后，所有可能成为逻辑通道 0 的引脚 | 远端活动优先进入 Detect。仅有本地请求时进入 L2.TransmitWake，在 P2 发送 Beacon |

这里的 64 ns 是本实现选择的侦听起点。PCLK 运行时，外部 `wake` 经过两级同步，脉冲要能被采到。PCLK 停止期间，外部常开逻辑仍须捕获并保持请求，直到控制器撤销停钟许可。

[双通道功能测试](../sim/tb_pipe_pm_wake.sv)用 Gen1 ×2、32 位 PIPE、62.5 MHz PCLK，错开两条通道的 PhyStatus。远端场景检查 128 ns 的活动和 RP 的通道选择。本地场景检查单拍请求、两种来源同时到达及侦听起点前后相邻的两个采样边沿。[双端控制器](../sim/tb_controller.sv)另用 Gen5 ×4 反向接线，在 EP 进入 P2 前给一拍唤醒。检查 EP 从物理引脚 3 发出 Beacon、RP 退出低功耗、双方重新训练、重新枚举及 BAR 和 DMA 读写。

```powershell
./sim/run.ps1 pipe_pm_wake -Parameters @{ROOT=0}
./sim/run.ps1 pipe_pm_wake -Parameters @{ROOT=1}
./sim/run.ps1 pipe_pm_wake -Parameters @{ROOT=0; LOCAL=1}
./sim/run.ps1 pipe_pm_wake -Parameters @{ROOT=1; LOCAL=1}
./sim/run.ps1 controller -Parameters @{N=4; G=5; W=32; EARLY_WAKE=1; POWER=1; REVERSE=1; RP_INVERT=5; EP_INVERT=10; STRESS=1; SEQUENTIAL=1; F1=250000; F2=250000; F3=500000; F4=500000; ALL_RATES=1}
```

### L1 中的 100 ms 计时

先查实际 PHY 在 L1 时的接收端直流阻抗。按 Base 5.0 §4.2.6.7.2，若满足 2.5 GT/s 的 ZRX-DC 要求，推荐保持 `L1_100MS_TIMEOUT=0`，可以一直等到有业务或对端唤醒。若达不到这个要求，设为 1。此时只在实际运行于 Gen3、Gen4 或 Gen5 的链路上启动定时恢复。各端按自己的 PHY 单独设置。

训练状态机复用已有的 16 ns 计数。启用该参数且最高代际至少为 Gen3 时，计数器从 22 位加到 23 位。每次进入 L1.Idle 重新计时，[时钟余量](phy.md#时钟偏差与训练计时)使 100 ms 门限对应 6,350,000 个计数周期，标称 101.6 ms。达到门限时，PHY 已就绪则在下一次 PCLK 边沿进入 Recovery.RcvrLock。PHY 仍忙时保留到期状态。等待期间若有其他唤醒源，仍按正常的 L1 退出条件提前恢复。

| 模块场景 | PCLK | L1.Idle 预期周期 | 退出条件 |
| --- | ---: | ---: | --- |
| Gen1，启用 | 62.5 MHz | 9,375,000 | 150 ms 后主动请求 |
| Gen2，启用 | 125 MHz | 18,750,000 | 150 ms 后主动请求 |
| Gen4，启用 | 500 MHz | 50,800,000 | 100 ms 门限到期 |
| Gen5，启用 | 1 GHz | 101,600,000 | 100 ms 门限到期 |
| Gen5，关闭 | 1 GHz | 150,000,000 | 150 ms 后主动请求 |

```powershell
./sim/run.ps1 recovery -Parameters @{L1_GEN=2; L1_TIMER=1}
./sim/run.ps1 recovery -Parameters @{L1_GEN=5; L1_TIMER=1}
./sim/run.ps1 recovery -Parameters @{L1_GEN=5; L1_TIMER=0}
```

带时钟余量的 Gen3 ×8 双端场景在 v0.272.0 的开发稿测得，使用反接、32 位 PIPE 和 250 MHz PCLK。EP 等待 25,400,000 拍，恰为 101.6 ms，退出后速率和 D3hot 保持。四次退出 L1 时两端都在 4 ns 内开始 UpdateFC，EP 在连续 27 次 PMCSR 读取期间再次进入 L1。主机另按 100、10、10 ms 三段实际等待，最终核对 L2 唤醒引脚。下列参数可用于相同场景。

```powershell
./sim/run.ps1 controller -Parameters @{N=8; G=3; W=32; REVERSE=1; L1_TIMER_PORT=1; POWER=1; HOST_TIMING=1; PM_POLL=1; RP_INVERT=91; EP_INVERT=174; ALL_RATES=1; TRACE=1}
```

双端控制器用 `L1_TIMER_PORT=0` 单独打开 RP 的计时，设为 1 时单独打开 EP，默认 -1 时都关闭。以下 Gen3 ×1、Gen4 ×2 和 Gen5 ×1 的周期记录来自加入时钟余量之前的版本。在 Gen3 ×1 上，EP 于第 19,866 拍进入 L1.Idle，第 25,019,867 拍进入 Recovery.RcvrLock，RP 六拍后跟进。两端保留 DL_Active 和速率，EP 的 D3hot 状态保持，回到 L0 后 12 ns 内启动两类 UpdateFC。随后验证配置读唤醒、D0 返回和 L2 唤醒后的重新枚举、BAR 和 DMA。

```powershell
./sim/run.ps1 controller -Parameters @{N=1; G=3; W=32; TRACE=1; POWER=1; REMOTE_WAKE=1; STRESS=1; L1_TIMER_PORT=1; WRITE_COUNT=128; RP_INVERT=1}
```

再用反接的 Gen4 ×2 单独打开 RP 计时。RP 在 500 MHz 的第 20,905 拍进入 L1.Idle，计满 50,000,000 拍后在第 50,020,906 拍进入 Recovery.RcvrLock。EP 在七拍后跟进。第 50,021,176 拍两端均已回到 L0，保留 Gen4、DL_Active 和 EP 的 D3hot。两端在各自退出后 4 ns 内启动 UpdateFC。随后 EP 从引脚 1 发出 Beacon，唤醒后重新枚举，BAR 和 DMA 读写通过。

```powershell
./sim/run.ps1 controller -Parameters @{N=2; G=4; W=32; L1_TIMER_PORT=0; WRITE_COUNT=256; STRESS=1; POSTED_BYPASS=1; POWER=1; REMOTE_WAKE=1; REVERSE=1; RP_INVERT=1; EP_INVERT=2; SEQUENTIAL=1; TRACE=1}
```

Gen5 ×1 的双端仿真使用 v0.192.0 和 1 GHz PCLK。初次建链后，外部主机等待 100,000,000 拍，完成 71 次本地配置访问和 77 次下游配置访问。两端各写入 131,200 B，EP 在数据写之间交替发送 1,025 次 MSI，另有一笔初始 MSI。两笔 4 KiB 并发读取的 64 个完成包逐一核对。

| 事件 | PCLK 编号或时长 | 检查 |
| --- | ---: | --- |
| EP 进入 L1.Idle | 100,075,049 | D3hot，数据链路有效 |
| EP 定时转入 Recovery.RcvrLock | 200,075,050 | 计足 100,000,000 拍后退出 |
| RP 跟进 | 200,075,056 | 两端保持 Gen5 |
| 双方回到 L0 | 200,075,195 | 各端在退出后 2 ns 内启动两类 UpdateFC |
| 再次进入 L1 和返回 D0 | 各 10,000,000 拍 | 进入请求中断后重发，排队的配置读触发唤醒 |
| EP 以 Beacon 唤醒 RP | 100,000,000 拍 | 重新建链后再等 100 ms，测试平台重配 EP 并核对 BAR 和 DMA |

本次以 `L1_TIMER_PORT=1`、`HOST_TIMING=1`、`HOST_ENUM=1`、`PM_RESTART=1` 和 `REMOTE_WAKE=1` 运行。L2 唤醒保留主电源。断电后由主机再次枚举的独立用例见[两轮主机访问](peer.md#断电后由主机重新枚举)。

[局部时序证明](../formal/l1.sv)以 0.25 ns 为单位，从任意初始状态和计数位置检查两种角色，每种角色分别启用和关闭计时。两条通道可独立退出电气空闲。证明同时检查两种唤醒请求在等待中的保留、离开状态时的清除、EP 的优先级及停钟许可。3 步基础检查和时序归纳均通过，5 步内命中全部 26 个局部覆盖点。覆盖七档 PCLK 的计数推进、进入时清零、到期时等待 PHY、主动唤醒以及过期后保持。由形式求解器从局部状态检查相邻两拍的关系，上表给出按当前门限换算的整段等待周期。

```sh
yosys -s formal/l1.ys
yosys-smtbmc -s bitwuzla -t 3 build/l1.smt2
yosys-smtbmc -s bitwuzla -i -t 3 build/l1.smt2
yosys-smtbmc -s bitwuzla -c -t 5 build/l1.smt2
```

在 Gen5 ×16、每通道 32 位、最大载荷 128 B、32 个 Tag 的 RP 通用综合中，启用计时后中间单元从 66,959 增至 66,961，最长组合路径仍为 63 级。

### 设备端发起唤醒

采用支持 Beacon 发送的 PIPE PHY 时，EP 在 P2 收到本地 `wake` 会进入 L2.TransmitWake。在本次协商的逻辑通道 0 拉低 TxElecIdle，数字发送器保持空闲，由 PHY 产生线上 Beacon。即便撤销 `wake`，EP 也会继续发送，直到接收器检测到对端退出电气空闲。EP 先恢复 TxElecIdle，下一拍才发起 P2 → P0。依据为 Base 5.0 §4.2.6.8.2 与 PIPE 5.1 §8.10、§8.12。

Beacon 发送与 P2 异步接收检测是两项独立的 PHY 能力。若系统依赖持续 Beacon 和随后的 Polling 唤醒对端，两个 PHY 均需声明异步接收检测支持，并在对应控制器设置 `ASYNC_DETECT=1`。启用异步检测后，[宽度协商失败返回 Detect](phy.md#宽度协商失败后的接收检测) 也可以在接收侧仍有信号时使用 P2。默认配置下，P1 检测仍需等候收发两侧都空闲。若 PHY 缺少 Beacon 发送能力，EP 在 P2 应保持 `wake` 为低，由平台唤醒主机。外部电源与时钟管理器要锁存短暂的唤醒指示并恢复时钟。EP 的本地请求仅用于指示发送 Beacon。主电源被移除后，重新上电按前文的基本复位流程处理。

`tb_recovery POWER=1` 覆盖对端 EIOS 早到、迟到和丢失。持续静默达到 128 μs 后进入 Recovery。`tb_pipe` 逐通道错开 PhyStatus 验证电源切换。`tb_controller` 在两端都允许停钟后暂停仿真时钟，并检查状态、地址和唤醒。默认由主机发起。`REMOTE_WAKE=1` 只向 EP 给出本地请求，经过数字通道将 EP 的 Beacon 传到 RP，核对引脚、重新枚举、BAR 和 DMA 读回。反接 Gen5 ×4 经物理引脚 3 唤醒 RP，随后重新协商到 Gen5 ×4。

另一次 Gen1 ×2 测试先切断设备到主机方向的物理通道 0，链路缩为 ×1。两端的逻辑通道 0 都落在引脚 1。设备从引脚 1 唤醒主机。仿真通道在主机返回 Detect 后修复接线，两端恢复 ×2，重新枚举和双向读写通过。

Gen4 的 ×2 主机反接 ×4 设备时，设备端在 L0 及 L1 只接通高两条通道的端接。在 P2 逐个激活 EP 的四个引脚，检查每个引脚都能请求恢复时钟。在 RP 上只激活 0 号以外的引脚，恢复六拍时钟，检查仍然处于 L2。主机本地唤醒时，再从 EP 闲置的引脚触发退出，检查两端分别返回 Gen1 Detect。早期未加入时钟余量时，采用 16 位 PIPE 且由 EP 发起，设备端经过 125 MHz 下的 1,500,001 拍等待再次检测，完成第二次枚举和双向传输。

```powershell
./sim/run.ps1 controller -Parameters @{N=2; G=2; W=16; REVERSE=1; ALL_RATES=1}
./sim/run.ps1 controller -Parameters @{N=1; G=1; W=32; REMOTE_WAKE=1}
./sim/run.ps1 controller -Parameters @{N=2; G=1; W=32; REMOTE_WAKE=1; RP_INVERT=1; EP_INVERT=2; LANE_LOSS=1; WRITE_COUNT=32}
./sim/run.ps1 controller -Parameters @{N=4; G=5; W=32; REVERSE=1; REMOTE_WAKE=1; RP_INVERT=5; EP_INVERT=10; WRITE_COUNT=96}
./sim/run.ps1 controller -Parameters @{RP_LANES=2; EP_LANES=4; G=4; REVERSE=1; RP_INVERT=1; EP_INVERT=4; WRITE_COUNT=128; MANAGE=1}
./sim/run.ps1 controller -Parameters @{RP_LANES=2; EP_LANES=4; G=4; W=16; REVERSE=1; REMOTE_WAKE=1; RP_INVERT=1; EP_INVERT=4; WRITE_COUNT=64; MANAGE=1; ALL_RATES=1}
```

在反接 Gen5 ×16 上还验证了 8 位 PIPE 和固定 4 GHz PCLK 设置。每次切速都执行切频握手。双向各写 512 笔 128 B，两笔并发整页读共核对 64 份返回。三次退出 L1 时，EP 的两类 UpdateFC 都在最初两拍内交给发送定界器，第二份距首拍 250 ps。此处计时点为控制器内部发送握手，32 位 PIPE 输出端的独立测量见[外部对端](peer.md#从-l1-返回后的额度更新时间)。

```powershell
./sim/run.ps1 controller -Parameters @{G=5; N=16; W=8; FLOOR=4000000; REVERSE=1; EP_INVERT=21845; RP_INVERT=42330; PM_RESTART=1; POWER=1; POSTED_BYPASS=1; WRITE_COUNT=512; ALL_RATES=1; SEQUENTIAL=1; CHECK_HINTS=1; STRESS=1}
```

### 持续载波下的重新建链

设备发出 Beacon 后要继续发送，直到接收到主机的活动。主机发出 Polling TS1 时，刚醒来的设备也会看到持续的信号。两端均可在 P2 检测时，就能在保持发送空闲的条件下确认接收器，再回 P0 发送。接线与保持时间要求见 [P2 异步接收检测](phy.md#p2-异步接收检测)。

[物理层双端场景](../sim/tb_link.sv)分别驱动两个端口的 PCLK，使用同一参考时钟。两端在公共边沿换钟，整个场景保持时钟运行。各行从本端进入 Detect.Quiet 计到首个 Polling TS1。所有场景重新进入原速率、原宽度的 L0，双向各核对 96 拍数据。

| 发起方 | 链路及每通道 PIPE 位宽 | RP 检测 | EP 检测 |
| --- | --- | --- | --- |
| EP | Gen1 ×2，32 位 | P2，448 ns | P2，448 ns |
| EP | Gen2 ×2，32 位，Gen1 用 250 MHz，Gen2 用 125 MHz | P2，1,016,092 ns | P2，1,016,092 ns |
| RP | Gen5 ×4，32 位 | 双向空闲，走 P1 | P2，1,016,367 ns |
| EP | Gen5 ×8，16 位，逐级均衡 | P2，1,016,181 ns | P2，1,016,183.5 ns |

[完整控制器](../sim/tb_controller.sv)另行验证停钟、唤醒和重新枚举。此处 RP 和 EP 共用仿真 PCLK，接收空闲指示经过顶层两级同步。在 Gen2 ×2 反接、Gen1 频率高于 Gen2 的场景，设备进入 D3hot 后响应了 13 次 PMCSR 读取。进入 L2 后停钟，设备从物理引脚 1 唤醒主机。另一组 Gen5 链路用 ×4 主机和 ×8 设备，只接两条通道且反接。设备响应 78 次 PMCSR 读取，停钟后从物理引脚 7 唤醒主机。两端先后检测，部分通道命中后各等待 762,001 拍复查。两组均恢复原宽度，完成重新枚举、BAR 检查和双向 DMA。仿真 PHY 模拟 Beacon 的活动指示，实际波形和时钟恢复由目标 PHY 验收。

```powershell
./sim/run.ps1 link -Parameters @{BEACON=1; MAX_GEN=2; PEER_GEN=2; W=32; N=2; REVERSE=1; PCLK_GEN1_KHZ=250000; PCLK_GEN2_KHZ=125000}
./sim/run.ps1 link -Parameters @{BEACON=2; MAX_GEN=5; PEER_GEN=5; W=32; N=4; REVERSE=1; BYPASS=1}
./sim/run.ps1 link -Parameters @{BEACON=1; MAX_GEN=5; PEER_GEN=5; W=16; N=8; REVERSE=1; FLOOR=125000}
./sim/run.ps1 controller -Parameters @{G=2; N=2; W=32; POWER=1; REVERSE=1; EP_INVERT=2; RP_INVERT=1; PM_POLL=1; F1=250000; F2=125000; ALL_RATES=1; REMOTE_WAKE=1; POSTED_BYPASS=1; WRITE_COUNT=137; STREAM_MSI=1; RP_CPL=32}
./sim/run.ps1 controller -Parameters @{G=5; N=4; RP_LANES=4; EP_LANES=8; CONNECTED=2; W=32; POWER=1; REMOTE_WAKE=1; PM_POLL=1; REVERSE=1; RP_INVERT=1; EP_INVERT=128; RETRY_EQ=1; ALL_RATES=1; POSTED_BYPASS=1; WRITE_COUNT=113}
```

## PHY 要求

训练以全摆幅系数和 FOM 评价为基础。根据 PHY 的参数选择[固定表或动态预设](phy.md)和 `MIN_FOM`。Gen4、Gen5 的接收裕量测量采用独立误差采样器，左右、上下各支持 32 步，范围分别为 20% UI 和 50 mV。PHY 经 PIPE 5.1 §8.29 的消息上报采样数与错误数。接入不同 PHY 时，应按供应商的实参调整 `pcie_margin` 的步数、范围并据实设置能力位。裕量寄存器使用物理通道编号。

## 验证范围

数字通道模型处理接收检测、不同通道的延迟、时钟切换、PIPE 消息应答和采样命令。速率和物理定时按 PCLK 周期计数。该模型中的 FOM 和采样结果来自仿真激励。设计的引脚电气特性、接收容限、目标工艺时序及与外部设备的互操作性均需另行验证。

`tb_controller` 在下列组合完成两端枚举，核对 BAR、按 128 B 边界拆分的读、反向 DMA 读写、MSI 和电源握手。两组 Gen5 还运行了全窗口读写，连续写入 32 组不同的 128 字节数据，逐笔读回并比较全部 4096 字节。D3hot 期间先用配置读唤醒，检查能再次进入 L1，再用 D0 配置写唤醒。

| G | N | W | REVERSE | STRESS | 数字仿真 |
| --- | --- | --- | --- | --- | --- |
| 1 | 2 | 32 | 1 | 0 | 通过 |
| 2 | 2 | 8 | 0 | 0 | 通过 |
| 3 | 4 | 16 | 1 | 0 | 通过 |
| 4 | 8 | 32 | 0 | 0 | 通过 |
| 5 | 1 | 32 | 0 | 1 | 通过 |
| 5 | 16 | 32 | 1 | 1 | 通过 |

使用 `FAULT=1` 时，接入至少四条通道的链路先翻转单条通道的一个位，恢复后再同时翻转最后一个 DW 内的第 1 和第 3 号字节。按 §7.7.3.3 读取 EP 偏移 128h，写 1 单独清除初次故障并核对其余位保留。Gen3 反接 ×4 的累计值为 0007h，Gen4 正接 ×4 为 000Eh，Gen5 反接 ×16 为 2005h。

按 §4.2.6.4.5、§4.2.7.2，Gen4 和 Gen5 恢复时先发 Control SKP 再发 SDS。每次只翻转一个线上位时，开启预编码会改变两个还原后的位，奇偶性保持。关闭预编码会改变一个位。两种情况都核对 170h、174h 和 178h 中的记录，并在下一组错误注入前清除。数字直连模型中三个奇偶位均来自同一发送端。

另用 `N=4, CONNECTED=2, G=5, REVERSE=1, FAULT=1` 验证部分接线。RP 接通物理通道 0、1，EP 接通物理通道 3、2，仿真保留 12 ms 重复检测间隔。两端协商为 ×2，未接线通道在 L0 保持电气空闲。注入一个空闲数据位错误后，验证恢复、双向访问和电源切换。Gen5 ×16 反接还完成了 `SEQUENTIAL=1, FAULT=1` 场景，逐代均衡后检查故障通道和恢复读写。

另一次独立的管理场景从 Gen5 ×1 开始，先在写请求后触发同速重训练并读回，再降至 Gen1，依次执行热复位、重新枚举、禁用和恢复。测试按两端各自的事件判断进度，保留了接收热复位的 2 ms 真实周期等待。可用以下命令运行。

```powershell
./sim/run.ps1 controller -Parameters @{N=1; G=5; MANAGE=2; POWER=0}
```

在反接的 Gen4 ×4 双端控制器上，热复位、重新枚举和 BAR 读写完成后，RP 置位再清除 Link Disable。两端发出 P1 命令后只唤醒 EP 引脚 0，EP 退出 Disabled，重新训练至 Gen4 ×4 并完成后续访问。见[禁用后的通道检查](phy.md#进入-p1-前的通道检查)。

`MANAGE=10` 保持协商速率发起热复位，恢复到原速率以后重新枚举和读写，再执行 Link Disable 与恢复。Gen5 ×2 反接、两端分别反转一对差分线的场景中，RP 和 EP 相隔 10 拍进入 Hot Reset，各自当拍清除 LinkUp 和 DL_Active。EP 等到最后一对有效 TS1 后的 2 ms 窗口结束再返回 Detect。两次重新建链都回到 Gen5 ×2，完成 BAR 读写。这里的数字 PHY 共用仿真节拍，分别依两端 PCLK 编码换算本地计时。测试主机使用短复位指令检验状态转移，平台软件应遵守 §7.5.1 与 §6.6 规定的复位持续时间及首次访问等待时间。

```powershell
./sim/run.ps1 controller -Parameters @{G=5; N=2; MANAGE=10; REVERSE=1; RP_INVERT=1; EP_INVERT=2; POWER=0}
```

`tb_recovery` 验证对端一直不给 Idle 时的重试上限、恢复时对端更新速率能力，以及已经发送 SDS 时才收到本地复位指令的 EDS 处理。

两端实例可以独立设置最高速率和通道数。双端模型的 `RP_MAX` 与 `EP_MAX` 分别控制速率，`RP_LANES` 与 `EP_LANES` 控制物理通道数，`CONNECTED` 表示实际接线数。下列不同能力组合均完成枚举、双向数据与休眠唤醒。

| RP 上限 | EP 上限 | 协商结果 | 额外检查 |
| --- | --- | --- | --- |
| Gen5 | Gen1 | Gen1 ×1 | 保持传统编码 |
| Gen2 | Gen5 | Gen2 ×1 | 数据和确认包注错，包内非法控制符 |
| Gen5 | Gen3 | Gen3 ×2 | 反向接线，降速后重新升速 |
| Gen4 | Gen5 | Gen4 ×2 | 全窗口读写 |

不同物理通道数也可配对。数字通道模型中，Gen5 ×2 RP 与 Gen4 ×1 EP 反接后选择 Gen4 ×1，Gen5 ×1 RP 与 Gen5 ×2 EP 反接后选择 Gen5 ×1。两次都保留了较宽端口的 12 ms 重复检测等待，较窄端口先进入 Polling.Active。两次都完成了数据传输、错误注入和电源切换。

### 最大有效载荷

`tb_controller` 的 `PAYLOAD` 对应两端的 `MAX_PAYLOAD`，单位为字节。选用大于 128 的值时，激励写两端的 Device Control，设置 MPS 和 4096 B 的 MRRS。两个方向在同一时刻分别发出一笔带 3 DW、4 DW 包头的内存写，写入互为反码的递增数据。随后同时读回，核对每个方向的整包写入次数、数据、Cookie、低位地址、剩余字节数和最后一包标志。

```powershell
./sim/run.ps1 controller -Parameters @{N=1; G=1; W=32; PAYLOAD=4096; RP_CPL=32; POWER=0}
./sim/run.ps1 controller -Parameters @{N=4; G=5; W=32; PAYLOAD=4096; RP_CPL=32; REVERSE=1; WINDOW_GUARD=1; PM_RESTART=1}
```

### 后到写入先完成

从 v0.153.0 起，`POSTED_BYPASS=1` 在两端各配置 16 个 Tag。每个方向发出 9 笔读，第一笔停在完成端，其余 8 笔填满接收队列。此时仍有 Tag 可用，两端都已用完 Non-Posted 包头额度。RP 再提交配置写，EP 再提交内存读，连续 5 拍都在等额度。两端从下一拍开始把尚未接受的请求换成通知写。

双方收到通知写后才恢复读服务，按原 Cookie 重提刚才被挡住的两笔请求。测试按顺序检查每向 10 份应答，最后确认所有 Tag 和应答预留都已释放。反接 Gen5 ×2 的场景同时检查了[训练末期禁用](#训练末期的软件禁用和热复位)。更早版本在已接收的读停顿时检查写入通过，记录如下。

Gen5 ×16 使用每通道 16 位 PIPE、2 GHz 时钟参数和 512 B 载荷，两个方向同时各写入 262144 B。RP 到 EP 用了 9140 拍，EP 到 RP 用了 9134 拍，按仿真周期折算分别为 57.36 和 57.40 GB/s。用例同时核对单向预编码、地址窗口、整页访问、损坏包恢复和关机后重新上电。下列参数可用于本页的 Verilator 双端仿真命令。

```sh
-GN=16 -GG=5 -GW=16 -GREVERSE=1 -GRP_INVERT=21845 -GEP_INVERT=43690 -GPOWER_CYCLE=1 -GPOSTED_BYPASS=1 -GWRITE_COUNT=512 -GPAYLOAD=512 -GSTRESS=1 -GFAULT=1 -GWINDOW_GUARD=1 -GEP_PRECODE=0
```

### 训练末期的软件禁用和热复位

在 Configuration.Complete 写入控制位时，物理层还在交换最后几组 TS2。RP 在第一次进入 L0 后转入 Recovery，按软件要求进入 Disabled 或 Hot Reset。这次先处理软件命令，跳过控制器自行发起的升速。软件明确要求的 Retrain Link 和对端通过训练序列提出的变速继续按原规则处理。依据为 Base 5.0 §4.2.6.4.5、§4.2.6.5。

- `MANAGE=14` 写入 Link Disable。按 §3.2.1，若数据链路仍在 DL_Inactive，物理 LinkUp 置位后也保持未启动。此时检查无本端流控包、无自动提速请求。两端进入 Disabled 后才清位。原先的 Gen5 ×16 逐代均衡用例会在禁用前多跑一次均衡。修正后第一次在 Gen1 进入 Disabled，重连时只在 Gen3、Gen4、Gen5 各运行一次。按每通道 32 位、Gen5 时钟 1 GHz 仿真，每方向各写入 96 KiB，检查两笔并发 4 KiB 读共 64 份完成包，再做降速、休眠和唤醒。
- `MANAGE=15` 写入 Secondary Bus Reset。两端以初始速度进入 Hot Reset。主机清位后先重新检测。按 §4.2.6.11，设备从最后一对带热复位标志的 TS1 重新计时，2 ms 超时后进入 Detect。初始 PCLK 为 62.5 MHz 和 500 MHz 时，仿真分别测得 125,001 拍和 1,000,001 拍。重连后分别达到 Gen5 ×4 和 Gen4 ×1，完成枚举、双向写入和读回。

```powershell
./sim/run.ps1 controller -Parameters @{G=5; N=2; W=32; REVERSE=1; POWER=0; MANAGE=14; POSTED_BYPASS=1}
./sim/run.ps1 controller -Parameters @{G=5; N=4; W=32; REVERSE=1; POWER=0; MANAGE=15; RP_INVERT=3; EP_INVERT=9; STRESS=1; WRITE_COUNT=128}
./sim/run.ps1 controller -Parameters @{G=4; N=1; W=16; FLOOR=500000; MANAGE=15; RP_INVERT=1; ALL_RATES=1; POWER=0; WRITE_COUNT=96}
```

以下参数用于本页的 Verilator 双端仿真命令。

```sh
-GN=16 -GG=5 -GW=32 -GMANAGE=14 -GEP_INVERT=38250 -GRP_INVERT=56899 -GREVERSE=1 -GPOWER=1 -GPOSTED_BYPASS=1 -GSTRESS=1 -GWRITE_COUNT=768 -GSEQUENTIAL=1 -GALL_RATES=1
```

### 连续两次断链

`MANAGE=13` 检查 RP 收到但主机应用尚未取走的写入。场景从两端各积压八笔单 DW 写开始，确认双方重试缓存排空后，通过 Link Disable 断开链路。EP 清空接收队列，RP 保留八笔。

1. 首次重连时主机继续暂停接收。RP 先给一个 Posted 包头和一个最大包的数据额度。主机开启 EP 的总线主控。配置写的成功回复已通过校验，应用响应等待八笔旧写。EP 再写一个 DW，实际占用第九个物理位置。对端此时已用完 Posted 包头额度。RP 再发配置读，收到设备和厂商编号。
2. 再次禁用链路。RP 保留两份已校验的配置响应和九笔写入。软件清除 Link Disable 后，主机继续暂停接收至少 40 μs。逐拍检查 RP 保持 Disabled，随后检查 Link Disable 读回为 0。主机只取走第一笔旧写，RP 便重新检测并训练。从 RP 进入 FC_INIT1 计时，到 EP 收齐首次通过校验的 P、NP、Cpl 三份 InitFC1，检查顺序和 34 μs 时限。
3. 主机按地址和数据逐笔接收余下八笔写入。第八笔写入握手后，主机暂停第九笔，先取走配置写的成功响应。配置读的结果此时仍在等待。第九笔交付后，主机读到 `00051234h`。两份结果分别核对原编号和成功状态，并检查没有重复。对端收到的包头额度恢复到八份，数据额度恢复到对应上限。重新枚举 EP，使用 DMA 读回九个 DW，写入反码并再次核对。

反接 Gen1 ×4 和 Gen5 ×2 的双端数字仿真中，第二次禁用分别持续约 41.8 μs 和 640.1 μs。两组都等待实际的 Detect.Quiet 超时。重新训练后，EP 收齐首组 InitFC1 分别用了 112 ns 和 7 ns，随后按预期交付全部写入、两份响应并恢复 DMA。

[v0.255.0](https://github.com/Meursualt/pcie5-mac/tree/v0.255.0) 的反接 Gen1 ×2 场景使用 32 位 PIPE，RP 采用 32 个完成包槽。首次训练和两次重连后分别等待 6,250,000 拍，每段同时测得 100 ms，共 300 ms。第八笔和第九笔写之后均读到各自的成功响应，DMA 恢复。反接 Gen4 ×4 使用 16 位 PIPE 和压缩的主机等待。接入要求见[主机的写入通道](transaction.md#链路断开)和[流控初始化](data-link.md#带着待交付写入重连)。

```powershell
./sim/run.ps1 controller -Parameters @{G=1; N=2; W=32; POWER=0; MANAGE=13; REVERSE=1; RP_INVERT=1; EP_INVERT=2; HOST_TIMING=1; RP_CPL=32; POSTED_BYPASS=1; TRACE=1}
./sim/run.ps1 controller -Parameters @{G=1; N=4; W=32; POWER=0; MANAGE=13; REVERSE=1; RP_INVERT=5; EP_INVERT=10; TRACE=1}
./sim/run.ps1 controller -Parameters @{G=5; N=2; W=32; POWER=0; MANAGE=13; REVERSE=1; RP_INVERT=1; EP_INVERT=2; ALL_RATES=1; TRACE=1}
```

### 热复位后接收旧的主机应答

[双端控制器](../sim/tb_controller.sv)的 `MANAGE=23` 连接 EP、RP 和两套 PIPE 控制。每个端口依据自己的握手切换 PCLK。两路从同相参考起步，分别等到新旧分频共有的上升沿再交接。两端频率不同时，数字通道仍传播电气空闲，暂停传递数据有效和块起点。这使 EP 可以按自己的 PCLK 完成热复位驻留，RP 可先回到 Gen1。对应逻辑也用于[双端链路模型](../sim/tb_link.sv)的本地时钟模式。

1. EP 先写再读主机地址 42001000h。RP 应用已读到旧值，暂缓提供应答。主机通过桥控制寄存器发起 Secondary Bus Reset。两端进入热复位后，主机再保持复位位 1 ms。
2. 检查 EP 的总线编号、BAR 和在途状态已清除。按 Base 5.0 §4.2.6.11，从 EP 最后接收连续复位训练序列起检查 2 至 3 ms 的等待。主机解除复位后，链路自动重建，随后重新枚举。
3. EP 改写同一地址后发起新读。旧应答仍在等待时，另一笔写可先到达主机内存。第一轮交付旧数据，第二轮交付旧中止。两轮都只收到新值，RP 共发出两份完成包，Secondary Status 保持为零。应用接口见[断链时尚未返回的应用应答](transaction.md#断链时尚未返回的应用应答)。

开发过程中完成了以下组合。表中每行都包含两次复位，只有打开 `HOST_TIMING` 的行执行完整的三段 100 ms 主机等待。

| 链路 | 每通道位宽 | 时钟与接线 | 主机等待 |
| --- | ---: | --- | --- |
| Gen1 ×2 | 32 | RP ×4 接 EP ×2，反接并翻转极性，62.5 MHz | 每段 6,250,000 拍，三次部分接线确认各隔 12.192 ms |
| Gen2 ×16 | 32 | 62.5 → 125 MHz，反接并翻转极性，RP 发送延迟两拍 | 每段 12,500,000 拍 |
| Gen3 ×1 | 32 | RP ×1 接 EP ×2，反接，250 → 125 → 250 MHz | 每段 25,000,000 拍，三次部分接线确认各隔 12.192 ms |
| Gen3 ×2 | 16 | 500 MHz 到达 Gen3，逐次握手 | 压缩 |
| Gen4 ×4 | 32 | 250 → 125 → 500 → 500 MHz，反接，RP 发往 EP 的数据延迟两拍 | 压缩 |
| Gen4 ×4 | 32 | RP 最高 Gen5，EP 最高 Gen4，250 → 500 MHz，反接并翻转极性，RP 发送延迟一拍 | 每段 50,000,000 拍 |
| Gen5 ×8 | 32 | 反接、极性翻转，到达 1 GHz | 压缩 |
| Gen5 ×16 | 32 | 反接，依次采用 62.5、250、500、500、1000 MHz | 压缩 |

Gen2 ×16 和完整等待的 Gen4 ×4 都用 v0.373.0 双端台架，各自从初次训练和两次热复位后的 DL_Active 开始计时。Gen2 使用 v0.378.0 的 RTL，三次等待合计 37,500,000 拍。Gen4 使用同一版 RTL 加上开发中的 SKP 接收优化，合计 150,000,000 拍。六段均为 100,000,000,000 ps。每组结束时，RP 都只发出两份新读请求的完成包。

Gen3 ×1 和 Gen5 ×16 两组使用 v0.373.0 的双端台架。Gen5 ×16 采用正在优化 SKP 识别和接收队列的开发版。Gen3 ×1 的每次部分接线检测从开始到重新检测均计 3,048,001 拍，三次主机等待共计 75,000,000 拍。

```powershell
./sim/run.ps1 controller -Parameters @{G=1; N=2; RP_LANES=4; EP_LANES=2; W=32; MANAGE=23; POWER=0; REVERSE=1; HOST_TIMING=1; RP_INVERT=2; EP_INVERT=1}
./sim/run.ps1 controller -Parameters @{G=2; N=16; W=32; POWER=0; MANAGE=23; TRACE=1; REVERSE=1; RP_INVERT=38505; EP_INVERT=15555; ALL_RATES=1; HOST_TIMING=1; RP_DELAY=2}
./sim/run.ps1 controller -Parameters @{G=3; N=2; W=16; POWER=0; MANAGE=23; RP_INVERT=1; EP_INVERT=2; ALL_RATES=1}
./sim/run.ps1 controller -Parameters @{G=4; N=4; W=32; POWER=0; MANAGE=23; REVERSE=1; RP_INVERT=10; EP_INVERT=5; F1=250000; F2=125000; F3=500000; RP_DELAY=2; REMOTE_WAKE=1; ALL_RATES=1}
./sim/run.ps1 controller -Parameters @{G=4; RP_MAX=5; N=4; W=32; MANAGE=23; POWER=0; HOST_TIMING=1; REVERSE=1; F1=250000; F2=250000; F3=250000; F4=500000; ALL_RATES=1; RP_INVERT=9; EP_INVERT=6; RP_DELAY=1; TRACE=1}
./sim/run.ps1 controller -Parameters @{G=5; N=8; W=32; POWER=0; MANAGE=23; REVERSE=1; RP_INVERT=51; EP_INVERT=204; RP_DELAY=1; ALL_RATES=1; REMOTE_WAKE=1}
./sim/run.ps1 controller -Parameters @{G=3; N=1; RP_LANES=1; EP_LANES=2; W=32; MANAGE=23; POWER=0; HOST_TIMING=1; REVERSE=1; F1=250000; F2=125000; F3=250000; RP_INVERT=1; EP_INVERT=2; RP_DELAY=2; TRACE=1}
./sim/run.ps1 controller -Parameters @{G=5; N=16; W=32; POWER=0; MANAGE=23; TRACE=1; REVERSE=1; RP_INVERT=21930; EP_INVERT=49980; RP_DELAY=1; F1=62500; F2=250000; F3=500000; F4=500000; ALL_RATES=1; SEQUENTIAL=1}
```

### 双向持续写入

`WRITE_COUNT` 让两端同时连续发出指定笔数的整包写入，每笔长度为 `PAYLOAD` 字节。接收侧的应用每 7 拍暂停 2 拍。按方向、包序号和包内 DW 序号生成数据，逐笔核对地址、长度、字节使能、顺序及全部内容。计时从本地应用的第一次请求握手算到远端内存接收最后一笔写入。两个时刻之差为下表周期数，包含首包延迟。最后另等两个方向的待确认列表和接收队列排空。

启用 `STREAM_MSI=1` 后，每笔 EP 写之间穿插一笔 MSI。RP 侧以最后一笔 MSI 的接收时刻为终点。五种通道数的结果和外部主机参数见[双向写入时连续接收 MSI](peer.md#双向写入时连续接收-msi)。

在 v0.162.0 的 Gen5 ×16 反接用例中，外部主机完成了 68 次本地寄存器访问和 74 次 Type 0 访问。主机将 BAR0 分配到 `0x190000000`，接收 MSI 向量 `0x20`。每向写入 8,192 笔 128 B，合计每向 1 MiB。32 位 PIPE 按 1 GHz 换算，RP → EP 为 23,443 拍、44.73 GB/s，EP → RP 为 22,811 拍、45.97 GB/s。随后验证 64 份读完成包、四次 ACK 丢失触发的重训练、L1 握手受阻后的恢复和 L2 唤醒。此用例采用压缩的主机等待时间。

下表记录 v0.70.0 仲裁方式下的 Gen5 双端数字仿真。每个方向传 262144 B，反接，32 位 PIPE，PCLK 为 1 GHz。按每向字节数除以经过的周期数折算十进制 GB/s。训练、枚举和测试前的写入读回不计入。表中每格按 RP → EP、EP → RP 的顺序排列。

| 宽度 | 载荷 B | 每向笔数 | PCLK 周期 | 每向 GB/s |
| --- | ---: | ---: | ---: | ---: |
| ×1 | 128 | 2048 | 87690 / 85492 | 2.99 / 3.07 |
| ×2 | 128 | 2048 | 43838 / 43836 | 5.98 / 5.98 |
| ×4 | 128 | 2048 | 25060 / 25060 | 10.46 / 10.46 |
| ×8 | 128 | 2048 | 13972 / 13963 | 18.76 / 18.77 |
| ×16 | 128 | 2048 | 10185 / 10177 | 25.74 / 25.76 |
| ×16 | 512 | 512 | 5734 / 5734 | 45.72 / 45.72 |
| ×16 | 4096 | 64 | 4367 / 4367 | 60.03 / 60.03 |

```powershell
./sim/run.ps1 controller -Parameters @{N=4; G=5; W=32; PAYLOAD=128; WRITE_COUNT=2048; POWER=0; REVERSE=1}
./sim/run.ps1 controller -Parameters @{N=16; G=5; W=32; PAYLOAD=4096; WRITE_COUNT=64; POWER=0; REVERSE=1}
```

v0.72.0 将下一帧的开头放进上一帧末拍的剩余位置，并使用 v0.71.0 的累计确认和额度调度。以下三组 Gen5 ×16 改为每向发送 1 MiB，按同一计时方法记录。每拍最多接纳一个新包，短包流量还受接纳速度限制。表中为仿真值，时钟取 1 GHz。RP → EP 使用 4 DW 地址包头，EP → RP 使用 3 DW 地址包头。

| 载荷 B | 每向笔数 | PCLK 周期 | 每向 GB/s |
| ---: | ---: | ---: | ---: |
| 128 | 8192 | 23307 / 22733 | 44.99 / 46.13 |
| 512 | 2048 | 19078 / 19077 | 54.96 / 54.97 |
| 4096 | 256 | 17223 / 17222 | 60.88 / 60.89 |

128 B 组合覆盖两次 12 位序号回绕和两个方向不同的反相信号。512 B 组合在连续写入后额外检查坏包、NAK、丢失确认、重放和去重。4096 B 组合还检查地址窗口保护、单向预编码和对端唤醒。用 Verilator 执行时，将本页的双端仿真命令换成对应的参数，并对大包加上 `--replication-limit 131072`。

```powershell
./sim/run.ps1 controller -Parameters @{N=16; G=5; W=32; PAYLOAD=128; WRITE_COUNT=8192; REVERSE=1; RP_INVERT=43690; EP_INVERT=21845; PM_RESTART=1}
./sim/run.ps1 controller -Parameters @{N=16; G=5; W=32; PAYLOAD=512; WRITE_COUNT=2048; REVERSE=1; POWER=0; WIRE_ERRORS=1; CHECK_HINTS=1; RETRY_EQ=1; MANAGE=3}
./sim/run.ps1 controller -Parameters @{N=16; G=5; W=32; PAYLOAD=4096; WRITE_COUNT=256; REVERSE=1; WINDOW_GUARD=1; REMOTE_WAKE=1; RP_PRECODE=0; EP_PRECODE=1}
```

#### 全宽链路上的 4 KiB 写入和中断

v0.206.0 的 Gen5 ×16 反接模型将 `PAYLOAD` 设为 4096，两端先验证整页写和整页读完成包，再各发 4,097 笔写入。每个方向 16,781,312 B。EP 在写入之间轮流发出 4,097 次 MSI，目标地址为 `0x1_fee00000`。主机逐笔检查 DMA 与 MSI 的先后次序。带宽只统计 DMA 数据。

| 方向 | 1 GHz PCLK 周期数 | DMA 载荷 | 占扣除编码开销后单向带宽的比例 |
| --- | ---: | ---: | ---: |
| RP → EP | 275,818 | 60.84 GB/s | 96.55% |
| EP → RP | 277,942 | 60.38 GB/s | 95.81% |

单向参照值按 32 GT/s × 16 × 128/130 ÷ 8 计算，约为 63.02 GB/s。表中为数字仿真的应用数据量除以协商 PCLK 对应的时间，包含接收暂停及双向链路维护开销。实际带宽由器件时序、所接 PHY 和应用端供数共同决定。

```sh
mkdir -p build
verilator --binary --timing -Wno-fatal --replication-limit 131072 --top-module tb_controller \
  --Mdir build/page16 -GG=5 -GN=16 -GW=32 -GPAYLOAD=4096 -GREVERSE=1 -GPOWER=0 \
  -GRP_INVERT=21845 -GEP_INVERT=43690 -GWRITE_COUNT=4097 -GSTREAM_MSI=1 \
  -GF1=250000 -GF2=250000 -GF3=500000 -GF4=500000 -GALL_RATES=1 \
  -f rtl/files.f sim/pipe_channel.sv sim/pipe_sideband.sv sim/tb_controller.sv
./build/page16/Vtb_controller
```

### 长延迟均衡和唤醒后的重新训练

v0.286.0 调整了[双端仿真](../sim/tb_controller.sv)的总时限。长往返延迟下，EP 请求评估的阶段 2 和 RP 请求评估的阶段 3 可能反复出现。每次记录进展后，约第 1 μs 以内的周期正常计入总时限，之后只给处于上述评估阶段的实际等待拍另计预算。原有的单阶段超时和最早评估时刻检查继续生效。训练进入次数与模拟 PHY 的评估次数在同一条链路上累计，断链时一起清零。

以下两组将往返延迟设为 99 μs，用 32 位 PIPE，PCLK 在 Gen3、Gen4 均为 500 MHz，Gen5 为 1 GHz，所有变速均握手。两组都使用反接和不同的接收极性掩码。

- Gen5 ×4 从 Gen3 逐代升速，普通重训练保留 P5/P6，软件要求重新均衡时从 P4 开始。双向各写 11,648 B，在 D3hot 中连续读取 106 次 PMCSR。EP 在进入 P2 前只发一拍唤醒请求，随后从物理通道 3 发送 Beacon。两端在第 2,381,481 拍再次回到 Gen5 的 L0，完成重新枚举、BAR 和 DMA。原总预算为 1,800,000 拍。
- Gen5 ×2 首次直升成功后，主机关闭直升，再依次指定 Gen1、Gen3、Gen4、Gen5。每次到达目标后分别读写 BAR 和执行 DMA。四个检查点的累计均衡次数依次为 1、2、3、4。

```powershell
./sim/run.ps1 controller -Parameters @{G=5; W=32; N=4; RETRY_EQ=1; SEQUENTIAL=1; EQ_CHANGE=1; EQ_REPAIR=1; EQ_RTT=99000; POWER=1; REMOTE_WAKE=1; ALL_RATES=1; TRACE=1; F3=500000; REVERSE=1; RP_INVERT=9; EP_INVERT=6; CHECK_HINTS=1; PM_POLL=1; EARLY_WAKE=1; PM_RESTART=1; POSTED_BYPASS=1; WRITE_COUNT=91}
./sim/run.ps1 controller -Parameters @{G=5; N=2; W=32; EQ_RTT=99000; F3=500000; F4=500000; REVERSE=1; RP_INVERT=1; EP_INVERT=2; CHECK_HINTS=1; RETRY_EQ=1; ALL_RATES=1; MANAGE=11; POWER=0; TRACE=1}
```

### 逐代均衡和共同空闲

v0.140.0 的 Gen5 ×16 双端控制器采用反接和两组不同的接收极性，延迟到 TS2 显示反相。Gen1、Gen2 的 PCLK 为 250 MHz，Gen3、Gen4 为 500 MHz，Gen5 为 1 GHz。每次变速都执行 PIPE 握手，检查 16 条通道的 Gen3 预设提示、逐代均衡、共同空闲和最终进入 L0。

双方各发出 512 笔 128 B 写入。RP → EP 使用 1,461 拍，EP → RP 使用 1,426 拍。以仿真的 1 GHz 节拍折算为 44.86 和 45.96 GB/s。随后 EP 同时发出两笔 4 KiB 读，核对全部 64 份分段返回，检查 MSI、接收器裕量和 L2 的唤醒引脚。

```powershell
./sim/run.ps1 controller -Parameters @{N=16; W=32; G=5; REVERSE=1; EP_INVERT=33264; RP_INVERT=41065; LATE_INVERT=1; SEQUENTIAL=1; CHECK_HINTS=1; F1=250000; F2=250000; F3=500000; F4=500000; ALL_RATES=1; STRESS=1; WRITE_COUNT=512; POWER=1}
```

### 两端最大宽度不同

按 Base 5.0 §4.2.6.1.2，只有部分通道检测到对端时，需要等待 12 ms，再次检测并确认接通的通道集合。测试从 Detect 的等待状态数到发起第二次检测，包含比较后切换状态的 1 拍。使用 Gen1 实际 PCLK 计算等待时间。当前门限为标称 12.192 ms，62.5 MHz 和 250 MHz 的预期状态停留周期分别为 762,001 和 3,048,001。32 位模式的时钟下限设为 125 MHz 时，实际选 250 MHz。

[数字 PHY 通道](../sim/pipe_channel.sv)分别给出电气活动和可解码数据。RP 热复位后较早退回 Gen1，EP 仍以高速发送，这时 RP 会继续观察到电气活动。两端回到同一速率、都处于 P0 才提供有效接收数据。P1 和 P2 下的唤醒检测保持独立。

反接的 ×8 RP 连接 ×4 EP，初次启动、热复位后、禁用再启用后三次都在 62.5 MHz 测得 762,001 拍。后两次均恢复到 Gen4 ×4。EP 在禁用时通过物理引脚 0 唤醒。随后完成 BAR、DMA 和 MSI，持续 41 次电源状态读取期间 EP 再次进入 L1。该双端场景共享 RP 的 PCLK，端口异速期间只用来核对控制顺序。

```powershell
./sim/run.ps1 controller -Parameters @{N=8; RP_LANES=8; EP_LANES=4; G=4; W=32; REVERSE=1; MANAGE=10; POWER=1; RP_INVERT=5; EP_INVERT=10; PM_POLL=1; ALL_RATES=1; TRACE=1}
```

下表为加入时钟余量前的记录。

| 连接 | 等待的端口 | PCLK | 状态停留周期 | 后续行为 |
| --- | --- | ---: | ---: | --- |
| RP ×2，EP ×1 | RP | 62.5 MHz | 750001 | Gen2 ×1，双向各写入 8192 B，降至 Gen1 再升速 |
| RP ×8，EP ×16，反接 | EP | 250 MHz | 3000001 | Gen3 ×8 启动，双向各写 32768 B，逐步升到 Gen5 ×8，再按软件请求回到 Gen1 ×8 |

第二组还核对通道提示、交错极性、两个带宽事件的本地 MSI 及休眠唤醒。RP 在第 3,027,208 拍进入 Gen5 的 L0，在第 3,028,512 拍回到 Gen1 的 L0。

```powershell
./sim/run.ps1 controller -Parameters @{RP_LANES=2; EP_LANES=1; G=2; W=32; RP_INVERT=1; EP_INVERT=1; POWER=0; MANAGE=3; WRITE_COUNT=64; TRACE=1}
./sim/run.ps1 controller -Parameters @{RP_LANES=8; EP_LANES=16; G=5; W=32; BOOT_SPEED=3; MANAGE=6; REVERSE=1; FLOOR=125000; RP_INVERT=90; EP_INVERT=42240; RP_PRECODE=0; EP_PRECODE=1; CHECK_HINTS=1; POWER=1; WRITE_COUNT=256; TRACE=1}
```

### 带宽设置与通知

RP 通过偏移 090h 的 Target Link Speed 指定代际上限。Polling 与初始通道编号交换通告全部硬件能力。从 Configuration.Complete 起锁存速率限制，在同一次 Recovery 的连续训练序列中保持速率掩码。偏移 070h 的第 5 位写 1 可要求重训练，第 27 位反映待开始或正在执行的训练。

按 Base 5.0 §4.2.6.5，RP 在本次离开 Detect 后只要记录过更高速率支持，软件要求重训练且 Target Link Speed 与当前速度不同，就发送 `speed_change=1`。对端最新通告用于自动调速，历史最高通告用于软件请求，进入 Detect 后清除。实际切换仍受双方本次 TS2 通告约束。

| RP 目标为 Gen5 | 协商时的速率 | 重训练的行为 |
| --- | --- | --- |
| EP 始终只支持 Gen1 | Gen1 | 不置 speed_change，直接经过 Recovery.Idle |
| EP 曾通告 Gen3，现仅通告 Gen1 | Gen1 | 置 speed_change，对端仍仅通告 Gen1 时经 Recovery.Idle 保持 Gen1。其后重新通告 Gen3 可再次协商 |
| EP 最高为 Gen3 或 Gen4 | Gen3 或 Gen4 | 置 speed_change，完成 Recovery.Speed，保持双方共同速率 |

`tb_recovery HISTORY=1` 检查能力撤回、两条状态路径和恢复通告。`MANAGE=9` 在双端分别核对 TS1、TS2、Recovery.Speed 是否执行、带宽状态和配置读。测试覆盖 Gen1 ×2、Gen3 ×1 及 Gen4 ×8 对端。反接的 Gen4 ×8 场景还核对两个方向各 32 KiB 的写入、两笔整页读和 Beacon 唤醒后的重新枚举。

```powershell
./sim/run.ps1 recovery -Parameters @{HISTORY=1}
./sim/run.ps1 controller -Parameters @{N=2; G=5; EP_MAX=1; MANAGE=9; REVERSE=1; REMOTE_WAKE=1}
./sim/run.ps1 controller -Parameters @{N=1; G=5; EP_MAX=3; MANAGE=9; POWER=0}
./sim/run.ps1 controller -Parameters @{N=8; G=5; EP_MAX=4; MANAGE=9; REVERSE=1; RP_INVERT=85; EP_INVERT=170; WRITE_COUNT=256; STRESS=1; REMOTE_WAKE=1}
```

Link Status 的带宽通知按 Base 5.0 §4.2.6 和 §7.5.3.8 区分。第 30 位记录完成的软件重训练或因可靠性问题变更带宽，第 31 位记录自主变化。由对端发起的变化参考训练序列中的 Autonomous Change 位。第 10、11 位分别控制两种中断，状态写 1 清除。DL_Down 期间初始均衡的变速会被过滤。

`MANAGE=5` 已分别验证从 Gen1 ×1、Gen3 ×2 和 Gen4 ×4 启动，上调至 Gen5 然后用软件重训练到 Gen1。`tb_recovery` 另模拟对端要求自主变速和异常电气空闲导致的降速。`tb_rewidth` 让训练对端从 ×4 缩至高两条通道，再缩至最高一条通道，检查 LinkUp 连续、禁用通道保持空闲以及 §4.2.2.4 规定的初始加扰种子保持。

若 RP 在 Configuration 或 Recovery 中收到新的 Retrain Link 写请求，本实现选择合并到当前训练。Link Training 在 Recovery.Idle 尾部发送 EDS 期间仍保持 1。在首次回到 L0 时，软件可直接读到管理状态，中断也在同一周期可用。若期间经过 DL_Down，则撤销待报告的管理事件。依据为 Base 5.0 §7.5.3.7–8。

`tb_config` 检查合并请求、断链取消和重新配置后单次 MSI。`MANAGE=8` 在 RP 自主降速的 RcvrLock 和 RcvrCfg 各写一次重训练请求。回到 L0 时，管理状态和自主状态都置位。只清除管理状态后，检查中断撤销且自主状态保持。再清除自主状态，观察 96 拍保持 L0，随后经配置读核对 BAR。Gen3 ×1 和反接 Gen5 ×4 两种场景均通过。

```powershell
./sim/run.ps1 controller -Parameters @{N=1; G=3; W=32; MANAGE=8; POWER=0}
./sim/run.ps1 controller -Parameters @{N=4; G=5; W=16; MANAGE=8; REVERSE=1; RP_INVERT=5; EP_INVERT=10; WRITE_COUNT=128; WINDOW_GUARD=1; PM_RESTART=1; STRESS=1; SEQUENTIAL=1}
```

#### 重写当前速率与真实变速的中断

按 Base 5.0 §7.5.3.7–8，[双端控制器](../sim/tb_controller.sv)用 `MANAGE=5` 检查 RP 传统中断，用 `MANAGE=6` 检查 RP MSI。两端至少要共同支持 Gen2。若开始时已处在共同最高速率，重写相同的目标，先确认链路维持 L0、带宽事件位为零、中断计数保持。然后关闭管理通知，发起一次到 Gen1 的软件重训练。管理状态置位但不产生中断。清掉状态，放开自动调速，检查升回最高速率时只报告自主带宽事件。最后只启用管理通知，再由软件降回 Gen1，检查管理事件和中断。

两组均先注入均衡请求，核对普通重训练保留已调好的参数，显式重新均衡从 P4 开始。反接 Gen5 ×16 采用 32 位 PIPE 和 RP MSI，变速前双向各写 16 KiB。反接 Gen4 ×2 采用 16 位 PIPE、99,000 ns 往返预算和 RP 传统中断。两组均完成枚举、BAR 访问、DMA 和全部带宽通知检查。主机端中断与设备端发送的 MSI 分开计数。

```powershell
./sim/run.ps1 controller -Parameters @{N=16; G=5; W=32; REVERSE=1; RP_INVERT=21845; EP_INVERT=43690; SEQUENTIAL=1; EQ_CHANGE=1; EQ_REPAIR=1; RETRY_EQ=1; EQ_RTT=2001; ALL_RATES=1; MANAGE=6; POWER=0; POSTED_BYPASS=1; WRITE_COUNT=128; RP_CPL=32}
./sim/run.ps1 controller -Parameters @{N=2; G=4; W=16; REVERSE=1; RP_INVERT=1; EP_INVERT=2; SEQUENTIAL=1; EQ_CHANGE=1; EQ_REPAIR=1; RETRY_EQ=1; EQ_RTT=99000; F1=125000; F2=500000; F3=1000000; ALL_RATES=1; MANAGE=5; POWER=0}
```

### 升速失败后的等待

Base 5.0 §6.11 要求普通变速失败后限制同一速率和更高速率的重试。RP 从返回 L0 的时刻起至少等待 200 ms（标称 203.2 ms）。内部以 0.25 ns 为单位倒计时。换钟确认前按两个可能周期中较短的一个计入，避免时钟已加快时提前重试。后续重训练和切换频率期间计时继续。若对端在新的训练序列中重新通告更高速率，可以提前恢复到该通告允许的档位。本次正在发送的速率掩码保持到本次协商结束。

软件仍可写 Retrain Link。若 §4.2.6.5 要求置位 `speed_change`，RP 会置位，并在等待期内把受限请求的速率通告保持在当前档位。按 §4.2.3，为均衡所需的变速豁免这段等待。判断要包含实际经过的中间代际，例如直升 Gen5 后又关闭旁路，Gen5 有缓存时 Gen3 和 Gen4 仍可能需要均衡。训练失锁后主动回退的链路另保留可靠性保护，软件可发起新一轮训练。

[tb_recovery](../sim/tb_recovery.sv) 使用真实计数范围。等待期间持续送入 SKP。参数 `RETRY` 选择下列场景，速率以接收和发送的训练字段核对。

| RETRY | 事件和观察结果 |
| --- | --- |
| 1 | Gen2 支持撤回。回到 Gen1 后隔两拍要求重训练，保留变速位和 Gen1 通告。对端重新通告后可协商到 Gen2 |
| 2、3 | 62.5 MHz 的第 12,700,000 拍允许重试，第 12,699,999 拍发起的协商仍使用 Gen1 通告 |
| 4、5、8 | 分别允许首次 Gen3 均衡、关闭直升后重新经过 Gen3 和 Gen4、软件要求在已训练的 Gen3 上重新均衡 |
| 6、7 | Gen2 失败后限制已训练的 Gen3。另在实际切到 Gen2 后丢失 TS2，验证回到 Gen1 时的等待 |
| 9 | 重新申请已训练的 Gen3 失败后，先成功运行 Gen2。按每拍 16 ns 和 8 ns 独立累计，跨过换频及 Recovery，标称 203.2 ms 到期后重回 Gen3 |
| 10、11 | 同样提议 Gen3、协商到 Gen2。若 Gen2 失锁回到 Gen1，等待覆盖 Gen2 和 Gen3。若 Gen2 成功，保留 Gen2，等对端再次通告 Gen3 |

```powershell
./sim/run.ps1 recovery -Parameters @{RETRY=10}
```

#### 休眠握手期间写入重训练命令

Base 5.0 §4.2.6.5、§4.2.6.7.2、§5.3.2.1 和 §7.5.3.7–8 规定了电源管理握手、退出 L1、软件重训练命令与状态的关系。当端口已经应答 PM_Enter_L1，收到对端的 EIOS 时先完成休眠握手。v0.288.0 的 RP 复用原有待处理标志，保持 Link Training 可见。确定进入 L1 后重新发出请求。先回到 L0，再执行定向 Recovery，第二次回到 L0 时报告带宽管理事件。

L2 路径会经过断链。这里在 L2 入口撤销旧命令。退出 L1 的 Recovery 途中若转入 DL_Down，也撤销属于旧链路的请求。在 DL_Down 当拍或之后另写的命令可在新链路执行。按 §7.5.3.8 中 Link Bandwidth Management Status 的条件，跨越 DL_Down 的命令不产生这项中断。

[联合场景](../sim/tb_pm_retrain.sv)连接配置空间、电源管理、训练状态机和 PIPE 控制逻辑，对端从有序集事件接口提供激励。Gen1 ×2、62.5 MHz 下，`PHASE=0` 在对端 EIOS 前一拍写 070h，1 在同拍，2 在本端排空发送流期间，3 在本端发 EIOS 时写入。`MODE=0` 核对 L1 唤醒、定向重训练和中断，1 走 L2 和重新连接，2 在退出 L1 时断链，3 再在 Detect 中写入新命令。最终 L0 连续检查 16 拍。下列八组使用同拍及更晚写入。

```powershell
foreach ($phase in 1..3) {
    foreach ($mode in 0,1) { ./sim/run.ps1 pm_retrain -Parameters @{MODE=$mode; PHASE=$phase} }
}
./sim/run.ps1 pm_retrain -Parameters @{MODE=2; PHASE=1}
./sim/run.ps1 pm_retrain -Parameters @{MODE=3; PHASE=2}
```

[配置寄存器证明](../formal/pm_retrain.sv)独立给定休眠、唤醒、断链与重连的顺序，允许握手停顿、外部唤醒和重复写入。检查命令保持、旧请求撤销、首次和最终 L0 的状态读数、中断和写 1 清除。18 步基础检查和时序归纳通过，六个场景在 13 步内可达，包括断链同拍写入新命令，以及多次写入合并后的完成通知。物理状态的推进由环境给出。

```powershell
yosys -s formal/pm_retrain.ys
yosys-smtbmc -s bitwuzla --presat -t 18 build/pm_retrain.smt2
yosys-smtbmc -s bitwuzla -i -t 5 build/pm_retrain.smt2
yosys-smtbmc -s bitwuzla -c -t 16 build/pm_retrain.smt2
```

#### 从 L1 唤醒后发起重训练

软件在 L1 先写 Perform Equalization，再写 Retrain Link。按 Base 5.0 §4.2.6.4.1、§7.5.3.7–8 和 §7.7.3.2，RP 在退出 L1 时执行均衡，进入阶段 1 时清除 Perform。首次回到 L0 时仍需处理排队的重训练，Link Training 保持为 1，LBMS 和中断均为 0。第二次恢复沿用刚训练好的系数。结束后 Link Training 清零，LBMS 置位并通知主机。

[双端场景](../sim/tb_controller.sv)以 `MANAGE=18` 让 EP 进入 D3hot，分别检查以上流程和仅写 Perform、由 EP 唤醒的流程。后一种只均衡一次，两个带宽状态位和中断均保持清零。最后用配置写和读确认 EP 回到 D0。主机等待时间在这些场景中缩短。[配置模块](../sim/tb_retrain_wake.sv)另检查 INTx、单次 MSI 和写 1 清除。

下表列出 RP 的时钟拍号。两次唤醒各自只进入一次均衡阶段 1。v0.330.0 及以前的[历史记录](https://github.com/Meursualt/pcie5-mac/blob/v0.330.0/docs/integration.md#从-l1-唤醒后发起重训练)把均衡推迟到了首次 L0 之后。

| 反接链路 | 每通道位宽 | 首轮进入 L1 | 阶段 1 | 首次 L0 | 重训练完成 | 再次进入 L1 | EP 唤醒后阶段 1 | 返回 L0 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Gen3 ×4 | 16 | 11,178 | 11,204 | 13,083 | 13,416 | 14,254 | 14,283 | 16,057 |
| Gen4 ×2 | 8 | 32,210 | 32,308 | 38,079 | 38,745 | 41,864 | 41,962 | 47,554 |
| Gen5 ×8 | 32 | 11,875 | 11,925 | 14,341 | 14,491 | 16,396 | 16,452 | 18,859 |

```powershell
./sim/run.ps1 retrain_wake
./sim/run.ps1 controller -Parameters @{N=4; G=3; W=16; MANAGE=18; TRACE=1; ALL_RATES=1; REVERSE=1; RP_INVERT=9; EP_INVERT=6}
./sim/run.ps1 controller -Parameters @{N=2; G=4; W=8; MANAGE=18; TRACE=1; ALL_RATES=1; REVERSE=1; RP_INVERT=2; EP_INVERT=1}
./sim/run.ps1 controller -Parameters @{N=8; G=5; W=32; MANAGE=18; TRACE=1; ALL_RATES=1; REVERSE=1; SEQUENTIAL=1; RP_INVERT=153; EP_INVERT=102}
```

#### 双端重训练

`tb_controller MANAGE=12` 从 Gen1 开始，设置软件目标 Gen2 并禁止自主调速。第一次重训练时，在两端相连的 PIPE 数据线上把 TS1 和 TS2 的符号 4 改为仅支持 Gen1，保留变速标志。第二次训练时恢复真实通告，RP 在本次训练期间维持 Gen1。第三次再写 Retrain Link 后切换到 Gen2。

每次检查全部活动通道上 RP 发出的符号 4、两端 LinkUp 和 DL_Active、管理状态以及训练结束后 64 拍内是否多出一次 Recovery。随后分别通过 BAR 和 DMA 写入并读回 128 B。按顺序记录三次 RP 发送的 TS1 / TS2 组数。

| 接线与时钟 | 首次撤回 | 恢复通告 | 再次请求 |
| --- | --- | --- | --- |
| ×2 反接、32 位、Gen1 62.5 MHz 和 Gen2 125 MHz | 20 / 16 | 20 / 16 | 20 / 32 |
| ×4 反接、16 位、Gen1 250 MHz 和 Gen2 500 MHz | 18 / 16 | 18 / 16 | 18 / 32 |

×4 场景再用一次命令从 Gen2 升至 Gen5。逐档检查 Gen3、Gen4、Gen5 的均衡入口次数和管理状态，最后读回之前在 Gen2 写入的数据。按计划经过中间速率可以连续训练，因 200 ms 等待而暂留当前速率的请求则在本轮结束。

```powershell
./sim/run.ps1 controller -Parameters @{N=4; G=5; W=16; BOOT_SPEED=1; MANAGE=12; REVERSE=1; ALL_RATES=1; RP_INVERT=5; EP_INVERT=10; EP_PRECODE=0; F1=250000; F2=500000; POWER=0}
```

### 重新接线后的通道宽度

[双端控制器](../sim/tb_controller.sv)的 `REJOIN=1` 先触发运行中通道丢失。链路恢复到原速率、半数通道后，接回失效方向的全部连线，再由 RP 发起一次软件重训练。

按 Base 5.0 §4.2.6.3.5 和 §4.2.6.4，双方首次进入 L0 前的宽度扩展通告决定了维持 LinkUp 时的扩宽资格。这里双方在 Configuration.Complete 发出的 TS2 都未声明动态扩宽。台架检查重训练前带宽状态已清除，再检查双方保持原速率与半宽，LinkUp 和 DL_Active 连续，LBMS 置位且 LABS 保持清零。主机保留中断使能，写 1 清除后核对状态和中断。故障前的数据仍可读回。

配合 `POWER=1`、`REMOTE_WAKE=1` 和默认电源流程，由 EP 发 Beacon，双方重新进入 Detect 后再协商完整宽度。端口宽于实际接线时，仿真总时限单独计入上电时的部分接线 Detect。各个状态原有的等待时间检查保持。

| 实际接线 | 在线重训练后 | 重新检测后 | 观测结果 |
| --- | --- | --- | --- |
| Gen1 ×2，反接 | ×1 | ×2 | 两端按幸存的逻辑通道 0 发送和识别 Beacon |
| Gen2 ×2，正接 | ×1 | ×2 | [外部主机](peer.md#外部主机枚举双端控制器)按来源核对 34 次 EP MSI 和 3 次 RP MSI |
| Gen3 ×4，反接 | ×2 | ×4 | 第 7,763,925 拍两端数据链路就绪，重新枚举及 BAR、DMA 验证通过 |
| Gen4 ×4，RP ×4 接 EP ×8，反接 | ×2 | ×4 | 16 位 PIPE，Gen1/2 为 500 MHz，Gen3/4 为 1 GHz |
| Gen5 ×8，RP ×16 接 EP ×8，反接 | ×4 | ×8 | EP 在信道模型的引脚 11 发送 Beacon，RP 在引脚 4（逻辑通道 0）收到。重新枚举及 BAR、DMA 通过，EP 与 RP 分别发出 194 和 3 次 MSI |

Gen1 至 Gen4 使用 v0.314.0 的 RTL。Gen5 使用 v0.317.0 的 RTL，双端外部主机仿真在第 27,605,929 拍两端数据链路都重新就绪，仿真时间为 75.4100595 ms。以下参数可用于复现。

```powershell
./sim/run.ps1 controller -Parameters @{N=2; G=1; W=32; REVERSE=1; REJOIN=1; REMOTE_WAKE=1; RP_INVERT=1; EP_INVERT=2; POWER=1; TRACE=1; WRITE_COUNT=41; POSTED_BYPASS=1}
./sim/run.ps1 controller -CompileOnly -Parameters @{N=2; G=2; W=32; REJOIN=1; REMOTE_WAKE=1; POWER=1; HOST_ENUM=1; TRACE=1; WRITE_COUNT=33; STREAM_MSI=1; RP_INVERT=2; EP_INVERT=1; POSTED_BYPASS=1}
python sim/host_probe.py
./sim/run.ps1 controller -Parameters @{N=4; G=3; W=32; REJOIN=1; REMOTE_WAKE=1; REVERSE=1; RP_INVERT=10; EP_INVERT=9; POWER=1; TRACE=1; WRITE_COUNT=65; POSTED_BYPASS=1; STREAM_MSI=1; RETRY_EQ=1}
./sim/run.ps1 controller -Parameters @{N=4; G=4; W=16; F1=500000; F2=500000; F3=1000000; F4=1000000; ALL_RATES=1; RP_LANES=4; EP_LANES=8; REVERSE=1; RP_INVERT=6; EP_INVERT=144; RETRY_EQ=1; POSTED_BYPASS=1; SEQUENTIAL=1; WRITE_COUNT=79; STREAM_MSI=1; POWER=1; REMOTE_WAKE=1; TRACE=1; REJOIN=1}
./sim/run.ps1 controller -CompileOnly -Parameters @{N=8; RP_LANES=16; EP_LANES=8; G=5; W=32; REVERSE=1; REJOIN=1; REMOTE_WAKE=1; POWER=1; TRACE=1; ALL_RATES=1; RP_INVERT=153; EP_INVERT=166; POSTED_BYPASS=1; WRITE_COUNT=193; STREAM_MSI=1; RETRY_EQ=1; SEQUENTIAL=1; HOST_ENUM=1; PAYLOAD=256}
python sim/host_probe.py
```

### 运行中通道丢失

双端控制器的 `LANE_LOSS=1` 在链路运行时断开 EP 到 RP 方向低半数通道，反方向仍然接通。下面这组 Gen1 ×2 场景保留真实的 Recovery 超时计数。两端通过重新编号恢复为 ×1，整个协商过程保持 LinkUp 和 DL_Active。用例检查带宽中断及清除、故障前写入值、恢复后的双向数据访问，以及 L1 和 L2/L3 Ready 的进入和唤醒。

```powershell
./sim/run.ps1 controller -Parameters @{N=2; G=1; REVERSE=1; LANE_LOSS=1; RP_INVERT=1; EP_INVERT=2; POWER=1; REMOTE_WAKE=1; TRACE=1}
./sim/run.ps1 controller -Parameters @{N=4; G=1; REVERSE=1; LANE_LOSS=1; RP_INVERT=5; EP_INVERT=10; POWER=1; REMOTE_WAKE=1; WRITE_COUNT=96; TRACE=1}
```

反接 ×4 用例中，RP 的物理通道 0、1 单向失效，另两条的训练序列相差一拍。RP 在第 1,506,017 个 PCLK 回到 Gen1 ×2 的 L0。两端保留数据链路，继续双向访问并完成电源管理流程。

在 Gen5 ×2 上断开同一方向的一条通道后，RP 先在 1 GHz 的时钟参数下等待 24 ms，再退回 Gen1。在 62.5 MHz 下重试接收锁定，随后重新编号为 ×1。在第 25,509,155 个 PCLK，RP 已进入 Gen1 ×1 的 L0。请求软件重训练后，第 25,510,255 个 PCLK 回到 Gen5 ×1 的 L0。故障前的写入仍能读回，恢复后双向传输和电源切换通过。仿真保留了两次等待的完整计数。按 Base 5.0 §4.2.6.3–4 检查 Recovery、Configuration 和重新协商。

反接 Gen5 ×4 运行中让 EP 至 RP 的低两条通道失效。RP 在第 25,514,603 拍回到 Gen1 ×2，软件请求重训练后经 Gen3、Gen4，在第 25,518,177 拍恢复到 Gen5 ×2。DL_Active 连续，故障前的数据保持。停钟后验证 RP 只接受物理引脚 2 上的 Beacon，此时它对应逻辑 0 号通道。另用每向 64 笔写入，在第 25,522,930 拍由 EP 引脚 1 发出 Beacon，RP 在第 25,522,933 拍进入 Detect 后恢复模拟线路。第 25,659,843 拍双方的 DL_Active 均已置位。确认恢复 Gen5 ×4 后重新枚举，BAR 与 DMA 数据读回通过。

```powershell
./sim/run.ps1 controller -Parameters @{N=4; G=5; W=32; REVERSE=1; RP_INVERT=5; EP_INVERT=10; LANE_LOSS=1; SEQUENTIAL=1; WRITE_COUNT=128; POWER=1; REMOTE_WAKE=1; TRACE=1}
```

从 v0.308.0 起，合用 `RETRY_EQ=1` 和 `LANE_LOSS=1` 时，原来的逻辑通道 0 和缩宽后接替它的物理通道都参加预置重试。仿真台逐通道核对 FOM 评估次数和发送系数。重新升速后，继续工作的通道保留原来的均衡结果，退出的通道回到 P4，各通道都无需重新评分。

下面两组采用 v0.305.0 的 RTL。正接 Gen3 ×2 降为 ×1，双方在第 7,628,736 拍恢复 Gen3。反接 Gen5 ×4 在故障前每向写入 173 个 256 B 包，EP 交错发送 173 次 MSI。经过包损坏、确认丢失和重放后再断开两条通道。双方第 30,550,235 拍回到 Gen1 ×2，第 30,555,638 拍恢复 Gen5 ×2。EP 从物理引脚 1 发送 Beacon，RP 在引脚 2 接收。重新接通全部通道后，第 31,100,041 拍双方数据链路就绪，重新枚举、BAR 和 DMA 读回通过。

```powershell
./sim/run.ps1 controller -Parameters @{N=2; G=3; W=32; RP_INVERT=2; EP_INVERT=1; RETRY_EQ=1; LANE_LOSS=1; WRITE_COUNT=19; STREAM_MSI=1; POSTED_BYPASS=1; POWER=0; TRACE=1}
./sim/run.ps1 controller -Parameters @{N=4; G=5; W=32; F1=250000; F2=250000; F3=500000; F4=500000; ALL_RATES=1; REVERSE=1; RP_INVERT=9; EP_INVERT=6; POSTED_BYPASS=1; RETRY_EQ=1; SEQUENTIAL=1; PAYLOAD=256; WRITE_COUNT=173; STREAM_MSI=1; WIRE_ERRORS=1; LANE_LOSS=1; POWER=1; REMOTE_WAKE=1; TRACE=1}
```

以下四组还在故障前同时发起两笔 4 KiB 读取，核对 64 个完成包。表中的拍数从仿真起点算起，恢复时刻取双方都回到 L0 的较晚一拍。各行按实测记录，Gen2、Gen3、Gen4、Gen5 分别基于 v0.193.0、v0.184.0、v0.191.0、v0.174.0 的 RTL，测试平台的状态清除操作会影响后续绝对拍号。重训练期间 LinkUp 和 DL_Active 保持。重新接通全部通道后，从 L2 唤醒并重新枚举，BAR 与 DMA 读回均通过。

| 原链路 | 每向写入 | 降宽后的 Gen1 | 软件重训练后 | L2 唤醒后双方 DL_Active |
| --- | ---: | --- | --- | --- |
| Gen2 ×4 | 32 KiB | ×2，第 4,512,447 拍 | Gen2 ×2，第 4,512,890 拍 | Gen2 ×4，第 4,643,750 拍 |
| Gen3 ×8 | 32 KiB | ×4，第 7,509,480 拍 | Gen3 ×4，第 7,510,023 拍 | Gen3 ×8，第 7,642,280 拍 |
| Gen4 ×4 | 32 KiB | ×2，第 13,515,988 拍 | Gen4 ×2，第 13,517,837 拍 | Gen4 ×4，第 13,653,271 拍 |
| Gen5 ×16 | 64 KiB | ×8，第 25,517,130 拍 | Gen5 ×8，第 25,520,718 拍 | Gen5 ×16，第 25,661,766 拍 |

Base 5.0 §4.2.4.8 规定了解偏斜时的接收错误处理。Gen3 用例中 RP 引脚 4 的缓存峰值为 48 个符号，容量为 64。Gen4 用例中 RP 的引脚 0 和 1 断开，第 15,346 拍引脚 2 和 3 已分别缓存 64、60 个符号。各再到达 4 个符号时只有引脚 2 溢出，位图为 `0x0004`。Gen5 用例中 RP 的接收引脚 0 至 7 断开，余下引脚继续收数，8、10、12、14 出现一次同时溢出。测试平台的 `LOSS_OVERFLOW=21760` 对应此时序下的实测位图 `0x5500`。仅在接收锁定阶段核准这一次事件，同时检查 Device Status 的可纠正错误置位和写 1 清除。事件缺失、重复、引脚不符或伴随其他错误均会使验证失败。默认值 0 要求全程无此错误。

```powershell
./sim/run.ps1 controller -CompileOnly -Parameters @{N=4; G=2; W=32; LANE_LOSS=1; REVERSE=1; RP_INVERT=9; EP_INVERT=6; HOST_ENUM=1; STREAM_MSI=1; WRITE_COUNT=256; STRESS=1; POSTED_BYPASS=1; POWER=1; REMOTE_WAKE=1; TRACE=1}
python sim/host_probe.py
./sim/run.ps1 controller -Parameters @{N=8; G=3; W=32; REVERSE=1; LANE_LOSS=1; LOSS_OVERFLOW=0; SEQUENTIAL=1; RP_INVERT=149; EP_INVERT=170; WRITE_COUNT=256; TRACE=1; STRESS=1; POWER=1; REMOTE_WAKE=1; POSTED_BYPASS=1}
./sim/run.ps1 controller -Parameters @{N=4; G=4; W=32; LANE_LOSS=1; REVERSE=1; RP_INVERT=5; EP_INVERT=10; POWER=1; REMOTE_WAKE=1; WRITE_COUNT=256; STRESS=1; POSTED_BYPASS=1; SEQUENTIAL=1; TRACE=1; LOSS_OVERFLOW=4}
./sim/run.ps1 controller -Parameters @{G=5; N=16; W=32; REVERSE=1; LANE_LOSS=1; RP_INVERT=16988; EP_INVERT=43833; POWER=1; REMOTE_WAKE=1; WRITE_COUNT=512; SEQUENTIAL=1; TRACE=1; STRESS=1; POSTED_BYPASS=1; LOSS_OVERFLOW=21760}
```

#### 缓存刚好填满和实际溢出

`RP_DELAY` 设置[数字通道](../sim/pipe_channel.sv)在 P0 给 RP 到 EP 的所有通道增加的 PCLK 拍数。原有的偶数通道一拍、奇数通道两拍仍然保留。接收端检测、时钟切换握手及低功耗载波检测保持原时序。这个参数按拍计数，切换速率时每拍对应的时间也会变化。

在 Gen4 ×8 反接、32 位、500 MHz 下，让 EP 至 RP 方向的物理通道 0 至 3 断开。给反方向增加 6 拍即 12 ns 的延迟，EP 晚些看到 RP 的训练序列，RP 因而继续收到更多数据。`LOSS_OVERFLOW` 给出期望的物理通道位图，测试平台只用它检查结果。

| RP 到 EP 额外延迟 | RP 引脚 4、5 观察到的峰值 | 解偏斜结果 | RP → EP、EP → RP 传输周期 |
| --- | --- | --- | --- |
| 0 拍 | 64、64 | 刚好填满，全程无溢出 | 1,025、1,263 |
| 6 拍 | 64、60 | 引脚 4、6 同拍溢出一次，位图 `0x0050` | 1,058、1,417 |

两组在断线前每向传输 24,704 B，EP 在 193 笔写之间发送 193 次 MSI。两笔 4 KiB 读合计收到 64 份完成包。开发时逐拍观察到，第二组第 13,740 拍没有出队，引脚 4 和 5 各收到 4 个符号。引脚 4 已满，引脚 5 还有 4 个空位。测试平台核对故障引脚、Device Status 和写 1 清除。两组都保持数据链路，恢复到 Gen4 ×4 后读回原数据并继续双向访问。

进一步在 6 拍延迟下接回线路并启用电源管理。台架核对物理引脚 4 和 6 的溢出并在 RP 清除错误后，接回线路，重训练后链路保持 Gen4 ×4。两次退出 L1 时，两类 UpdateFC 均在 2 ns 内开始发送。随后 EP 从物理引脚 3 发起 Beacon，RP 从对应的物理引脚 4 接收。恢复全宽后重新枚举，BAR 及 DMA 数据检查通过。

```powershell
$traffic = @{G=4; N=8; W=32; REVERSE=1; LANE_LOSS=1; RP_INVERT=150; EP_INVERT=105; POWER=0; WRITE_COUNT=193; STRESS=1; POSTED_BYPASS=1; STREAM_MSI=1; SEQUENTIAL=1; TRACE=1; ALL_RATES=1}
./sim/run.ps1 controller -Parameters $traffic
./sim/run.ps1 controller -Parameters ($traffic + @{RP_DELAY=6; LOSS_OVERFLOW=80})
$traffic.POWER = 1
./sim/run.ps1 controller -Parameters ($traffic + @{RP_DELAY=6; LOSS_OVERFLOW=80; REJOIN=1; REMOTE_WAKE=1})
```

#### 单向断线时逐通道记录满载

[双端台架](../sim/tb_controller.sv)在两个发送端都清空待确认包后，以 `LOSS_WAIT` 选择断线前等待的下降沿数，默认 32。取 0 时对齐当前或下一个下降沿。在原速率和原宽度的 Recovery.RcvrLock 中，`LOSS_FULL` 检查仍连接的 RP 引脚中哪些曾经用完解偏斜空间。默认值 −1 关闭这项比较。`LOSS_OVERFLOW` 单独核对收到额外数据时报告的错误及通道号。依据 Base 5.0 §4.2.4.8、§4.2.6.4。

| 速率、接线与 PIPE | 额外延迟 | 等待拍数 | 曾填满 | 报告溢出 | 恢复宽度 |
| --- | ---: | ---: | --- | --- | --- |
| Gen1 ×4，16 位，125 MHz | 1 | 0 | 0 | 0 | ×2 |
| Gen5 ×16，32 位，1 GHz | 3 | 31 | 5500h | 5500h | ×8 |
| Gen5 ×16，32 位，1 GHz | 3 | 32 | FF00h | 0 | ×8 |

两组 Gen5 记录都在断线前双向各写入 32,896 B，EP 交错发出 257 次 MSI。两笔并发的 4 KiB 读核对了 64 份完成包。断线仅作用于 EP 到 RP 方向的引脚 0 至 7。

等待 31 拍时，第 16,749 拍 RP 引脚 8、9 分别已有 64 和 60 个符号。该拍没有取出数据，又各收到 4 个符号。引脚 8、10、12、14 一起报告一次溢出，位图为 5500h。等待 32 拍时，引脚 8 至 15 均曾填满，直到转入训练都没有再向已满的通道写入。两组均保持数据链路和原有数据，接回线路后先维持 ×8，随后通过 L2 唤醒、重新枚举和数据访问。

这组仿真使用开发时冻结的 RTL 和台架。31 拍场景从逐拍追踪读出峰值，32 拍与零等待场景使用台架内的逐通道检查。下列参数可在当前台架中选择这三种情况。

```powershell
./sim/run.ps1 controller -Parameters @{G=1; N=4; W=16; REVERSE=1; LANE_LOSS=1; RP_INVERT=6; EP_INVERT=9; POWER=1; WRITE_COUNT=49; POSTED_BYPASS=1; STREAM_MSI=1; TRACE=1; LOSS_OVERFLOW=0; ALL_RATES=1; RP_DELAY=1; REJOIN=1; REMOTE_WAKE=1; LOSS_FULL=0; LOSS_WAIT=0}
$loss = @{G=5; N=16; W=32; REVERSE=1; LANE_LOSS=1; RP_INVERT=16988; EP_INVERT=43833; POWER=1; WRITE_COUNT=257; STRESS=1; POSTED_BYPASS=1; STREAM_MSI=1; SEQUENTIAL=1; TRACE=1; ALL_RATES=1; RP_DELAY=3; REJOIN=1; REMOTE_WAKE=1}
./sim/run.ps1 controller -Parameters ($loss + @{LOSS_WAIT=31; LOSS_FULL=21760; LOSS_OVERFLOW=21760})
./sim/run.ps1 controller -Parameters ($loss + @{LOSS_WAIT=32; LOSS_FULL=65280; LOSS_OVERFLOW=0; PM_RESTART=1; PM_POLL=1})
```

这些场景用 Verilator 5.055 的定时模型执行。双端共享 RP 已确认的 PCLK，各端按本地 PCLK 编码计时。在具备 Verilator 和 C++20 工具链的环境中，可以用下面的命令生成模型。测试平台省略部分无关的输出引脚，参数和任务实参的位宽也可能触发工具警告。

```sh
verilator --binary --timing -Wno-fatal --top-module tb_controller \
  -GN=2 -GG=5 -GREVERSE=1 -GLANE_LOSS=1 -GRP_INVERT=1 -GEP_INVERT=2 \
  -GPOWER=1 -GREMOTE_WAKE=1 -GTRACE=1 -f rtl/files.f \
  sim/pipe_channel.sv sim/pipe_sideband.sv sim/tb_controller.sv
./obj_dir/Vtb_controller
```

```powershell
./sim/run.ps1 controller -Parameters @{N=2; G=5; BOOT_SPEED=3; MANAGE=5; REVERSE=1}
```

在 Gen5 ×2 反接场景，`RP_PRECODE=0, EP_PRECODE=1` 只在 RP 至 EP 方向开启预编码。另用 `RETRY_EQ=1, MANAGE=3` 使 RP 的一个接收通道拒绝一次评估，EP 的对应通道拒绝两次。通过消息总线确认两端分别写入 P6 和 P5 的发送系数，其他通道仍为 P4，降速再返回后保留选择。按 PIPE 5.1 §8.20，取消一次评估仍会等待并确认旧结果，忽略其分数。即便写确认滞后，也会在下一次请求前发出撤销。

`tb_pm` 覆盖链路恢复打断 L1 协商的情况。`tb_margin` 验证独立左右 / 上下步进、超限回退、清除误码、转发 Retimer 反馈和速率变化时停止采样。

顶层使用整包并行接口，组合路径包含包解析、数据选择和校验。升高时钟频率或通道数会提高实现难度。Yosys 的通用综合与结构检查只验证 RTL 转换和连接，实际最高时钟和应用吞吐量需在指定工艺和布线条件下测定。

例如把 `MAX_PAYLOAD` 从 128 增至 4096 时，每条应用数据通道由 1024 位增至 32768 位。下方的综合流程也在 Gen5 ×2 EP、`MAX_PAYLOAD=4096`、32 位 PIPE 配置完成，结构检查通过。Verilator 检查这个宽度时可指定 `--replication-limit 131072`，让工具接受显式的整包清零与掩码。

对 Gen5 ×16、32 位 PIPE 的 RP 执行了以下通用综合和结构检查。宽数据通道在展开接收逻辑时需要调高 slang 的循环展开上限。

```sh
yosys -p 'read_slang --unroll-limit=50000 --top pcie_controller -G ROOT_PORT=1 -G LANES=16 -G PIPE_WIDTH=32 -f rtl/files.f; hierarchy -check -top pcie_controller; proc; opt; memory -nomap; opt; check -assert; stat'
```

在 v0.121.0 的同一条命令中加入 `-G MAX_PAYLOAD=256 -G TAGS=32 -G CPL_DEPTH=128`，得到 67,665 个通用中间单元，结构检查报告 0 个问题。此处保留存储器，单元数随工具版本和优化设置变化。
