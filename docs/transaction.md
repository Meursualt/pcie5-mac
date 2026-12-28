# 事务接口

`pcie_tl` 包含一个请求端、一个完成端和单功能配置空间。链路双向传输，两个端口都可发起访存。应用侧所有握手在 PCLK 上升沿采样，`valid` 和 `ready` 同时为 1 时接受一次请求。应用在等待接受期间保持输入稳定。下文给出本地发起端在 Non-Posted 请求受阻时的切换规则。

## 本地发起请求

| req_op | 操作 | 有效的参数 |
| --- | --- | --- |
| 0 | 读内存 | 字节地址、DW 数、字节使能 |
| 1 | 写内存 | 同上，附带小端数据 |
| 2 / 3 | RP 读 / 写配置空间 | req_target 为 BDF，req_addr 为功能内偏移，长度为 1 DW |
| 4 / 5 | RP 读 / 写 I/O | 32 位地址，长度为 1 DW |

- `req_addr` 低两位为 0，`req_len` 的范围是 1 至 1024，单位是 4 字节。1 DW 的 `req_last_be` 应为 0。第一个 DW 放在 `req_data[31:0]`。应用按设备 MPS、MRRS、4 KiB 边界拆分访问。
- 握手当拍的 `req_error` 表示本地拒绝，本次没有生成 TLP。常见原因包括地址窗口、字节使能或命令寄存器配置错误。内存写是 Posted 请求，成功提交后无返回包。
- `req_cookie` 是应用自选的 16 位编号。返回通道每次握手给出一份 Completion，`rsp_cookie` 用于关联，`rsp_len` 为数据 DW 数，`rsp_last` 表示最后一份。`rsp_byte_count` 包括这一份在内的剩余有效字节跨度，`rsp_lower` 是第一个有效字节的低七位地址。数据仍按 DW 对齐。应用应检查 `rsp_poisoned` 和 `rsp_status`，后者的 0、1、4、7 分别表示成功、请求不受支持、完成端中止、本地超时。配置访问遇到 CRS 会重新发出。
- 请求端用 5 位范围内的 Tag，`TAGS` 取 2 到 32 的 2 次幂。配置访问的超时为 1 秒，其余为 20 毫秒。
- 读完成边界按 Base 5.0 §2.3.1.1 和 §7.5.3.7 处理。RP 向下游读按 128 B 预留返回槽。EP 缺省按 64 B 预留，软件可在确认上游主机支持 128 B 后设置 EP Link Control 寄存器的位 3。`CPL_DEPTH` 取 2 的幂，RP 至少 32，EP 至少 64。
- 应用在当前拍取走的完成结果立即腾出一个槽。若待发读请求需要两个槽，满队列时释放第一个仍会阻塞，释放第二个的同一拍即可接受请求。该路径让 `rsp_ready` 参与计算 `req_ready`，上层需避免在两者之间建立反向组合反馈。断链期间 RP 生成的本地 UR 也可以当拍使用腾出的队首槽。
- 配置读遇到 UR、CA 或链路断开时，RP 在本地把 `rsp_data[31:0]` 设为全 1，供软件探测设备。应答保留失败状态和 `rsp_len=0`。线上错误完成包的长度字段按规范忽略。
- 匹配完成包时核对 Tag、请求者 ID、TC、RO、No Snoop、剩余字节数和低位地址。接收端忽略完成包的 IDO。发送端未启用 IDO，生成完成包时该位清零。
- 按 Base 5.0 §2.3.1.1，PCI-X 桥返回的首个内存读完成包允许设置 BCM。接收端核对该包覆盖的字节数，向应用返回的 `rsp_byte_count` 仍是含当前包的剩余总字节数。后续包再次设置 BCM 按格式错误处理。控制器自身生成的完成包将 BCM 清零。
- 内存读完成包的请求者和 Tag 匹配，只有 Byte Count、Lower Address 或这两个字段不符时，按 Base 5.0 §2.3.2 脚注 28 的建议作为 Unexpected Completion 丢弃。保留原请求、剩余字节数和缓冲预留。若 TC、长度、分段或 BCM 同时违规，仍按 Malformed TLP 处理。检查分段边界使用原请求的下一字节地址。
- 配置请求收到 CRS 后，原请求在线上结束。重发被阻塞时，提前收到的同 Tag 完成包按 Unexpected Completion 处理。只有 Non-Posted 发送端的 `valid` 与 `ready` 同拍为 1 后才重新开放匹配。参考 Base 5.0 §2.3.2。

### 发起端的写入优先通行

`req_*` 每拍最多接受一项，只有握手成功的请求才转交控制器。在 `req_valid=1` 且 `req_ready=0` 的上升沿，尚未被接收的读、配置写或 I/O 写仍归应用管理。若有解除阻塞所需的内存写，应用可以从下一拍起改送这笔写，保存原请求及 Cookie，写入握手后再提交原请求。控制器只在接受该请求时才为它分配 Tag 和应答空间。已完成握手的请求交给控制器管理，应用只处理它返回的状态。

同一 TC 下，较晚的写入可以通过受阻的 Non-Posted 请求。应用有多个请求源时应让写入有机会被选中，及时重提保留的请求。等待接受的 Posted 写需保持到握手完成，后续读写按提交次序处理。参见 Base 5.0 §2.4 表 2-40 A2 至 A4、B2、C2 和[额度用尽时的双端测试](integration.md#后到写入先完成)。

### 配置读完成边界

先读主机端口的 Link Control。若位 3 为 1，可对端点的 Link Control 做一次读改写，置位相同的位。本设计中两个寄存器都在 070h，RP 固定上报 1。软件应保留其他控制位，写入高半字时注意状态位的写 1 清除语义。

请求握手时按地址覆盖的边界区间数预留返回槽，并在该 Tag 上保存边界。之后修改寄存器仅影响新请求。例如地址 60 至 131 共 72 字节，按 64 B 占 3 个区间，按 128 B 占 2 个区间。`tb_requester` 让两笔读同时在途，交错返回，检查错误的分段被拒绝。最后一份分段或失败状态会释放该请求剩余的预留量。

| EP 设置 | 每笔 4 KiB 读预留 | 64 个空槽下可同时发起的整页读 |
| --- | ---: | ---: |
| 64 B，位 3 清零 | 64 | 1 |
| 128 B，位 3 置位 | 32 | 2 |

整页读取还需将 Max Read Request Size 设置到 4096 B，并有足够的 Tag 和请求额度。通过 `tb_controller` 的 `STRESS=1` 场景检查两笔在途请求。固定最大载荷为 128 B，应用暂停取数，发出两笔读后将位 3 清零，再核对两组各 32 份返回的应用编号、数据、剩余字节数和末包标志。

### 请求端返回空间的形式验证

[验证模块](../formal/requester.sv)分别连接 EP 和 RP，使用 32 个 Tag、64 个返回槽、128 B 最大载荷。首个时钟要求复位，并约束 DL_Active 只会在 DL_Up 时出现。其余时间，链路、复位、输入请求、收到的完成包和应用接收许可均可变化。请求负载与应用编号固定为零，只验证控制和容量。

参考模型根据请求首尾字节所在的读完成边界独立计算最坏分段数，并从实际请求包头取得 Tag，核对保留的边界。端点设置可以在任意一拍改变。按 Tag 顺序累加，每个位置的差值必须正好是对应请求仍占用的预留槽，末尾累计数必须等于 RTL 的总预留量。检查已排队和仍预留的总量始终不超过 64，退休、超时、断链收尾和同拍释放时的计数和环形队列指针保持一致。该证明覆盖所列参数下任意长度的输入序列。包内容、地址路由和实际时限另由模块功能测试及[独立对端](peer.md)检查。

每个活动 Tag 的剩余有效字节跨度为 1 至 4096，加上首个 DW 的起始偏移后向上取整，应等于剩余 DW 数。对于最多 128 B、无摘要、成功的最后一份普通读完成包，模型独立解释线上的字节数和低地址。只有位置匹配才释放 Tag。错误包和意外包均不会进入应用队列、引发 CRS 重试或释放请求。覆盖搜索在第 2 步找到了连续两拍接收两笔 4 KiB 内存读的场景，在第 3 步找到已接收部分数据后收到错位尾包的场景。

从 v0.92.0 起，空闲 Tag、等待重试的配置请求和已超时的请求都并行选择最低编号。验证模块用顺序扫描作参考，在每个时刻核对三种选择，包括空集合。`tb_requester` 先占满所有 Tag，倒序释放偶数编号并重新分配，然后让所有请求同时超时。RP 还按逆序收到配置重试通知，让链路层接口保持 `ready=1` 和 `DL_Active=0`，恢复后检查每项重发的原始包头、数据和长度。形式验证另按实际发出包头的 Tag 登记重试，检查重试等待只在发送握手、超时、断链取消或复位时结束。

```powershell
./sim/run.ps1 requester -Parameters @{ROOT=1; TAGS=32}
./sim/run.ps1 requester -Parameters @{ROOT=0; TAGS=8}
```

在 Windows OSS CAD Suite 中运行以下命令，两种角色的基础检查和时序归纳均应通过。

```powershell
New-Item -ItemType Directory -Force build | Out-Null
yosys -s formal/requester.ys
$checker = Join-Path (Split-Path -Parent (Get-Command yosys-smtbmc).Source) 'yosys-smtbmc-script.py'
foreach ($role in 'ep','rp') {
    python -B $checker -s bitwuzla --noprogress -t 3 "build/requester_$role.smt2"
    python -B $checker -s bitwuzla --noprogress -i -t 3 "build/requester_$role.smt2"
    python -B $checker -s bitwuzla --noprogress -c -t 6 "build/requester_$role.smt2"
}
```

## 处理对端访问

- EP 使用一个 64 位、可预取、默认 4 KiB 的 BAR0。RP 用本地 `csr_*` 访问 Type 1 配置空间，`csr_addr` 为字节偏移，读为组合逻辑，按 `csr_be` 同步写。先设置总线号和转发窗口，再发下游请求。
- 对小于一页的 BAR，检查请求的首尾地址。越过 BAR 但仍位于同一页的访问按 UR 处理，应用端不会收到局部写入。跨 4 KiB 页的请求按 Malformed TLP 处理。
- 完成端接收读请求时锁存 Device Control 的 MPS。第一段最多取 MPS 减去地址在自然 128 B 边界内的偏移量。后续每段最多取 MPS，最后一段按剩余长度返回。例子中 MPS 设为 512 B，地址偏移 124 B，读取 1024 B，会依次向应用请求 388、512、124 B。起始地址对齐、MPS 为 4096 B 时，可用一个完成包返回整页。每个分段分别处理字节使能和剩余字节数。
- EP 的 `irq_valid/irq_ready` 触发单向量 MSI。RP 在 `mem_p_*` 接收这笔内存写。`system_error` 对应 Root Control 中允许上报的错误。
- RP 发出 `turn_off` 后，两端在相应关机消息生效时停止接受新请求及 MSI。应用可在关机确认前结束已接受的读应答。
- PCI Express EP 收到 MRdLk 时，以 CplLk 与 UR 状态结束请求，保留剩余字节数和首字节地址。当前实现未通告 AtomicOp 执行能力。合法原子请求返回 UR，字节数按单个操作数计算，错位请求按 Malformed TLP 处理。依据为 Base 5.0 §2.2.7、§2.2.9、§2.3.1.1 和 §6.5。
- 按 §2.3.1 的 10 μs 限制，EP 应用需及时接受 Posted 写，或由系统约束发送时机，保证正常工作时每个请求在规定时间内获接收并释放相应额度。

`tb_segments` 核对全部六档 MPS，覆盖首地址偏移 124 B、首尾部分字节、仅余一个 DW、4 KiB 长度与字节数的特殊编码、应用和链路两侧等待，以及在第二段发生中止时结束请求。

### 让写入通过暂停的读请求

从 v0.90.0 起，原先共用的 `mem_valid` 和 `mem_ready` 拆分成两组独立握手。应用可在同一拍接收两路。每一路只在自己的 `valid` 和 `ready` 同时置位时接收一次。地址均为完整字节地址，长度单位为 DW。

| 通道 | 应用接收的字段 | 接收后 |
| --- | --- | --- |
| `mem_p_valid` 和 `mem_p_ready` | 普通内存写，含 MSI。字段为 `mem_p_addr`、`mem_p_len`、`mem_p_first_be`、`mem_p_last_be`、`mem_p_data` | 按字节使能提交写入，无返回包 |
| `mem_np_valid` 和 `mem_np_ready` | 内存读或 RP 接收的 I/O 读写。字段为 `mem_np_addr`、`mem_np_len`、`mem_np_first_be`、`mem_np_last_be`。`mem_np_io` 表示 I/O，`mem_np_write` 标识 I/O 写，写值在 `mem_np_wdata[31:0]` | 每次握手对应一份应答。拉高 `mem_rsp_valid`，保持至 `mem_rsp_ready`。读值放在 `mem_rdata`，用 `mem_abort` 表示中止 |

按 §2.2.5，1 DW 请求的字节使能可以全部为零。对支持的地址，控制器丢弃空内存写，直接完成空内存读和空 I/O 读写，两组应用请求口都不会拉高。读完成携带 1 DW 零值。空内存读的 Byte Count 为 1，Lower Address 保留请求地址低 7 位。I/O 的 Byte Count 为 4，Lower Address 为 0。对未开放的地址仍按 UR 处理。

应用应在等待回应读或 I/O 时继续处理写入。单端口存储器需公平仲裁，避免等待某笔读请求时又堵住释放这笔读的通知写。接收队列按 Base 5.0 §2.4 表 2-40 保留先前写入对后续请求的顺序约束。后到的写入可通过受阻的读和 I/O 请求，适用于同一 TC。

`tb_completer` 在两路同时有效时，依次暂停两路、单独接收写、同拍接收读写、等待读结果时继续写。`tb_windows` 检查 I/O 读写被暂停时的通路。`tb_controller` 设为 `POSTED_BYPASS=1` 时，两端各自等到对端的通知写才允许接收先前的读请求。`sim/peer.py --pipe --page` 另用独立参考端核对被暂停的读请求最终返回的内容。

### 完成端如何拆分内存读

[完成端证明](../formal/completer.sv)使用单功能 EP、4 KiB 的 BAR 和 4096 B 最大载荷。输入从该页内起始。模型逐项检查首尾字节使能和跨页条件，只有符合要求的内存读才进入分段处理。每个请求长度为 1 至 1024 DW，允许选择 3 DW 或 4 DW 地址格式、任意 TC、10 位 Tag、RO 和 No Snoop 属性。TH 置位时按全字节读处理。允许接收请求后改变 MPS、暂停存储器或完成包接口、中止返回、复位及断链。

参考模型记录读区间的起止字节，独立计算当前剩余长度。每个分段都检查访问地址、字节使能、载荷上限、下一处分界和完成包字段。非末段在 128 B 边界结束，发生 CA 后结束当前请求。证明只检验控制与包头，数据值由 `tb_completer`、双端读回和独立对端核对。

基础检查和时序归纳均通过。覆盖搜索在第 1 步分别找到字节使能违规和跨页违规的路径，又在第 2、4、7 步找到空字节读、完整 4 KiB 的单个完成包，以及整页请求先返回部分数据再中止的路径。

```powershell
New-Item -ItemType Directory -Force build | Out-Null
yosys -s formal/completer.ys
$checker = Join-Path (Split-Path -Parent (Get-Command yosys-smtbmc).Source) 'yosys-smtbmc-script.py'
python -B $checker -s bitwuzla --noprogress -t 6 build/completer.smt2
python -B $checker -s bitwuzla --noprogress -i -t 6 build/completer.smt2
python -B $checker -s bitwuzla --noprogress -c -t 10 build/completer.smt2
```

## 逐通道配置寄存器

通道号从 0 开始，按最大支持宽度编排。低编号通道占用低位，最后一个寄存器中空余的位读回 0。读配置时先按整张表选择一个 DWORD，省去每条通道依次比较地址的逻辑。

| 表 | 首地址 | 每条通道 | 可见条件 |
| --- | --- | --- | --- |
| Gen3 均衡预设和接收提示 | 12Ch | 16 位 | `MAX_GEN` 至少为 3 |
| Gen4 均衡预设 | 180h | 8 位 | `MAX_GEN` 至少为 4 |
| Gen5 均衡预设 | 1C0h | 8 位 | `MAX_GEN` 为 5 |
| 裕量控制和状态 | 1E8h | 低 16 位控制，高 16 位状态 | `MAX_GEN` 至少为 4 |

按 Base 5.0 表 7-58、7-69、7-78、7-81 至 7-83，[配置空间证明](../formal/config.sv)逐项比较两种端口角色、五个代际上限和五种宽度的 50 个实例。地址、通道预设、裕量状态、写入值和字节使能都可独立变化。模型在首拍复位，分别记录每条通道的低字节和高字节。数据链路有效且当前为 Gen4 或 Gen5 时才接收裕量命令。第 7 位保持 0。复位、热复位或 `dl_active` 变为 0 后，控制字恢复到 `9C38h`。

基础检查、时序归纳和覆盖检查均已通过。两个覆盖场景分别在 EP 和 RP 的第 15 号通道先写低字节、再写高字节，随后从 224h 读回 `A512h`。在仓库根目录运行以下命令。

```sh
yosys -s formal/config.ys
yosys-smtbmc -s bitwuzla -t 3 build/config.smt2
yosys-smtbmc -s bitwuzla -i -t 3 build/config.smt2
yosys-smtbmc -s bitwuzla -c -t 6 build/config.smt2
```

单独对 Gen5 ×16 的配置模块做 Yosys 通用综合。在相同的 `read_slang`、`proc`、`flatten`、`opt`、`memory -nomap` 和 `opt` 流程下，EP 的最长组合路径从 67 级降到 13 级，RP 从 67 级降到 15 级。通用逻辑单元分别从 378 降到 311、从 513 降到 443。这里只比较模块内的组合逻辑结构。

## 配置头的 Cache Line Size

按 Base 5.0 §7.5.1.1.7，两种角色的偏移 `0Ch` 都保留软件写入的 8 位值，初始为零。它用于兼容传统软件，传输仍按 MPS、MRRS 和完成边界分段。相邻的 Latency Timer 与 BIST 保持零，Header Type 在 EP 上为 0，在 RP 上为 1。

`tb_tl` 走 EP 配置包和 RP 本地寄存器，遍历全部 16 种字节使能。只有选中最低字节时才更新。`tb_config` 检查 D3hot 保留与复位清零。`tb_controller` 在次级总线复位和链路禁用后核对 EP 恢复默认值和 RP 保留原值，断电复位后两端都清零。使用[外部主机枚举](peer.md#外部主机枚举双端控制器)时，主机也先完成两端 0Ch 的编程，随后在 Gen5 ×16 远端唤醒后核对 RP 保留、EP 清零。

## 主机端口双向地址判断

Base 5.0 §7.5.1 定义 Type 1 的内存窗口和 Command 控制位。普通窗口比较物理地址的高 12 位并要求 32 位以上地址位全零。预取窗口比较完整地址的位 63 至 20。两类窗口均按 1 MiB 对齐，包含上下界。上界小于下界时该窗口为空。

| 访问方向 | 放行条件 | 其余处理 |
| --- | --- | --- |
| 主机向设备发内存请求 | Memory Space Enable 为 1 且命中任一下游窗口 | 本地 `req_error` |
| 设备向主机发内存请求 | Bus Master Enable 为 1 且地址位于已启用的下游窗口之外 | 读请求返回 UR，写请求丢弃并记录 Posted UR |

本设计只有一个下游端口，未启用 ACS Upstream Forwarding。按 §6.12.1.1，入口收到目标指向自身出口的请求时，规范将处理方式留给实现决定。本实现选择 UR，保护主机一侧的写接口。主机软件应按系统地址图设置窗口，并避免与主机内存和 MSI 目标重叠。

`tb_windows` 检查普通与预取窗口的首末地址、跨 8 GiB 边界、地址高位、空窗口和命令位切换。`tb_controller` 的 `WINDOW_GUARD=1` 在真实 TLP 路径上先写入一组主机数据，再让设备回指自身 BAR。读回主机原数据，同时核对 UR、设备状态和总线主控的关闭与重新开放。

### 接收时的配置

从 v0.145.0 起，主机端每个 Posted 包和它通过 LCRC、序号检查并进入队列时的配置一起保存。记录包括 Bus Master Enable 和 Memory Space Enable 的有效值、普通与预取内存窗口以及 MPS。主机暂停接收期间，软件清除总线主控位、改变窗口、减小 MPS 或进入 D3hot，都会影响后续到达的请求。已排队的写仍按各自到达时的设置判断。应用应保持主机侧写入通道可用，直到已接受的写入交付完毕。

`WINDOW_GUARD=1` 让 EP 向同一地址依次发出五笔写入。在主机暂停接收期间，前两笔获准，第三笔到达时关闭总线主控，第四笔到达时该地址落在下游窗口，第五笔到达前恢复原设置。进入 D3hot 后才释放应用。检查第一、第二、第五笔按序交付，另外两笔各报一次 UR。回到 D0 后通过 DMA 读回第五笔数据。Gen1 ×1 使用单 DW 写入。Gen5 ×8、32 位 PIPE、`PAYLOAD=512` 时三笔通过的写入各为 256 B，排队后还把 RP 的 MPS 从 256 B 调回 128 B。

## 链路断开

按 Base 5.0 §2.9，EP 在 DL_Down 时清空事务状态和非粘滞配置，应用同步终止对应上下文。RP 保留自身配置，使用事先预留的返回缓存向本地应用交付未完成请求的 UR 状态。已入队的返回结果仍可读取。断链期间提交的有效 Non-Posted 请求也由本地返回 UR，Posted 写以 `req_error` 结束。若断链时有正在进行的 PME_Turn_Off，RP 将它作为已确认处理。

RP 保留已经进入接收队列的上行 Posted 包。应用在 `dl_up=0` 期间仍须按照 `mem_p_valid && mem_p_ready` 接收这些写入。Bus Master Enable 和窗口按包入队时的状态判断。主机应在重新分配这些 DMA 目标地址前先完成交付。EP 在断链时清空接收队列。两端的基本复位都会清空所有缓存。

`tb_pme` 让一次写入阻塞后续消息，断链后才允许应用接收。已接收的 PM_PME 与 ERR_FATAL 分别进入主机 PME 和次级状态寄存器。旧连接的 INTx 与 PME_TO_Ack 在重连后失效。新连接的 INTB 仍能正常置位。参见[带着待交付写入重连](data-link.md#带着待交付写入重连)。

RP 采用板上固定连接。Slot Status 的 Presence Detect State 恒为 1，DLL 活动状态变化会置位配置偏移 078h 的第 24 位，写 1 清除。第 12 位控制该事件是否触发本地中断。EP 的 Device Control 2 位于 088h，置位第 4 位会暂停完成超时检测，清零后仍在途的请求从头计时。

RP 对 PME、DLL 活动状态变化、两种带宽变化和各代均衡请求分别记录待处理中断，使用同一个向量。

- 传统模式下，`root_irq` 汇总本地 INTA 与下游的 `intx[3:0]`。Command[10] 屏蔽本地 INTA，Status[3] 仍显示本地待处理状态。下游 INTx 引脚独立转发。
- 配置 054h、058h 的 64 位地址与 05Ch 的 16 位消息数据后，将 050h 的第 16 位置 1。每个新启用且待处理的源或已启用源的新事件触发 `root_msi_write`，同拍多源合并。主机按每拍可接受一笔写接入，消息数据高 16 位补零。软件写 1 清除当前 PME 后，排队的下一条 PME 可立即触发新通知。
- `tb_tl` 核对屏蔽、转发、不同事件同时挂起、连续 PME 与断链和重连期间的本地 MSI。`tb_controller` 的 `N=2 G=5 REVERSE=1 BOOT_SPEED=1 MANAGE=6` 检查自主升速和软件降速分别产生一笔主机 MSI。

RP 的 Root Status 保存当前和下一条 PME 的请求者 ID。依据 Base 5.0 §5.3.3.3.1，两条记录占满时仍取走后续 PM_PME，丢弃溢出项并释放 Posted 额度，让后方的配置读应答继续前进。软件清除当前事件的同一拍若收到新 PME，下一条晋升为当前事件，新 PME 进入刚释放的空位。配置空间偏移 080h 的第 16、17 位分别表示当前和排队状态。

`tb_pme` 将真实的链路接收队列接到 RP 事务层，把第三条 PM_PME 和读取 PMCSR 的完成包同时入队，核对交付顺序、前两条 ID、清除后接收重试。模拟对端负责重送，当前 EP 未通告主动产生 PME 的能力。

从 v0.150.0 起，请求端并行检查公共字段和各类请求的路由条件，在途请求和本地 UR 使用相同的字节数与起始地址。断链时，主机先为未完成的请求排入应答，再用空闲位置接收新的本地读请求。上层在同拍取走一个应答时，可以立即复用该位置。主机在队满时仍能接收并拒绝断链期间的 Posted 写。

`tb_disconnect` 在 8 个 Tag 被占用时触发断链，检查每个请求只返回一次 UR、快速重连、关机握手、EP 复位和超时开关。第二次断链留下一个中止请求的应答，再加入 63 个本地 UR。第 65 笔读使用字节掩码 `0110`，阻塞三拍后与第一次取走应答同拍进入。按 Cookie 检查全部应答，最后一笔的 Byte Count 为 2，Lower Address 为 5。

和[物理层的结构比较](phy.md#训练序列直流平衡的形式验证)使用相同方法。Gen5 ×16、32 位、128 B、32 个 Tag 的 RP，从整机任意起点到请求端组合单元的最长路径从 69 步降至 50 步，整机单元数从 67,496 降至 67,467。独立对端在 Gen5 ×4 下占满 32 个 Tag 和 64 个应答槽，核对 66 份 128 B 分段与 2 份迟到应答。

```sh
python sim/peer.py --pipe --gen 5 --lanes 4 --root-port --invert --dynamic --reads --precode tx
```

RP 的 Bridge Control 位于配置偏移 03Eh。bit 0 控制 Secondary Status 中的主设备数据奇偶错误记录，bit 1 控制接收错误消息向上转发，bit 2 控制低 64 KiB 中的 ISA I/O 地址例外。错误报告依次经过转发控制、Device Control 与 Command 的报告使能，以及 Root Control 的系统错误使能。本地检测的错误直接进入报告使能判断。门控和状态记录按 Base 5.0 图 6-3、§6.2.8 和 §7.5.1 实现。

## DMA 写与 MSI 共用发送队列

在 EP 上，DMA 写与 MSI 都使用 Posted 额度。两路都在申请发送时，控制器先完成已选中的包。若两路从空闲时同时申请，先发送 DMA 写。此后每次握手把下一次机会交给另一方。上层分别按 `req_valid && req_ready`、`irq_valid && irq_ready` 统计已接纳的写和中断。用于通知 DMA 完成的中断应在相关写请求全部握手后提交。协议消息仍优先处理。

`tb_tl` 先暂停发送，依次提交 DMA 写和 MSI，再交替开放和暂停发送。40 拍内完成 12 对 DMA 写与中断，检查等待期间包的选择和数据。独立参考端在耗尽 Posted 额度后，分别放行 16 笔 DMA 写与 16 笔 MSI，并在每次放行时核对线上内容。

## 错误上报

当前配置使用基础错误报告，未声明 AER。按 Base 5.0 §6.2.3.2.4 与图 6-2，Advisory Non-Fatal 在判断 AER 为否后结束。因此针对 Non-Posted 的 UR、CA 与意外完成包不会产生 ERR_COR 或更新 Device Status。表 7-21 对 UR 状态给出了通用描述，本实现按图 6-2 的专门分支处理。常规 PCI Status / Secondary Status 独立记录目标中止、主设备中止和奇偶错误。Posted UR 仍记录并按报告使能发送消息。

读完成包中的毒化数据连同 `rsp_poisoned` 交付。应用要把这个标记和数据一起处理，隔离出错结果。带毒化标记的配置写、内存写、I/O 写和带数据的控制消息均阻止实际写入。对应的 Non-Posted 请求收到 UR 完成包。对同一报文，格式错误优先于 UR，UR 优先于毒化错误。不同报文在同一拍发生错误时各自判断报告条件。

EP 识别 PM_Active_State_Nak 和 Unlock，并检查这两类消息使用 TC0。当前固定接线模型未启用 ASPM 和锁定事务，收到这两类合法消息时保持当前工作状态。Set_Slot_Power_Limit 的值和比例存入 Device Capabilities 的位 27 至 18。测试覆盖毒化和错误 TC 的消息到达时寄存器保持原值。

RP 收到 PM_Active_State_Request_L1 后优先发送 TC0、路由 100b、消息码 14h 的 PM_Active_State_Nak。按 Base 5.0 §2.2.8.2、§3.6.2.2、§5.4.1.2.1，同拍的保留 DLLP 编码会被忽略。请求之间按 L0 中的 9.5 μs 静默间隔区分。Posted 额度用尽时保留待发消息，继续处理重发与额度更新。`tb_aspm` 在 Gen1、Gen5 的 ×16 接口验证两种定界方式、重复请求、关机消息和其他 TLP 等待期间的交付顺序。

从 [PIPE 端注入毒化写请求](peer.md#毒化写入与错误报告)可核对状态记录、消息和系统错误引脚之间的关系。

### TLP 摘要与实际长度

当前设备端和主机端口均未通告 ECRC 检查。按 Base 5.0 §2.2.3 和 §2.7.1，TD 置位时，包末尾带有一个 DW 的摘要。Length 仍只统计数据。接收端保留整包进行链路 CRC 检查，事务层按 Fmt、Length 和 TD 核对实际 DW 数。若大小正确，忽略摘要值。摘要随包头占用空间，不额外消耗数据额度。

TD 置位却缺少摘要，或 TD 清零却多出一个 DW，均记录 Malformed TLP。即使链路层已经 ACK，错误请求仍应丢弃。遇到错误完成包时，保留原 Tag 及预留空间，继续等待有效返回或超时。Device Status 的 Fatal Error Detected 可写 1 清除，此时 Transactions Pending 仍反映未完成请求。见[独立对端检查](peer.md#带摘要的请求和完成包)。

### 毒化完成包和奇偶错误

v0.163.0 修正了迟到的毒化完成包漏记 PCI 状态的问题。对于格式正确且携带数据的完成包，接收端分别判断是否带毒化标记、是否匹配未完成请求。依据为 Base 5.0 §2.3.2、§6.2.3.2.3、§6.2.7.1、§7.5.1.1.4 和 §7.5.1.3.7。

| 收到的完成包 | 应用看到的结果 | PCI 状态 |
| --- | --- | --- |
| 重复或迟到，Tag 未占用或分片位置错误 | 丢弃，保留仍在等待的请求 | 带毒化标记时记录奇偶错误 |
| 匹配请求且带毒化标记 | 这一份分片的 `rsp_poisoned` 为 1 | 记录奇偶错误 |
| 后续正常分片 | 这一份分片的 `rsp_poisoned` 为 0 | 原状态保留到软件清除 |

EP 使用 Status，RP 使用 Secondary Status。收到毒化完成包时设置位 15（Detected Parity Error）。若 EP 的 Command 位 6 或 RP 的 Bridge Control 位 0 打开，同时设置位 8（Master Data Parity Error）。两个状态位各自写 1 清除。`tb_tl` 对两种角色分别检查开关、干净包、未占用 Tag、独立清位及 Device Status 保持。[独立对端](peer.md#32-笔在途读和返回背压)另用仍在等待分片的 Tag 发送迟到包。

## 依据与功能验证

Base 5.0 第 2 章规定包格式、路由、字节使能和完成规则，第 5 章定义电源管理，第 6、7 章定义错误与配置行为。

`tb_requester` 检查独立构造的包头、多个在途请求、乱序及分段完成、4096 字节读、CRS、异常完成和超时。`tb_completer` 检查配置访问、10 位 Tag 回传、128 B 拆分、持续写入时读的进展、UR 与 CA。`tb_tl` 检查错误状态、MSI、INTx、PME 排队与溢出、关机消息握手和请求冻结。

`tb_requester` 默认检查 RP，令两个 Tag 分别取回 4 KiB 数据，并把两组完成包交错送达。设置 `ROOT=0` 验证 EP 接收 64 B 边界的主机应答。`tb_controller` 的 `STRESS=1` 场景把 MRRS 设为 4096 B，同时保持 MPS 为 128 B，双向各用一条请求读回一整页。分别核对每个分段的低位地址、剩余字节数、数据、Cookie 和末包标志。
