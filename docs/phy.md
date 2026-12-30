# 逻辑物理层

`pcie_phy` 以 Original PIPE 的 PCLK 为整个数字通路的工作时钟。`ROOT_PORT=1` 选择下行端口，`ROOT_PORT=0` 选择设备端上行端口。`MAX_GEN` 选择能力上限。根端口通过 `target_speed` 选择目标代际，速度变化经 Recovery 协商。链路先以 Gen1 训练，Gen3 及以上经过均衡流程。接口中的 `gen` 从 1 开始，PHY 的 `Rate` 从 0 开始。

每个 PIPE 向量的低位切片对应物理通道 0。每条通道低字节先传。链路侧的每一拍先列出同一符号时刻的全部逻辑通道，再列下一时刻。实际使用低 `link_width × PIPE_WIDTH` 位。`tx_take` 表示接收该拍发送数据，`data_valid` 表示收到一拍。每个方向独立处理补偿拍。PIPE 接收侧持续交付数据，上层应预留接收空间。

`pause_req` 在要插入 SKP 或退出 L0 时发出。成帧器结束当前包，Gen3 及以上还要把 EDS 放在数据块最后一 DW，在提交最后一拍的周期给出 `stream_paused`。`pcie_phy_tx` 锁存这次许可，随后发送有序集。解扰后接收端在训练结束时按通道获取共同的数据起点，带容量为 64 个符号的逐通道缓冲。

## PHY 对接条件

每条通道都有一个 `rx_termination` 输出，1 要求 PHY 接通接收端接，0 要求高阻。按 PIPE 5.1 第 54 页的 RXTermination 定义接线。若所选 PCIe PHY 省略了这个可选引脚，需用该 PHY 的等效端接控制或核对其自主控制时机。

基本复位期间异步关闭全部端接。复位解除后，Detect.Quiet 先请求全部接通，再允许进入 Detect.Active。通过 Configuration.Complete 进入 Configuration.Idle 时，设备端仅保留本次配置的物理通道，主机端维持全部端接。重新协商期间沿用上次的设置，直到新的宽度确定。L1 保留原设置，Detect、L2.Idle、Disabled 恢复全部端接。PHY 负责在接收检测前使端接稳定，满足进入相应状态后 1 ms 内的阻抗要求。依据为 Base 5.0 §4.2.4.9、§4.2.6.1、§4.2.6.3.5、§4.2.6.8–9 及 §8.4.5.4。

通道顺序反转和差分对的正负极性独立处理。按 Base 5.0 §4.2.4.5 和 §4.2.6.2，Polling.Active 与 Polling.Configuration 都会识别反相的 TS1 或 TS2 标识。识别后，MAC 在对应通道的 PIPE 地址 003h 写第 1 位。即便对端提前发送下一阶段的 TS1，已完成的连续 8 个 TS2 判断仍然有效，端口继续发完所需 TS2。

按 PIPE 5.1 §7.1.4、§8.17，测试 PHY 在收到提交后的第 20 个 PCLK 应用极性纠正。`tb_controller` 的 `RP_INVERT`、`EP_INVERT` 分别是主机与设备本地接收差分对的位掩码。模型在解码后的标识符上模拟极性错误，`LATE_INVERT=1` 只在 TS2 暴露错误。已检查 Gen1 ×2、Gen3 ×1、Gen4 ×2 和反接 Gen5 ×2 的端口枚举和双向读写。命令示例为

```powershell
./sim/run.ps1 controller -Parameters @{N=2; G=5; W=16; REVERSE=1; RP_INVERT=3; EP_INVERT=1; LATE_INVERT=1; RETRY_EQ=1}
```

采用公共时钟、Original PIPE、固定每通道位宽。PCIe 5.0 按 PIPE 5.1 §2 及表 2-1 使用低引脚数接口，PCLK 从外部送入 PHY。外部无毛刺时钟电路根据 `pclk_rate` 准备频率，在 `clock_request` 有效后切换，稳定后将 `clock_switched` 拉高，等 `clock_request` 撤销时再拉低。MAC 对所有通道收齐 PclkChangeOk 后才请求切频，收齐 PhyStatus 及许可撤销后恢复发送。复位释放前需先提供 Gen1 对应的稳定时钟。早期版本对时钟方向的描述已在 v0.3.1 更正。

PHY 负责电气接口、时钟恢复、8b/10b 编解码、块同步及弹性缓冲。逻辑侧实现 TS1/TS2、有序集调度、扰码、预编码、训练及通道映射。每条通道的 `pcie_pipe_bus` 按 PIPE 5.1 §6.1.4、§7、§8.28 编解码消息。连续写在最后一个提交时同时生效。需要 PHY 回报结果的操作会等待状态写回。

时钟控制器看到的 `pclk_rate` 是目标编码，`timer_pclk` 保持上次确认的频率，采到 `clock_switched` 后更新。实际频率可能在确认前就已变化。训练状态机按[各阶段的时间要求](#时钟偏差与训练计时)处理这段间隔，事务层分别计算[配置访问和普通请求的超时](transaction.md#换钟期间的完成超时)。Gen1 和 Gen2 同用 500 MHz 的 16 位场景，以及 Gen3 和 Gen4 同用 500 MHz 的 32 位场景，都已完成切速握手与双端数据传输。后者还检查了休眠和唤醒。

```powershell
./sim/run.ps1 controller -Parameters @{G=4; F1=250000; F2=250000; F3=500000; F4=500000; ALL_RATES=1}
```

默认均衡采用静态全摆幅 PHY 参数，FS 为 40，LF 为 12，初始选择 P4。预设 0 至 10 的映射见 `pcie_equalizer.fixed_taps`。对端提出系数调整时会检查三个系数之和、最低低频摆幅和前游标限制。每条通道在候选值回显后单独请求接收质量评估，按 `MIN_FOM` 决定保留候选或继续试下一个预设。标准依据为 PCIe Base 5.0 §4.2.3、§4.2.4、§4.2.6、表 8-1。

### 弹性缓冲

按 PIPE 5.1 §7.1.4 和 §8.14，PHY 使用默认半满模式（Nominal Half Full）。地址 003h 的第 0 位保持为零。PHY 自行补偿收发时钟偏差。MAC 接收实际送达的 SKP 符号，接收状态 001 和 010 分别表示增加和减少。每条通道独立判断有效拍，解偏斜缓存把各通道的有效数据重新合为一行。[独立参考端](peer.md#弹性缓冲与通道延迟)检查正常链路的 SKP 长度和延迟。另见 [tb_skew](../sim/tb_skew.sv)，它在接收接口人为改变各通道的 SKP 长度以检查缓冲区。

#### Gen1 和 Gen2 的逐通道 SKP 补偿

Base 5.0 §4.2.1、§4.2.7.1、§4.2.7.4、§4.3.6.7 和 PIPE 5.1 §8.14–8.15 区分线上符号和本地接口。发送端发 COM 和 3 个 SKP。经过两级 Retimer 后，线上各通道同一组可保留 1 至 5 个 SKP。半满模式的接收 PHY 还可独立增减 1 个。MAC 在 COM 所在的有效拍读取 `RxStatus`。010 可以让最后一个 SKP 消失，001 才允许第 6 个。即使只剩 COM，也要重置该通道的扰码器，随后第一个数据符号立即参加解扰。

`RxStatus` 只指明一个字。若同拍有多个 COM，接收器需要分清是哪一组缩短了。例如 `COM SKP COM D` 的最后一个字节可能是训练序列里的链路号，也可能是包中的数据。[逐通道判定](../rtl/phy/pcie_skp_resolve.sv)先看后续字符。若加扰后的数据恰好与训练序列相同，就按解偏斜缓存里的数据位置，核对逻辑通道 0 的包头。×16 还要检查同一位置的通道 8，那里可以紧接前八条通道上的 DLLP 开始一个 TLP。若两次符号损坏产生相同的接收字和状态，接口本身没有额外的字节位置可供判定。例如 `COM SKP COM COM IDL IDL D` 同拍报删除时，接收器保留较早的 EIOS 候选。

8 位接口每拍只有一个符号。16 和 32 位接口各自为每条通道保留 32 和 16 个字的队列，当删除报告对应的字内有多个 COM 且归属仍不明确时，接收器才开始缓存。无有效数据的空拍可以消化积压。失锁事件跟着前面的字入队。参考通道尚未建立数据流时，本地失锁也能结束等待。队列已满且同拍有字出队仍可接收新字。真正溢出会触发接收故障，停止交付受影响的通道并在恢复训练时重新同步。队列容量包含判定所需的后续字符，允许的物理偏斜另按 Base 5.0 表 8-10 核对。

判断是否继续等待时，参考通道若领先 1 至 14 个字符，只需检查最近相应长度的包起点标记。各个 COM 候选共享这 14 个判断。最终区分数据和训练序列时仍使用完整的 64 位标记。队列并行计算本拍出队和保持队首时的写入位置，满队同拍出入时新字写到末槽。见[读写与时钟补偿交错](peer.md#缩短和延长的-skp-与读写交错)。

以 v0.386.0 为基线，Gen5 ×16 RP 使用 32 位 PIPE、512 B 载荷上限、32 个 Tag，启用动态预置和 L1 的 100 ms 计时。Yosys 展平顶层并保留存储器后，通用单元由 81,698 个增至 82,861 个，最长组合路径从 68 级降至 58 级，终点由接收补偿逻辑移到 LTSSM。实际时钟余量需在目标工艺上测量。

- [双通道 ACK](../sim/tb_skp_packets.sv)检查 8、16、32 位的各个字节偏移、两种速率和任意一条通道本地增减 SKP。每组输入带 8 个 ACK，逐字节核对输出和 K 标记。[相邻有序集](../sim/tb_skp_adjacent.sv)覆盖 TS2 连续计数、L0 转入 TS1、EIOS 中一个损坏的 IDL，以及第 6 和第 7 个 SKP。
- [电气空闲识别](../sim/tb_skp_idle.sv)按 Base 5.0 §4.2.4.3 检查 COM 和至少两个 IDL。PHY 报告删除后保留 0 至 4 个 SKP，紧接 Gen1 的一组或 Gen2 的两组 EIOS。每组独立选择完整序列，或将任意一个 IDL 换成 COM、SKP、FTS、SDP 或同值的数据字符。反例把 COM 换成同值数据，或仅给一个 IDL 置 K 位。8、16、32 位所有起始位置共 9,800 组，其中 280 组反例均未误报。Gen2 的 32 位接口在 125 MHz 连续送数，另对前一组在字节 0、后一组在字节 3 满足条件的 300 组输入，逐拍检查两个接收事件同时出现。
- [×16 数据分配](../sim/tb_skp_stripes.sv)用 256 B 写包制造看起来像 TS1 或 TS2 的数据。普通写包从通道 0 开始，通道 15 的首个载荷字节接在 COM 后。`MIXED=1` 让 ACK 占通道 0 至 7，写包从通道 8 开始。这个组合检查了 56 组错拍、反接和训练标识的变化。32 位 Gen2 每拍有效时使用 125 MHz，隔拍有效时使用 250 MHz。
- [训练错码](../sim/tb_skp_recovery.sv)在一条通道上去掉首个 TS1 的 COM 标志，或让链路号变成 K.SDP。检查受损通道随后的 3 组 TS1 和其余通道的 4 组。该场景由台架驱动训练状态，观测接收模块。
- [连续传输](../sim/tb_skp_rate.sv)缩短补偿间隔，连续输入 40 对 SKP，首尾相隔 117 拍，核对 368 个数据与控制字符。[队列上限](../sim/tb_skp_limit.sv)的 `MODE=0/1` 检查满队同时进出和多等一拍时的溢出恢复，`MODE=2/3` 在参考通道从未识别 TS2 时让两路或仅一路失锁。这些压力输入单独检验缓存，实际发送间隔由时钟补偿调度器控制。

32 位接口收到 `COM SKP COM SKP` 时，两个 COM 后都有 SKP，可以直接交付。在 Configuration.Complete 或 Recovery.RcvrCfg 收到首个数据之前，短训练序列没有横跨两个补偿期限的机会，`COM SKP COM D` 中第二个 COM 可直接作为训练序列的起点。

其余情况先看每个 COM 后的 4 个符号，区分电气空闲、普通有序集和可能的训练序列。仍有疑问时，再看至第 8 个符号，检查训练标识。只要所有候选都已排除训练，就从队首直接交付。前面已经寄存的结果和失锁事件仍按接收顺序处理。

[连续补偿后接收写包](../sim/tb_skp_prefix.sv)独立生成逐位扰码。Gen1 ×1 下，一个 1280 B 写包跨过两个补偿期限。对端连续补偿后，插入 0、1、2 或 5 个双字的逻辑空闲，再送 4 B 写包。8 组结果都逐字节核对数据、控制标记和两个补偿事件。从第二个包的引脚 END 到解偏斜输出 END，32 位接口分别用 2、3、3、3 拍，16 位接口分别用 3、5、5、5 拍。

若前缀仍符合训练格式，队列已有 16 个符号就可用当前输入字补足检查窗口。这个字仍按原顺序入队。无效空拍保持等待，失锁分隔符只排除跨过它的候选。参考通道先前已提交的数据位置、这一拍即将提交的字节数、候选前的数据字节数一起确定候选所在列。若逻辑通道 0 已从 COM 读到有序集的后续字符，同一列的其他通道便可结束等待，后续训练字符仍逐个交给各自的解析器。可能为 K.SDP 的候选继续等待通道 8 的判定。

[双候选场景](../sim/tb_skp_stripes.sv)让 16 条通道都在各自的双 COM 拍报告删除。通道 0 收到 K.SDP，通道 8 紧跟 K.STP。通道 0 和通道 15 同时出现两种不同的训练序列字节形状。20 组不同通道延迟、反接和时钟组合都保留了两份 SKP 和完整数据流。对应的实际时限见[同速重训后的累计确认](peer.md#同速重训后的累计确认)。

[顺序证明](../formal/skp_delivery.sv)跟踪任意一个接纳的事件，检查它前面的字数、原始数据、K 位、状态、失锁分隔、容量和溢出清空。输入停止且参考判断解除后，每拍交付一个剩余事件。额外按候选前的非 COM、非 SKP 字节数计算列位置，检查同列可放行、错列继续等待、空拍和失锁。参考位置取解偏斜队列的 64 个空位加一拍字节数为上限。模型还从原始队列独立取得前缀，检查符合训练格式的候选不会被提前排除，并核对提前交付时的缩短标记。16、32 位分别通过 12 步初始检查与时间归纳，各命中 9、11 个覆盖点，最晚在第 33、17 步达到满队同时进出。[脚本](../formal/skp_delivery.ys)默认 32 位，16 位将第一行改成 `-G W=16`。

```powershell
./sim/run.ps1 skp_idle -Parameters @{G=2; W=32}
./sim/run.ps1 skp_packets -Parameters @{G=2; W=16; LANE=1; PAIR=2; LEAD=1}
./sim/run.ps1 skp_stripes -Parameters @{MIXED=1; TS_TWO=1; REVERSE=1; FULL_RATE=1; SKEW=-12}
./sim/run.ps1 skp_stripes -Parameters @{MIXED=1; ALL_SHORT=1; TS_TWO=1; REVERSE=1; FULL_RATE=0; SKEW=3}
./sim/run.ps1 skp_recovery -Parameters @{LANES=16; REVERSE=1; DAMAGE=2; BAD_LANE=8}
./sim/run.ps1 skp_limit -Parameters @{MODE=3}
./sim/run.ps1 skp_prefix -Parameters @{W=32; IDLE_DW=2}
```

### 按通道复位弹性缓冲

收到有效数据时，RxStatus 的 101 和 110 分别表示弹性缓冲溢出和欠载。按 PIPE 5.1 §7.1.9、§8.15.3 和 §8.15.3.1，控制器在 L0 对报告该错误的活动物理通道发出一次复位。Gen1 在 EIOS 之前仍接受有效的缓冲状态，即使线路已指示电气空闲。消息总线把地址 008h 的第 1 位置 1，第 0 位保留当前块对齐设置。两个请求同拍到达时一起提交。若总线正在等待应答，则保留请求。解码错误和普通时钟补偿均无需复位缓冲。

PHY 收到命令后在 16 个 PCLK 内完成复位，执行期间同时保持 RxValid、RxDataValid 和 1xx 状态。端口进入 Recovery，继续接收复位反馈，恢复后保持原速率和宽度。

[消息总线测试](../sim/tb_pipe_bus.sv)检查同时写入、等待应答期间追加请求和最终写入次数。[双端控制器](../sim/tb_controller.sv)的 `MANAGE=16` 在 RP 和 EP 上各注入一次溢出、一次欠载和一次解码错误。每端只在指定通道观察到两次复位。每次提交后 PHY 保持五拍错误状态，随后用两个方向的内存写入和读回核对传输。

```powershell
./sim/run.ps1 pipe_bus
./sim/run.ps1 controller -Parameters @{MANAGE=16; POWER=0; G=2; N=2; W=8; F1=500000; F2=1000000; REVERSE=1}
./sim/run.ps1 controller -Parameters @{MANAGE=16; POWER=0; G=3; N=4; CONNECTED=2; W=32; REVERSE=1; EP_INVERT=12; RP_INVERT=2}
```

双端检查覆盖 Gen1 ×1、Gen2 ×2、Gen3 ×2、Gen4 ×8、Gen5 ×4 和 Gen5 ×16。共注入 36 次错误并核对 24 次复位。Gen5 ×16 使用逐代切速、通道反接、部分差分对反相，最终 PCLK 为 1 GHz。Gen2 用两倍频率，Gen3 在四条物理通道上只接通两条，分别检查无效拍和未连接通道的错误码。独立对端在 Gen5 ×2、16 位 PIPE 下送入 10 组变长 SKP，保持 L0 且未观察到复位命令。

[双端控制器](../sim/tb_controller.sv)在 Gen1 ×2 反接、16 位、250 MHz 下开启 `EARLY_EB`，在有效错误拍之前留出两拍同步线路指示。从两端依次注入溢出、欠载和解码错误。RP 物理通道 1、EP 物理通道 0 各提交两次缓冲复位。解码错误以 EDB 替换首个数据字节，先记物理通道，再按数据顺序从逻辑通道 1 送入组帧器。Gen2 ×2、16 位、500 MHz 的同类检查也通过。每次恢复后检查原速率和宽度，最后完成双向内存写入及读回。

```powershell
./sim/run.ps1 controller -Parameters @{MANAGE=16; EARLY_EB=1; G=1; N=2; W=16; REVERSE=1; POWER=0; F1=250000}
```

### 电气空闲指示早于接收数据

按 PIPE 5.1 §9.4，Gen1 的 `RxElecIdle` 反映线路活动，弹性缓冲可能还在输出有效字符。训练状态机继续使用同步后的线路指示。接收器逐通道按 `RxValid` 和 `RxDataValid` 采样，保留 EIOS 前的数据。收到 COM 和至少两个有效 IDL 后，解析器在同一拍停止向数据通路送字节，直到该通道的 `RxValid` 拉低。Gen2 仍可连续解析多组 EIOS。环回退出单独检查第 4 个字符所在的有效拍。

[双通道接收器](../sim/tb_rx_idle_tail.sv)让两条通道的有效拍错开。8、16、32 位共 7 个起始位置覆盖全部字节偏移。在 L0 保持输入有效，EIOS 后再给出类似第二组 EIOS 的字节和溢出、欠载状态，检查数据、错误及缓冲复位都没有多报。重新锁定后把 Link Number 改成 7。32 位时，TS2 最后一个字节和 EIOS 前三个字符同拍，两条通道都要保存新编号，再清除连续训练计数。

在 Gen5 ×16 RP、32 位 PIPE、512 字节载荷、32 个 Tag、动态预设和长 L1 计时配置下，这次修订的初稿先生成事件，再用事件选择解析状态。最终改为匹配字符时直接选状态。按相同的 Yosys 流程，通用单元从 70,554 降至 70,363，最长组合路径从 64 级降至 54 级。

#### 第四个字符上的接收错误

Gen1 的数据提取可以在收到 COM 和两个 IDL 后停止。错误判断还要包括第 4 个字符。按 PIPE 5.1 §8.15.1–3 和 §9.4，接收器逐字节比较连续四个字符。连续两个 COM 后收到两个 IDL 时，保留后一个 COM 对应的第 4 个字符。若该字符在下一拍，期间的 `RxDataValid=0` 会保持这个位置。失去 `RxValid` 后清除旧的 K 标志。

当 `RxStatus=100` 且 PHY 用 K+EDB 标出了错误位置时，只有所有 EDB 都落在四字符边界之后才忽略这笔错误。L0 的第 4 个字符所在拍仍检查无定位的 100、码组差错 111 和缓冲错误 101、110。后续整拍的状态与数据一起丢弃。先前已送往解偏斜缓存的错误字节仍按其原位置交付给定界器。

[32 位接收场景](../sim/tb_rx_edb_tail.sv)检查 20 组位置和状态组合，以及中途掉锁后重新接收。第 4 个字符可以隔三个空拍到达。另在同一拍混合边界内外的 EDB，或将两个 EDB 都放在尾部。掉锁场景要求旧的 COM 和新到的三个 IDL 分开处理，紧随的 EDB 必须报告。

与上面相同的 Gen5 ×16 RP 配置中，直接串联解析状态和错误屏蔽的初稿最长为 62 级。改为并行判断字符窗口后，Yosys 生成 71,291 个通用单元，最长 54 级。该数字用于比较逻辑结构，实际时钟上限还要结合目标器件和布线测量。

[双端物理层](../sim/tb_link.sv)将数据、K 位和两种有效标志一起延迟，电气空闲指示只经过两拍同步。测试在每个引脚检查四个字符，两端进入 P2 后，由 EP 发 Beacon 或由 RP 本地唤醒。恢复 L0 后双向各核对 96 拍数据。仿真中 `sleep_req` 表示上层已经完成低功耗协商。

| Gen1 链路 | 每通道位宽 | PCLK | 数据延迟 | 从 Detect.Quiet 到首个 TS1 |
| --- | ---: | ---: | ---: | ---: |
| ×1 | 8 位 | 1000 MHz | 20 拍 | 23 ns |
| ×2 反接 | 32 位 | 250 MHz | 9 拍 | 112 ns |
| ×4 反接 | 16 位 | 250 MHz | 8 拍 | 112 ns |
| ×2 反接 | 8 位 | 500 MHz | 12 拍 | 56 ns |
| ×8 反接 | 32 位 | 250 MHz | 8 拍 | 112 ns |

表中五组由 EP 发 Beacon。另在 Gen1 ×4 反接、16 位、500 MHz 下将接收数据延迟 12 拍，使用 `BEACON=2` 让 RP 从本地发起唤醒。两个端口都收齐缓冲中的 EIOS。RP 在双方线路仍为空闲时进入 P1 执行检测。EP 检测到载波后，从 Detect.Quiet 到首个 TS1 用时 56 ns。此组保留完整检测计时，从仿真开始到恢复后完成数据交换为 12.331837 ms。

```powershell
./sim/run.ps1 rx_idle_tail -Parameters @{W=32; LEAD=2}
./sim/run.ps1 rx_edb_tail
./sim/run.ps1 link -Parameters @{MAX_GEN=1; PEER_GEN=1; N=4; W=16; REVERSE=1; BEACON=2; PCLK_GEN1_KHZ=500000; RX_DELAY=12}
./sim/run.ps1 link -Parameters @{MAX_GEN=1; PEER_GEN=1; N=2; W=32; REVERSE=1; BEACON=1; PCLK_GEN1_KHZ=250000; RX_DELAY=9}
```

### 多通道接收检测

按 PIPE 5.1 §8.9 和第 10 章，在 P1 发起接收检测时，每条通道同时拉高 `tx_detect_rx`，保持到最后一条通道返回 PhyStatus。控制器只在各通道首次应答时采样该路 RxStatus，收齐后一起撤销检测请求、报告结果，再执行已排队的电源或速率切换。这样，共用检测信号的 PHY 提前应答某一路时，其他通道仍能完成检测。

P0 下同一组引脚还用来指定环回通道。增强环回可在其他通道发出干扰码型。接入这种模式时，PHY 应能分别控制受测通道与干扰通道。

[PIPE 模块功能测试](../sim/tb_pipe.sv)在各通道依次退出复位时就给出检测请求，进入检测后立即请求 P0。让通道从高编号到低编号逐一应答，交错返回有接收器和无接收器，逐拍检查 P1、全通道请求、结果及后续 P0 命令。五种通道数和三种位宽的组合与三个额外的时钟下限场景共 18 组均通过。

### P1 应答期间重新启用端口

[训练与 PIPE 联合测试](../sim/tb_detect_power_rate.sv)连接训练状态机和 PIPE 控制模块，由台架提供已识别的训练序列和电气空闲。×2 端口进入 Gen2 L1.Idle 时，先让一条通道确认 P1，随即拉低 `enable`。最后一条通道应答前保持 Gen2，随后在 P1 内回到 Gen1，发送端保持电气空闲，接收端保持 `RxStandby=00`。检测和退出 P1 也逐通道确认。依据为 Base 5.0 §4.2.6.1.1–2 及 PIPE 5.1 §8.3、§8.6.1、§8.9。

| 32 位 PIPE 的 PCLK | 先应答 P1 的通道 | 从进入 Detect.Quiet 到 Detect.Active | 再次检测到的接收器 |
| --- | --- | ---: | --- |
| 62.5 → 125 → 62.5 MHz | 1 | 1.016024 ms | 通道 0 和 1 |
| 固定 250 MHz，切速时免换钟握手 | 0 | 1.016004 ms | 仅通道 0 |
| 固定 250 MHz，每次切速都握手 | 0 | 1.040060 ms | 仅通道 1 |

最后一组把 `enable` 保持在低电平，越过 1 ms 仍未发起检测。两组单通道结果都经过至少 12 ms 再次确认。两路均退出 P1 后，只有检测到接收器的通道开始发送 TS1。

```powershell
./sim/run.ps1 detect_power_rate
./sim/run.ps1 detect_power_rate -Parameters @{FIXED=1}
./sim/run.ps1 detect_power_rate -Parameters @{FIXED=1; ALL_RATES=1}
```

### P2 异步接收检测

Base 5.0 §4.2.6.1、§8.4.5.7 规定接收检测使用 Gen1。PIPE 5.1 §8.3 要求进入 P1 时收发方向均空闲。退出 L2 后，对端可能一直发送 Beacon 或 Polling TS1，单靠等候两端同时空闲会让双方互相等待。按 PIPE 5.1 §8.9、§8.21、§8.22，支持 `AsynchReceiverDetectSupport` 的 PHY 可在 P2 完成检测。板级参数 `ASYNC_DETECT` 默认关闭，应按 PHY 手册选择。

- 从 L2 进入 Detect.Quiet 后先经 P0 回到 Gen1。若从更高速率返回，接收空闲指示同步后逐通道跟踪，等满标称 1.016 ms 再启动检测。线上已空闲时申请 P1。启用异步检测且此时对端仍在发送，才重新申请 P2。两条路径均只在 Gen1 发出检测命令。
- P2 检测时保持 TxElecIdle 和 MAC 时钟。PHY 在每条通道上保持 PhyStatus 与 RxStatus，直到 MAC 释放 TxDetectRx。控制器为每条通道同步两拍 PhyStatus，首次应答时采样该路保持稳定的 RxStatus。收齐后统一撤销请求，等所有通道的 PhyStatus 经同步回到低电平才报告结果。布线与时序约束需保证状态总线在采样沿满足建立时间。
- 若仅部分通道有接收器，保持 P2 等 12 ms 再检测。两次结果不同或首次完全未检出时返回 Detect.Quiet。持续的旧载波只触发一次。再次退出空闲的通道或新的 12 ms 超时可以触发下一轮。离开 Detect 后按正常顺序回到 P0。停钟许可仅用于 L2.Idle。

[PIPE 场景](../sim/tb_pipe_async_detect.sv)在两个 PCLK 边沿之间改变应答，检查两路错开、连续检测、高速请求被抑制和恢复 Gen1 后重新检测。[LTSSM 和 PIPE 场景](../sim/tb_pipe_pm_wake.sv)从 L2 唤醒，经全未命中、新通道活动、部分命中与复查不一致，最后两路均成功并进入 L0。在 62.5 MHz 下，两段等待均为 762,000 拍加一个状态切换沿。

```powershell
./sim/run.ps1 pipe_async_detect
./sim/run.ps1 pipe_pm_wake -Parameters @{AGAIN=1}
```

[双通道形式模型](../formal/pipe.sv)用 16 位 PIPE、Gen1 125 MHz、Gen2 250 MHz、每次变速握手的配置通过 4 拍基础检查和时序归纳。12 个覆盖点在 32 步内全部到达。第 8 和 10 步分别覆盖首级同步及等待释放时复位，第 17 步覆盖第二条通道应答前撤销检测意图后仍报告 `01`，第 21 步覆盖等待释放期间申请 P0 并持续至就绪。这里检查逐拍逻辑，实际异步路径还需在目标工艺下检查。

```powershell
$recipe = Get-Content -Raw formal/pipe.ys
$recipe.Replace('--top proof_pipe','--top proof_pipe -G LANES=2 -G FIRST=260 -G COUNT=1').Replace('build/pipe.smt2','build/pipe_p2.smt2') | Set-Content -Encoding ascii build/pipe_p2.ys
yosys -s build/pipe_p2.ys
yosys-smtbmc -s bitwuzla --presat -t 4 build/pipe_p2.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/pipe_p2.smt2
yosys-smtbmc -s bitwuzla -c -t 32 build/pipe_p2.smt2
```

### 宽度协商失败后的接收检测

普通训练也可能卡在对端持续发送、双方无法同时进入电气空闲的状态。宽度协商超时退回 Detect.Quiet 后，按以下顺序选择检测方式。

- 已发出的 P1 命令保持到最后一条通道确认。等待期间再次收到信号时，沿用 P1。
- 若 PHY 支持异步检测且设置 `ASYNC_DETECT=1`，已有一条通道持续活动时，另一条通道退出空闲就可以触发 P2 检测。仅有旧信号时，等待 Detect.Quiet 的 12 ms 超时。到期同拍若所有通道都空闲，优先申请 P1。
- 从高速返回 Gen1 时，换速后的首个有效采样用作基准。此后每条通道独立记录新活动。如果该通道在 1 ms 等待期结束前又回到空闲，清除它的记录。另一条通道上一直存在的旧信号不会因此提前触发探测。

[双通道用例](../sim/tb_pipe_pm_wake.sv)令宽度协商在 2.032016 ms 后超时。RP 在第二条通道开始发送后申请 P2，EP 在原信号持续 12.192016 ms 后申请 P2。两者都经历全未命中、新通道退出空闲、仅一路命中、复查结果不同，再次等待后两路成功，随后回到 L0。另一组用例给出一拍全空闲，两路分开确认 P1。

[换钟用例](../sim/tb_detect_clock.sv)在等待期间让对端退出空闲。EP 从 Gen3 的 250 MHz 回到 Gen1 的 62.5 MHz 时在 Detect.Quiet 停留 1.124034 ms。从 Gen5 的 1 GHz 返回 Gen1 的 250 MHz，在 Rate 已经请求 Gen1、换钟尚未确认时进入 Detect.Quiet，停留 1.0970085 ms。两组都在 P2 发出检测，随后回到 P0，以 Gen1 进入 Polling。

```powershell
foreach ($r in 0,1) {
    ./sim/run.ps1 pipe_pm_wake -Parameters @{ROOT=$r; BACKOFF=1; AGAIN=1}
    ./sim/run.ps1 pipe_pm_wake -Parameters @{ROOT=$r; BACKOFF=1; ASYNC_DETECT=1}
}
./sim/run.ps1 detect_clock -Parameters @{G=3; F1=62500; WAIT_UP=0; ACK_UP=0; STATUS_UP=0; WAIT_BACK=96; ACK_BACK=9000; ROOT_PORT=0; TO_DETECT=1; ASYNC_DETECT=1}
./sim/run.ps1 detect_clock -Parameters @{G=5; F1=250000; WAIT_UP=2974; ACK_UP=1604; STATUS_UP=940; WAIT_BACK=13799; ACK_BACK=27000; ROOT_PORT=0; TO_DETECT=2; ASYNC_DETECT=1}
```

[双通道决策模型](../formal/p2.sv)分别从 1 ms 或 12 ms 门限前四拍开始。此时 Gen1 采样已有效，P0 就绪，至少有一路正在活动，还没有锁存的新活动。每拍独立改变两路空闲状态和电源应答，用各通道曾经空闲的历史推导期望结果。检测固定返回全未命中，便于检查重试。EP 和 RP 均通过 8 拍基础检查、6 拍归纳。每个角色的六个覆盖点最迟在第 12 步到达。完整换钟过程由上面的物理层用例检查。

关闭 `ASYNC_DETECT` 时，将 v0.363.0 的 LTSSM 与改动前的版本做时序等价检查。EP 和 RP 各检查 Gen1 至 Gen5、×1 至 ×16 的五种通道数、8、16、32 位的所有组合，另各检查一组打开 `L1_100MS_TIMEOUT` 的 Gen5 ×16、32 位配置。共 152 组、231,969 个比较点全部通过。

```powershell
yosys -s formal/p2.ys
foreach ($port in 'ep','rp') {
    yosys-smtbmc -s bitwuzla --presat -t 8 "build/p2_$port.smt2"
    yosys-smtbmc -s bitwuzla -i -t 6 "build/p2_$port.smt2"
    yosys-smtbmc -s bitwuzla -c -t 20 "build/p2_$port.smt2"
}
```

### 时钟与有效数据拍

[PIPE 形式验证](../formal/pipe.sv)根据外部输入独立预测每条通道的命令、应答、时钟和数据引脚。首拍复位，之后允许任意时刻复位、修改目标速率与电源状态，各通道可独立给出许可和完成信号。目标速率为 Gen1 至 Gen5，目标电源为 P0、P0s、P1 或 P2。默认自动选频的三组 ×16 接口为 8 位固定 4 GHz、16 位最低 250 MHz 并在每次变速时握手、32 位原生频率。

加入 P2 检测之前，[验证脚本](../formal/pipe.ys)配合 Bitwuzla 通过 4 拍基础检查和时序归纳。检查命令互斥、变速前的电气空闲与接收待机、换钟请求与应答、计时频率更新、检测结果和完成拍。用独立的 PCLK 计数器核对发送节拍、块起点和补偿拍。80 拍内的可达性检查覆盖错开完成检测、部分通道先撤销换钟许可及从 P2 返回 P0。第 72 步找到 32 位 Gen5 连发 64 拍、经过补偿槽后加入新通道的路径。性质针对时序安全。PHY 应答时延、时钟稳定性和实际频率由外部器件保证。命令见[项目说明](../README.md)。

[全部时钟组合](../formal/pipe_matrix.py)在项目根目录用 Python、Yosys 的 read_slang、yosys-smtbmc 和 Bitwuzla 运行。每条通道的位宽决定可选频率，Gen1 到 Gen4 逐代指定，Gen5 固定。每种通道数有 280 个编号。0 至 139 只在换钟时握手，140 至 279 每次切速都握手。每组从引脚输入独立计算速率、供电状态、分频和发送位置，允许在命令等待期间任意修改目标值。每批共享输入，每个实例分别断言。对五种通道数的 1,400 个实例分别进行 4 拍基础检查和时序归纳，全部通过。可达性搜索单独用于默认自动选频组合。

```sh
python formal/pipe_matrix.py
```

`tb_clock_plans` 将 Gen1 到 Gen5 的合法 PCLK 组合按固定接口位宽展开。8 位有 120 种，16 位有 12 种，32 位有 8 种。两种握手策略合计检查 280 个场景，每种都从 Gen1 逐代切换到 Gen5 再降至 Gen1。两条通道错开应答，外部时钟在最后一条通道许可后再等 2 至 5 个周期。测试分别在切换前、切换确认时和收到 PhyStatus 后检查计时频率。每档检查 130 个原生节拍，Gen3 以上其中 128 个承载数据，其余两个为同步头留出时间。

当每通道 32 位并且 PCLK 下限为 125 MHz 时，Gen1 的可选频率中只有 250 MHz 符合下限。进入 Gen2 后，原生频率 125 MHz 已经满足要求。双端测试在每个 L0 周期核对各端选频与计时频率。Gen2 ×4 反接、极性反转的两端分别在 1,353 和 1,346 拍内送达 16 KiB 连续写入数据，随后降回 Gen1，再升至 Gen2 并完成低功耗握手。这些拍数来自数字链路模型。

```powershell
./sim/run.ps1 controller -Parameters @{G=2; N=4; W=32; FLOOR=125000; MANAGE=3; REVERSE=1; STRESS=1; WRITE_COUNT=128; RP_INVERT=3; EP_INVERT=12; TRACE=1}
```

在双端控制器上用 Verilator 的定时仿真运行了 Gen5 ×16、每条通道 8 位的反接场景。各代际的时钟参数都设为 4 GHz，启用逐代均衡、交错极性反转、单向预编码和每次切速握手。457,365 个抽象 PCLK 周期内完成枚举、双向整页读写、裕量测量、损坏包和丢失 ACK 的重发、降至 Gen1 再升速以及休眠和远端唤醒。这里的频率用于控制器计时换算。双端模型按周期驱动，实际电路的传播延迟需另行验证。

```powershell
./sim/run.ps1 controller -Parameters @{N=16; G=5; W=8; FLOOR=4000000; F1=4000000; F2=4000000; F3=4000000; F4=4000000; ALL_RATES=1; REVERSE=1; RP_INVERT=21845; EP_INVERT=43690; SEQUENTIAL=1; MANAGE=3; STRESS=1; WIRE_ERRORS=1; POWER=1; REMOTE_WAKE=1; RP_PRECODE=1; EP_PRECODE=0}
```

### 时钟偏差与训练计时

Base 5.0 §4.2.5 对一般训练超时给出下限和最多一半的延长量。均衡的部分阶段另用 24 至 26 ms、32 至 36 ms 的窄窗口。计时若只按标称周期计算，快钟会提前到期。

本实现给板级时钟的条件是在每个计时窗口内，累计的实际 PCLK 时间位于标称值的 0.9847 至 1.0203 倍之间。这个范围参考 Base 5.0 表 8-16 的 REFCLK 绝对周期，按公共时钟、同源倍分频建立预算。PIPE 5.1 §8.1 规定时钟关系，具体 PCLK 仍应根据 PHY 和板卡实测确认。短窗也要满足这个条件。停钟、换频交接和串行引脚延迟按各状态的独立约束计入。

| 等待条件 | 计时器的标称门限 | 按上述周期范围换算 |
| --- | ---: | ---: |
| Disabled 收到 EIOS 后的尾部和转换 | 20.5 ns | 20.186 至 20.916 ns |
| 1 ms 最短等待 | 63,500 个 16 ns 单位 | 1.000455 至 1.036625 ms |
| 12 ms 接收检测 | 12.192 ms | 12.005462 至 12.439498 ms |
| 24 ms 均衡阶段 | 24.384 ms | 24.010925 至 24.878995 ms |
| 32 ms 均衡阶段 | 32.512 ms | 32.014566 至 33.171994 ms |

表中为计数门限，实际转移还包括采样、比较和 PHY 等待。毫秒下限统一使用每毫秒 63,500 个 16 ns 单位，表 4-16 中的 128 μs 和 4 ms 分别用标称 130.048 μs 和 4.064 ms。按 UI 定义的窗口继续跟随线速。

在 [Detect 功能用例](../sim/tb_detect.sv)中，Gen1 周期为 15.998402 ns，比标称快约 100 ppm。原版本无接收器时只等了 11.998817 ms。使用新门限后，无接收器、部分接线后结果变化、连续两次确认 ×2 这三段等待都为 12.190798 ms。再把 PCLK 周期分别调到板级范围的两端，三段各测得 12.005478 ms 和 12.439514 ms，均位于 12 至 18 ms 内。

```powershell
./sim/run.ps1 detect -Parameters @{HALF_FS=7999201}
./sim/run.ps1 detect -Parameters @{HALF_FS=7877600}
./sim/run.ps1 detect -Parameters @{HALF_FS=8162400}
```

### Detect 和一致性测试期间换钟

按 Base 5.0 §4.2.6.1.1，进入 Detect.Quiet 时若还在其他速率，需要至少停留 1 ms 并切回 Gen1。Rate 引脚已请求 Gen1、PHY 尚未完成切换时，也保留这段等待。计时器从预备切换到收到时钟确认之间按两个周期中较短的一个累计，防止新时钟先加速导致提前退出。环回进入时也使用这一逻辑。PHY 需在进入 Detect.Quiet 起 1 ms 内完成 Gen1 的接收阻抗调整。

按 §4.2.6.2.2，Polling.Compliance 的变速空闲要大于 1 ms 且至多 2 ms。控制器将目标取在中间的 1.5 ms，等满 93,750 个 16 ns 单位且 PHY 就绪才开始发送。直到采到 `clock_switched` 的边沿都按旧周期计时，下一拍开始按新周期计时。这样，即便旧时钟在请求后又运行了 1.7 ms，这段时间也会计入。

**平台应分别核对时钟确认延迟和 PHY 完成时间。** PIPE 5.1 §8.6.1 规定换钟的握手次序，§8.21 表 8-2 要求 PHY 提供换速时间。本项目的 `clock_switched` 由外部时钟电路产生。下列预算是本实现的一组充分条件，便于换算目标 PHY 的参数。

- 设旧、新周期为 P 和 Q。开始物理切换至采到确认共 n 个间隔，交接间隔位于两个周期之间，其余间隔采用新周期。计时误差至多为 `n × |P − Q|`。将其控制在 450 μs 内。比如 62.5 MHz 与 1 GHz 相差 15 ns，含交接和确认沿最多 30,000 个间隔。
- 从进入变速空闲状态到 `pipe_ready` 持续有效至多 1.95 ms，包括许可、换钟、PhyStatus 和本次所需的预设表交换。给板级时钟偏差、时钟停顿和串行边界误差合计预留 40 μs，给数字接口首尾拍再预留 64 ns。在这些条件下，两个方向的空闲均在 1.009936 至 1.990064 ms 之间。
- 上述预算用于测试模式。Detect 的 1 ms 约束以及 Recovery.Speed 的独立上下限需分别核算。数字仿真按标称 PCLK 计时，实物还要检查时钟偏差、阻抗和引脚电气空闲时刻。

[单通道 32 位 PIPE 用例](../sim/tb_detect_clock.sv)分开控制物理换钟、时钟确认和 PHY 应答，并检查空闲前后的有效拍。默认 RP 的旧钟先运行 1.7 ms，Gen2 下额外延迟 PHY 应答 112 μs。下表中前两行从第一个有效空闲拍计至首个正确测试图样或返回的 TS1。后两行撤销使能后重新启用端口，让对端在发出 P1 命令后恢复活动，最后一列记录 Detect.Quiet 驻留时间。

| 场景 | 进入测试时的空闲 | 退出测试时的空闲或 Detect 驻留 |
| --- | --- | --- |
| RP，Gen2，旧钟延迟切换 | 1.812060 ms | 1.948036 ms |
| RP，Gen5，双向确认延迟 29,999 拍 | 1.0499935 ms | 1.9500255 ms |
| RP，Gen2，直接回到 Detect，Gen1 PCLK 为 250 MHz | 1.500114 ms | 1.016314 ms |
| EP，Gen5，在返回 Gen1 的确认前转入 Detect | 1.4385535 ms | 1.0307295 ms |

```powershell
./sim/run.ps1 detect_clock
./sim/run.ps1 detect_clock -Parameters @{G=5; WAIT_UP=0; ACK_UP=29999; STATUS_UP=0; ACK_BACK=29999}
./sim/run.ps1 detect_clock -Parameters @{F1=250000; WAIT_UP=3250; ACK_UP=28; STATUS_UP=2300; WAIT_BACK=4077; ACK_BACK=12001; TO_DETECT=1}
./sim/run.ps1 detect_clock -Parameters @{G=5; ROOT_PORT=0; WAIT_UP=81250; ACK_UP=4095; STATUS_UP=400; WAIT_BACK=1250; ACK_BACK=2047; TO_DETECT=2}
```

### 切换速率时的电气空闲窗口

按 Base 5.0 §4.2.6.4.3 与 PIPE 5.1 §8.6.1，先等接收通道进入空闲。两端均已空闲后，成功协商至少保持 800 ns，失败回落至少保持 6 μs，额外等待上限为 1 ms。

[联合场景](../sim/tb_pipe_speed_idle.sv)让对端在本端发出最后一组 EIOS 时已进入空闲。以 PHY 在 `TxDataValid` 有效时采到 `TxElecIdle` 上升沿为起点，量到首次采到有效发送数据。另检查 Rate 改变时发送器仍空闲、`RxStandby` 有效，跨入 Gen3 时第一拍带块起始标志。

[训练状态机](../rtl/phy/pcie_ltssm.sv)按 0.25 ns 累计时间。在 `clock_request` 有效、尚未采到 `clock_switched` 的区间，外部可能仍用旧时钟，也可能已用新时钟。控制器同时保留两个计数。

- 最短经过时间按较短周期累加，包含采到确认的那个边沿。到达下限后再留 16 ns，覆盖最后一组 EIOS 到 PHY 实际采到空闲的偏差。按 [PIPE 发送节拍](../formal/pipe.sv)计入 128b/130b 头部产生的补偿槽，8、16、32 位时这段偏差分别最多为 3.75、6、12 ns。
- 最长经过时间复用空闲计数器，换钟请求期间按较长周期累加。还要为进入 RcvrLock 和首个有效采样沿预留两个周期。若要降频，从目标档位可见时起就按较慢的时钟预留，覆盖换钟许可刚好在最后一拍到达的情况。
- 预算不足时，保持发送空闲并退回 Detect，等待未决的 PHY 命令结束。若实际已升频而确认长期延迟，按较长周期计算可能提前退回 Detect。

### 换钟确认晚于实际切换

Recovery.Speed 既有下限也有上限。成功与失败分别预留标称 816 ns、6.096 μs，再加上前述首拍余量。提前终止的门限取标称 980 μs，最慢时钟下折合 999.894 μs。握手必须在扣除两拍储备前就绪，最快时钟下可能仅有约 965 μs。如果目标 PHY 的交接或串行延迟需要更多时间，应重新核对这项板级预算。

`PERIOD_PPM` 调整仿真的实际周期，正值使时钟变慢。表中为设置的偏差。时钟半周期按 1 fs 取整（4 GHz、−15,300 ppm 时为 123,087 fs），结果按 1 ps 显示。`CLK_WAIT`、`CLK_ACK_DELAY`、`STATUS_DELAY` 分别延迟换钟、时钟确认和 PhyStatus，按拍计数。`HOLD_NS` 和 `RETURN_NS` 设定升速与失败回落的换钟许可延迟。

| 每通道位宽 | Gen1 到目标 PCLK | 周期偏差 | 成功变速 | 协商失败回到 Gen1 |
| --- | --- | ---: | ---: | --- |
| 8 位 | 4 GHz → 1 GHz | −15,300 ppm | 845.488 ns | 6.021539 μs |
| 16 位 | 125 MHz → 1 GHz | +20,300 ppm | 890.211 ns | 6.377386 μs |
| 32 位 | 62.5 → 125 MHz | −15,300 ppm | 838.964 ns | 6.061814 μs |
| 32 位 | 62.5 → 125 MHz | +20,300 ppm | 通过 | 999.694021 μs 恢复发送 |
| 32 位 | 62.5 → 125 MHz | +20,300 ppm | 通过 | 999.877675 μs 保持空闲返回 Detect |
| 32 位 | 62.5 → 125 MHz | 标称 | 1.540 μs | 979.964 μs 恢复发送 |
| 32 位 | 62.5 → 125 MHz | 标称 | 1.548 μs | 979.984 μs 返回 Detect，等对端空闲后进入 P1 再发 TS1 |

```powershell
./sim/run.ps1 pipe_speed_idle -Parameters @{W=8; F1=4000000; F3=1000000; PERIOD_PPM=-15300; CLK_WAIT=3; CLK_ACK_DELAY=37; STATUS_DELAY=3}
./sim/run.ps1 pipe_speed_idle -Parameters @{W=16; F1=125000; F3=1000000; PERIOD_PPM=20300; CLK_WAIT=5; CLK_ACK_DELAY=17; STATUS_DELAY=3}
./sim/run.ps1 pipe_speed_idle -Parameters @{W=32; F1=62500; F2=125000; PERIOD_PPM=-15300}
./sim/run.ps1 pipe_speed_idle -Parameters @{W=32; F1=62500; F2=125000; PERIOD_PPM=20300; RETURN_NS=999600}
./sim/run.ps1 pipe_speed_idle -Parameters @{W=32; F1=62500; F2=125000; PERIOD_PPM=20300; RETURN_NS=1000000; EXPECT_TIMEOUT=1}
./sim/run.ps1 pipe_speed_idle -Parameters @{W=32; F1=62500; F2=125000; HOLD_NS=1400; RETURN_NS=979808; CLK_WAIT=2; CLK_ACK_DELAY=2; STATUS_DELAY=1}
./sim/run.ps1 pipe_speed_idle -Parameters @{W=32; F1=62500; F2=125000; HOLD_NS=1420; RETURN_NS=980000; CLK_ACK_DELAY=4; STATUS_DELAY=2; EXPECT_TIMEOUT=1; RX_RESTART=1}
```

[此前的标称周期记录](https://github.com/Meursualt/pcie5-mac/blob/v0.271.0/docs/phy.md#换钟确认晚于实际切换)保留了加入时钟余量前的临界观测。

[切速计时证明](../formal/speed_window.sv)在三个 PIPE 位宽上分别任选起始、目标代际和合法 PCLK。将 140 套完整时钟计划按这四项去重，得到 314 种配对（8、16、32 位分别有 185、71、58 种），其中升频 112 种、降频 112 种、保持 90 种。参考模型独立累计实际经过时间，允许一次换钟、确认滞后任意拍，以及换钟前后 PHY 忙。初始条件包含从 RC_WAIT 实际进入和已等待任意多个旧时钟周期的情况。

[验证脚本](../formal/speed_window.ys)对两条物理通道的训练状态机完成 4 拍基础检查和时序归纳，三档位宽共 30 个局部覆盖点最晚在第 6 步到达。检查包括首个发送采样沿和超时转入 Detect 的边沿。模型要求 PCLK 连续运行，交接间隔介于新旧周期之间，目标档位在 16 ns 内可见，换钟请求保持到确认，确认后使用新周期。实际平台若有停钟或更长的交接间隔，需独立计入这段时间。

### 由 PHY 提供均衡参数

按 §4.2.6.4.2，EP 在阶段 2、RP 在阶段 3 发出预设请求。每条通道从首个携带该请求的 TS1 发到 PIPE 的那一拍开始计时。稳定时间取 1 µs 和 500 ns 加上 `EQ_ROUND_TRIP_NS` 两者中的较大值。随后收到连续两组匹配的新 TS1，才根据 Reject 位决定是否启动接收质量评估。

`tb_equalizer` 在 60、500、1290 ns 往返预算下，分别推迟首个请求、暂停回报、只提供一个回报和提供连续两个回报。`tb_controller` 设 `RETRY_EQ=1` 时逐条通道记录线上请求的首拍，按该代际的 PCLK 检查每次评估时间。测试参数 `EQ_RTT` 对应顶层 `EQ_ROUND_TRIP_NS`。Gen5 ×8、32 位 PIPE、反接场景以 1731 ns 预算逐代升速，核对了各代首次请求和重试的等待时间。

#### 均衡等待的时钟偏差与补偿空拍

控制器将稳定时间乘以 1.016，按 16 ns 向上取整，再加一个 16 ns 间隔。这样在最快允许时钟下仍等待足够长的时间。最后一个间隔覆盖 Gen3 完整的 TS1 块，避免把开始于稳定门限前、结束于门限后的 TS1 当成第一组新回报。每个候选的评估窗口通常为标称 100 µs。若往返预算很长，窗口延长到稳定等待结束后至少再留标称 512 ns，供接收两组 TS1 和 PHY 评分。若 PHY 仍未给出评分，窗口结束后尝试下一个候选。各阶段的总时限仍由 LTSSM 控制。

[均衡时间场景](../sim/tb_eq_window.sv)使用实际的有序集解析器、TS 观察器和均衡器，由测试台提供首拍及 PHY 分数。早期实现的 Gen5 EP 在 1,784.77 ns 发起评估，比 1,790 ns 门限早了约 5.23 ns。另一个 Gen3 RP 在 99,000 ns 往返预算下提前放弃候选。计入偏差后，最大往返预算下测得候选超时为 100.077–103.695 µs，低于 2 ms。测试包括主机、设备、Gen3 至 Gen5 以及两端时钟偏差。

在原生节拍下 `DIV=1`。按 PIPE 5.1 表 3-1，Gen3 的三种位宽及 Gen4 的 8 位允许 `DIV=2`，Gen3 的 8 位还允许 `DIV=4`。测试按 §8.26 在第 4、8、16 个完整块后分别为 8、16、32 位接口插入一个数据字时间的空拍，核对空拍两侧的 TS1 仍可组成连续回报。

```powershell
./sim/run.ps1 eq_window -Parameters @{G=3; W=8; DIV=4; RTT=99000; ROOT=1}
./sim/run.ps1 eq_window -Parameters @{G=3; W=16; DIV=2; RTT=99000; SLOW=1}
./sim/run.ps1 eq_window -Parameters @{G=4; W=8; DIV=2; RTT=500; ROOT=1}
./sim/run.ps1 eq_window -Parameters @{G=5; W=32; RTT=1290}
```

#### 预设表交换

选择 `DYNAMIC_PRESETS=1` 时，PHY 需提供动态预设更新和 FOM 反馈。按 PIPE 5.1 §8.28，复位释放、PCLK 稳定且 PhyStatus 已拉低时开始交换消息。切换至高速率时，模型先按下表提交当前通道的 FS 和 LF，收到 ACK 后再用 PhyStatus 表示变速完成。

| 速率 | PHY 写给 MAC 的 FS / LF 地址 | MAC 请求的预设索引 |
| --- | --- | --- |
| Gen3 | 006h / 007h 或 403h / 404h | 0 至 10 |
| Gen4 | 008h / 009h 或 405h / 406h | 11 至 21 |
| Gen5 | 00Ch / 00Dh | 22 至 32 |

PIPE 5.1 的两处描述需要和所选 PHY 确认。

- 表 7-2 将 403h 起的一段地址列作保留，§7.2.18–21 又在其中定义了与 §7.2.7–10 同名的四个参数。这里按同一组 FS、LF 处理两种地址。PHY 写向 MAC 时，两种地址共用已提交值，同组写同一字段以最后一次为准。MAC 写向 PHY 使用另一套地址空间。
- §7.2.7 和 §7.2.18 对复位时 FS 的有效时间有要求，§8.28.1 同时要求在首次 PhyStatus 拉低前保持消息总线空闲。此处按后者安排传输，在首次拉低的那一拍即可接收命令。集成时应让 PHY 在内部提前准备好初值，并在速率切换应答前完成当前速率的成对提交与确认。

MAC 在 405h 置位 GetLocalPresetCoefficients，并携带当前索引。PHY 用 400h 至 402h 的一组写操作提交前游标、主游标和后游标。每条物理通道独立保存 11 项，完成本次提交后才请求下一项。每次进入新的高速率都会重新读取当前表。初始设置经 402h 至 404h 发给 PHY，完成写确认后再留出 256 ns 生效时间。各通道都准备好后才能继续训练。使用固定表时省去查询等待。

按 PIPE 5.1 §7.1.7 和图 8-14，收到对端的拒绝后，先撤销 RxEqEval，再置 InvalidRequest。下次发出 RxEqEval 时同时清除 InvalidRequest。已有有效预设时，先用该预设重新评估一次。结果达到门限就保留它，仍低于门限则继续搜索后面的候选。两次提交之间等待 PHY 的写确认。

`tb_dynamic` 在三个速率上遍历全部预设和系数约束，检查 P0 在切速后更新。每个速率上，P4、P5 和 P6 三次 FOM 为 120，均低于门限 121。收到 P7 拒绝后重评 P6，这次 FOM 为 200，保留 P6。模拟数值用于检查控制流程，实际 `MIN_FOM` 应来自 PHY 的误码率标定。

设备端在 Phase 0 收到的初始预设属于保留编码时，保留该编号，按 P4 选择合法系数，并置位 Reject Coefficient Values。Phase 1 继续通告原编号和实际 FS、LF。按 Base 5.0 §4.2.6.4.2，Phase 2 和 Phase 3 的应答端在收到连续两组匹配的 TS1 后响应。非法请求的反馈与实际发送设置分别保存，单组新 TS1 不改变既有拒绝反馈。

### 各速率的对端 FS 和 LF

PIPE 5.1 §7.1.16–17 的 406h、407h 从 MAC 写往 PHY，携带对端在当前速率通告的全摆幅 FS 与低频 LF。与上面的本地系数不同，这组值由均衡器从收到的训练序列中取得。每条通道分别保存 Gen3、Gen4、Gen5 的一对值。切回已训练速率并跳过阶段 1 时，直接选中该速率的记录。进入 Detect.Quiet 后清除旧链路的记录。

[切速场景](../sim/tb_pipe_peer_limits.sv)在消息总线上检查 406h 和 407h 成组写入。Gen3 至 Gen5 依次收到 40/12、44/14、48/16。直接从 Gen5 返回 Gen3 时应送出 40/12。把 Gen4 改为 42/12 后再切换速率，各代仍保持各自的值。重新开始检测后，旧值清零。

### 延迟确认时的均衡控制

PIPE 5.1 §7.1.7 要求在均衡阶段 2 或 3 首次发起接收评估时同时置位 `RxEqEval` 与 `RxEqInProgress`，阶段结束时再清除进度位。消息总线按已派发的 006h 写入保持进度。撤销尚未派发的请求时保持空闲。如果上一阶段的写确认推迟到下一阶段，先清除上一阶段的控制位，再触发新评估。

[延迟写应答场景](../sim/tb_pipe_eval_delay.sv)分别检查总线忙时撤销请求、阶段退出后请求多保持一拍、跨阶段延迟确认和迟到的质量评分。执行命令如下。

```powershell
./sim/run.ps1 pipe_peer_limits
./sim/run.ps1 pipe_eval_delay
```

[均衡派发证明](../formal/pipe_eval.sv)从实际发往 PHY 的字节流识别提交到 006h 的写入。模型设为单通道 Gen5，极性设置可与均衡争用总线。PHY 可以延后确认或回送评分，先后次序可变。基础检查、时序归纳和五个覆盖点通过，包含合法高评分、撤回未发出的评估、跨阶段优先清除、过期评分迟到及拒绝后重新评估。四次提交 03h → 02h → 06h → 03h 的轨迹在第 20 步到达。先单独撤下评估位，再置位 InvalidRequest，开始下一次评估的同时清除 InvalidRequest。这个模型核对控制顺序及评分归属，实际响应时间取决于接入的 PHY。

### 切速期间的发送系数与写确认

PIPE 5.1 §8.8、§8.28.1 和 Base 5.0 §4.2.6.4.3 分别约束系数生效时间、消息次序及切速时的电气空闲区间。控制器在换钟期间暂停派发新的 MAC 写组，继续处理在途写组、读响应和 PHY 回报。这样，PHY 可以先收到 FS/LF 的确认，再用 PhyStatus 完成交接。

静态和动态预设都通过 402h、403h、404h 写入发送系数。三条命令取同一拍的值，以 404h 提交。最后一条确认到达前如果目标变化，确认后再写一组。在 Recovery.Speed、Detect.Quiet、Polling 的变速和返回，以及 Loopback 变速时，每条通道都要就绪。静态设置下，L1 和 L2 的电源握手仍直接使用 PIPE 的交接结果。

- Gen1 使用 `TxDeemph=1`，对应 −3.5 dB。
- Gen2 和 Gen3 以上分别按 128 ns 和 256 ns 预留生效时间。切速时在写确认后按 62.5 MHz 基准取 9 和 17 拍，再按 PCLK 倍率换算，留出时钟偏差。
- Recovery.Speed 仍在标称 980 μs 截止。若此时旧写尚待应答，回到 Detect 后先完成旧写和 Gen1 设置再启动检测。实际 PHY 的响应时间需满足[切速等待预算](#切换速率时的电气空闲窗口)以及 Detect 的时限。PHY 若一直扣住写确认，后续写组将持续等待。

[系数写组场景](../sim/tb_fir_rate.sv)在固定表和动态表两种设置下，从 Gen2 切到 Gen3 再回 Gen1。Gen3 在第一组还只传到 402h 时改写目标，逐笔检查先完整提交 P4，再完整提交 P6。按 500 MHz 档的偏快时钟，第二组提交到就绪为 272.845 ns。动态模式还要求交接完成前先应答 PHY 提交的 FS 和 LF。

[双端链路场景](../sim/tb_link.sv)在链路退回 Gen1 后再次升至 Gen3，在最后一条物理通道延迟写确认。下表的时间来自数字接口上的采样沿。引脚处的实际生效时间还需目标 PHY 测量。

| 链路 | 注入条件 | 观测结果 |
| --- | --- | --- |
| ×2，32 位 | EP 的 008h 和 404h 确认各延迟 300 拍 | 008h 提交至 404h 提交 1,240 ns，之后 1,200 ns 收到确认，再过 280 ns 才恢复发送 |
| ×2，32 位 | 双端 404h 确认跨过切速截止和整个常规 Detect 等待 | 进入 Detect 后 12.400028 ms 才收到确认。Gen1 设置提交后 288 ns 发出首个 TS1 |
| 反接 ×4，16 位 | 同上，Gen1 PCLK 为 125 MHz | 进入 Detect 后 12.400014 ms 收到确认。Gen1 设置提交后 144 ns 发出首个 TS1 |
| ×8，8 位 | EP 的 008h 和 404h 确认各延迟 511 拍 | 008h 提交至 404h 提交 521 ns，之后 511 ns 收到确认，恢复发送前再等 274 ns |

旧实现在 ×2 场景中等待约 12.192 ms 后就用残留的 Gen3 系数发出了 Polling TS1。修订后两端在扣住确认期间保持电气空闲，释放后都能重新训练到 Gen3 并双向传输。

```powershell
foreach ($d in 0,1) { ./sim/run.ps1 fir_rate -Parameters @{DYNAMIC=$d} }
foreach ($a in 300,-1) { ./sim/run.ps1 link -Parameters @{N=2; W=32; MAX_GEN=3; PEER_GEN=3; FIR_ACK=$a} }
./sim/run.ps1 link -Parameters @{N=4; W=16; MAX_GEN=3; PEER_GEN=3; REVERSE=1; PCLK_GEN1_KHZ=125000; PCLK_GEN2_KHZ=250000; FIR_ACK=-1}
./sim/run.ps1 link -Parameters @{N=8; W=8; MAX_GEN=3; PEER_GEN=3; PCLK_GEN1_KHZ=500000; PCLK_GEN2_KHZ=1000000; FIR_ACK=511}
```

### 写确认与系数就绪的形式验证

[参考模型](../formal/fir_commit.sv)针对单通道、32 位 Original PIPE 和静态预设表。模型从实际 M2P 字节重建 402h 至 404h 的一组写入。检查提交的三个抽头取自同一目标值，确认前没有下一组写入。PHY 可任意延迟确认，包括一直等待，也可以在相反方向逐笔发起读或写。反向请求等候仲裁的上限为 9 拍。

在速率稳定时，按代际选择合法 PCLK。切换期间允许速率编码先变化，计时仍暂用原时钟。模型用 250 ps 为单位独立累计有效时钟时间。Gen2 的数字等待下限为 144 ns，Gen3 至 Gen5 为 272 ns，包含设计预留的时钟偏差余量。检查 `presets_ready` 拉高时的目标值、提交值、等待时间和写确认状态。这个下限针对标称周期，PHY 引脚的实际响应时间需另行测量。

四步基础检查和时序归纳通过。7 个覆盖点中，第 3 步可到达代际由 Gen1 改为 Gen5、PCLK 仍为 62.5 MHz 的切换窗口。第 11 步覆盖目标已变时提交旧写组。第 12 步覆盖双向确认及反向读回复。第 80 步覆盖 Gen2 至 Gen3 切钟后就绪，以及先退出应答阶段再收到确认。第 81 步覆盖应答阶段退出和确认在同一沿发生，设置保持就绪。

```powershell
New-Item -ItemType Directory -Force build | Out-Null
yosys -s formal/fir_commit.ys
yosys-smtbmc -s bitwuzla -t 4 build/fir_commit.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/fir_commit.smt2
yosys-smtbmc -s bitwuzla -c -t 88 build/fir_commit.smt2
```

### 消息总线的提交与读回

[总线功能测试](../sim/tb_pipe_bus.sv)在一组写入中同时更新 Gen3、Gen4，再从另一组地址读回。随后只更新 Gen4，确认 Gen3 保持原值。动态均衡测试先用 006h、007h 写入 32、10，再用 403h、404h 覆盖为 36、12。修正前，第二次提交仍读到第一组参数。修正后，三个速率的 33 次预设查询、12 次接收评估和拒绝后的重评均通过。

[形式验证](../formal/pipe_bus.sv)按独立的地址表和逐字节待提交值检查成组写入的原子提交、重复写、单拍状态位、保留地址读零和读响应数据。起始复位，PHY 按 §8.28.1 串行发起请求，写组内允许多次写，读写互斥。地址与字节内容任意。MAC 可同时向 PHY 写入。即使本端正在等对方的写确认，仍会发出对方所需的应答。

在连续 PCLK 且未再次复位的条件下，收到提交数据或读地址的末拍后，至多有 9 个忙周期，然后给出写确认或读响应头。读数据在响应头的下一拍返回。这个上限来自本实现的最长连续三条写命令。四步基础检查和时序归纳通过，7 个覆盖点最晚在第 13 步全部到达，包含等待对方确认、两种应答各等满 9 拍，以及一次提交同时替换 Gen4 的 FS 和 LF。模型还从总线空闲、优先级、待写系数和速率就绪条件推导写组起点，逐拍核对 9 个字节及其对应的三个地址，并检查写入和等待确认期间保持未就绪。第 11 步可覆盖第九字节发出时速率交接尚在进行、目标值已变。第 12 步可覆盖此时双方在同一拍相互发送写确认。系数和均衡效果另由[独立对端](peer.md#动态-phy-预设)核对。

```powershell
./sim/run.ps1 pipe_bus
./sim/run.ps1 dynamic
```

## 发送电压设置

Link Control 2 的位 9 至 7 控制发送电压。依据 Base 5.0 §4.2.6.4.1，从 L0 或 L1 进入 Recovery.RcvrLock 时采样，整个 Recovery 沿用这份设置。切换速率和均衡结束后再次进入 RcvrLock 时仍然保持。软件可以在此期间写入下次要使用的值。Polling.Active 使用默认电平，Polling.Compliance 采用测试设置。

Base 5.0 §4.2.6.2.3 规定，进入 Polling.Configuration 时将 Transmit Margin 恢复为 0。[配置模块](../rtl/tl/pcie_config.sv)在进入的同一拍读回默认电平，同时保留软件写入的其他字段。从下一拍开始，即使仍在发送 TS2，RP 也能通过本地配置接口为下一次 Recovery 设置新值。按 §7.5.3.19 表 7-34 写 090h 时，低字节只改动电压编码的位 7，高字节只改动位 9 至 8。

[配置功能测试](../sim/tb_poll_margin.sv)在 Gen1 链路上分别设置五种代际上限。先写入 7，再让另一次写入与状态切换重合，检查电压立即恢复到 0。接着只写低字节，读回 1，随后分两次写入，检查最终值 5 一直保留到 Configuration。可用 `1..5 | ForEach-Object { ./sim/run.ps1 poll_margin -Parameters @{G=$_} }` 逐个运行。两种端口角色的所有宽度和代际组合都纳入[配置空间证明](transaction.md#逐通道配置寄存器)。

Base 5.0 给出 192 ns 的引脚生效时限。按 PIPE 5.1 §8.7 给 PHY 留出最多 128 ns，数字仿真从进入 RcvrLock 起检查每条通道在 64 ns 内完成对 408h 的提交。期望值直接取自仿真主机写入的编码。实际引脚变化取决于 PHY 响应和电气特性，集成时需同时核对以上两段延迟。

[双端功能场景](../sim/tb_controller.sv) `MANAGE=22` 使用首次自动升速，运行时将双方共同目标设为 Gen2 或更高。RP 在 Polling.Configuration 的第一个完整周期只写第二字节，设置电压档位 4。读回 090h 时目标速率保持原值，发送器仍用默认电平。首次进入 Recovery.RcvrLock 后，每条已连接的 RP 通道都要向 PHY 提交 `408h = 04h`。

| 接线与目标 | 首次进入 Recovery 时的 PCLK | 逐通道结果 |
| --- | --- | --- |
| 双端 ×2 反接，Gen3，32 位 PIPE | 62.5 MHz | 两条通道各 4 拍，64 ns |
| RP ×8 接 EP ×4，反接，Gen5，16 位 PIPE | 125 MHz | 四条通道各 4 拍，32 ns。断电复位后再次逐条测得 32 ns |

两组都完成枚举、BAR 访问、读完成边界检查、DMA 和 MSI。第二组还覆盖部分接线下的两次 12 ms 接收器复测等待、休眠唤醒和重启后重新枚举，复位会清除上一轮提交记录。

```powershell
./sim/run.ps1 controller -Parameters @{N=2; G=3; W=32; REVERSE=1; RP_INVERT=1; EP_INVERT=2; MANAGE=22; POWER=0; TRACE=1}
./sim/run.ps1 controller -Parameters @{N=4; RP_LANES=8; EP_LANES=4; CONNECTED=4; G=5; W=16; REVERSE=1; RP_INVERT=5; EP_INVERT=10; MANAGE=22; POWER=1; POWER_CYCLE=1; ALL_RATES=1; TRACE=1}
```

`MANAGE=7` 先在 L0 编程，切速期间改写 RP 的寄存器，再从 L0 发起下一次训练。启用电源场景时还会在 L1 改写 RP，检查返回 L0 前再次采样。Gen2 ×2 反接用例在 Gen2 和 Gen1 均用 4 拍提交，按 125 MHz 和 62.5 MHz 分别为 32 ns 与 64 ns。反接 Gen5 ×16 使用 32 位 PIPE 时，0 号物理通道的 RP、EP 分别在 4 拍与 9 拍提交。每条通道都在时限内。降为 Gen1 后再次重训练和从 L1 唤醒时，0 号物理通道各用 4 拍。

```powershell
./sim/run.ps1 controller -Parameters @{N=2; G=2; W=32; REVERSE=1; MANAGE=7; POWER=1; RP_INVERT=1; EP_INVERT=2}
./sim/run.ps1 controller -Parameters @{N=16; G=5; W=32; MANAGE=7; WRITE_COUNT=512; REVERSE=1; RP_INVERT=21845; EP_INVERT=43690; POWER=1; REMOTE_WAKE=1; STRESS=1; ALL_RATES=1; CHECK_HINTS=1}
```

## 接收端裕量测量

Gen4 和 Gen5 采用独立误码采样器，由 PHY 报告采样数与错误数。通过物理通道号 `i` 访问 `1E8h + 4 × i`，低 16 位写命令，高 16 位读状态。RP 本地接收器编号为 1，EP 本地接收器编号为 6。接线反转时仍使用各端自己的物理通道号。

顶层的 `GEN4_` 和 `GEN5_` 参数分别选用 PHY 在 16 GT/s 与 32 GT/s 下公布的数据。每个速率的各通道取值相同。依据 Base 5.0 §4.2.13、表 8-11 和 PIPE 5.1 第 135 至 137 页。时间步数采用 PIPE 给出的下限 8。

| 参数后缀 | 允许值 | 默认值 | 向接收器发出的读取命令载荷 |
| --- | --- | ---: | --- |
| `TIME_STEPS` | 单向 8 至 63 步 | 32 | 8Ah |
| `TIME_RANGE` | 单向 20 至 50，单位为 1% UI | 20 | 8Bh |
| `VOLT_STEPS` | 单向 32 至 127 步，Gen4 还可设为 0 | 32 | 89h |
| `VOLT_RANGE` | 单向 5 至 50，单位为 10 mV | 5 | 8Ch |

例如 `GEN4_VOLT_STEPS=0` 时，能力查询 88h 返回 14h，电压步数和电压范围都读回 0。电压步进请求返回 NAK，PHY 保持正常位置。Gen5 需要电压测量。其他情况下能力查询返回 17h。偏移指令中的方向位独立于步数。测量用的 PHY 应能分辨左右和上下，支持全部物理通道并发，并能一次接受所通告范围内的偏移变化。

`tb_margin` 在同一实例内切换速率，核对能力和越界步数。`tb_controller` 在 Gen4 使用只测时间的 EP 和可测电压的 RP，在 Gen5 让 RP 的电压达到第 127 步、EP 的时间达到第 63 步。配置读分别核对步数与范围，再检查正向、反向和恢复正常设置的应答。

按 Base 5.0 §4.2.13.3，主机软件先确认 L0、当前速率、活动通道与 Margining Ready，保持设备在 D0，保存并暂停自主变速。结束时发出 Go to Normal Settings，读回完成状态，恢复原链路控制设置。每次判断状态时都应核对接收器、命令类型和应答载荷。

按 PIPE 5.1 表 8-5，改变方向或在时间与电压间切换时，先停止原测量。MAC 会等待旧的启动反馈以及停止命令的反馈。清零命令等待 PHY 写确认和随后提交的零误码数，原采样位置保持不变。计数由 PHY 按 Base 5.0 表 8-11 上报。

误码数超过门限时，MAC 发出停止请求。在 PHY 提交最终计数前，软件仍读到测量进行中。提交后读取结果码 `00` 和最终误码数。`tb_margin_bus` 从默认门限 4 开始，依次上报 4、5 和停止时的 63，检查最终采样计数 127 与误码数一起生效。它还核对向左 63 步、向右 63 步、向下 127 步在 PIPE 地址 1 上的写值分别为 3Fh、BFh、FFh，检查排队期间取消、迟到的启动回报与清零期间交错的计数上报。

按 §4.2.13.2，100 ms 准备时限从接到有效步进命令时开始。`tb_margin` 让前一条停止命令耗时 35 ms，随后在同速 Recovery 中延迟新命令的启动回报，检查总时限和超时状态。`tb_controller` 在 RP 侧调电压、EP 侧调时间。每次换命令前先写 No Command 并读回确认。方向切换和结束时，两端都恢复普通设置再清除误码计数。默认仿真用短驻留时间检查命令顺序。

### 裕量步进的准备期限

Base 5.0 §4.2.13.2 为有效步进命令的准备过程规定了 100 ms 上限。为覆盖[板级时钟偏差](#时钟偏差与训练计时)，控制器在第 98,000 个标称微秒脉冲结束等待。最慢侧每个脉冲间隔为 1.0203 µs，合计 99.9894 ms。下一个 PCLK 对外更新状态。最快侧的标称 98 ms 对应 96.5006 ms。若命令到达时微秒计数器已有余数，首个区间会相应缩短。计时包含停止上一步的用时，进入同速 Recovery 时继续累计。

[Gen5 EP 功能场景](../sim/tb_margin_budget.sv)把每个微秒脉冲压成一拍，按两种偏差端点设置仿真周期。慢钟下，即便为状态更新另留一整个脉冲，至迟 99.9904203 ms 就能报告失败。测试在 100 ms 检查寄存器，再送迟到的 PHY 回报，确认步骤保持停止。快钟下提前一个脉冲收到回报，测量应正常开始。运行 `./sim/run.ps1 margin_budget` 可复核。[形式模型](../formal/margin.sv)按新期限检查两种端口，均通过六步基础检查和时序归纳，各自七个覆盖点均已到达。

### 新测量位置的采样计数

Base 5.0 表 8-11 要求接收新的测量步进时清零采样计数。按 PIPE 5.1 §8.29，PHY 可以先应答写请求，再上报清零后的采样计数。[裕量控制器](../rtl/phy/pcie_margin.sv)在设置新位置的等待期内，对 8Fh 采样计数查询返回 0。

运行 `./sim/run.ps1 margin_step`。[测量步进场景](../sim/tb_margin_step.sv)在前一步上报 37 后切换偏移。延后 PHY 写应答，分别在应答前后查询，均读到 0。新测量上报后读到 11，重复原位置的测量命令仍读到 11。

### 按实际速率累计裕量样本

在 [双端控制器仿真](../sim/tb_controller.sv) 设 `MARGIN_DWELL=1`。两个方向的接收器分别调电压和时间。在两边都返回“测量进行中”后才开始计时。每一步至少测 1.6 亿位，超过 Base 5.0 §4.2.13.3 建议的 1 亿位。主机两次读取同一通道状态的间隔至少为 10 μs。

[数字 PHY](../sim/pipe_sideband.sv) 将每个测量周期内传输的全部串行位计入样本数，按链路速率除以 PCLK 频率计算每拍位数。每次改变偏移，从零重新计数。按表 8-11 将 `3 × log₂(位数)` 向下取整，最大编码为 127。编码变化时通过 PIPE 消息总线提交采样数及误码数。主机发送 8Fh 查询，两端在清除误码前后均须返回 81（51h）。在结束正向和反向测量时，主机还会停止采样、清除误码，再读取最后的样本数。该检查针对寄存器、计时和消息顺序。实际误码率与眼图取决于所接 PHY 和通道。

| 链路 | 每通道位宽 | PCLK | 每步驻留 | 每步时钟数 | 每拍采样位数 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Gen4 ×1 | 32 | 500 MHz | 10 ms | 5,000,000 | 32 |
| Gen5 ×2 反接 | 32 | 1 GHz | 5 ms | 5,000,000 | 32 |
| Gen4 ×2 反接 | 16 | 1 GHz | 10 ms | 10,000,000 | 16 |
| Gen5 ×1 | 8 | 4 GHz | 5 ms | 20,000,000 | 8 |

前两项覆盖三步测量和测量中清除误码。后两项增加停采后的末值读回。Gen4 ×2 模拟两级 Retimer 的存在标志和广播命令应答。下例使用 8 位 PIPE 在同一 PCLK 下逐拍计数。上述记录按固定步长仿真中的周期数换算协议时间。v0.208.0 起，[双端仿真](integration.md#双端仿真的时钟周期)的时间轴随 PCLK 档位变化。

```sh
mkdir -p build
verilator --binary --timing -Wno-fatal --top-module tb_controller --Mdir build/margin \
  -GN=1 -GG=5 -GW=8 -GPOWER=0 -GMARGIN_DWELL=1 -GWRITE_COUNT=1024 \
  -GF1=4000000 -GF2=4000000 -GF3=4000000 -GF4=4000000 -GALL_RATES=1 \
  -f rtl/files.f sim/pipe_channel.sv sim/pipe_sideband.sv sim/tb_controller.sv
./build/margin/Vtb_controller
```

### 降速后撤回裕量命令

Base 5.0 §4.2.13 要求速率改变时结束测量，§4.2.13.3 要求软件写回 No Command，避免升速时重新生效。表 7-81 对 Margining Ready 清零时的写入结果未作定义。为让软件在降速后仍能完成清理，本控制器从 v0.203.0 起采用以下做法。

- 链路从 Gen4 或 Gen5 降到 Gen1 至 Gen3，PHY 停采。原控制字保留，`Margining Ready` 读回 0。
- 数据链路有效时，软件一次写两个控制字节 `9C38h` 即可撤回。单字节写和其他命令保持原控制字。此时应读回低 16 位核实。低速链路上没有 Control SKP 回报。
- 重新升到 Gen4 或 Gen5 时，RP 的 Control SKP 传送 No Command。此时软件可以重新读取状态。若链路已进入 DL_Down，控制字会自动复位。

旧版本在 Gen4 ×1 降到 Gen1 后，EP 对配置写返回成功，读回的命令仍为 `061Eh`。在 [双端控制器](../sim/tb_controller.sv) 上用 `MANAGE=4` 重现。新场景先让 RP 进入电压偏移、EP 进入时间偏移，降到 Gen1 后分别经本地 CSR 和配置写撤回，检查升速时两向 Control SKP 的载荷和控制字。两级 Retimer 模型还会在重新协商前保留上次检测结果，符合 Link Status 2 对最近一次协商的定义。

Gen4 ×4 使用 32 位 PIPE，Gen5 ×8 使用 16 位 PIPE，两组均反接。两端分别监视与 RP 最后一条逻辑通道相连的接收引脚。从开始升速起，每组有效命令都须是 `9C38h`，在目标速率还要检查 SDS 前的上一组有序集正是有效的 Control SKP。前者随后切断电源并重新枚举，后者由 EP 物理引脚 7 发出 Beacon 唤醒 RP。

```powershell
./sim/run.ps1 controller -Parameters @{G=5; N=8; W=16; REVERSE=1; RP_INVERT=85; EP_INVERT=170; F1=500000; F2=500000; F3=1000000; F4=1000000; ALL_RATES=1; MANAGE=4; POWER=1; REMOTE_WAKE=1; STRESS=1; WRITE_COUNT=257; POSTED_BYPASS=1; STREAM_MSI=1}
```

### 重新进入 L0 后的误码门限

按 Base 5.0 §4.2.13.2，进入 L0 后若未收到 Set Error Count Limit，后续步进使用默认门限 4。v0.164.0 修正了 L1 前的门限会沿用到新一步的问题。每条通道增加一个标志，记录本次 L0 是否收到过有效设限命令。同速 Recovery 期间继续使用独立采样器，已在执行的步骤保留原门限。

| 场景 | 返回 L0 后的行为 |
| --- | --- |
| 门限设为 1，发出 No Command 后进入 L1 | 新步骤在 4 个错误时继续，5 个时通知 PHY 停止 |
| 门限设为 7，当前步骤经历同速 Recovery | 原步骤在 5 个错误时仍运行。改变偏移后，新步骤使用默认值 4 |
| 控制寄存器保持门限为 1 的命令经过 Recovery | 返回 L0 时寄存器仍呈现有效设限命令。下一步在 1 个错误时继续，2 个时停止 |

[功能测试](../sim/tb_margin.sv)检查上述三条路径。[消息总线测试](../sim/tb_margin_bus.sv)在旧门限为 7 时离开 L0，再进入后检查第 5 个错误触发停止，直到 PHY 提交最终计数才报告 63 个错误、127 个采样计数单位。

[形式模型](../formal/margin.sv)以控制器接纳新步进为起点，用独立的倒计时核对准备期限和停止旧步骤花费的时间。它跟踪下一步及当前步骤的门限，检查达到和超过门限时向 PHY 发送的命令。只有第一拍复位是环境假设。规范未定义测量中途重新设限的结果，当前门限比较在下一条不同步进时恢复。EP 和 RP 均使用默认的 32 步参数，经过六步基础检查和时序归纳。覆盖了门限 4 的两侧和旧步骤保留门限 7、下一步回到 4 的场景。

### 广播清错与本地停止交错

RP 向本地接收器和 Retimer 广播 Clear Error Log 时，软件可能先看到远端的成功回报并改发 No Command，此时本地 PHY 仍在提交上一步停止测量的最终计数。控制器保存待执行的清错请求，等本地完成启动或停止握手，在 Gen4 或 Gen5 的 L0 中先清错，再启动后续的测量。若进入 Recovery，本实现让独立误码采样器暂停，待回到 L0 再派发。依据为 Base 5.0 §4.2.13.2–3 和 PIPE 5.1 §8.28.1、表 8-5。

[广播清错功能测试](../sim/tb_margin_broadcast.sv)连接裕量控制器和 PIPE 消息总线。Gen5 下模拟一个 Retimer，直接在校验后的 Control SKP 接口送入远端状态，检查地址 0 收到一次独立的清错命令。清错后误码数从 3 变成 0，采样计数仍为 86。保持已经完成的清错命令时，后续产生的 6 个新错误仍然保留。

| NEXT | 在本地停止结果到达前发生的事件 |
| --- | --- |
| 0 | 软件已读到远端应答，改发 No Command |
| 1 | 合法新步进在准备期被撤回 |
| 2 | 刻意请求越界步进，接收器返回 NAK |
| 3 | 链路进入 Recovery，返回 L0 后执行清错 |
| 4 | 新步进一直有效，先清错再启动 |

### 清错与停止的应答顺序

本地测量正在运行时，如果软件在 Clear 之后要求回到正常设置，控制器会保持测量位置和清错请求。即便地址 008h 的块对齐写占用总线，PHY 也会先收到地址 000h 的清错写，再收到 Stop。每次独立清错都要等 PHY 的 Write Ack 和之后提交的零错误计数。Ack 前的周期性零报告和 Ack 后的非零报告都无法结束这次清错。新步进仍按原有流程同时复位两种计数。

软件切换命令前需先发送并回读 No Command。一直保持 Clear 只执行一次。上一笔已经派发时，即使下一笔与旧零报告同拍到达，也会再发一次清错写。若两笔都在等同一次 Stop 完成，停止后的一次清零就覆盖两笔请求。保持正常设置也允许这笔清错完成。

换速、退出 L0 和 Recovery 或 DL_Down 时，取消尚未派发的清错，包括同拍刚取得总线使用权的请求。已派发的写在复位前仍需收齐应答和零报告，后续测量等它结束。集成时 PHY 须在这类切换后交付在途报告，否则后续测量会持续等待。依据为 PIPE 5.1 表 8-5、§8.28–8.29 和 Base 5.0 §4.2.13.2–3。

| NEXT | 新增的控制器与 PIPE 总线功能场景 |
| --- | --- |
| 5、9 | Gen5、Gen4 块对齐写应答延迟，清错后紧跟停止 |
| 6–8 | 等待派发时降速或断链，重新开始测量 |
| 10、12、13 | 空闲时断链，区分已派发、未派发及同拍仲裁 |
| 11、17 | Start 等待应答时广播清错，之后撤回或保持正常设置 |
| 14、15 | 测量中换速或断链，PHY 迟到的应答与计数仍归原请求 |
| 16、18–20 | 连续清错，覆盖同拍交接、广播撤回与同值重提 |
| 21 | 停止过程中连续两次广播，在最终计数到达后清零 |

例如，运行 `./sim/run.ps1 margin_broadcast -Parameters @{NEXT=18}` 检查同拍交接。这 17 组场景在各自修订阶段均已通过。测试按时钟拍控制消息先后，未测量软件端的响应时间。

[裕量控制形式模型](../formal/margin.sv)分别在 EP 和 RP 上独立记录命令，每个角色都通过 12 步基础检查和时序归纳，命中全部 12 个覆盖点。[总线形式模型](../formal/pipe_clear.sv)在独立清错和块对齐写竞争时逐字节核对消息。允许应答和整组计数报告之间任意等待，通过 18 步基础检查和 8 步时序归纳，命中全部 4 个覆盖点。

### 检测 Retimer 并接收裕量回报

最高速率为 Gen4 或 Gen5 时，Link Capabilities 2 的两项检测能力均置位。Gen1 下由 Configuration.Complete 成功进入 Idle 时，按参与协商的各条通道首次连续 8 组匹配 TS2 的结果，更新 Link Status 2 的位 6 和位 7。起始两组 TS2 可以早在 Lanenum.Wait 收到。进入 Detect、热复位及协商未完成时保留旧结果，基本复位清零。依据为 Base 5.0 §4.2.6.3.5、§7.5.3.18 和 §7.5.3.20。

有 Retimer 时，RP 对广播 Clear Error Log 和 Go to Normal Settings 仍执行本地操作，同时从上行 Control SKP 取回状态。按 §4.2.13.2，检查 Margin CRC 和 Margin Parity 后再更新。双端模型用最后一条逻辑通道的下行广播触发上行回报，模拟第二级 Retimer 的接收器 4。这里验证的是控制器收发行为，模拟对端只实现本用例所需的中继器动作。

从 v0.102.0 起，RP 对目标接收器 2 至 5 的有效回报也在 Recovery 中更新，仍以 DL_Down 复位为先。按 §4.2.13.2，收到回报后 1 μs 内要更新状态。`tb_margin` 核对下一拍生效，并保留回报中的 Usage Model 位。`tb_controller` 在同速重训练时让接收器 2 只在 SDS 前的 Control SKP 给出能力回报。返回 L0 后读到 `170A880Ah`，高半字为回报，低半字为原命令。

`tb_controller` 在两端都支持 Gen4 及以上时用 `MANAGE=2` 测试两级、一级和零级三次协商。先从 RP 本地寄存器和 EP 配置读核对两级标志，再操作裕量、降速、热复位及重新枚举，最后禁用并恢复链路。最后一次在前 7 组 TS2 里注入两级标志，检查寄存器最终清零。

```powershell
./sim/run.ps1 controller -Parameters @{N=2; G=5; W=32; REVERSE=1; RP_INVERT=1; EP_INVERT=2; MANAGE=2; REMOTE_WAKE=1}
```

## 已执行的物理层模块功能测试

### 收发通道重排

`tb_lane_map` 对所有 15 种物理通道数与 PIPE 位宽组合，逐一选取合法的连续通道组。用不同的发送和接收数据检查正接、反接、起始位置、K 位和组外清零，包括未发送数据时的零宽度，共计 537 组双向检查。收发共用 `pcie_lane_map`，每个字节和对应的 K 位一起移动，单独选择通道组的起点与组内顺序。

v0.172.0 按 1、2、4、8、16 条通道分别生成固定的排列，由协商宽度选择其中一种。用 Yosys 对照 v0.171.0 的排列，在 15 种配置中同时检查收发两个方向。数据、K 位、通道起点、反接选择和宽度字段的所有二态取值均参加比较，结果一致。在 Gen5 ×16、32 位 PIPE、128 B 载荷、32 个 Tag 的 RP 模型上，通用单元数从 67,379 降至 67,370，最长组合路径从 67 级缩至 64 级。物理频率仍需在目标工艺下验证。

在反接、反相、双向预编码和动态预设的 Gen5 ×16 链路上，[独立对端](peer.md#序号和流控额度同时回绕)与 EP 各写入 4,103 笔。双向重发序号 4095、0、1 后，重复包再次收到累计 ACK 1，双方消费并回收全部 8 份 Posted 头部与数据额度。最后逐字节核对整页内容。

```sh
python sim/peer.py --pipe --width 32 --lanes 16 --gen 5 --reverse --precode both --dynamic --invert --direct full --wrap
```

发送通道的 `controls` 输入把 K 位放在高位、符号放在低位。有序集和测试码型从生成器直接送入这个输入。普通帧只使用 STP、SDP、END、EDB 和 PAD 这几种 K 字符，控制输入置零，实际帧中的 K 位仍逐字节控制是否加扰。接收侧并行送入真实 PIPE 字及其 K 位。块编码下 SKP 绕过加扰与预编码，接收器直接用 PIPE 符号识别 SKP 长度和尾部。

v0.110.0 将 Gen3、Gen4、Gen5 各自的均衡状态寄存器分开更新。`tb_controller` 核对进入第二、三阶段时已完成的阶段和初次建链后各代际的最终状态。`tb_loopback` 还检查回环测试保留普通链路的均衡记录。

以 Gen5 ×16、32 位 PIPE、32 个 Tag、128 B 最大载荷的 EP 进行 Yosys 通用结构比较。与 v0.109.0 相比，v0.110.0 的最长组合路径从 92 级降至 80 级，通用逻辑单元从 66,689 个增加至 66,731 个。终点在链路训练状态机和接收定界器中的最长路径分别从 88 级降至 70 级和 76 级。测量方法见[数据链路层](data-link.md#发送仲裁)，实际频率取决于工艺和布局布线。

`tb_codec_words` 用逐位模型检查每拍收发、加扰器状态、奇偶位和暂停。Gen1、Gen2 检查 TS1 后的首个数据拍、COM 在拍内的各种位置、不同长度的 SKP 和关闭扰码的情况。Gen3 以上遍历 8 个通道种子，Gen5 分别启用和关闭预编码。构造持续偏向 1 或 0 的训练符号，按每个符号更新参考计数，核对计数达到 ±511 后方向反转的结果。EIEOS 紧随数据块时将计数清零，紧随训练序列时保留计数。在第 11 号符号结束时，另构造正负 14、16、30、32 八个值，核对 15 和 31 两个门限。8、16、32 位接口共检查 64,960 拍。每种位宽出现 486 次单符号和 159 次双符号修正，参考计数分别触发 128 次上限和 204 次下限饱和。

### Gen1、Gen2 的加扰与解扰

按 §4.2.4.1 和 §4.2.6.3.5，每条活动通道单独记住连续两组 TS2 的关闭加扰请求。两组的链路号与通道号需符合本次分配，符号 6 要一致。全部通道都收到请求时，Gen1、Gen2 在进入 Configuration.Idle 后关闭加扰。Gen3 及以上始终使用加扰。进入 Idle 还需满足独立的连续 8 组 TS2 条件，按能力与速率检查 Retimer 标志，关闭加扰位的变化不打断这 8 组。

[训练序列验证](../formal/training.sv)在 Configuration.Complete 选择任意一组链路号、通道号和训练字段，逐组记录最近 8 次匹配以及最近 2 次请求。分别检查计数、关闭加扰条件、SKP 和 EIEOS 间隔、训练中断与清除，覆盖 8b/10b 有无 Retimer 检测和 128b/130b 三种情况。运行下方命令时将 `balance` 换成 `training`，再执行 `yosys-smtbmc -s bitwuzla -c -t 12 build/training.smt2` 查看可达场景。

接收端直接用 PIPE 上的 K 位和对应原始字节检测 COM、SKP、FTS 和 IDL，与数据解扰同时进行。历史窗口保留解扰结果，K 字符在两个位置的值一致。`tb_os_events` 还让线上有效载荷与 COM 同值，逐一检查不同字节位置的保留掩码和控制字符识别。

[逐位参考模型](../formal/legacy.sv)按线路发送顺序一次推进 1 位，核对 8、16、32 位接口的发送字、接收字、两端移位寄存器和跳过加扰的剩余符号数。首拍复位，后续可改变任意数据、K 位、Gen1 或 Gen2 选择、暂停、复位、电气空闲和加扰禁止信号。COM 重新装载全 1 初值，SKP 保留寄存器。对没有 COM、SKP、IDL 或 FTS 命令的任意一拍，验证模型可独立选择完整输入或置零的控制输入。基础检查和时序归纳均通过。下方命令中的 `balance` 换成 `legacy` 即可验证。

### Gen3 至 Gen5 的加扰与预编码

按 Base 5.0 §4.2.2.4–5，发送顺序从符号最低位开始。对加扰寄存器的 23 个输入位分别做标记，[独立参考模型](../formal/blocks.sv)逐位移位并跟踪每个标记经过的反馈抽头。根据这些标记计算 8、16、32 位接口每拍的加扰掩码和下一拍状态。参考表直接列出规范中的八个通道初值。用 [Yosys 脚本](../formal/blocks.ys)把常量查找表展开为逻辑，再执行首页的基础检查、时序归纳与覆盖命令。

- 首拍复位，后续允许暂停、重新复位和任意位置的新块头。限定 Gen3 至 Gen5、两种有效同步头以及电气空闲时无数据推进。逐拍检查 SKP 保持寄存器、EIEOS 标识后的第 16 个符号重装初值和其他块的状态推进。
- 发送和接收分别使用任意数据字。Gen5 开启预编码时，每个数据位按前一线上位核对，块起始的前一位置 1。对其他速率和关闭预编码的方向，核对各位只与扰码掩码异或。
- 非训练有序集的符号保持原值。TS1 和 TS2 在这里检查首字节及加扰状态，后续的平衡修正见下一节。该证明从通道编解码器获得块头和通道索引的位置开始，链路分配和跨通道对齐另由训练和对端用例检查。

在 16 位 PIPE 的 ×4 RP 上，独立对端将各通道分别延迟 0、1、2、3 拍。Gen3、Gen4、Gen5 分别完成 5、10、10 组变长 SKP，读回 640、1,280、1,280 字节。Gen5 只有 RP 发送方向开预编码。另用 Gen4 逐通道检查时间与电压裕量，并在引脚 3 注入控制字段校验错误。

```sh
python sim/peer.py --pipe --root-port --lanes 4 --width 16 --dynamic --all-rates --pclk-khz 125000 500000 1000000 1000000 --gen 3 --elastic --invert
python sim/peer.py --pipe --root-port --lanes 4 --width 16 --dynamic --all-rates --pclk-khz 125000 500000 1000000 1000000 --gen 4 --elastic
python sim/peer.py --pipe --root-port --lanes 4 --width 16 --dynamic --all-rates --pclk-khz 125000 500000 1000000 1000000 --gen 5 --elastic --precode tx --invert
python sim/peer.py --pipe --root-port --lanes 4 --width 16 --dynamic --all-rates --pclk-khz 125000 500000 1000000 1000000 --gen 4 --margin --invert
```

### 训练序列直流平衡的形式验证

按 §4.2.4.1，训练符号在加扰和预编码后计入直流平衡。控制器锁存发出的训练字，在下一拍计算累计值。32 位接口直接用第 8 至 11 号符号计完后的结果处理下一拍，8 和 16 位接口在处理第 12 号符号时先保存决定。每个位置都能在第 14、15 号符号发出前完成选择。

在 32 位发送端，符号 14 和 15 的选择只看正负和 ±15、±31 两个门限。从 v0.148.0 起，选择电路与逐符号饱和计数同时工作。若字内触及 ±511，整个字最多改变 32，饱和前后的符号及门限判断相同。若未触及上限或下限，两种计算的值相同。跨字保存的仍为逐符号饱和后的累计值。

[验证模块](../formal/balance.sv)按符号统计发送线上 1 和 0 的数量差，并在正负 511 处饱和。首拍复位，速率限于 Gen3 至 Gen5，块起点使用合法的两种同步头。数据、暂停、电气空闲、复位、种子和预编码选择可变。时序归纳已核对三种位宽的计数、训练状态、修正门限和实际发出的修正字节。它检查计数逻辑，线上序列编码另用逐位模型与独立对端核对。

```powershell
New-Item -ItemType Directory -Force build | Out-Null
yosys -s formal/balance.ys
$checker = Join-Path (Split-Path -Parent (Get-Command yosys-smtbmc).Source) 'yosys-smtbmc-script.py'
python -B $checker -s bitwuzla --noprogress -t 3 build/balance.smt2
python -B $checker -s bitwuzla --noprogress -i -t 3 build/balance.smt2
```

发送端以整个 PIPE 字计算预编码的前缀异或。旁路字节保留原值，不改变已预编码的前一位。直流平衡按已发送的位统计。一个字最多改变 32，远小于上下限之间的 1022。对字内各符号后的累计变化取最大、最小值，即可确定饱和时舍去的位数，保留随后回到范围内的变化。依据为 Base 5.0 §4.2.2.4–5、§4.2.4.1。

从 v0.302.0 起，发送端让预编码和数据奇偶校验共用整拍的加扰结果，再按字节选择需要旁路的符号。训练序列的首字节与直流修正字节保持原值。接收端直接从线上数据计算奇偶位。Gen5 启用预编码时，连续异或中的中间位各出现两次，整拍只需前一位与末位。在块起点，前一位取 1。

对照 v0.301.0，用 Yosys 对收发两种方向、8 / 16 / 32 位分别做二态等价检查。发送方向的 141 / 165 / 221 个比较点和接收方向的 107 / 123 / 155 个比较点全部通过。发送方向的前一位寄存器由时序归纳闭合。四态仿真中，消去成对异或可能改变未知值的传播。

在 Gen5 ×16、32 位 PIPE、32 个 Tag、128 B 最大载荷的 RP 上，同时启用 `L1_100MS_TIMEOUT` 与 `ASYNC_DETECT`，通用单元从 68,177 个减至 67,985 个，最长组合链从 64 步减至 61 步。单独对 32 位编解码器做 `techmap` 后，发送方向为 3,489 → 3,453 个原语，最长链同为 100 步。接收方向为 1,644 → 1,584 个原语，最长链从 43 步降至 40 步。具体工作频率还要结合工艺库和布线测量。

用 Yosys 的 `read_slang`、`proc`、`flatten`、`opt`、`memory -nomap`、`opt` 比较结构。以寄存器和存储器为界，每经过一个组合单元计一步。32 位 `pcie_lane_codec` 的发送和接收最长路径在 v0.61.0 分别降至 61、49 步，在 v0.73.0 分别为 48、31 步。训练状态机并行判断各通道的有序集、速率及请求，再按活动通道掩码汇总。Gen5 ×16、每通道 32 位、最大载荷 128 B 的 RP 整体由 v0.72.0 的 69,125 个中间单元、152 步变为 67,043 个中间单元、135 步。最高频率需结合目标工艺和布线评估。

v0.148.0 同口径下，32 位发送编码器从 456 个单元、38 步变为 461 个单元、27 步。Gen5 ×16、32 位、128 B、32 个 Tag 的 RP 整体最长路径仍为 71 步，位于接收定界器。用独立对端从 Gen1 直接升到 Gen5 ×8，打开通道反接、极性翻转、动态预设和双向预编码后，每方向 96 笔写入及 16 对 DMA 和 MSI 交错写入通过。最长确认间隔为 48 个符号时间，测试上限为 163。

```sh
python sim/peer.py --pipe --gen 5 --lanes 8 --direct full --reverse --dynamic --invert --precode both --traffic
```

下例以每通道 16 位逐代升至 Gen5。两端分别反转交错的通道极性，每次变速均握手，核对逐通道提示和均衡重试。每向连续传输 1,536 笔 128 B 写入，RP → EP 和 EP → RP 分别用 8,092 和 7,817 个 PCLK 周期。随后检查禁止自主变速、软件控制的降速与升速及远程唤醒。

```powershell
./sim/run.ps1 controller -Parameters @{N=16; G=5; W=16; REVERSE=1; RP_INVERT=43690; EP_INVERT=21845; SEQUENTIAL=1; CHECK_HINTS=1; ALL_RATES=1; RETRY_EQ=1; POWER=1; REMOTE_WAKE=1; MANAGE=4; WRITE_COUNT=1536}
```

### 解偏斜缓存的顺序与容量

在接收方，每条通道有 64 个符号位置。已收到完整一拍的所有活动通道同时读出，随后把每条通道这一拍有效的符号按顺序写入。每条通道直接保存空位数。每拍最多写入一个字。若所有活动通道都能读出，读操作会腾出至少一个字的位置，此时只检查队头是否对齐。若有通道还未备好，直接用上一拍登记的空位数判断溢出。空位计数器同时结算本拍的读写。

[形式模型](../formal/deskew.sv)为每条通道独立记录已占用的位置数与队首地址，按符号依次插入，检查占用数加 RTL 空位数始终为 64。复位时任取一个观察位置，位置有效时核对它保存的数据、K 标志、块起点和有序集边界。用物理通道号、协商宽度、起始通道及反接设置重新计算接收端输出的字节位置，另从输出的符号和 K 标志核对各列是否同时空闲。模型以受测存储器的队头标志判断多通道冲突，存储器本身由任意位置的内容断言检查。

首拍要求复位，活动通道组允许为空或任意位置的合法连续组。相邻拍可以改变通道组、反向设置及清除信号，各通道的有效符号掩码任取。×1、×2、×4、×8、×16 与每通道 8、16、32 位的 15 种组合均通过基础检查和时序归纳。×2 的 8、16、32 位接口分别在第 65、33、17 步内到达 6、7、7 个覆盖目标。公共场景有满队列同拍进出、队首回绕、溢出、反接交付、边界交付和标志冲突。16 和 32 位接口还要求一次写入从第 63 槽跨到第 0 槽。用 [Yosys 脚本](../formal/deskew.ys)首行的 `N` 和 `W` 选择通道数与位宽，命令见 [README](../README.md)。

从 v0.393.0 起，[解偏斜模块](../rtl/phy/pcie_deskew.sv)按每拍字节数把每条通道分成 1、2 或 4 个存储体。令每拍字节数为 B，符号槽号除以 B 的余数选择存储体，商选择行。有效字节按先后顺序写入连续槽位，最多 B 个，因此同拍每个存储体最多写一次。读位置始终按 B 对齐，所有存储体同时读相同行号。写指针跨过末行时，低序号存储体从首行开始写。每个存储体有一个同步写口和一个异步读口。

[功能台架](../sim/tb_deskew_banks.sv)用逐符号的线性队列核对 ×4 的 8 位、×8 的 16 位和 ×16 的 32 位配置。每种有效掩码都从每个存储体起写，另切换到非零起点的反接半宽链路。除写入、读出和剩余空间外，还检查控制边界上的块起点和 K 位、满队列同拍出入及清空与溢出的优先级。

使用 Yosys 0.70+360 的 Xilinx UltraScale 映射比较 v0.392.0 与 v0.393.0 的独立解偏斜模块，均配置 ×16、每通道 64 槽。LC 为工具估算值，RAM32M16 为映射出的分布式存储器原语。此处未做布局布线。

| 每通道位宽 | 原估算 LC | 新估算 LC | FDRE 数量变化 | RAM32M16 数量变化 |
| --- | ---: | ---: | ---: | ---: |
| 16 | 20,577 | 1,930 | 11,264 → 0 | 0 → 32 |
| 32 | 31,374 | 4,422 | 10,240 → 0 | 0 → 64 |

保留抽象存储器时，32 位模块由每通道一块四读四写存储器改为四块单读单写存储器。新增写入选择逻辑使模块通用单元从 1,025 个增至 2,097 个。在下节的 Gen5 ×16 RP、512 B、32 个 Tag、动态预置与 L1 长计时配置下，控制器合计 84,653 个通用单元，最长组合路径为 61 级。

独立 PIPE 对端连接 ×16 端点的物理通道 8 至 15，启用反接、极性翻转、动态预置和双向预编码。控制器经过两次检测，以 Gen5 ×8 工作。各通道错开 0 至 3 个数据拍，共处理 14 组变长 SKP，读回 1,792 字节，未收到 NAK。

```powershell
./sim/run.ps1 deskew_banks
python sim/peer.py --pipe --elastic --gen 5 --lanes 8 --port-lanes 16 --first-pin 8 --width 32 --reverse --invert --precode both --dynamic --dlf plain
foreach ($w in 16,32) {
    yosys -p "read_slang --top pcie_deskew -G LANES=16 -G PIPE_WIDTH=$w rtl/phy/pcie_lane_map.sv rtl/phy/pcie_deskew.sv; synth_xilinx -family xcu -top pcie_deskew -flatten -noiopad -noclkbuf; check -assert; stat"
}
```

v0.321.0 与 v0.320.0 的 [解偏斜模块](../rtl/phy/pcie_deskew.sv)在上述 15 种组合上共核对 80,557 个二态等价点，包括任意寄存器、存储内容下的当前输出与下一拍状态。按[下节](#控制器组合路径)的 Gen5 ×16 RP、512 B 配置，通用单元由 69,396 个降至 69,380 个，顶层最长路径由 57 级降至 55 级。

v0.169.0 的 Gen5 ×16、32 位 PIPE、128 B 载荷、32 个 Tag 的 RP 模型，Yosys 的通用逻辑单元数由 67,420 降至 67,379。后续两种角色的综合数据见[控制器组合路径](#控制器组合路径)。

`tb_deskew_full` 让快通道先存满 64 个符号，待最慢通道补齐后，所有通道同时读写 256 个符号，逐字节核对反接后的数据和 K 位。覆盖 ×2 的 8 位、×8 的 16 位、×16 的 32 位接口，以及溢出、块起点冲突、有序集边界冲突和恢复。每条通道每拍最多写入一个字宽，读出时必定腾出同样多的空间，因此队头的有效指示可独立于当拍写入数量。

在 Gen5 ×4、8 位 PIPE、反接并单向预编码的双端控制器上，写入时损坏 TLP 和连续四次确认，检查 NAK、重放计数回绕及 Recovery。另一次错置同步头中断跨拍 TLP。核对每笔写操作实际执行一次，并按原地址读回 128 B。独立对端在 Gen2 ×4 让各通道轮流中断 Idle 共 64 个符号时间，Gen5 ×8 在 SDS 前插入四个全零数据块，两次都等完整的公共空闲条件成立后才进入 L0。

### 控制器组合路径

v0.227.0 将通道起点的两位选择合并成一层四选一。接收端在保存有序集历史时处理 K 标志，在识别到完整 SKP 尾部时发出校验位置。接收定界器提前标记跨拍包头的末字节，仍按包头处理该位置。训练状态机提前选出均衡结束时的目标状态。环回退出并行比较当前 PIPE 字内的符号，Gen5 发送预编码则分别对每个有效前缀求异或。

| 角色 | v0.226.0 通用单元数 | v0.227.0 通用单元数 | 整体最长路径 | 接收定界器最长路径 | 训练状态机最长路径 |
| --- | ---: | ---: | ---: | ---: | ---: |
| EP | 65,938 | 64,901 | 61 → 56 | 61 → 55 | 61 → 56 |
| RP | 66,198 | 65,161 | 61 → 56 | 61 → 55 | 61 → 53 |

两次都选用 Gen5 ×16、32 位 PIPE、128 B 最大载荷、32 个 Tag，开启 L1 的 100 ms 计时。用 Yosys 执行 `read_slang`、`hierarchy -check`、`proc`、`flatten`、`opt`、`memory -nomap`、`opt`、`check -assert` 和 `stat`。表中每一级代表一个组合逻辑运算，路径以寄存器和存储器为界。实际时钟频率要由目标工艺下的时序分析确定。

[通道映射](../rtl/phy/pcie_lane_map.sv)和[接收定界器](../rtl/dl/pcie_rx_framer.sv)按五种通道数与三种位宽核对组合逻辑。[解偏斜证明](../formal/deskew.sv)检查队列顺序与边界，[预编码证明](../formal/blocks.sv)按线上前一位独立还原数据。[环回退出证明](../formal/loop_exit.sv)在 8、16、32 位接口上按字节独立计数，检查按有效拍推进的硬件及其退出时刻。

v0.320.0 将 [Gen1、Gen2 的逐字节解析](../rtl/phy/pcie_os_rx.sv)改成同时判断两个互斥条件和当前状态。每个字节要么补齐前一组 EIOS，要么以 COM 开始新序列，其余情况按当前状态继续。用两态选择位保留原先条件判断对未知值的处理。

对照 v0.319.0，将解析器的寄存器输出作为共同输入，用 Yosys 对各输出和下一拍状态做二态等价检查。8、16、32 位 PIPE 各通过 656、803、808 个比较点。32 位独立解析器的通用单元从 668 个降到 617 个，最长路径从 35 级降到 31 级，输出字节保留掩码的路径从 27 级降到 22 级。

Gen5 ×16 RP 选择 32 位 PIPE、512 B 最大载荷、32 个 Tag，启用动态预设和 L1 的 100 ms 计时。相同流程下顶层通用单元从 70,212 个降至 69,396 个。整机最长路径仍为 57 级，经过接收错误判定、解偏斜队列与训练状态机。

### 带有接收错误的训练序列

按 Base 5.0 §4.2.1.1.3、§4.2.4.8、表 4-20 及 PIPE 5.1 §8.15.2，PHY 可以交付原有字节，同时用 RxStatus 的 111 报告 8b/10b 码组错误（Disparity Error）。只有 `rx_valid` 和 `rx_data_valid` 同时有效的接收拍才参与处理。Gen1 还要排除电气空闲。每条通道各自记录正在收集的 16 字节有序集中是否出现错误，遇到暂停保持原值。某拍同时包含两组训练序列的字节时，PIPE 没有指出具体出错的字节，因而两组都排除。短 EIOS 的识别仍按其单独的容错规则处理。

修正前出现过两个相反的故障。Gen1 ×1 中，一组带错 TS1 加七组好 TS1 就能提前完成 Polling.Active。Gen3 双通道 16 位 PIPE 中，下一组首拍的错误又会抹掉前面第八组好 TS1。v0.199.0 让报错与解析器输出保持同一拍，保留已经收完的好序列。出错通道从下一组有效 TS1 重新计数，另一条通道保留原结果。

- [有序集功能测试](../sim/tb_os_events.sv)覆盖 Gen1、Gen2 全部起始位置和 16 个出错位置，含紧邻的 TS1 与 TS2，共新增 224 组。每个有效拍之间插入暂停。
- [双通道接收测试](../sim/tb_alignment.sv)在 Gen3、Gen4、Gen5 的第二条通道依次标记每个可能出错的接收拍，对 8、16、32 位接口共检查 84 个位置。首次错误紧跟第八组正确 TS1。
- [有界验证](../formal/ts_fault.sv)直接构造相邻的 TS1 和 TS2，按两组在字节流中占据的区间计算期望事件。覆盖五种代际、三种位宽、合法起始偏移、任意逐拍错误标志和最多一次停拍。检查 36 步，8 个覆盖点全部到达。范围限于这里的两组输入，完整建链见[独立对端](peer.md#polling-的连续训练序列)。

```powershell
./sim/run.ps1 os_events
foreach ($width in 8,16,32) {
    ./sim/run.ps1 alignment -Parameters @{W=$width}
}
```

### 长有序集与同拍后续数据

[接收解析器](../rtl/phy/pcie_os_rx.sv)在一组 16 个字符结束时，可能还要处理同一 PIPE 字中的后续数据。TS1 和 TS2 的最后一个标识必须与前面的标识一致。Gen2 的 EIEOS 由 COM、14 个 EIE 和最后一个数据字符组成。Base 5.0 表 4-12 注 1 建议接收端兼容部分旧发送端对最后一个字符的加扰。因此这里检查最后一位 K 标志为 0，允许该数据字节取任意值。

[形式模型](../formal/legacy_tail.sv)并行检查 8、16、32 位接口。每个接口接收一组指定格式的训练序列或 Gen2 EIEOS，起始位置任取，允许有效传输之间有任意长度的暂停。前后普通数据的原始值和解扰值相互独立。训练序列最后一个标识任意一位翻转时，检查恰好一次 `OS_BAD` 并清除同拍后续字符。完整序列须保留后续字符。模型将 PHY 错误、缩短和扩展指示固定为零。4 步基础检查和时序归纳通过，17 个覆盖目标最晚在第 18 步到达，其中包含末字节不同于 D10.2 的 EIEOS。

[四态功能台架](../sim/tb_legacy_tail.sv)在 16 位与 32 位接口遍历会留下后续字符的所有位置。180 组输入中有 20 组末字节确定，160 组末字节有一位为 X。每组都在结束前插入一个数据和 K 输入全为 X 的无效拍，核对输出事件、保留掩码和下一拍普通数据。

```powershell
./sim/run.ps1 legacy_tail
```

[形式验证命令](../README.md)使用 [Yosys 脚本](../formal/legacy_tail.ys)。

### Gen1 和 Gen2 的接收错误定位

依据 Base 5.0 §3.6.3.1、§4.2.1.2、表 4-20 和 PIPE 5.1 §8.15.1–2，接收状态和该拍传输的符号一起处理。各通道可能相差多拍。如果先向数据链路层报告错误，解偏斜队列中前一个完整包的 END 可能还在路上。相反，紧跟 STP 的错误也可能早于 STP 到达，漏发 NAK。

- 有效传输上的 `RxStatus=100` 按 PHY 用 EDB 替换解码失败字节的约定定位。若没有 EDB，按该物理通道的整个传输字处理。`111` 表示8b/10b 码组错误（Disparity Error），多字节接口只给出出错通道和时钟拍。实现对该通道本拍的符号做保守标记。若 PHY 也把 Disparity Error 编码成 100，接入时应确认 EDB 替换约定，特别是同拍还含原生 EDB 的情况。
- [物理接收端](../rtl/phy/pcie_phy_rx.sv)先记录物理通道的 Lane Error Status。完成解扰和有序集识别后，用内部保留的 K00 对错误符号作标记，一起进入解偏斜队列。这个标记只在控制器内部使用。若错误所在的 SKP 已被去除，仍报告 Receiver Error 并进入 Recovery，保留先前收到的数据。
- [接收定界器](../rtl/dl/pcie_rx_framer.sv)按字节顺序保留错误前结束的包，若中断 TLP 则安排 NAK。它遇到 K00 时保留帧错误，跳过已记录的物理通道位，避免软件写 1 清除后又被同一次事件置位。

[物理层与数据链路层联合场景](../sim/tb_rx_disparity.sv)检查有偏斜时的同拍 STP、END 后的 PAD、EDB 替换和领先通道的 SKP 错误。恢复后再发同序号写入，逐字节核对数据和线上 ACK/NAK。每组只向应用交付一份有效写。完整链路的握手、训练和寄存器检查见[独立对端](peer.md#写包边界和通道错误)。

```powershell
./sim/run.ps1 rx_disparity -Parameters @{N=4; G=2; W=8; SKEW=3; LANE=1; SAME=1}
./sim/run.ps1 rx_disparity -Parameters @{N=2; G=2; W=32; SKEW=1; LANE=1; AFTER=1; SAME=1; DECODE=1}
./sim/run.ps1 rx_disparity -Parameters @{N=4; G=2; W=8; SKEW=3; LANE=1; AFTER=1; IN_SKP=1}
```

### 坏有序集前后的写入

Gen1 和 Gen2 的各条通道可在不同拍看到同一段数据。若领先通道率先报告坏有序集，慢通道上更早发送的包尾可能仍在路上。依据 Base 5.0 §3.6.3.1，接收端按出错位置决定哪个包需要重发。

[解析器](../rtl/phy/pcie_os_rx.sv)保留故障前的数据，屏蔽本拍余下的字符。同拍识别第三个短事件时保留已登记的错误。新 COM 的时钟补偿指示也要保留前一候选的失败结果。16 字符长的训练序列或 Gen2 EIEOS 在前一个字就已开始，接收端用未加扰的末尾字符并行判断本拍是否可以接收后续数据。

[接收队列](../rtl/phy/pcie_phy_rx.sv)继续排出较早的数据。若坏通道的最后一个字没有填满，用内部 K00 补齐空位，让定界器按顺序处理 END 和错误。若其他通道已结束接收，先释放含有旧字符的最后一个字。已结束且队列为空的通道无法再提供配对字符，此时切断数据流。所有通道从下一次训练完成处重新对齐。

[联合台架](../sim/tb_rx_disparity.sv)构造 24 字节写入并在发送端检查反馈。下表的序号均为十六进制。

| `BAD_OS` | 注入位置 | 所见响应 |
| --- | --- | --- |
| 1 | END 后的 SKP 损坏，再发同序号写 | ACK 000、000、001，首笔只交付一次 |
| 2 | 写入缺最后一拍 | NAK FFF，重发后 ACK 000、001 |
| 3 | 写入中插入坏 SKP，继续送原校验码和包尾 | NAK FFF，重发后 ACK 000、001 |
| 4 | 恢复训练时好通道先识别 TS1，余下符号不足一个字 | 同上 |
| 5 | 第一拍末尾的 COM 后紧跟 SKP、COM、COM、SKP | 同上，并检查同拍留下 SKP 和错误 |
| 6 | 未完成的序列被带 `RxStatus=010` 的单个 COM 打断 | 同上，并检查错误在下一拍可见 |

`PHASE` 选择有序集在 PIPE 字中的位置，`ROW` 选择解偏斜队列里一拍余下的数据量。前三行在 Gen1 和 Gen2、×1 至 ×8、8 至 32 位中的 8 种配置各自遍历两种偏移，共 186 组。第一行观察到错误相对 END 从提前 3 拍到滞后 2 拍。另用 6 组同拍输入检查第三行的原始 END 确实与解析器发现故障同拍到达。第四行覆盖 8 组先后抵达的 TS1，第五和第六行分别覆盖 16 和 19 组，另对第六行增加 14 组逐拍检查。

```powershell
./sim/run.ps1 rx_disparity -Parameters @{G=2; N=2; W=32; LANE=1; SKEW=3; PHASE=2; ROW=2; BAD_OS=3}
./sim/run.ps1 rx_disparity -Parameters @{N=2; W=16; LANE=0; SKEW=1; ROW=1; BAD_OS=4}
./sim/run.ps1 rx_disparity -Parameters @{G=2; N=2; W=32; LANE=1; SKEW=2; PHASE=3; ROW=2; BAD_OS=5}
./sim/run.ps1 rx_disparity -Parameters @{G=2; N=4; W=16; LANE=3; SKEW=3; ROW=1; BAD_OS=6}
```

完整控制器与独立对端经过 Recovery 后再从内存读回两笔写入，操作见[对端说明](peer.md#坏-skp-与写入重放)。

### 被移除的字符发生接收错误

当 PIPE 把错误标在已被解析器移除的字符上，数据链路层仍需知道当前包在哪个位置中断。Gen1 和 Gen2 按以下顺序处理。

1. 在有效接收拍记录出错的物理通道。`RxStatus=100` 有 EDB 时取首个替换位置，仅保留它之前的数据。`111` 或未定位的 `100` 影响整拍。Gen1 已越过 EIOS 的无效尾部仍按原有规则忽略。
2. 若故障前只剩完整的队列字，立即发起恢复，等之前的数据全部交付后再通知链路层切断。若还剩部分字，用 K00 补齐，交给定界器逐字符处理。首个错误落在正常数据上的情况仍由原位置的 K00 标记。
3. 若另一条通道已收到 EIOS 或 TS1，同样补齐它最后一个字里的空位。所有活动通道同拍确认 TS1 时，[PHY](../rtl/phy/pcie_phy.sv)根据已登记的待处理状态保持接收，直到最后一个字送出。此前已完成的写入保留，仍未结束的写入触发 NAK。

[联合场景](../sim/tb_rx_disparity.sv)用 `BAD_OS=1/2/3` 选择完整、截短和保留原包尾的写入，再用 `CODE_AT` 指定 PIPE 报错位置。0 表示在移除的 SKP 上报告码差错，附加 `CLOSE=1` 改为 EIOS。正值表示用 K.EDB 替换 TS2 的指定字符。接收端必须在注入拍记录该通道。

220 组组合覆盖 60 组 SKP、40 组 EIOS 和 120 组 TS2 字符替换。另有 12 组让 EIOS 前的完整包尾停在未满的队列字里。训练交接使用 `BAD_OS=4`，以 `AFTER=1` 选择已有 END 的包。24 组先后到达和 32 组同拍到达的 TS1 均核对了每个填充位置的 K00、线上 ACK 或 NAK、重复包处理及下一笔写入。

```powershell
./sim/run.ps1 rx_disparity -Parameters @{G=2; N=2; W=32; LANE=1; SKEW=2; ROW=2; BAD_OS=3; CODE_AT=0}
./sim/run.ps1 rx_disparity -Parameters @{G=1; N=2; W=32; SKEW=1; ROW=1; BAD_OS=1; CODE_AT=0; CLOSE=1}
./sim/run.ps1 rx_disparity -Parameters @{G=2; N=2; W=32; LANE=1; SKEW=2; PHASE=2; ROW=1; BAD_OS=3; CODE_AT=15}
./sim/run.ps1 rx_disparity -Parameters @{G=2; N=2; W=32; LANE=1; SKEW=0; ROW=2; BAD_OS=4; AFTER=1}
```

### 初次建链时的完整训练序列

Base 5.0 §4.2.6.2.1、§4.2.6.2.3 和 §4.2.6.3.5 对起算时刻有不同要求。

- Polling.Active 正常转移从进入状态起计满 1024 组 TS1。24 ms 超时后只有部分通道满足接收条件时，另查收到第一组 TS1 或 TS2 后是否发满 1024 组 TS1。
- Polling.Configuration 和 Configuration.Complete 从首组 TS2 之后至少发完 16 组 TS2。EP 在 Lanenum.Accept 已收到合格 TS2 时，进入 Complete 后发送的首组也可以计入。

[训练状态机](../rtl/phy/pcie_ltssm.sv)从发送器取得每组首个有效字的位置，在首拍采样接收资格，在末拍计数。这也用于[恢复训练](#恢复训练时只计完整的-ts2)。PIPE 节流时，前一组的尾拍和下一组首拍之间可能还有空拍。若对端在空拍中送完第一组，紧接的整组也应计入。

[双通道场景](../sim/tb_training_response.sv)在 Gen1、32 位 PIPE 上以 COM 和最后一个标识字核对每组，另数 SKP。62.5 MHz 下，RP 在两个 TS2 阶段原先都可能只发 15 个完整组。修订后 RP 和 EP 均发满 16 组再继续。EP 从前一状态继承接收资格时，16 组共占用 64 个传输字。

| PCLK | 24 ms 门限附近的接收相位 | 1023 个完整 TS1 | 1024 个完整 TS1 |
| --- | --- | --- | --- |
| 62.5 MHz | 发送一组 TS1 的中间 | Detect.Quiet | Polling.Configuration |
| 250 MHz | 前组尾拍与下组首拍之间的第二个空拍 | Detect.Quiet | Polling.Configuration |

四种情况都经过 13 个 SKP。定时器按[时钟偏差](#时钟偏差与训练计时)留出余量。下例选用 250 MHz，每四个 PCLK 传一个字。参数 `+mode=0` 和 `+mode=1` 分别检查两个 TS2 阶段，默认选第一个。

```powershell
./sim/run.ps1 training_response -Parameters @{GAP=1} -CompileOnly
vvp build/tb_training_response.vvp +mode=2
vvp build/tb_training_response.vvp +mode=3
```

### 重新配置时的首个 TS2 与 EIEOS

按 Base 5.0 §4.2.4.3，Gen3 至 Gen5 在 Configuration.Complete 内第一次收到有效 TS2 时，重新计算 EIEOS 的发送间隔。EP 从 Lanenum.Accept 带来的接收记录仍用于判断训练进度。接收译码器在采样后一个 PCLK 才上报结果，所以还需记住采样时所处的状态，排除恰好在前一状态末拍收到的 TS2。

[双通道 EP 场景](../sim/tb_eieos_phase.sv)先进入目标速率的 L0，再触发重新编号。通道 0 先收到四组受损序列，通道 1 更晚才合格。测试台在发送第 5 组时记录本状态中首个有效 TS2，按实际发送的块头核对 EIEOS 间隔。原先再发 27 组就插入 EIEOS，修订后为 32 组。期间插入的一个 SKP 和各个空拍均不算作 TS2。

| 速率与每通道位宽 | 观察窗口内的空拍 | EIEOS 数量 | 结果 |
| --- | ---: | ---: | --- |
| Gen3、8 位 | 874 | 1 | 回到 Gen3 L0 |
| Gen4、32 位 | 3 | 1 | 回到 Gen4 L0 |
| Gen5、32 位 | 4 | 2 | 两组连续，回到 Gen5 L0 |

```powershell
./sim/run.ps1 eieos_phase -Parameters @{G=3; W=8; CROSS_SKIP=1}
./sim/run.ps1 eieos_phase -Parameters @{G=4; W=32; CROSS_SKIP=1}
./sim/run.ps1 eieos_phase -Parameters @{G=5; W=32; CROSS_SKIP=1}
```

### 恢复时的首个 TS2 与 EIEOS

依据 Base 5.0 §4.2.4.3 和 §4.2.6.4.4，Gen2 至 Gen5 在 Recovery.RcvrCfg 第一次收到 TS2 时清零 EIEOS 间隔计数。以前若对端首个 TS2 和本端第 32 个训练序列一起结束，发送端会在下一拍多插入一组 EIEOS。现在由已解码的 TS2 直接重置计数，并保留接收采样时的状态，阻止前一状态的 TS2 触发清零。连续匹配和速率协商仍由原来的判据处理。

[双通道功能测试](../sim/tb_rcfg_interval.sv)连接 PIPE 控制、训练状态机和实际发送逻辑。对端在接收译码接口送入训练序列。`EARLY=0` 表示两端同拍结束，`EARLY=1` 表示对端早一个 PCLK 结束。后一种情况下，译码事件恰好落在本端末拍。这里约定清零优先，只累计接收后新开始的完整训练序列。Gen2 的 32 位 PIPE 以 250 MHz 运行，每两个时钟发送一拍，测试台在末拍前的空拍送入提前事件。

两个角色、四个速率、三种位宽和两种相位共 48 种组合在开发过程中均已回到 L0。Gen2 检查 COM、K 位、EIE 和实际 TS2 标识，变速前最后 32 组 TS2 必须连续。Gen3 和 Gen4 每满 32 组且仍需训练时插入一个 EIEOS，Gen5 插入两个。提前一拍时高速端发出 128 组 TS2 后直接转 EIOS。同拍结束的 Gen3 EP、32 位场景发出 129 组 TS2 和 4 个 EIEOS。

```powershell
./sim/run.ps1 rcfg_interval -Parameters @{G=2; ROOT=1; W=32; EARLY=1}
./sim/run.ps1 rcfg_interval -Parameters @{G=3; ROOT=0; W=32; EARLY=0}
./sim/run.ps1 rcfg_interval -Parameters @{G=5; ROOT=1; W=8; EARLY=1}
```

### 有序集识别与训练

v0.179.0 把逐字节扫描和块编码的选择放到整拍扫描之后。两种解码都从同一份寄存状态开始，Gen3 以上只保留块解码结果。没有增加流水拍。对 8、16 和 32 位版本分别使用 Yosys 比较整模块的时序逻辑，374、519、521 个比较点均通过。单通道 32 位识别器的通用单元由 680 降至 650，最长组合路径由 38 级缩至 34 级。

结合 v0.176.0 的速率选择与 v0.178.0 的接收定界器，在 32 位、Gen5 ×16、最大载荷 128 B、32 个 Tag 的主机端口上，通用单元从 v0.174.0 的 67,562 降至 66,937。进入训练状态机的最长路径从 64 级降至 61 级，整个控制器的最长路径仍为 64 级。使用相同的 Yosys 展平、保留存储器和通用逻辑计数设置。

独立对端在 Gen1 ×2 的 8 位接口和 Gen3 ×8 的 32 位接口分别连续发送双向各 96 笔写入，最长确认等待为 26 和 48 个符号时间。Gen2 ×4 主机端口在 32 位 PIPE、Gen1 和 Gen2 均为 250 MHz、每次切速都握手的条件下，核对 5 组变长补偿序列和 640 B 写入读回。Gen5 ×16 主机端口使用 16 位 PIPE、双向预编码与动态均衡。前一包的 ACK 分别在 4 KiB 长完成包结束前 248、131 个符号时间到达，两轮都在长包末尾后 27,423 个符号时间观察到同一长包的重传。

```sh
python sim/peer.py --pipe --gen 5 --lanes 16 --width 16 --root-port --all-rates --pclk-khz 250000 500000 1000000 1000000 --precode both --direct full --dynamic --invert --timing overlap
```

`tb_os_events` 在 8、16、32 位 PIPE 下分别检查 229、401、745 组输入，共 1,375 组。Gen1 和 Gen2 覆盖每个字节位置、暂停、反相 TS1、FTS、连续缩短的 SKP 和 EIOS。若一拍收到两个有序集的结束符，`os_kind` 与 `os_tail` 按线上顺序同时给出两次指示。覆盖同拍收到两个缩短的 SKP，以及多组缩短的 SKP 之间夹有 FTS 或训练后连续收到两个 COM 的情况。状态机在同一拍检查两处事件，尾随的 EIOS 会中断连续训练计数。

按 §4.2.4.3，Gen1 与 Gen2 的 EIOS 只要收到 COM 及其后三个 IDL 中的两个就有效。若其中一个被解成另一个 COM，保留原候选，直到剩余符号能够区分它和新序列。若首个 IDL 被解成 SKP，随后两个 IDL 仍可确认电气空闲。新增场景逐个改变损坏位置和 PIPE 内的字节偏移，替换符号取 COM、SKP、FTS、STP，交替插入停拍。每次损坏后直接发下一组 EIOS，或先发一组最短的 SKP。

[有界检查](../formal/idle_entry.sv)对 8、16、32 位接口改变起始位置、停拍、错误标志及一个 IDL 的字节值和 K 位。前两个 IDL 均有效时，收到第 3 个字符便可识别，其他单字符损坏需要 4 个字符。Gen1 在第一组以后接收四个任意字符，Gen2 接收另一组独立损坏的 EIOS。中间可插入短 SKP。在 17 拍范围内检查数据掩码、四字符错误边界和事件次序，要求 Gen1 只报告第一组，Gen2 收齐后报告两组。三种位宽分别覆盖连续 COM 后跨拍的第 4 个字符、Gen1 尾部的相似序列和 Gen2 连续两组受损 EIOS。9 个覆盖点最晚在第 12 步到达。

32 位接收器使用已寄存的符号计数对齐跨拍的 16 字节训练序列，同时判断短序列。按相同 Yosys 流程，v0.125.0 到 v0.126.0 的通用单元从 578 个增至 680 个，最长组合路径从 45 级降到 38 级。

Gen1、Gen2 的 8b/10b 接收端以 COM 后三个 IDL 中至少两个带有效 K 标记为 EIOS 的判据。每种起始位置都测试了 K 标记的 8 种组合。线上 COM 后允许 1 至 5 个 SKP，接收 PHY 还可按[逐通道补偿](#gen1-和-gen2-的逐通道-skp-补偿)增减一个。接收端在超长序列中保持错误判定，遇到同值的数据字节时结束序列并保留该字节。测试用 40 字节越过原 5 位计数器的回绕点。参考 Base 5.0 §4.2.4、§4.2.7。

按 v0.73.0 相同的通用综合方法，v0.74.0 将 32 位 `pcie_os_rx` 的中间单元从 627 个减至 577 个，最长组合路径从 72 步减至 45 步。相同的 Gen5 ×16 RP 顶层使用 66,243 个中间单元，最长组合路径为 133 步。

`tb_recovery` 的 `TAIL=1` 让第一个 TS2 和 EIOS 同拍到达 Recovery.RcvrCfg。状态机在训练计数更新前先检查这一拍的 TS2，保留 Gen2。随后模拟还没收到 TS2 就进入电气空闲，检查降到 Gen1 前连续发送的两个 EIOS。`POWER=1` 另检查在 SKP 后同拍到达的 EIOS 能触发 L2/L3 Ready。

Gen3 至 Gen5 按 Base 5.0 §4.2.7 检查 8、12、16、20、24 字节的 SKP，另测损坏、缺少尾部和紧接数据块的情形。Gen4、Gen5 还检查 Control SKP 的裕量字段、CRC 和奇偶位。上述场景可运行 `./sim/run.ps1 os_events`。

`tb_link` 使用两份独立实例分别作为根端口和设备，物理模型给奇数通道增加一拍延迟，给各通道的 PhyStatus 安排不同的返回时间。每种配置都校验升速后的两个方向各 96 拍数据，并在降回 Gen1 后再次双向传输。测试时钟采用周期抽象，状态机根据协商的 PCLK 编码换算时间。

| 通道 | 每通道位宽 | 目标速率 | 反向接线 | 仿真 |
| --- | ---: | --- | --- | --- |
| ×1 | 32 | Gen5 | 否 | 通过 |
| ×1 | 32 | Gen5 | 否 | 双方选择跳过中间速率的均衡，Gen1 直接切换到 Gen5，完成均衡、预编码、传输与降速 |
| ×2 | 16 | Gen2 | 是 | 通过 |
| ×2 | 8 | Gen5 | 是 | 通过，时钟下限 500 MHz，含切频握手 |
| ×4 | 32 | Gen3 | 是 | 通过 |
| ×8 | 32 | Gen4 | 否 | 通过 |
| ×16 | 32 | Gen5 | 是 | 通过 |

`tb_detect` 在 62.5 MHz 等效周期下覆盖全无接收端、两次检测结果变化、两次稳定为 ×2 三种情况，检查了 12 ms 等待。 `tb_equalizer` 检查了接收质量低、对端拒绝、非法系数、更新预设和保留合法系数。

×2 Gen5 和 ×1 直接升至 Gen5 的场景验证了时钟切换握手。其余组合在 v0.3.0 验证，采用抽象时钟。该层测试使用数字通道模型与同源 RTL。互操作、真实信号质量、时序收敛和 PCI-SIG 一致性测试仍待验证。

## 电气测试模式的逻辑侧

按 Base 5.0 §4.2.6.2、§4.2.7–12 和 PIPE 5.1 §8.18 实现 Polling.Compliance。支持 Link Control 2 强制选择、接收 TS1 指令和被动测试负载顺序。控制器在 8b/10b 速率使用逐通道的 `tx_compliance` 让 PHY 将对应有效拍首字节的运行差异设为负。高代际的 Data Block 经正常通道加扰，标记块和抖动模式走 Ordered Set 路径。时钟采用公共参考时钟，修改型码流采用非 SRIS 周期。

`tb_pattern` 检查了通道轮转、符号类型、误码锁定和饱和、双 SKP、预设标记以及一轮完整的 Gen5 修改型码流。`tb_compliance` 逐项核对表 4-21 的 54 个设置及回绕，检查 Gen2 与 Gen5 软件进入、8 组 EIOS 和恢复到 Gen1。Gen3 和 Gen4 上行端场景把修改型码流送回接收器，检查锁定和误码计数，再用收到的 EIOS 触发退出。

`tb_compliance` 还检查了保存对端速率通告的过程。对端只在第 7 号通道发出请求，在控制器进入测试状态前撤回 TS1。遍历 32 种速率位图，检查控制器选用与本端共同支持的最高速率。在额外的四态仿真中，逐位尝试 0、1、X 和 Z 共 1,024 种组合，保留原先只采纳明确置位的速率这一仿真行为。线路上的有效通告由协议限定。

在 Gen5 ×16 的 RP 训练状态机中，改为依次检查更高速率并覆盖选择结果，Yosys 展开的优先选择路径由 11 级降为 4 级，模块最长组合路径由 71 级降为 64 级，通用逻辑单元从 4,777 降为 4,479。

### Gen2 发射去加重的读回

按 Base 5.0 §4.2.6.2.2、§7.5.3.19 表 7-34 和 §7.5.3.20 表 7-35，链路在 5 GT/s 运行时，Link Status 2 的位 0 应反映当前发射去加重。控制器把这个状态放在 `090h[16]`。0 表示 −6 dB，1 表示 −3.5 dB。

普通训练保存协商值。进入 Polling.Compliance 或 Loopback 时，均衡器可能另选发射值。状态位跟随[均衡器实际送给 PIPE 的设置](../rtl/phy/pcie_phy.sv)，多通道以最低编号的有效物理引脚为准，与传统环回的参考通道选择一致。下一次测试用的设置可提前写入 `090h[15:12]`。当前码型保持原档位直至退出。

[控制器台架](../sim/tb_peer.sv)在 RP 写入 `0012h`、`1012h`，每轮等到 Gen2 有效发射，写下一档预设并保持 32 拍，核对控制字段、状态和每条已连接通道的 [PIPE 消息总线寄存器](../sim/pipe_sideband.sv)，再清除进入位，等到 Gen1 恢复发送 TS1。原实现首轮读到 `00010052h`，修正后位 16 为 0。两种接线均通过，一种为 ×8 全接、Gen1 和 Gen2 同为 250 MHz 并逐次握手，另一种只接 ×8 的 6、7 号引脚，经过两轮检测和完整等待。

```sh
verilator --binary --timing -Wno-fatal --replication-limit 131072 --top-module tb_peer \
  --Mdir build/deemphasis -GPIPE=1 -GROOT_PORT=1 -GPAYLOAD=128 -GLANES=2 -GPINS=8 -GFIRST_PIN=6 \
  -f rtl/files.f sim/pipe_sideband.sv sim/tb_peer.sv
build/deemphasis/Vtb_peer +gen=2 +deemphasis
```

### Gen2 同速重训时改变去加重

[双端 PHY 台架](../sim/tb_link.sv)让 RP 最高支持 Gen3，EP 最高支持 Gen2。先在 Gen2 以 −3.5 dB 互发数据。RP 将目标调到 Gen3 并发起重训，双方最高共同速率仍是 Gen2。第二次 RP 选择 −6 dB，EP 两次的本地默认值都与 RP 相反。依据为 Base 5.0 §4.2.6.4.3–4、§4.2.6.5 和 §7.5.3.20。

台架从每条 PIPE 的数据、K 位和有效拍识别完整 TS2。RP 的符号 4 位 7 和位 6 从二进制 11 变为 10。第二次协商期间，每端从收到首个对端 TS2 起都发出 32 组完整 TS2，随后逐通道发出两组连续的 EIOS。RP 和 EP 分别在双方共同空闲 832 ns 和 836 ns 后恢复发送。在这次重训中，PIPE 速率、250 MHz 的 PCLK 和链路宽度均保持不变，带宽变化指示保持为零。

第二次协商还检查各引脚的 402h 至 404h 写入、末次提交和应答，要求从写应答到恢复发送至少经过 128 ns。两次进入 L0 时都核对 PHY 送往 `090h[16]` 的状态和对端模型保存的值，再各交换 96 拍双向数据。完整配置空间读回由[控制器场景](#gen2-发射去加重的读回)覆盖。

下列两种接线分别在固定 250 MHz 下直接连接单通道，以及在四通道反接下从 Gen1 的 62.5 MHz 切换至 Gen2 的 250 MHz。

```powershell
./sim/run.ps1 link -Parameters @{GEN2_LEVEL=1; N=1; W=32; MAX_GEN=3; PEER_GEN=2; FLOOR=250000}
./sim/run.ps1 link -Parameters @{GEN2_LEVEL=1; N=4; W=32; MAX_GEN=3; PEER_GEN=2; FLOOR=62500; PCLK_GEN2_KHZ=250000; REVERSE=1}
```

### 修改型码型的锁定和暂停

在 Gen1 和 Gen2 下，每条通道独立查找连续四个符号。若 `RxValid` 撤低，旧的半段序列随符号锁定一起失效。若只有 `RxDataValid` 撤低，接收器保留这半段。两种情况都保留已获得的码型锁定指示和累计错误数。

[双通道场景](../sim/tb_pattern_gap.sv)将相同的四个符号分两段送入两条通道。通道 0 在中间掉锁，通道 1 只暂停。再注入一次错误，从实际发送的两份 ERR 符号读回通道 0 为 `00h`，通道 1 为 `81h`。随后两条通道都收到完整码型，再掉锁和注入一次错误，分别读回 `81h` 和 `82h`。两个速率的 8、16、32 位接口均覆盖。

```powershell
./sim/run.ps1 pattern_gap -Parameters @{G=1; W=8}
```

### 对端和软件同时要求进入测试模式

Base 5.0 §4.2.6.2.2 分别规定测试参数选择和退出条件。收到对端连续八组带 Compliance Receive 的 TS1，且进入测试时软件也置位 Enter Compliance，按对端通告选择速率和码型，仍接受软件清位或 EP 收到的 EIOS 作为退出条件。

[重合请求场景](../sim/tb_compliance_overlap.sv)将训练序列观察器、链路训练状态机和测试模式控制器相连。RP 以 Gen1 运行，软件清位退出。EP 按对端通告切到 Gen2，在收到 EIOS 后退出。两端均发出八组 EIOS，分别保持 1,200,016 ns、1,200,024 ns 电气空闲，再以 Gen1 回到 Polling.Active。

```powershell
./sim/run.ps1 compliance_overlap
./sim/run.ps1 compliance_overlap -Parameters @{ROOT=0}
```

## 环回从端

按 Base 5.0 §4.2.6.10 与 PIPE 5.1 §8.16，`tx_detect_rx` 在 P1 表示接收检测，在 P0 发送活动期间表示 PHY 内部环回。PHY 在环回中保持极性处理与时钟补偿，并继续向 MAC 输出接收符号。MAC 观察接收序列，向 PHY 发出结束环回和进入电气空闲的命令。Gen1 采用规范允许的单组 EIOS 退出，其余代际检测连续四组，128b/130b 检查前三组完整内容和第四组前四个符号。

Gen1、Gen2 按每个可能的字节起点检查 COM 和紧随的三个符号，三个中至少有两个必须是带 K 标志的 IDL。Gen2 在当前组及前移 4、8、12 个符号的组都满足时退出。这样，前一个错误候选里的 COM 仍能成为新序列的起点。

按 §4.2.6.10.2 和 PIPE 5.1 的接收有效信号定义，失去符号锁定与正常空拍分开处理。[掉锁场景](../sim/tb_loop_lock.sv)用 Gen2 ×1 先接收三组 EIOS，令 `RxValid` 撤下一拍，恢复后重新接收四组。只在第四组的最后一拍发出退出请求。每个有效拍后都插入一个 `RxDataValid=0` 的空拍，仍然能跨空拍累计。8、16、32 位 PIPE 均通过。

```powershell
./sim/run.ps1 loop_lock -Parameters @{W=8}
./sim/run.ps1 loop_lock -Parameters @{W=16}
./sim/run.ps1 loop_lock -Parameters @{W=32}
```

[环回退出形式验证](../formal/loop_exit.sv)保存最近 15 个符号的 COM 和 IDL 标志，与当前输入拼接。从原始窗口重新计算每组有效性，逐拍核对三种位宽下的退出请求。允许任意字节、K 位、暂停和中断。运行 `./sim/run.ps1 loopback -Parameters @{G=2; FAST=1}` 可重现四组退出序列前紧邻一个多余 COM 的场景，检查完整 PHY 的环回退出及 2 ms 电气空闲。

### 增强环回清除本速率的均衡结果

按 Base 5.0 §4.2.6.4.2、§4.2.6.10，进入增强环回均衡时，当前速率的完成位和三个阶段的成功位一起清零。环回过程只调整受测通道，经过各阶段时这四位保持为零。其余速率的结果不受影响。`eq_done` 另行记录可复用的训练系数，软件读到的结果来自 `eq_status`。

[单通道 RP 场景](../sim/tb_recovery_entry.sv)先以 Gen2 建链，再由软件把目标速率改为 Gen5，依次完成 Gen3、Gen4、Gen5 均衡。随后在未经过 Detect 的条件下重新配置链路，由对端请求增强环回。进入阶段 1 前三组结果合计为 `FFFh`，此后逐拍核对至 Loopback.Active，结果保持 `0FFh`。

```powershell
./sim/run.ps1 recovery_entry -Parameters @{ROOT=1; RESTORE=5; HISTORY=5; RETURN_GEN=5; SOFTWARE=1}
```

### 进入环回时等待换钟

Base 5.0 §4.2.6.10.1 规定环回从端在发完 EIOSQ 后保持 2 ms 电气空闲，在这段时间内切到目标速率。按 §4.2.5 的默认计时容差，允许的区间为 2 至 3 ms。

最后一组 EIOSQ 结束后，首个有效空闲采样最多还需 16 ns。控制器为它预留一格。外部时钟可能已经加快，确认信号还在路上。仅在环回进入的 `LB_CHANGE` 状态且 `clock_request` 有效时，训练计时器按新旧 PCLK 中较短的周期累计。收到确认后按新周期继续，保留不足一格的时间。

[环回从端场景](../sim/tb_loopback.sv)切换实际仿真时钟，用两个有效 PIPE 采样边沿测量从空闲到重新发送的间隔，并核对首个 EIEOS。以下四组在加入时钟余量前均从 Gen1、32 位、62.5 MHz 开始。新版本把 2 ms 最短等待设为标称 2.032 ms。

| 目标 | 换钟后等待的上升沿数 | 数字空闲时长 |
| --- | ---: | ---: |
| Gen3，250 MHz | 4 | 2,000,014 ns |
| Gen3，250 MHz | 10 | 2,000,014 ns |
| Gen4，500 MHz | 7 | 2,000,011 ns |
| Gen5，1 GHz | 12 | 2,000,009.5 ns |

Gen3 两个场景修正前分别只有 1,999,938 和 1,999,866 ns。若外部仍以较慢的旧钟运行或停钟，实际等待会变长。集成时须把时钟切换、PHY 响应和串行输出延迟一并计入 3 ms 上限。

```powershell
./sim/run.ps1 loopback -Parameters @{G=3; ENTRY_KHZ=62500; CLK_ACK_DELAY=10}
./sim/run.ps1 loopback -Parameters @{G=5; ENTRY_KHZ=62500; CLK_ACK_DELAY=12}
```

开启 `ENTRY_KHZ` 和 `EXIT_GAP` 可以在同一次环回中切换 PCLK 并在块头补偿空拍退出。Gen4 ×2 RP 的通道 1 从 62.5 MHz 切换到 500 MHz，确认延迟 17 拍，进入环回时的发送空闲实测 2.032011 ms。退出时保持到首个有效空闲采样，之后又等了 1,016,007 拍（2.032014 ms）才回到 Detect。Gen5 ×1 EP 从 250 MHz 切换到 1 GHz，确认延迟 23 拍。首个恢复发送拍还核对实际 PCLK 半周期。进入和退出分别等待 2.0320035 ms 和 2,032,015 拍（2.032015 ms）。

```powershell
./sim/run.ps1 loopback -Parameters @{G=4; N=2; ROOT=1; TEST_LANE=1; CLK_ACK_DELAY=17; ENTRY_KHZ=62500; EXIT_GAP=1}
./sim/run.ps1 loopback -Parameters @{G=5; N=1; ROOT=0; CLK_ACK_DELAY=23; ENTRY_KHZ=250000; EXIT_GAP=1}
```

### 在发送空拍中退出环回

进入 Loopback.Exit 后，若 `TxDataValid` 为低，受测通道保持环回。首个有效拍同时释放 `TxDetectRx/Loopback` 并让所有通道的 `TxElecIdle` 置位。从进入状态到 PHY 采到命令，Gen1 至 Gen5 的最大等待依次为 16、8、8、4、2 ns，包含高代际的块头补偿。计时器多留一格 16 ns，使 PIPE 采到空闲命令至 Detect.Quiet 的标称间隔落在 2.032 ms 到 2.032 ms 加 16 ns 之间。依据为 Base 5.0 §4.2.5、§4.2.6.10.3 和 PIPE 5.1 §8.16、§8.19、§8.22。

加入时钟余量前，32 位 PIPE、250 MHz 下，Gen1 在三个空拍后转入空闲，从首个有效空闲拍到 Detect.Quiet 共 500,001 拍，即 2,000,004 ns。Gen3 在块头补偿空拍退出，共 500,003 拍，即 2,000,012 ns。×2 RP 另在物理通道 1 检查退出区间，发送预设也从受测通道读取。外接 PHY 在串行侧发出 EIOS、进入电气空闲的实际延迟需按其数据手册和测量结果核对。

```powershell
./sim/run.ps1 loopback -Parameters @{G=1; EXIT_GAP=1}
./sim/run.ps1 loopback -Parameters @{G=3; EXIT_GAP=1}
./sim/run.ps1 loopback -Parameters @{G=3; N=2; TEST_LANE=1; ROOT=1; EXIT_GAP=1}
```

`tb_loopback` 覆盖 Gen1、Gen2 快速进入、Gen3 预设调整、Gen5 两种端口方向的均衡和 2 ms 退出计时。Gen5 ×2 场景还检查非受测通道的 EIEOS、块同步头和修改型数据。测试对象为 MAC 的 PIPE 控制与接收判断。线上实际回送的比特完整性由外接 Original PIPE PHY 验证。

当其他通道仍在正常训练时，按 §4.2.6.3.1 和 §4.2.6.10.1，选作测试通道的那条物理通道须连续收到两组请求。每组均为 TS1，Loopback 置位，增强控制字段为 01b，且支持 32 GT/s。控制器按通道保留前一组的指示。普通环回请求后跟单组增强请求时继续等待。

以下两个场景交替发送普通和增强请求，再连发增强请求。检查均衡、受测通道的 PIPE 环回、其余通道的修改型码型和最终退出。第二个场景选中物理通道 3，通道号与扰码种子均使用默认物理编号。

```powershell
./sim/run.ps1 loopback -Parameters @{G=5; N=2; EQ=1; MIXED=1; NOISE=1}
./sim/run.ps1 loopback -Parameters @{G=5; N=4; TEST_LANE=3; ROOT=1; EQ=1; MIXED=1; NOISE=1}
```

按 §4.2.6.10.1，在 Loopback.Entry，接收器忽略 Link 和 Lane 编号及其 PAD 标志。符号 6 至 9、序列类型和控制位仍按环回状态检查。测试在相邻 TS1 中切换编号，保持受测物理通道的扰码种子。Gen3 ×1 和 Gen5 ×4 的 EP 分别在物理通道 0 和 2 上完成环回。Gen5 ×2 RP 在通道 1 上交替接收数值和双 PAD。三个场景各收到两组 TS1 后进入 Loopback.Active，随后完成 EIOS 识别和退出计时。

```powershell
./sim/run.ps1 loopback -Parameters @{G=3; N=1}
./sim/run.ps1 loopback -Parameters @{G=5; N=4; TEST_LANE=2; EQ=1; MIXED=1; NOISE=1}
./sim/run.ps1 loopback -Parameters @{G=5; N=2; TEST_LANE=1; ROOT=1; EQ=1; MIXED=1}
```

对 Gen3 至 Gen5，参考模型逐字节计数，每 16 个符号核对一次有序集同步头。前三组均完整、第四组头和前四个符号正确时，第 52 个有效符号使监测器发出退出请求。暂停保持进度，掉锁时上层撤销使能，清掉历史。三种位宽都检查各代际正常退出、临界拍错误字节、临界拍暂停和撤销使能。五代共 24 个覆盖点均在 52 步内命中。基础检查和时序归纳均通过。

### 受测通道与干扰通道的发送预设

按 Base 5.0 §4.2.6.4.2 和 §4.2.6.10，进入增强环回均衡时，只有受测通道使用请求的预设。其他通道即使此前收到不同的 EQ TS1 请求，也要用 P4 产生干扰码型。启用动态系数时，切换速率期间按目标速率的 PHY 表重新读取系数。Polling.Compliance 仍使用该测试指定的预设。

[双通道均衡测试](../sim/tb_eq_loop_lanes.sv)让两条通道分别收到 P7 和 P6 请求，随后选通道 0。从切速完成前到 Gen5 各个均衡阶段以及 Loopback.Active，检查通道 0 保持 P7，通道 1 为 P4。EP、RP 分别使用固定系数（FS 为 40）和切速期间才更新的动态表（FS 为 50）。

```powershell
./sim/run.ps1 eq_loop_lanes -Parameters @{ROOT=0; DYNAMIC=1}
./sim/run.ps1 eq_loop_lanes -Parameters @{ROOT=1; DYNAMIC=0}
```

## 端点结束均衡的条件

Base 5.0 §4.2.6.4.2.2.2 和 §4.2.6.4.2.2.4 对两条路径规定了不同的 EC=00 接收次数。每条活动通道都要满足连续 TS1 的条件，且链路号和通道号正确。端点发完当前训练序列后进入 Recovery.RcvrLock。测试模式下进入 Loopback.Entry。

| 收到 EC=00 的阶段 | 连续次数 | 正常建链后该速率的状态位 |
| --- | ---: | --- |
| 第一阶段，根端口选择提前结束 | 8 | 3h，均衡完成、第一阶段成功 |
| 第三阶段 | 2 | Fh，均衡完成、三个阶段均成功 |

`tb_loopback` 在退出时采样接收器的实际计数。Gen5 ×1 在第一阶段结束时取得 8，Gen5 ×2 的完整流程取得 2，非受测通道同步发送测试码型。两个场景都检查了 EIOS、2 ms 的空闲时间和均衡状态保持。普通链路的配置读见[独立参考端](peer.md#第一阶段提前结束均衡)。

```powershell
./sim/run.ps1 loopback -Parameters @{G=5; N=1; EQ=1; PHASE1_ONLY=1}
./sim/run.ps1 loopback -Parameters @{G=5; N=2; EQ=1; NOISE=1}
```

### 对端拒绝与本端评分同时到达

EP 在阶段 2、RP 在阶段 3 请求对端改变发送设置。若第二组匹配的拒绝 TS1 恰好与 PHY 的合格评分同时到达，拒绝优先。本端撤销该候选通过的指示，避免 LTSSM 提前结束当前阶段。依据为 Base 5.0 §4.2.6.4.2.1.3 和 §4.2.6.4.2.2.3。

[均衡应答测试](../sim/tb_eq_reject_edge.sv)先送两组其他预设的拒绝和一组当前预设的拒绝，确认 P4 评估仍在进行。第二组 P4 拒绝与好评同拍时，检查 P4 被排除，随后 P5 通过。Gen3 至 Gen5 的两种角色共六组均通过，Gen4 和 Gen5 还切换了 Retimer Equalization Extend 位。

```powershell
./sim/run.ps1 eq_reject_edge -Parameters @{G=5; ROOT=0}
./sim/run.ps1 eq_reject_edge -Parameters @{G=4; ROOT=1}
```

### 对端拒绝与评估窗口结束

接收 TS1 的观察器会在时钟边沿更新连续计数。如果本地低分或本实现选用的评估窗口恰好在接收 TS1 的同一拍结束，均衡器额外保留当前候选一拍，等观察器给出判定。出现连续两组匹配的拒绝时，先按 PIPE 5.1 §7.1.7 报告 InvalidRequest，再重评最近一次得到对端确认且本轮结束前没有遭拒的设置。本地分数不足时，已经得到对端确认的设置仍可用于此回退。若还没有这样的历史，继续尝试下一个预设。

[联动用例](../sim/tb_eq_feedback.sv)连接训练序列观察器、均衡器和 PIPE 消息总线。EP 和 RP 各测试 Gen3、Gen4、Gen5 三种速率和下列三种时序，观察到 PIPE 地址 006h 的控制字节依次为 `02h → 06h → 03h`。

| MODE | 第二组拒绝到达时刻 | 检查结果 |
| --- | --- | --- |
| 0 | P5 合格评分到达 | 排除 P5，重评并保留 P4 |
| 1 | P5 低分到达 | 排除 P5，重评 P4 仍低分后改试 P6 |
| 2 | 请求 P7 的 100 μs 评估窗口到期 | 低摆幅对端拒绝 P7，重评 P6 |

按 Base 5.0 §8.3.3.3 表 8-1，P4 至 P6 在两种摆幅下均须支持。前两项刻意注入先确认 P5 再拒绝的异常应答，回退次序是本实现对冲突应答的处理选择。最后一项模拟低摆幅下对端没有实现 P7 的情况。

```powershell
./sim/run.ps1 eq_feedback -Parameters @{G=4; ROOT=1; MODE=0}
./sim/run.ps1 eq_feedback -Parameters @{G=5; ROOT=0; MODE=1}
./sim/run.ps1 eq_feedback -Parameters @{G=3; ROOT=1; MODE=2}
```

## 均衡请求与错误定位

EP 记录在均衡阶段 2 接受的预设，再与 Recovery.RcvrLock 收到的 TS1 比较。发现变化时通过 TS2 请求相应速率的重新均衡。RP 记录请求并根据 Link Control 3 的 bit 1 通知软件。Gen3、Gen4、Gen5 的状态分别位于配置空间 090h 的 bit 21、16Ch 和 1ACh 的 bit 4。三种场景均在 `tb_controller` 中通过改变 TS1 预设和对应的奇偶位触发，并核对两端状态与中断清除。测试使用 Gen3 ×1 8 位、Gen4 ×1 16 位和 Gen5 ×1 32 位。Gen2 的另一个场景使用反接 ×2、32 位、250 MHz 时钟下限，读取并核对设备端的去加重状态。

按 Base 5.0 §4.2.6.4.5 和 §4.2.7.2，Gen4 和 Gen5 的每条通道在 L1 期间保留数据奇偶值。唤醒后，第一个 Control SKP 携带上一次数据流的奇偶信息，随后由 SDS 开始新的数据流。切速经过 Recovery.Speed 时清零。Standard SKP 在 Gen3 清零奇偶值，在 Gen4 和 Gen5 保留。`tb_codec` 让奇偶值为 1 的发送与接收通道进入电气空闲，分别核对 L1 返回和切速的差异。

Gen3 数据奇偶错误以及裕量校验错误记录在 Lane Error Status。Gen4 和 Gen5 在每个 Control SKP 分别比较本地与前两级 Retimer 的奇偶位，结果记录在 170h、174h 和 178h。状态按物理通道编号，软件写 1 清除。热复位保留，基本复位清零。`tb_lane_status` 在反接 ×4 链路上分别注入四类错误，逐一核对 8、16、32 位接口上的结果。

### 训练结束时的 SKP 排期

[发送端](../rtl/phy/pcie_phy_tx.sv)按 Base 5.0 §4.2.7.3 在非 SRIS 的 370 至 375 块窗口内选第 372 块作为排期点。最后一组 TS2 结束时，若标准 SKP 已到期，先发送它，再进入数据流前导。Gen3 的前导只有 SDS，Gen4 和 Gen5 还在 SDS 前紧挨着发送 Control SKP。参见 §4.2.6.3.6 和 §4.2.6.4.5。

| 计划结束 TS2 的块号 | 实际结束 TS2 的块号 | 标准 SKP 的位置 |
| ---: | ---: | --- |
| 371 | 371 | 前导期间才到期，首个数据块用 EDS 收尾后发送 |
| 372 | 372 | 第 373 块，在前导之前 |
| 373 | 374 | 第 373 块，在最后一组 TS2 之前 |

[功能场景](../sim/tb_skp_preamble.sv)把 4 KiB 写包、EDS、Recovery 和下一次排期连在一起。它连接 PIPE 控制、成帧器和逻辑物理层发送模块，用 `sent` 和 `finished` 模拟训练状态机交接。逐拍检查同步头、补偿空拍和有序集字节，直到第 744 块排期的 SKP 已发出且数据流继续。Gen3 至 Gen5、三种位宽和三个交接时点共 27 组通过。仿真按有效拍与空拍计数，使用固定周期时钟。

```powershell
foreach ($w in 8,16,32) { ./sim/run.ps1 skp_preamble -Parameters @{W=$w} }
```

### EDS 后的非法有序集

按 Base 5.0 §4.2.2.3.3–4（第 265–267 页），EDS 后只允许 SKP、EIOS 或 EIEOS。接收端先交付出错位置之前已经收齐的包，随后报告接收错误并停止处理当前数据流。正常作废的包按 §3.6.3.1（第 239 页）丢弃。

在 Gen3 至 Gen5，接收器用有序集标记的空闲 K 位携带类型错误。各通道先按原始物理位置记录出错通道。等各通道的标记对齐，接收器再清空后续数据。这样即使下一块已到达，队列中的前一个数据块仍可完整交付。

若标记已携带类型错误，收齐 16 字节后产生的同一组解码错误由该标记统一上报。若前一块缺少 EDS，由接收定界器报告一次帧错误。这样在通道 0 领先五拍时，较早完成的解码也会等到前一块交付。同一标记同时违反两条规则时仅上报一次。

运行 `./sim/run.ps1 eds_order`。[接收通路测试](../sim/tb_eds_order.sv)在 Gen5、32 位 PIPE 的 ×16 实例上分别选择 ×16、×8、×4、×2 和 ×1。×16 时最后一拍结束两份正常 TLP、一份由 EDB 作废的 TLP 和一份 ACK DLLP，末尾放 EDS 或故意改为空闲。原实现在 EDS 后紧跟 FTS 时丢失两份正常 TLP 和 ACK，并误发一次 NAK。

42 组输入均交付两份正常 TLP 和一份 ACK，NAK 为零。5 组合法 EIEOS 无报错，37 组违规输入各报告一次错误。用例包括紧跟 FTS、首字节损坏且整组无法解码、遗漏 EDS、单独在首条或末条通道注错、停拍及两拍或五拍偏斜。测试同时核对 EDS 次数和物理通道位置。

下列五种附加配置各覆盖上述 42 组输入，共 210 组，逐拍检查高代际有效数据的 K 位为零。各场景在复位后固定协商宽度。数据流恢复到 L0 的检查另见[独立 PIPE 对端](peer.md#eds-后非法有序集与完整恢复)。

```powershell
./sim/run.ps1 eds_order -Parameters @{W=8; G=3; REVERSE=1}
./sim/run.ps1 eds_order -Parameters @{W=16; G=4; REVERSE=0}
./sim/run.ps1 eds_order -Parameters @{W=8; G=5; PRECODE=1}
./sim/run.ps1 eds_order -Parameters @{W=16; G=5; PRECODE=1; REVERSE=1}
./sim/run.ps1 eds_order -Parameters @{W=32; G=5; PRECODE=1; REVERSE=1}
```

### SKP 损坏与先前数据的交付

按 Base 5.0 §4.2.2.3.3–4，第一个符号正确的 SKP 也可能在后续符号出现错误。[接收端](../rtl/phy/pcie_phy_rx.sv)先记录故障通道，停止向这条通道的解偏斜队列写入，再让各通道对齐交付较早的完整数据。故障通道的旧数据和边界标记退休后，向链路报告错误。如果某条活动通道已脱离数据流且队列为空，余下数据已无法对齐，此时立即结束等待。PIPE 缓冲溢出或下溢仍可立即触发恢复。

若新块头截断上一组，[解析器](../rtl/phy/pcie_os_rx.sv)会在首拍挡住后续数据和标记。32 位接口同拍收到完整 EIOS 时，同时保留上一组的错误和这次空闲指示。进入 Recovery 后，较慢通道迟到的错误只对实际入队的同组标记补记物理通道状态。清空沿上未被采纳的下一组不会获得这项归属。

在 Gen5 ×16、32 位 PIPE、通道 0 领先三拍的场景中，第二个 SKP 符号出错曾使两个 TLP、一个 ACK DLLP 和 EDS 一起丢失。修订后，先前完整包按原序号交付，EDB 作废的包仍被丢弃。仅损坏 SKP 时没有额外 NAK，全链路报告一次接收错误。

[接收功能场景](../sim/tb_eds_order.sv)通过 `SKP_DAMAGE=1` 选择。每种配置 21 组，共 63 组通过。覆盖不同损坏位置、标记仍在等待或恰好出队、缺少 EDS、SKP 被数据或 EIOS 截断、失去一条通道、清空与新标记同拍及错开一拍。最后两种情况额外核对迟到的坏符号和 PIPE 缓冲故障分别应记在哪些通道。

```powershell
./sim/run.ps1 eds_order -Parameters @{W=16; G=3; REVERSE=1; SKP_DAMAGE=1}
./sim/run.ps1 eds_order -Parameters @{W=32; G=4; REVERSE=0; SKP_DAMAGE=1}
./sim/run.ps1 eds_order -Parameters @{W=8; G=5; REVERSE=1; PRECODE=1; SKP_DAMAGE=1}
```

### 通道错开时收到未定义同步头

按 Base 5.0 §4.2.2.3.3–4，接收端在各通道对齐后检查同步头。若领先的通道先收到 00 或 11，原先立即清空解偏斜缓存，其他通道刚送到的上一块末尾会一起丢失。v0.248.0 用缓存已有的两个标志区分普通数据、数据块起点、有序集和坏头。物理通道先记录错误位置，链路按顺序交付之前的完整包，轮到坏头时才报告接收错误。按 §3.6.3.1，接收错误打断正在接收的 TLP 时才需要为它调度 NAK。

同通道同拍的 `RxStatus=100` 与未定义同步头合并处理。弹性缓冲溢出和欠载（101、110）仍立即触发恢复。[弹性缓冲场景](../sim/tb_sync_buffer.sv)对 ×8 的首尾通道分别注入 00 和 11，并叠加两类故障。8 组均在当拍上报，随后三拍没有重复的全链路错误或误交付。

[跨通道场景](../sim/tb_sync_order.sv)在 Gen5、32 位 PIPE、16 条物理通道上分别协商 ×8 和 ×16。模拟 0 至 3 拍的偏斜，覆盖作废后重用序号、EDS、连续数据块、跨块 TLP 和合法 EIEOS。38 组中含 6 个合法对照，旧逻辑有 24 组失败。延后处理坏头后全部通过，共交付 30 个 TLP、28 个 ACK DLLP，识别 18 个 EDS，32 次收到坏头，其中 8 次打断未收完的 TLP 并调度 NAK。随后收窄了同拍故障的合并条件，前述 38 组只用 000 和 100，这两类输入的处理保持一致。

```powershell
./sim/run.ps1 sync_order
./sim/run.ps1 sync_buffer
```

### EDS 后只有部分通道收到数据块

Base 5.0 §4.2.2.3.3 要求 EDS 后一块出现数据时报告帧错误，并强烈建议记录收到数据的通道。原来当一部分通道送来 SKP，其余通道送来数据块时，解偏斜器会触发恢复，但没有记录数据块的物理位置。现在解偏斜器在取出这一组同步头时给出数据块所在的物理通道，控制器结合定界器保留的 EDS 状态更新 Lane Error Status（128h），沿用已有的恢复请求。

[通道定位场景](../sim/tb_split_lane.sv)连接接收数据通路和配置空间，在 Gen5、32 位 PIPE 下运行 26 组输入。×8 中只有通道 2 和 5 收到数据块时，寄存器读回 0024h。另检查 ×4、×16、反向接线、只使用上半组引脚、通道偏斜和 EDS 后暂停六拍。SDS、SKP、解偏斜溢出和外部清除用来排除错误的通道记录。

```powershell
./sim/run.ps1 split_lane
```

按 v0.248.0 的 RTL 单独比较这项改动。Gen5 ×16、32 位、128 B 最大载荷、32 个 Tag、启用 L1 100 ms 计时器的 RP 顶层，通用单元从 66,163 增至 66,170，最长组合路径保持 54 级。两个信号只在控制器内部传递。

### Gen3 至 Gen5 的本地 SKP 增减

Base 5.0 §4.2.7.2、§4.3.6.7 定义线路上的 SKP。两级 Retimer 后可有 1 至 5 组前缀，每组四个符号，最后还有四个尾部符号。按 PIPE 5.1 §8.14，半满模式的 PHY 在本地还可增减一组。接口上最短时只剩 4 字节尾部，最长时为 24 字节前缀和 4 字节尾部。Gen3、Gen4 前缀是 AAh，Gen5 是 99h。

- **只剩尾部时**，接收器要求有序集块头和 `RxStatus=010` 同拍出现。E1h 此时表示 SKP_END，Gen4 和 Gen5 还可用 78h 表示 SKP_END_CTL。正常 SDS 同样以 E1h 开始。只有识别出 SKP 才保持扰码状态并跳过 Gen5 预编码。32 位 PIPE 在一个时钟内接收整组，Gen3 直接使用刚结束的块类型判断是否比较奇偶位。
- **增加一组时**，从块首到尾标记所在拍都可以报告 001。接收器在这个区间内记住报告，允许在 `RxValid` 保持而 `RxDataValid` 为零的时钟单独收到状态。前缀达到 24 字节后，最晚等到尾标记才判断是否有插入报告。缺少报告或继续出现前缀都记为坏组。
- **事件同拍时**，32 位接口可在发现上一块截断的同时收完新 SKP。主事件报告上一块损坏，尾事件报告新 SKP。只在收齐合法尾部后处理对应的奇偶位。

[接收器功能场景](../sim/tb_skp_blocks.sv)用逐位参考扰码和 Gen5 预编码生成含 ACK 与 EDS 的数据块，检查跨 SKP 的扰码状态、包边界、下一个 ACK、裕量命令及本地和两级 Retimer 的奇偶位。Gen3 至 Gen5 各在 8、16、32 位接口检查两种极端长度，每个有效字位置轮流单独携带 001。另在 Gen3 的 8 位二倍和四倍时钟、16 和 32 位二倍时钟，以及 Gen4 的 8 位二倍时钟下，将唯一的 001 放在尾标记前的空拍。

[形式模型](../formal/skp.sv)独立跟踪前缀、尾部进度和奇偶值。允许任意停拍和提前到达的新块头。检查截断时保留错误、合法 SKP 事件与参考模型一一对应，以及收齐前后扰码和奇偶状态的变化。三种位宽联合完成 9 步初始检查与时间归纳，22 个覆盖点最晚在第 25 步命中。

```powershell
./sim/run.ps1 skp_blocks -Parameters @{G=3; W=32; DIV=2}
./sim/run.ps1 skp_blocks -Parameters @{G=5; W=32}
```

### 同拍第二个 Control SKP 事件

Gen4、Gen5 的接收端有时要在同一拍报告两件事。前一个块尚未收齐，新块头已经到达，解析器首先报告截断。若 PHY 又把下一份 Control SKP 缩短至最后 4 字节，32 位接口在这一拍就能完整接收它。接收器分别处理前一个块和这份 Control SKP。

按 Base 5.0 §4.2.13.2、§7.7.3.3，RP 必须检查裕量字段的 CRC 和奇偶位。本设计也在 EP 检查。任何一项不匹配都丢弃裕量信息，在 Lane Error Status 的对应物理通道置位。在 Recovery.Idle 的 SDS 到来前，控制器已能独立记录这个错误。

[接收与配置空间场景](../sim/tb_ctl_tail.sv)在 ×2 链路上让逻辑通道 0 的前一个 SKP 标识损坏，紧接着送入只剩 4 字节的 Control SKP。正常值、同时翻转两位 CRC 保持奇偶不变、仅翻转 Margin Parity 三种输入分别检查。每次都核对两路事件、裕量有效位和 128h 的结果，再依次写 1 清除另一条通道和目标通道。正接与反接、两种角色、两档速率和三种位宽共 72 种组合通过。16 位和 8 位接口分别用两拍和四拍接收这四个字节。

[等待对端电气空闲的场景](../sim/tb_recovery.sv)把截断和完整 Control SKP 同时送到 LTSSM，时间选在静默窗口的最后一拍。按 §4.2.4.4 和表 4-16 记录第二个事件后，端口继续在 P0 等待完整的新窗口。Gen4 为 65,024 拍，Gen5 为 130,048 拍。下一窗口没有活动时进入 Recovery，链路重新回到 L0。

```powershell
foreach ($width in 8,16,32) {
    foreach ($root in 0,1) {
        ./sim/run.ps1 ctl_tail -Parameters @{W=$width; ROOT=$root}
    }
}
./sim/run.ps1 recovery -Parameters @{L1_GEN=4; CTL_TAIL=1}
./sim/run.ps1 recovery -Parameters @{L1_GEN=5; CTL_TAIL=1}
```

### 截断 SKP 后的奇偶检查

按 Base 5.0 §4.2.7.2，线路上的 SKP 由 1 至 5 组 SKP 符号和 4 字节尾部组成，每组 4 个符号。8 位 PIPE 收到 SKP_END 或 SKP_END_CTL 后，下一拍才带有奇偶位，还要等两个字节才收齐尾部。16 位 PIPE 的标志和奇偶位在同一拍，完整尾部占两拍。32 位 PIPE 用一拍收完尾部。

[有序集解析器](../rtl/phy/pcie_os_rx.sv)在接受完整尾部的最后一拍通知[通道编解码器](../rtl/phy/pcie_lane_codec.sv)比较并清零。中间停拍保留进度。若前导 SKP 符号损坏，或新块头提前到达，保留累计奇偶值，撤销这次比较。发送端由最后一拍的发送握手触发清零。Gen3 使用 Standard SKP，Gen4 和 Gen5 使用 Control SKP。裕量字段的 CRC 独立检查。

[通道状态用例](../sim/tb_lane_status.sv)在反接 ×4 的物理引脚 0 上截断一个 SKP，送入 EIEOS 并清除 128h 的错误，再发 SDS、数据及带正确奇偶值的 SKP。Gen3、Gen4、Gen5 各覆盖奇偶值 0 和 1。六种情况下均只记录一次原始接收错误。随后在同一块内停拍并翻转引脚 0 的本地奇偶位，Gen3 的 128h 或 Gen4、Gen5 的 170h 正确置位，174h 和 178h 保持为零。

逐个组合三种位宽、Gen3 至 Gen5 和 8、12、16、20、24 字节长度，共 45 种情况。暂停在最后一拍前检查错误寄存器为零，接收最后一拍后再核对本地及两级 Retimer 的错误位。另在 Gen4 和 Gen5 破坏第 3 个 SKP 符号，或在收到第 14、15 个字节后截断。12 种损坏场景均只记录原始接收错误。再发一个合法 Control SKP，核对出错引脚保留前一段的累计值，其余三条已正常清零。

反接 Gen5 ×8 的 8 位 PIPE 独立对端在各引脚加入 0 至 3 拍延迟。Standard 和 Control SKP 各遍历五种长度，10 段 128 字节写入全部读回。另一路在单向预编码下逐通道检查时间和电压裕量，并在物理引脚 7 损坏控制字段的 CRC 和奇偶位。

```sh
python sim/peer.py --pipe --lanes 8 --width 8 --gen 5 --reverse --dynamic --all-rates --pclk-khz 500000 1000000 2000000 4000000 --elastic --renumber --precode both --invert
python sim/peer.py --pipe --lanes 8 --width 8 --gen 5 --reverse --dynamic --all-rates --pclk-khz 500000 1000000 2000000 4000000 --margin --precode rx --direct edge
```

[时序归纳](../formal/skp.sv)把接收解析器和通道编解码器相连，逐拍核对连续 SKP 数量、尾部进度、三位奇偶值及错误输出。Gen5 开启预编码时，一段数据内相邻的两个异或项共享同一个线上位，整拍的奇偶变化只需首位之前和末尾的位。首拍复位，限定 Gen3 至 Gen5、合法块头和电气空闲时无有效传输。允许随时停拍和重新开始块，覆盖 8、16、32 位接口。可用 [Yosys 脚本](../formal/skp.ys)及首页命令复现。

## 自主均衡

RP 的 `GEN3_RX_HINTS` 按物理通道编号设置。提示与发送预设 P4 一起通过 8b/10b EQ TS2 传给设备。设备在配置偏移 12Ch 开始的每个 16 位通道条目中，通过 [14:12] 和 [11:8] 读回对应的接收提示与发送预设。EP 上电未训练值分别为 7 和 15。提示值用于诊断，当前模拟 PHY 的接收评估由 FOM 决定。Gen5 直升时同一段码位用于预编码请求和保留位，Gen3 的记录保持原值。依据为 Base 5.0 §4.2.3、§4.2.6.4 和表 7-58。

`tb_controller CHECK_HINTS=1` 通过主机本地 CSR 与下游配置读核对两端的值，覆盖反接 Gen3 ×2、×8，逐级升速的 Gen5 ×4 以及直接升速的 Gen5 ×1。

初始协商支持 Gen3 或更高时，RP 在计划的均衡完成前暂缓发送 DLLP。EP 等到收到第一份下行 DLLP 才启动发送。Gen5 双方均支持且启用直接升速时，可由 Gen1 直接进入 Gen5。关闭此选项时会依次执行 Gen3、Gen4、Gen5 的均衡。

每条通道在收到第 8 组符合建链条件的 TS2 时检查此前 7 组和当前一组的增强控制字段。01b 和 10b 都支持直升。各通道分别保留最近一个合格窗口的判断，直至进入 Configuration.Idle。32 GT/s 状态里的接收字段则按最近收到的有效增强控制字段更新。见[独立对端检查](peer.md#直升-gen5-的协商)。

### 均衡失败后仍由主机先发控制包

是否需要等待下行首个 DLLP，由首次建链时双方通告的共同速率决定。按 Base 5.0 §4.2.3 和 §4.2.6.4.1，主机可以在均衡失败后回到较低速率，在 Recovery 中撤下 Gen3 及以上的通告。EP 在这种情况下继续等待。收到第一份下行 DLLP 后，即可按协议发送和初始化流控。

首次双方只通告到 Gen2 时，之后在 Recovery 中首次提高速率通告不会让 EP 中途进入等待。已接收过 DLLP 的链路进行软件重训练时保持原有交换结果。断开重连后，按新一轮的初次通告重新判断。用于改变速率的当前通告仍按 §4.2.6.4.4 更新。

[设备端训练与流控联动用例](../sim/tb_dllp_fallback.sv)让 Gen3 Phase 0 计满 12 ms，回到 Gen1 后只收到 Gen1 和 Gen2 的通告。EP 在等待期间保持静默，随后响应下行 Feature 并完成缩放流控初始化。另一轮从较低的初始通告起步，在首个下行控制包前提高通告，完成普通流控初始化后升到 Gen3 并恢复 UpdateFC。最后断链再训练，以首份 InitFC1 解除等待。可运行 `./sim/run.ps1 dllp_fallback`。

### 在线重配置期间的增强控制字段

按 Base 5.0 表 4-6、4-7 和 §7.7.6.4 表 7-73，支持 Gen5 的端口在 LinkUp 为 0 的 Polling 和 Configuration 阶段收发增强链路行为控制字段。配置空间 1ACh 的位 7 至 6 记录最近一次有效的接收值，位 10 反映对端是否给出无需均衡的编码。当前实现使用普通 TS1 和 TS2。

当链路仍为 LinkUp，双方通过 Recovery 重新进入 Configuration 时，符号 5 的高两位为保留位。发送端将它们置零，接收端保留首次建链取得的值。链路断开后接收值清零。

[状态寄存器功能场景](../sim/tb_rate_history.sv)连接训练序列计数器、LTSSM 和配置空间。在 Gen1 下首次交换 Gen5 能力，初值依次为 00b、01b、10b。在线重配置时分别注入 10b、11b、00b，逐拍检查 1ACh 和均衡旁路选择。EP 和 RP 均使用 4 条物理通道中的高 2 条，EP 反接。每轮返回 L0 后断开链路，检查状态清零。

```powershell
./sim/run.ps1 rate_history -Parameters @{ENHANCED=1; ROOT=0}
./sim/run.ps1 rate_history -Parameters @{ENHANCED=1; ROOT=1}
```

每条通道按速率保存初始预设和最终系数。同速重做从原初始预设开始，重新切回已训练的速率则恢复最终设置。进入均衡时自动清除对应速率的请求和主机端的 Perform Equalization 位。依据为 Base 5.0 §4.2.3 表 4-3、§4.2.6.4。

`tb_eq_cache` 使用不同的初始值、协商结果和保留预设编码验证两类恢复。`tb_controller` 分别以 Gen5 ×1 直升和 Gen5 ×2 反接逐级升速检查首个 DLLP 的时点和方向、切回已训练速率后的数据，以及均衡阶段的次数。Gen4 ×1 还覆盖关闭自主调速后由软件触发分步切速、请求中断和自动清除。

### 收到保留预设编号时的选择

Base 5.0 表 4-4 中，11 至 15 为保留编号。这里分开记录对端在 Recovery.RcvrCfg 发来的编号、实际采用的发送系数和随后发出的训练序列。§4.2.3 第 282 页给出了 EP 回显保留编号的例子。对于 RP 从 EQ TS2 选择起始参数，本实现采用 §4.2.6.4.1 和 §4.2.6.4.2.1.1 第 347 至 348 页对 Downstream Port 列出的优先级。

| 端口 | 收到保留编号后采用的系数 | 后续 TS1 的预设字段 |
| --- | --- | --- |
| RP | 使用本地通道寄存器的 P4。Gen3 由本端选择，Gen4 和 Gen5 只采用本端支持的请求值 | Phase 1 填 P4。同速重做仍从 P4 开始 |
| EP | 依 §4.2.6.4.2.2.1 选择本实现支持的 P4 | Phase 0 回显收到的编号并置 Reject，Phase 1 继续回显原号并清除 Reject |

[双角色功能场景](../sim/tb_eq_cache.sv)覆盖 Gen4 的编号 12、逐级进入 Gen5 的编号 15 和从 Gen1 直接进入 Gen5 的编号 11。低速路径从 Symbol 6 取编号，高速路径从 Symbol 7 取编号。最后给出有效的 P6 编码但撤销接收资格，检查 RP 使用 P4 并保留此前的记录。

[起始预设模型](../formal/initial_preset.sv)从均衡器的输入接口开始，改变接收资格、全部 16 个编号、动态 PHY 系数表与限值。两种角色接收相同激励，分别核对历史记录、发送系数、TS1 中的编号、阶段、拒绝位和系数字段。七步有界检查通过，五个覆盖点命中，包括无资格和四条升速路径。连续 TS2 的识别由链路训练模块负责。

```powershell
./sim/run.ps1 eq_cache
yosys -s formal/initial_preset.ys
yosys-smtbmc -s bitwuzla --presat -t 7 build/initial_preset.smt2
yosys-smtbmc -s bitwuzla -c -t 7 build/initial_preset.smt2
```

### 等到发送系数生效再更新应答

Base 5.0 §4.2.3 和 §4.2.6.4.2 要求 RP 在 Phase 2、EP 在 Phase 3 先落实新设置，再用 TS1 回报。每条通道记录最近一次实际发出的 Reject、预设编号及三个系数。在新写组尚未提交或还在等待稳定时，TS1 整组沿用旧回报。

从 v0.310.0 起，在这两个应答阶段，稳定时间从 PIPE 消息总线提交 404h 算起。Write_ACK 仍控制何时能发起下一组写。预设拒绝和再次请求相同系数无需改动硬件，已稳定的设置可以在确认到达前回报。先退出应答阶段而确认还在路上时，控制器重新等待确认和稳定时间。若确认恰好在退出该阶段的时钟沿被接收，已经稳定的设置维持就绪。

[双通道测试](../sim/tb_eq_time.sv)先请求 P6 和 P7，再重复 P6 并让第二条通道请求保留编号 13，最后两条通道请求相同的显式系数。表中单位为 ns，从第二组已解码的显式请求送达监视器起算。通道 1 故意将这次写的确认推迟到提交后 96 ns。逐组解扰、解码 TS1，并核对回报内的每个字段。

| 角色和 PIPE 位宽 | 404h 提交 | 通道 0 / 1 确认 | 通道 0 / 1 首次新应答 | 预留 256 ns 后可用于接收的时间 |
| --- | ---: | ---: | ---: | ---: |
| Gen3 EP，8 位 | 11 | 13 / 107 | 294 / 295 | 233 |
| Gen4 RP，16 位 | 11 | 13 / 107 | 286 / 287 | 233 |
| Gen5 EP，32 位 | 11 | 13 / 107 | 286 / 287 | 233 |

Base 5.0 第 349、356 页的 500 ns 从第二组请求在接收引脚结束算至新设置在发送引脚生效。PIPE 5.1 §8.8 给出高代际 256 ns 的切换时限，§9.9 另列消息提交后的 128 ns 要求。表中按 256 ns 保守估计。集成方还需确认接收通路延迟、引脚时序和 PHY 的写确认上限。若下一次请求改变系数，上一笔确认拖延会推迟新写。

首档预设请求对通道 1 刻意推迟前一笔确认 640 ns。三组的 404h 分别到第 624、626、652 ns 才提交，用于检查错过时限时仍保留完整旧回报。[独立对端测量](peer.md#实测第一组均衡回报)另从 PIPE 观察两端的训练序列。

`LATE_ACK` 改为延迟 P7 本次写的确认 4 µs。先接收 P7，随后拒绝 P13，最后回报显式系数。模式 1 检查非法系数回显，模式 2 请求与 P7 相同的合法系数，检查 Reject 清零且保留实际发出过的编号 P13。参考端按 500 ns 加上 500 ns 往返时间等待，核对随后连续两组 TS1。两种模式都检查确认前没有下一笔写。Gen3 RP 先退出 Phase 2 时，确认后 272 ns 再次就绪。另两组用 `ACK_AT_EXIT` 把确认安排在退出的同一拍。

```powershell
./sim/run.ps1 eq_time -Parameters @{G=3; W=8; ROOT=0; ACK_NS=156}
./sim/run.ps1 eq_time -Parameters @{G=4; W=16; ROOT=1; ACK_NS=184}
./sim/run.ps1 eq_time -Parameters @{G=5; W=32; ROOT=0; ACK_NS=170}
./sim/run.ps1 eq_time -Parameters @{G=3; W=8; ROOT=1; LATE_ACK=2}
./sim/run.ps1 eq_time -Parameters @{G=4; W=16; ROOT=1; LATE_ACK=2; ACK_AT_EXIT=1}
./sim/run.ps1 eq_time -Parameters @{G=5; W=32; ROOT=0; LATE_ACK=1; ACK_AT_EXIT=1}
```

### 系数应答沿用上一次发出的预设编号

按 Base 5.0 §4.2.3 第 281 至 282 页，收到系数请求后，无论接受或拒绝，应答 TS1 的预设字段都沿用此前发出的编号。拒绝系数时，TS1 回显请求中的系数并置 Reject，发送器保留实际设置。回到 Recovery.RcvrLock 后，按 §4.2.6.4.1 使用实际采用的预设。

例如，发送器正在使用 P7。对端请求保留编号 13，本端拒绝并已经在 TS1 中回显 13。对端随后改为请求一组系数，这时回复中的预设编号仍是 13。若中间插入 EIEOS，导致回显尚未发出，则沿用上一组真正发出的 TS1 编号。发送模块接收新 TS1 首拍的同时收到下一组有效请求时，首拍刚发出的编号也计入。

[双通道功能用例](../sim/tb_eq_coeff_reply.sv)从已解码的训练序列驱动接收端，发送端经过实际的逐通道编码、解扰和有序集识别。两种角色都检查 Gen3、Gen4 和 Gen5 的首次系数请求、预设拒绝、系数接受与拒绝，以及回到 RcvrLock 时的字段和 `TxDeemph`。在 Gen5 连续两组 EIEOS 附近，通道 0 尚未发出 11，应答保留 7，通道 1 同拍发出 12，应答保留 12。测试覆盖数字接口，实际发射器系数生效的 500 ns 要求需在 PHY 上测量。

```powershell
./sim/run.ps1 eq_coeff_reply -Parameters @{ROOT=0}
./sim/run.ps1 eq_coeff_reply -Parameters @{ROOT=1}
```

### 重新建链后的通道预设

按 Base 5.0 §2.9.1、§7.7.3.4、§7.7.5.9、§7.7.6.9，EP 记录训练中收到的预设。普通 Recovery 降速保持记录，进入 Detect.Quiet 后清除上一次连接留下的值。RP 硬件配置保持原值。

[配置空间与均衡器联合场景](../sim/tb_preset_reset.sv)驱动两种角色的训练状态，沿扩展能力链查找三种速率的通道表，并尝试写零以检查只读属性。普通降到 Gen1 后 EP 的 Gen3 表仍为 5600h。热复位后以 Gen1 重新建链，EP 的三项读回 7F00h、F0h、F0h，RP 仍为 2404h、44h、44h。随后直接升至 Gen5，仅 Gen5 一项更新。运行 `./sim/run.ps1 preset_reset` 可复现。

### 均衡超时后的再次升速

按 §4.2.6.4.1、§4.2.6.4.4，进入 RcvrLock 时，EP 根据本轮换速收到的均衡预设判断是否立即进入均衡。只收到普通 TS2 时，等待所有已配置通道出现连续八组满足条件、EC 非零的 TS1。是否已有可恢复的系数记录另行判断，避免第一次均衡失败后把无效记录用作预设。

[EP 重试场景](../sim/tb_eq_retry.sv)在 ×1 链路上首次升到 Gen3，在均衡阶段 0 按 250 MHz 计满 3,000,000 拍，即 12 ms。回落 Gen1 后，用普通 TS2 再次升速。旧实现尚未收到新 TS1 就进入阶段 0。修正后等第 8 组有效 TS1 到达才进入，随后从阶段 1 返回，最终达到 Gen3 L0。该用例直接提供训练序列识别结果，运行命令为 `./sim/run.ps1 eq_retry`。

### 同速重训练和重新均衡

按 Base 5.0 §4.2.3、§4.2.6.4，进入均衡时根据当前速率和此前的训练记录决定是否恢复起始预设。v0.142.0 在 Recovery.RcvrLock 确定要进入阶段 0 或 1 的同一处生成此控制信号。L0 和等待低功耗握手时共用接收到训练序列、检测到退出电气空闲及收到恢复请求的判断。

[tb_controller](../sim/tb_controller.sv) 同时启用 `EQ_CHANGE`、`EQ_REPAIR` 和 `RETRY_EQ`。两端初次训练时让一条通道分别调到 P5 和 P6，改变 TS1 的预设字段和相应奇偶位，引起重新均衡请求。只写 Retrain Link 时，检查请求中断保持、各通道的最终系数保持、评估次数不变。再写 Perform Equalization 和 Retrain Link，检查两端在阶段 1 回到 P4，所有通道的评估次数各加一，命令位与中断一起清除。

已验证 Gen3 ×2 的 8 位 PIPE、Gen4 ×4 的 16 位 PIPE 和 Gen5 ×8 的 32 位 PIPE。三个场景均完成双向写入和读回，并打断一次 L1 协商，检查恢复、配置读与唤醒。另用 Yosys 对比新旧训练状态机。Gen1 ×1、Gen2 ×2、Gen3 ×4、Gen4 ×8、Gen5 ×16 的 EP 和 RP 共十种配置均通过等价检查。

```powershell
./sim/run.ps1 controller -Parameters @{G=5; N=8; W=32; EQ_CHANGE=1; EQ_REPAIR=1; RETRY_EQ=1; SEQUENTIAL=1; CHECK_HINTS=1; PM_RESTART=1; POWER=1; WRITE_COUNT=384; REVERSE=1}
```

### 从对端发起的恢复中执行软件均衡

依据 Base 5.0 §4.2.3、§4.2.6.4.1–2、§4.2.6.4.4 和表 7-56，RP 在 Link Control 3 的 `124h[0]` 保存 Perform Equalization。该命令可以比 Retrain Link 先写入。如果对端先发 TS1 或先唤醒链路，RP 在进入 Recovery.RcvrLock 时读取命令。配置写与 L1 退出同拍时，直接使用这拍写入的值，配置读回仍来自寄存器。与当前速率相同的 Gen3 至 Gen5 目标会在这次恢复中进入阶段 1，清除命令。没有新命令的下一次恢复沿用已训练的系数。

变速时，每档各有一个重做标志。在允许的起始速率上发起重新均衡，控制器用软件选择的目标速率标记该请求，决定是否在 TS1 中请求重做、在 TS2 中交换预设，并在切换后使用起始预设。若对端改报已有训练结果的低档，RP 恢复低档的系数并保留软件命令。下次成功切至指定档位时再消耗命令。Gen3 到 Gen4、Gen4 到 Gen5 的软件流程都要求先处于相邻的较低速率，详见第 342–343 页。

[同速恢复](../sim/tb_recovery_entry.sv)在三个速率下分别检查预先写入、和首个 TS1 同拍写入，以及命令清零后的恢复。`WAKE_EQ=1` 将发起方式换为对端从 L1 退出电气空闲，仍检查三种写入时机。双端的唤醒和中断先后见[唤醒后重训练](integration.md#从-l1-唤醒后发起重训练)。

[变速场景](../sim/tb_eq_rate.sv)先训练目标档再降一档。主机只写目标和 Perform，8 拍后由对端发起变速。`TOGETHER=1` 让首个变速 TS1 与写 Perform 同拍到达。台架把实际发送字节解扰，逐组核对 Redo、速度通告和 P4 预设。两个速率组合各检查正常同步和 Extended Synch，另用 `LOWER=1` 让对端先拒绝升速，第二轮再同意。每轮观察到 129 个 EQ TS2，其中第一个与对端第一个 TS2 同时结束，随后又完整发送 128 个。延长同步时，每轮还检查了携带变速请求的 1,015 个 TS1。原实现回到高档时遗漏了预设交换，命令仍为 1。

```powershell
./sim/run.ps1 recovery_entry -Parameters @{ARM_EQ=3}
./sim/run.ps1 recovery_entry -Parameters @{ARM_EQ=4; WAKE_EQ=1}
./sim/run.ps1 eq_rate -Parameters @{G=4; EXT=0; LOWER=1}
./sim/run.ps1 eq_rate -Parameters @{G=5; EXT=1; LOWER=1; TOGETHER=1}
```

### 返回旧速率后由对端重新发起均衡

Base 5.0 §4.2.3 和 §4.2.6.4.1–2 分别规定了恢复训练结果和进入均衡时的发送设置。EP 经过普通 TS2 回到已训练的速率，先在 RcvrLock 使用上次调好的均衡系数。若每条已配置通道随后都收到连续八组符合条件且 EC 非零的 TS1，进入 Phase 0 时改用起始预设和该预设对应的系数。此轮没有新的 EQ TS2，历史编号为保留值时选 P4。实际收到保留值时的回显与拒绝处理保持原样。

[双通道返速场景](../sim/tb_eq_return.sv)先在 Gen3 用 P6 和保留编号 P15 进入均衡，Phase 3 接受前游标、主游标、后游标为 3、30、7 的显式设置。降至 Gen1 再回到 Gen3 后，两条通道先后收到 9 组和 8 组 EC=01 的 TS1。旧逻辑在 Phase 0 仍然通告这组显式系数。修订后两条通道分别使用 P6 的 5、35、0 和 P4 的 0、40、0，回到 Gen3 L0。

8、16、32 位 PIPE 均由接收编解码器解扰发送字节。跨越状态切换的那组 TS1 从首拍到尾拍保持同一份均衡字段和校验位，下一整组使用新字段。这里检查 MAC 侧的数字设置。消息总线提交和 PHY 引脚实际生效时间需分别按 PIPE 5.1 §8.8、§9.9 核对。

```powershell
./sim/run.ps1 eq_return -Parameters @{W=16}
```

### 直升后逐代重新均衡

Base 5.0 §4.2.3、表 4-3、表 7-56 和表 7-72 规定了软件选择均衡路径时的起始速率与控制位。使用直升时，Gen3 与 Gen4 的系数尚未训练。如需为这两档建立设置，软件应先暂停新请求并等在途事务收尾，再按以下顺序操作。

1. 在两端 1A8h 写入 3，关闭旁路和免均衡选择。本控制器只实现旁路能力，第 1 位固定为 0，读回为 1。
2. RP 在 090h 的低半字设置目标 Gen1 和第 5 位 Hardware Autonomous Speed Disable，在 070h 的低半字置位 Retrain Link。等训练结束并核对实际速率。
3. 依次选择 Gen3、Gen4、Gen5。每次先置位 RP 的 124h 第 0 位 Perform Equalization，再设目标速率、发起重训练。保留无关字段，写控制寄存器时避开高半字的写 1 清除状态。每次核对自动清除、当前速率、阶段结果和链路可用性。

`tb_controller MANAGE=11` 从直升成功的 Gen5 链路开始，逐步检查 RP 发送前的 TS1、TS2 速率和均衡字段，两端的状态以及逐通道的 PIPE 接收评估次数。首次 Gen5 设置已经入缓存，最后一次 Gen5 仍须重新评估。每档在两个方向各完成一组 128 B 写入和读回，链路保持 DL_Active。

| 参数 | 直升后依次进入 Gen1、Gen3、Gen4、Gen5 时带变速标志的 TS1 / TS2 数量 |
| --- | --- |
| ×4 反接、16 位 PIPE、交错极性、EP 请求预编码关闭 | 18 / 128，19 / 32，18 / 128，17 / 128 |
| ×8 正接、32 位 PIPE、Gen3 与 Gen4 均为 500 MHz、RP 请求预编码关闭 | 19 / 128，18 / 32，18 / 128，19 / 128 |
| ×16 反接、8 位 PIPE、Gen3 至 Gen5 均为 4 GHz 的数字时钟设定、两端预编码 | 18 / 128，19 / 32，18 / 128，17 / 128 |

在 ×4 中，指定的 RP 通道首次评估失败一次，指定的 EP 通道失败两次。各自再次升至 Gen5 时，这两条通道的 Gen5 累计评估次数分别为 3 和 4，其他通道均为 2。

```powershell
./sim/run.ps1 controller -Parameters @{N=4; G=5; W=16; MANAGE=11; REVERSE=1; ALL_RATES=1; RETRY_EQ=1; RP_INVERT=5; EP_INVERT=10; EP_PRECODE=0; CHECK_HINTS=1; POWER=0}
./sim/run.ps1 controller -Parameters @{N=8; G=5; W=32; MANAGE=11; ALL_RATES=1; RP_INVERT=195; EP_INVERT=60; RP_PRECODE=0; F1=250000; F2=250000; F3=500000; CHECK_HINTS=1; EQ_RTT=1500; POWER=0}
./sim/run.ps1 controller -Parameters @{N=16; G=5; W=8; MANAGE=11; REVERSE=1; ALL_RATES=1; RETRY_EQ=1; RP_INVERT=43690; EP_INVERT=21845; CHECK_HINTS=1; POWER=0; F1=1000000; F2=2000000; F3=4000000; F4=4000000; EQ_RTT=1731; STRESS=1; WRITE_COUNT=256; POSTED_BYPASS=1}
```

## 通道编号和降宽

按 Base 5.0 §4.2.6.3.1–4，RP 先在检测到接收器的通道上分配 Link 号。至少一条通道确认该编号后，首次编号可以跨过仍在发送旧 TS2 或尚未送回成对 TS1 的通道。EP 只响应同一 Link 号，保留应答直至收到带通道号的 TS1。

双方从有编号的通道里选连续的 ×1、×2、×4、×8 或 ×16。组内应包含收到的 0 号或最大编号，宽度至多为最大编号加一。同样宽时本实现选物理位置较低的一组，EP 根据两端编号决定方向。进入 Lanenum.Wait 时重新记录各通道号，区分刚提出的新编号与仍在重复的上一次编号。双方撤回编号时回到 Detect。

只有部分通道给出可用方案时，从首次收到候选方案开始留出通道间的到达时间差。8b/10b 额外等待至少两组训练序列，128b/130b 等待至少 34 组，EIEOS 单独计算。这样，即使对端先长时间发送 Link/PAD，晚一组才到达的通道仍可参与。在线缩宽沿用最初连接时确定的加扰种子。

`tb_lane_numbers` 独立枚举连续区间，按每个非空通道组合核对 RP 顺接与 EP 两种方向的协商结果，并检查不同 Link 号以及三个阶段的 PAD 撤回。`tb_rewidth` 在 Gen1、Gen3 和 Gen5 按 ×4、×2、×1 连续变化，核对插入 EIEOS 后实际发送的 TS1 数量及两类带宽通知。

v0.80.0 的编号测试对 ×1、×2、×4、×8、×16 分别覆盖了 1、3、15、255、65,535 种非空组合。×16 的主机端验证了 65,535 次顺接协商，设备端以两个方向各验证 65,535 次，共 131,070 次。该测试直接在训练状态机输入处控制每条通道的训练序列。实际 PIPE 上的单向断线和恢复见[双端控制器用例](integration.md)。

```powershell
./sim/run.ps1 lane_numbers -Parameters @{N=4; ROOT=0}
./sim/run.ps1 rewidth -Parameters @{G=5}
```

### 同组引脚重新编号

根据 Base 5.0 §4.2.6.3.3.2 和 §4.2.6.3.4.2，EP 在 Lanenum.Accept 等待确认时还要处理对端发来的新编号。例如，两个引脚先收到 1、0，随后改为 0、1。参与协商的引脚和宽度都没变，但 EP 需要重新进入 Lanenum.Wait，用新的顺序发 TS1。

v0.196.0 从选中区间的首尾引脚取编号，按同一个比较结果决定状态跳转和记录方向。收到匹配的 TS2 或所有通道撤回编号时，仍优先按对应条件退出。RP 始终沿本地物理顺序编号。

v0.245.0 先比较通道编号的最高位，再每次比较两位，保留所有并列最大编号的引脚。选好起点后，用两个错开目标宽度的掩码取出连续引脚。针对 EP 和 RP 的五种通道数，分别给新旧逻辑任意二进制输入，同时比较所选引脚和方向，十种配置全部通过。比较包含重复编号和非法编号。四态仿真中若编号含 X，未知位的传播可能变化。

[形式验证](../formal/width.sv)从任意训练历史出发，分别为 EP 和 RP 枚举连续区间，独立计算选中的引脚、方向和宽度。检查两种 Accept 状态的通道选择、Lanenum.Accept 重新进入 Wait 的条件及下一拍的编号。代际可取 Gen1 至 Gen5，固定 PclkRate，检查范围限于这些局部转换。五种宽度都通过基础检查和时序归纳。×1 命中 2 个覆盖点，其他宽度各命中 6 个，包含上半组降宽和 EP 在同组引脚上双向改号。完整复位到建链的过程见[独立对端用例](peer.md#训练期间更改编号顺序)。

## 同一通道上的连续控制请求

依据 Base 5.0 §4.2.4.1、§4.2.6.3.1、§4.2.6.4.5，接收端在同一条物理通道上检查相邻两组 TS1。8b/10b 比较符号 6，128b/130b 比较符号 6 至 9。中间插入 SKP 可保留上一组信息。

在 Configuration.Linkwidth.Start 收到两次禁用或环回请求，或在 Recovery.Idle 收到两次热复位、禁用、环回请求或连续两组 Lane PAD 时，按各自的条件进入下一状态。两组的 Link 或 Lane 编号可以变化。普通通道分配仍检查编号。进入 Hot Reset 后，§4.2.6.11 要求应答和计时刷新时两组编号都与已分配的编号相符。

[接收测试](../sim/tb_ts_direct.sv)从有序集驱动训练监视器与状态机。Gen1、Gen3 分别覆盖改变编号、改变控制位、损坏连续符号、插入 SKP 和 Hot Reset 状态内的应答。Gen1 另检查初次分配时的禁用、环回与普通提议。

```powershell
./sim/run.ps1 ts_direct
./sim/run.ps1 ts_direct -Parameters @{G=3}
```

## 禁用后重新检测

按 Base 5.0 §4.2.6.9，进入 Disabled 后，本端先发送 16 到 32 组带 Disable Link 的 TS1，随后发送 EIOSQ，最后切到电气空闲。RP 等待上层解除禁用，包括[断链后等待接收空间](data-link.md#带着待交付写入重连)。EP 在任一活动通道上收到 EIOS 后，单独检测每条活动通道退出电气空闲的边沿。该边沿可以在本端仍发送 TS1 时出现。若到 2 ms 门限（标称 2.032 ms）时仍未收到 EIOS，EP 回到 Detect。末拍的有效 EIOS 也会被接收。

如果禁用命令在 Linkwidth.Start 的一组 TS1 中途生效，原组的最后一拍可能落在 Disabled。原组的 Disable Link 位仍为零。计数门限现在为 17，容纳这一组尾拍后，线上仍有 16 或 17 组完整的禁用 TS1。

[发送测试](../sim/tb_disable_boundary.sv)在 Gen1 ×1 上遍历禁用命令到达的每个 PIPE 拍，从串行化后的符号 5 读取控制位。32、16、8 位各有 4、8、16 个触发位置。原先会出现仅 15 组有效请求的情况。修改后的 28 个位置中，25 个发送 16 组，3 个发送 17 组，随后均有一组 EIOS。

```powershell
./sim/run.ps1 disable_boundary
./sim/run.ps1 disable_boundary -Parameters @{W=16}
./sim/run.ps1 disable_boundary -Parameters @{W=8}
```

[tb_lane_numbers](../sim/tb_lane_numbers.sv) 各场景均从 Gen1 Detect 开始，完成编号、L0 和 Recovery，检查 16 至 32 组带禁用标志的 TS1 和 1 组 EIOS。多通道场景交换通道顺序。

| `DISABLE_TEST` | 通道数 | 对端行为 | 结果 |
| ---: | ---: | --- | --- |
| 1 | ×2 | 本端发 TS1 时送入 EIOS，随后仅一条通道进入和退出电气空闲 | 保持 Disabled 到该通道退出 |
| 2 | ×4 | 在 62.5 MHz 的 127,000 拍边界送入 EIOS | 等待退出沿，避免误判超时 |
| 3 | ×1 | 全程没有 EIOS | 等满 2 ms 后回到 Detect |
| 4 | ×16 | 本端仍在发送 TS1 时，对端一条通道短暂退出电气空闲 | 记住退出沿，发完本端 EIOS 后回到 Detect |
| 5 | ×8 | 引脚 0 收到第一个 EIOS 的同一拍，引脚 7 退出电气空闲 | 捕获同拍的两个事件，回到 Detect |

### 进入 P1 前的通道检查

按 PIPE 5.1 §6.1.3、§8.3、§8.6.1、§8.9，进入 P1 前发送和接收两侧都要空闲。Gen2 及更高代际的接收空闲入口需要逻辑判断。控制器在 Disabled 内发完本端的禁用序列，收到对端 EIOS 后给尾部符号和电气转换至少 20 ns（标称计数门限 20.5 ns），再请求切回 Gen1。这个时间包括 Gen3 下识别前 4 个字节后余下的 12 ns，以及发射器进入空闲的 8 ns。更早解除禁用时在 Detect 中完成回落。

Gen1 的 PIPE 切换完成后留出两拍，供顶层同步接收空闲指示。首次可信采样没有可靠的前一拍，此时仅在已收到 EIOS 的活动通道上识别重新出现的活动。后续采样按每条活动通道从空闲到活动的变化判断。即使只唤醒一条通道，EP 也会退出 Disabled。其余通道一直报告活动时，控制器在 Detect 中继续等待双向空闲。

在 Disabled 和 Detect 中，采到全部接收侧空闲且满足驻留时间后，才允许从工作状态切入 P1。`at_p1` 是 PIPE 接口已经发出 P1 命令的反馈。命令发出后，即使对端再次发送，控制器也会保持 P1 并等齐各通道的 PhyStatus，然后才能在引脚上执行接收检测。热复位后以及恢复变速超时后的 Detect 使用同一判断。

[双通道场景](../sim/tb_pipe_pm_wake.sv)让链路宽度协商超时。RP 和 EP 均在 2,000,016 ns 回到 Detect。先只有一条通道空闲，20 拍后两条同时空闲一拍，随后对端恢复活动。两条通道分开返回 P1 应答，第二条推迟 8 拍。两端均等齐应答后再检测，最后回到 L0。

[双端 PHY](../sim/tb_link.sv)的 `DISABLE=7` 在返回 Gen1 后的首个有效采样点，只让物理引脚 0 出现活动。该引脚收过 EIOS，EP 返回 Detect。`DISABLE=8` 屏蔽该引脚上的 EIOS，EP 保持 Disabled，直至另一条收过 EIOS 的通道退出空闲。两组均在 Gen3 ×2 上重新建链并双向各传输 96 拍。反接 Gen5 ×4 还检查了首个有效采样点的单通道唤醒。

```powershell
./sim/run.ps1 pipe_pm_wake -Parameters @{ROOT=0; BACKOFF=1}
./sim/run.ps1 pipe_pm_wake -Parameters @{ROOT=1; BACKOFF=1}
./sim/run.ps1 link -Parameters @{N=2; MAX_GEN=3; PEER_GEN=3; DISABLE=7}
./sim/run.ps1 link -Parameters @{N=2; MAX_GEN=3; PEER_GEN=3; DISABLE=8}
./sim/run.ps1 link -Parameters @{N=4; MAX_GEN=5; PEER_GEN=5; BYPASS=1; REVERSE=1; DISABLE=7}
./sim/run.ps1 pipe_speed_idle -Parameters @{W=32; F1=250000; F2=125000; HOLD_NS=1040; RETURN_NS=1000120; CLK_ACK_DELAY=7; STATUS_DELAY=3; EXPECT_TIMEOUT=1; RX_RESTART=1}
./sim/run.ps1 pipe_speed_idle -Parameters @{W=16; F1=125000; F3=500000; HOLD_NS=1420; RETURN_NS=1000020; CLK_WAIT=3; CLK_ACK_DELAY=9; STATUS_DELAY=1; EXPECT_TIMEOUT=1; RX_RESTART=1}
```

在两组恢复变速超时场景中，回到 Gen1 时对端仍有活动。两种位宽均保持发送空闲，等接收端安静后切到 P1，随后成功检测并重新发出 Polling TS1。完整控制器还覆盖了反接 Gen4 ×4 热复位和重新枚举，在禁用后只唤醒 EP 物理引脚 0，再次训练并完成读写。

```powershell
./sim/run.ps1 lane_numbers -Parameters @{N=4; DISABLE_TEST=2}
./sim/run.ps1 controller -Parameters @{G=4; N=4; W=32; MANAGE=10; REVERSE=1; EP_INVERT=10; RP_INVERT=5; ALL_RATES=1; POWER=0; TRACE=1}
```

### 从 Disabled 到首次接收检测的形式验证

[双通道证明](../formal/p1.sv)把训练状态机直接接到 32 位原生时钟的 PIPE。EP 和 RP 均从本端已发完禁用序列、发送空闲且处于 P0 的时刻开始。首拍让任意活动通道收到 EIOS，起始速率任选 Gen2 至 Gen5。保持 Disabled 时，模型检查收到 EIOS 后一拍计时仍为零，随后按旧 PCLK 累计满标称 20.5 ns 才请求 Gen1。RP 可随时解除禁用。另从已回到 Gen1 的 Detect.Quiet 第 63,499 或 761,999 个计数开始，检查 1 ms 和 12 ms 门限（标称 1.016 ms、12.192 ms）两侧的行为。

模型保持端口使能，模拟两级接收空闲同步。各通道可独立给出换钟许可，保持到换钟确认后本通道返回 PhyStatus。换速、P1 和接收检测各自重新记录应答，每轮每通道最多返回一次，等待时间任意。模型逐拍核对换钟确认、P1 命令和 TxDetectRx。即使等待 P1 时对端恢复活动，也要保持命令，等齐应答后才允许引脚发起检测。检测结果按各通道应答当拍的 RxStatus 汇总。

[验证脚本](../formal/p1.ys)对两种端口分别完成 4 拍基础检查和时序归纳。EP 的 9 个覆盖点和 RP 的 6 个覆盖点全部到达。步数从各自的起点按 0 计。EP 第 10 步覆盖首个可信采样中有、无 EIOS 的通道分别唤醒，第 11 步覆盖后续单通道退出空闲。两种端口均在第 18 步找到三轮应答全部错开、P1 等待期间恢复活动、最终仅通道 0 检出接收器的完整路径。第 22 步覆盖 Gen5 退回 Gen1 的请求。

```powershell
yosys -s formal/p1.ys
foreach ($role in 'ep','rp') {
    yosys-smtbmc -s bitwuzla --presat -t 4 build/p1_$role.smt2
    yosys-smtbmc -s bitwuzla -i -t 4 build/p1_$role.smt2
    yosys-smtbmc -s bitwuzla -c -t 24 build/p1_$role.smt2
}
```

## SDS 首拍与热复位或禁用

按 Base 5.0 §4.2.2.3.2、§4.2.4.3、§4.2.6.4.5，Recovery.Idle 可以转向 Hot Reset、Disabled 等状态。高速数据流从发送 SDS 开始。PIPE 在两个有效数据拍之间可能停送，控制器只在实际发送块首字节时记录数据流已开始。

Gen3 ×1、8 位 PIPE、4 GHz PCLK 下，每个有效字节后有三拍空隙。在最后一组 TS2 后的第二个空拍指示热复位，原实现会把尚未交给 PHY 的 SDS 当作已发送，第一个有效块却是数据块。修正后的时序如下。

- 首个 SDS 字节还未发出时，直接发带 Hot Reset 或 Disable Link 位的 TS1。Gen4 和 Gen5 已经启动的前置 Control SKP 会完整发送。
- 已发出首字节时，先发完 SDS。下一个数据块以 EDS 结束，随后是 EIEOSQ 和目标状态的 TS1。Gen3、Gen4 的 EIEOSQ 含一组 EIEOS，Gen5 的含连续两组。

[发送路径场景](../sim/tb_sds_hold.sv)用接收事件驱动 RP 到达 Recovery.Idle，连接实际 PIPE 时钟控制、训练状态机、发送定界器与编码器。对每个有效字节检查块头和顺序，独立解扰数据块及 TS1 的控制位。三种速率都核对本地热复位和链路禁用，Gen3 额外覆盖第二个空拍，两类指令共 14 种时序。该场景的接收侧直接提供已解码的训练事件。

```powershell
./sim/run.ps1 sds_hold -Parameters @{G=3}
./sim/run.ps1 sds_hold -Parameters @{G=4; DISABLE=1}
./sim/run.ps1 sds_hold -Parameters @{G=5}
```

同版将进入一致性测试、宽度变化与结束换速的事件放入各自的状态转换分支。先隔离这项结构改写，以 v0.356.0 的训练状态机为基准做二态等价检查。两种角色、五档最高速率、五档通道数和三档 PIPE 位宽共 150 组，另加 Gen5 ×16、32 位下两端的长 L1 计时与 P2 检测组合 6 组，共 244,885 个比较点通过。SDS 首拍的行为变更由上面的发送路径场景单独核对。

## 热复位计时

Base 5.0 表 4-20 规定 RP 和 EP 在 Hot Reset 期间都清除 LinkUp。按 §4.2.6.11，RP 发出的热复位需要同一条已配置通道的两个连续 TS1 确认。它们都要置位热复位标志，链路号与通道号都要匹配。确认后即使应答消失，软件仍可保持复位。没有有效确认时，RP 在 2 ms 后开始退出。

依据 Base 5.0 §4.2.4.3、§4.2.6.11、§8.4.5.5 及 PIPE 5.1 §8.19，正常协议退出时先发完整的最后一组热复位 TS1，再发送 EIOSQ，最后进入 Detect.Quiet。Gen1 发送一组 COM 和三个 IDL，Gen2 连发两组。Gen3 至 Gen5 发送带有序集同步头的 16 个 66h 字节。发送计数只在完整序列的有效末拍推进。整个过程保持 P0 和原速率，直到 PHY 能在有效拍采到空闲命令。全局撤销 `enable` 仍走直接停止路径。

[双端 PHY 场景](../sim/tb_link.sv)在一次 TS1 中途撤销 RP 的热复位命令，逐拍检查最后的 TS1、EIOSQ 字节、K 位、块头和空闲边沿。收到应答的 RP 覆盖五个代际，Gen1 还检查 EP 在最后一对应答后等待 2 ms，以及另一个 RP 收不到对端应答时的 2 ms 退出。共六个场景。实际串行输出从最后一个 UI 到满足空闲电压的延迟由 PHY 实测。

```powershell
./sim/run.ps1 link -Parameters @{HOT=1; MAX_GEN=1; PEER_GEN=1}
./sim/run.ps1 link -Parameters @{HOT=2; MAX_GEN=1; PEER_GEN=1}
./sim/run.ps1 link -Parameters @{HOT=1; MAX_GEN=2; PEER_GEN=2; N=2; FLOOR=250000}
./sim/run.ps1 link -Parameters @{HOT=1; MAX_GEN=3; PEER_GEN=3; W=16; FLOOR=500000}
./sim/run.ps1 link -Parameters @{HOT=1; MAX_GEN=4; PEER_GEN=4; W=8; FLOOR=250000}
./sim/run.ps1 link -Parameters @{HOT=1; MAX_GEN=5; PEER_GEN=5; BYPASS=1}
```

`tb_lane_numbers` 的 RP ×4 场景让测试器提前解除本地指令，分别检查单个 TS1、错误链路号和错误通道号，随后通过通道 3 给出有效应答。第二次保留指令但一直发送错误链路号，62.5 MHz 下核对第 127,000 拍及返回 Detect 的时刻。`tb_recovery` 另在 Gen3 先撤销对端确认，再由本地解除指令，检查已收到的确认仍然有效。

```powershell
./sim/run.ps1 lane_numbers -Parameters @{N=4; ROOT=1; RESET_GAPS=1}
./sim/run.ps1 recovery
```

依据 Base 5.0 §4.2.6.11，EP 接收同一条已分配通道上编号匹配、连续置位 Hot Reset 的两组 TS1 后，重启 2 ms 计时器。后续每一对都可重新计时。SKP 会保留上一组训练信息，计时器只采纳该通道本次收到的 TS1。其他通道收到的普通 TS1 对计时没有影响。

`tb_lane_numbers` 在反接 ×2 链路上经过训练和 Recovery 后进入热复位。先持续发出复位请求超过 2 ms，再让该通道改发 SKP，另一条通道继续传输普通 TS1。在 62.5 MHz 下检查最后一对有效请求之后的 127,000 拍和返回 Detect 的时刻。双端测试另经 Gen4、降速、热复位、禁用、重新枚举和 Beacon 唤醒后验证双向传输。

```powershell
./sim/run.ps1 lane_numbers -Parameters @{N=2; ROOT=0; RESET_GAPS=1}
./sim/run.ps1 controller -Parameters @{N=2; G=4; W=32; MANAGE=2; REVERSE=1; REMOTE_WAKE=1; RP_INVERT=1; EP_INVERT=2; WRITE_COUNT=128}
```

### 热复位后等待对端空闲

RP 发完 EIOSQ 时，EP 仍可能按照自己的 2 ms 计时发送热复位 TS1。按 PIPE 5.1 §8.3、§8.9 和 Base 5.0 §4.2.6.1.1、§4.2.6.11，控制器在本端发送空闲后先保持 P0，等 Gen1 就绪、满足返回 Gen1 的驻留时间并看到所有接收引脚空闲，再申请 P1。只有进入 P1 才会在引脚上发起接收端检测。

Detect.Quiet 的 12 ms 计时继续运行。若到期时接收端仍有活动，状态机进入 Detect.Active，等待接收侧空闲后再切 P1。若接收引脚持续报告活动，物理检测也会持续等待。

[双端功能场景](../sim/tb_link.sv)使用反接的 Gen1、32 位 PIPE 和 62.5 MHz 时钟。加入时钟余量前，从 RP 发出空闲起，×4 正常场景在 2,000,120 ns 观察到接收空闲。×8 场景额外把 RP 的接收活动保持到 12 ms 之后，实测等待 12,000,152 ns。两组均检查等待期间的供电状态和检测引脚。随后 RP 发出的 Polling TS1 在 EP 自己的 12 ms 到期前唤醒了 EP，双方重新进入 L0。

```powershell
./sim/run.ps1 link -Parameters @{N=4; W=32; REVERSE=1; MAX_GEN=1; PEER_GEN=1; FLOOR=62500; HOT=3}
./sim/run.ps1 link -Parameters @{N=8; W=32; REVERSE=1; MAX_GEN=1; PEER_GEN=1; FLOOR=62500; HOT=4}
```

### 热复位期间两端分别切换时钟

`HOT=5` 给两端分别生成 32 位 PIPE 时钟。两端同速时采样沿对齐，各自在换钟请求后选择新旧时钟共有的边沿切换。测试台按已确认的频率更新分频器，并逐拍检查控制器使用的频率码。线路上仍有信号时，已回到 62.5 MHz 的 RP 应保持 P0，接收端报告线路有活动，数据无效。这里用同一参考时钟模拟切速，未加入独立晶振频差。

| 场景 | EP 最后一对热复位 TS1 至 EIOS | RP 等待接收空闲 |
| --- | ---: | ---: |
| Gen4 ×4，通道反接、允许均衡旁路 | 2,032,008 ns | 2,032,038 ns |
| Gen5 ×1，逐级训练 | 2,032,003 ns | 2,032,023 ns |

RP 的 Detect.Quiet 到期后发起检测。EP 收到 RP 发出的 Polling TS1，在自己的计时到期前醒来。两组均恢复至原速率和宽度，随后双向各核对 96 拍数据。Gen5 组采用首版时钟驱动，按控制器已确认的频率码切换。Gen4 组采用独立分频器。

```powershell
./sim/run.ps1 link -Parameters @{N=4; W=32; REVERSE=1; MAX_GEN=4; PEER_GEN=4; FLOOR=62500; HOT=5; BYPASS=1}
./sim/run.ps1 link -Parameters @{N=1; W=32; MAX_GEN=5; PEER_GEN=5; FLOOR=62500; HOT=5}
```

## 接收静默与切速回退

按 Base 5.0 §4.2.4.4、表 4-16 和 §4.2.6.4–5，L0 采用共用的 128 μs 窗口（标称计时 130.048 μs）。每条已配置通道各自记录标准 SKP 或 Control SKP，收齐所有通道后开始新窗口。窗口末拍到达的符号也参与判断。若仍有活动通道缺少 SKP，端口请求结束当前数据流并进入 Recovery。该超时本身无需报错。锁定丢失和解码错误有各自的触发路径，可以更早发起恢复。

Recovery.RcvrCfg 也按每条已配置通道记录 TS1 或 TS2。Gen1 和 Gen2 的窗口为 1280 UI，Gen3 以上为 4 ms（标称计时 4.064 ms）。在没有收到任何 TS2 的前提下，只要有一条活动通道缺少训练序列，就按本次恢复的变速历史决定是否回退。收到首个 TS2 的同一拍优先记录该事件。进入 Recovery.Speed 后，要等到接收侧都已空闲，此时任何一条活动通道的相关接收都会重新计时。

切速时，接收端按状态分别观察 TS1/TS2 或电气空闲退出。独立计时器以 0.25 ns 为单位，每拍按当前 PCLK 累加，保留完整等待窗口。首次协商成功后若新速率无法工作，先回到进入 Recovery 时的速率。继续失败且速率仍高于 Gen1 时回到 Gen1。Gen1 的接收锁定超时会检查链路号和通道号，再决定重新协商宽度或返回 Detect。

- `tb_link SILENCE=1` 先发送超过 128 μs 的正常空闲数据和 SKP，再屏蔽 RP 的全部输入并同时置位 RxElecIdle。测试核对到期拍、两端恢复、LinkUp 保留和恢复后的双向数据。
- `tb_recovery TIMING=1` 以 Gen3、32 位 PIPE 从 16 ns 计时周期中途重新开始等待，检查 4 ms、4680 UI 和 16000 UI 三个窗口。默认模式还验证从 Gen3 协商至 Gen1 失败后恢复到 Gen3。
- `tb_rewidth FOREIGN=1` 在 ×4 的四条通道持续送入错误编号，检查 24 ms 后退回 Detect，且带宽状态保持不变。
- `tb_rewidth GAP=1` 在 ×4 的最后一条通道上延后 SKP 和 TS1。先在窗口末拍恢复一次，再保持静默。Gen2 的 32 拍和 Gen5 的 4,000,000 拍接收窗口到期后，链路回退至 Gen1 并保留 LinkUp。另一次 Gen1 ×4 场景在窗口结束后收到有效 TS2，恢复到 Gen1 ×4。
- `GAP=2` 先把 ×4 缩到物理通道 2 和 3，再让首组 TS2 正好在接收窗口末拍到达。只有这两条通道参与新窗口，恢复后保留原速率和 ×2。

```powershell
./sim/run.ps1 rewidth -Parameters @{G=2; GAP=1}
./sim/run.ps1 rewidth -Parameters @{G=5; GAP=2}
```

### 双端丢失 SKP 的检查

`tb_link` 在链路正常工作超过一个 128 μs 窗口后注入故障。`SILENCE=1` 屏蔽接收端全部输入。`SILENCE=2` 只移除 RP 最后一条物理通道的 SKP，保留该通道的接收锁定及其他通道的数据。以下场景均保持 LinkUp，恢复后每个方向各核对 96 拍数据。

| 链路和接口 | 故障 | 触发 Recovery 的时刻 |
| --- | --- | --- |
| Gen1 ×2，8 位，4 GHz | 仅去掉通道 1 的 SKP | 512,000 拍。通道 0 收到 25 组 SKP |
| Gen2 ×2，32 位，125 MHz | 仅去掉通道 1 的 SKP | 16,000 拍。通道 0 收到 50 组 SKP |
| Gen2 ×4 反接，16 位，250 MHz | 仅去掉通道 3 的 SKP | 32,000 拍。收到 SKP 的通道掩码为 `0x7` |
| Gen4 ×2 反接，16 位，1 GHz | 全部输入静默 | 128,000 拍 |
| Gen4 ×2 反接，16 位，1 GHz | 仅去掉通道 1 的 SKP | 3,023 拍。RP 最高 Gen4，EP 最高 Gen5，通道 0 的边界标志触发失配。恢复后双向数据正确 |
| Gen5 ×4 反接，32 位，1 GHz | 仅去掉通道 3 的 SKP | 1,513 拍。通道 0 至 2 已收到块边界，通道 3 缺少边界，解偏斜器提前发现失配 |
| Gen5 ×8 反接，32 位，1 GHz | 仅去掉通道 7 的 SKP | 1,513 拍。收到 SKP 的通道掩码为 `0x7F`，由块边界失配提前触发 |

v0.327.0 修复两处仍引用旧信号 `deskew.overflow` 的仿真监视器。[链路台架](../sim/tb_link.sv)要求当拍实际读出了队首，读取会空出一整拍，因此错误来自标志不匹配。[控制器台架](../sim/tb_controller.sv)在单向丢失通道时要求当拍没有出队，再用 `no_room` 逐位检查拥塞的物理通道。这项区分与 v0.321.0 的空间计算一致。

```powershell
./sim/run.ps1 link -Parameters @{MAX_GEN=2; PEER_GEN=2; N=2; W=32; SILENCE=2}
./sim/run.ps1 link -Parameters @{MAX_GEN=4; PEER_GEN=5; N=2; W=16; SILENCE=2; REVERSE=1; TRACE=1}
./sim/run.ps1 link -Parameters @{MAX_GEN=5; PEER_GEN=5; N=4; W=32; SILENCE=2; REVERSE=1}
```

## 从连续八组 TS2 记录速率

Configuration.Complete 和 Recovery.RcvrCfg 正常进入 Idle 时，所有已配置通道都要各自收到连续 8 组符合条件的 TS2。本端还要完成规定的发送次数。Base 5.0 §4.2.6.3.5 和 §4.2.6.4.4 允许从任一已配置通道记录速率。这里固定取物理编号最小的活动通道，即使只连接高半组引脚或通道顺序反转，也沿用这一选择。

假设选中通道已经连续 8 次通告 Gen3，本端还在发 TS2。此时收到一组带 Gen5 标志的 TS2，仍按 Gen3 处理。若又连续收齐 8 组符合条件的新通告，则采用新值，包括第 8 组和本端最后一组 TS2 同拍的情形。Gen5 直达均衡还要逐通道检查同一组连续序列的 Gen5 位和增强训练控制。带变速请求进入 Recovery.Speed 的路径单独保存协商结果。

[链路训练状态机](../rtl/phy/pcie_ltssm.sv)并行计算正常进入 Idle 时的速率和进入变速流程时的速率，选中后再写入记录。训练、环回和一致性测试也共用一处扰码种子选择逻辑。

以 v0.348.0 为参考，分别展开 Gen1 至 Gen5 上限、×1 至 ×16 五档通道数、每通道 8、16、32 位和两种角色。在寄存器初值相同的二态模型中，Yosys 的逐点比较和一步归纳通过全部 150 组配置。对 Gen5 ×16、32 位、32 个 Tag、512 B 载荷上限的 RP，开启动态预设和 100 ms 超时，展平并优化后测得控制器最长组合路径从 59 级降到 55 级。这里按通用逻辑单元计数，工作频率仍需用目标工艺做时序分析。

高速下因 2 ms 或 48 ms 超时试进 Idle 时，保留此前的速率记录。这两条超时路径按各自的退出条件处理。测试中的短尾和改报用于检查异常输入的影响。

[速率记录功能用例](../sim/tb_rate_history.sv)把逐通道训练序列计数器接到状态机，检查首次配置、恢复、本次速率、历史最高速率、直达均衡和带变速请求的协商。已覆盖 16 条物理通道中使用高 8 条的 RP 和反接 EP、8 条中使用高 4 条的 RP，以及 2 条中只使用高 1 条的 EP。

```powershell
./sim/run.ps1 rate_history -Parameters @{N=16; ROOT=0}
./sim/run.ps1 rate_history -Parameters @{N=16; ROOT=1}
./sim/run.ps1 rate_history -Parameters @{N=8; ROOT=1}
./sim/run.ps1 rate_history -Parameters @{N=2; ROOT=0}
```

[四通道形式模型](../formal/rate_history.sv)从训练序列计数器的输出开始，允许每条通道提供不同的速率、编号和连续计数。它从状态入口或本轮尚未记录合格序列的局部状态起步，独立记录每个活动引脚是否已收齐八组，并核对选中的通道、本次速率和历史最高速率。模型允许任意初始计时与发送进度，超时检查针对到达门限时的状态转换。

两种端口通过三步基础检查和时序归纳，9 个覆盖点均在三步内可达。覆盖包括低两条通道先后出现不同速率，先完成的通道随后只有 7 组新通告，高两条通道在退出当拍更新速率，EP 从 Lanenum.Accept 延续已收齐的 TS2，以及两类超时保留原值。可用 [Yosys 脚本](../formal/rate_history.ys)生成模型。

```sh
yosys -s formal/rate_history.ys
yosys-smtbmc -s bitwuzla --presat -t 3 build/rate_history.smt2
yosys-smtbmc -s bitwuzla -i -t 3 build/rate_history.smt2
yosys-smtbmc -s bitwuzla -c -t 3 build/rate_history.smt2
```

## 仅部分通道收到 TS2

按 Base 5.0 §4.2.6.4.4，速率协商需要同一条通道的连续 8 个合格 TS2。普通 TS2 有一条通道满足即可。带预设的 EQ TS2 可以在所有已配置通道都合格后继续，或在首条通道合格后等满 1 ms。端口采用合格通道提供的速率、去加重或自主变化信息。没有收到新预设的通道从 P4 开始训练。

速率以首个合格的协商结果为准。按 Base 5.0 §4.2.2.5、§4.2.4.1 和 §4.2.6.4.4，各条通道按实际协商的速率保存远端请求的预设。在 32 GT/s 使用同一速率下最近连续 8 组匹配 EQ TS2 的预编码请求。后到的其他速率提议既不改写该速率的预设，也不缩短等待其余通道的 1 ms 窗口。

发送计数从每条通道收到首个带变速请求的 TS2 开始。使用 8b/10b 时，至少发出 32 个，中途遇到 EIEOS 重新计数。使用 128b/130b 时，至少发出 128 个，允许插入 EIEOS。对端撤回变速请求后，返回 Idle 也要满足连续的发送条件。

`tb_speed` 让通道 0 留下旧速率，通道 1 负责完成协商。`STRAY=1` 还让通道 0 提前发送 4 个请求，检查端口仍按通道 1 的起点等待。两类编码下都检查了标准 TS2 以及部分 EQ TS2 的 1 ms 窗口，核对均衡器分别采用 P4 和 P7 及其对应系数。`PARTIAL_LOCK=1` 覆盖 24 ms 后仅一条通道锁定的情况，`REJECT=1` 覆盖 Gen2 上对端撤回变速的情况。

```powershell
./sim/run.ps1 speed -Parameters @{START=3; TARGET=4; STRAY=1}
./sim/run.ps1 speed -Parameters @{START=1; TARGET=5; EQ=1; STRAY=1}
```

`tb_speed` 在请求 Gen5 时用 `LOWER_OFFER=1` 让对端随后改报 Gen4，检查 Gen5 的预设和预编码保持。用 `FIRST_LOWER=1` 让对端先报 Gen4，检查 P7 写到 Gen4、Gen5 仍为复位值。`DROP_PRECODE=1` 验证对端在同一速率撤销预编码请求。

在 `tb_controller` 中，`SEQUENTIAL=1 RETRY_EQ=1` 使模拟 PHY 在每个速率分别拒绝初次或前两次评估。测试核对进入各代 L0 时每条通道的评估次数和最终发送系数，覆盖 ×1 的 8 位接口、反接 ×2 的 16 位接口与反接 ×4 的 32 位接口。×4 同时进行单向预编码、包损坏和丢失 ACK 的故障注入。

### 恢复训练时只计完整的 TS2

按 Base 5.0 §4.2.6.4.4，收到首组符合条件的训练序列时，本端可能刚发到一组 TS2 的中间。状态机立即记录接收结果，在下一组发送开始时才启用计数。切速按最终选中的通道判断，低速编码至少 32 组，高速编码至少 128 组。返回 Idle 从首组 TS2 后算 16 组，遇到 EIEOS 重新计数。转回 Configuration 从首组 TS1 后算 16 组。

[双通道功能场景](../sim/tb_response_phase.sv)连接 PIPE、发送器、两个独立接收观察器与训练状态机。以发送起点锁存已收到请求的通道，在对应 TS2 尾部计数。两侧错开相位，通道 1 的接收还比通道 0 晚一个 PCLK。改动前曾在完整组数只有 15、31 或 127 时转态。

| 场景 | 观察到的完整 TS2 | 插入序列 |
| --- | ---: | --- |
| Gen1、32 位，升至 Gen2 | 32 | 1 个 SKP |
| Gen2、32 位，回到 Gen1 | 32 | 1 个 EIEOS，1 个 SKP |
| Gen3、32 位，回到 Gen1 | 128 | 4 个 EIEOS |
| Gen4、16 位，回到 Gen1 | 128 | 4 个 EIEOS |
| Gen5、16 位，回到 Gen1 | 128 | 8 个 EIEOS |
| Gen5、32 位，另一通道延迟 37 组，返回 Idle | 16 | 2 个 EIEOS |
| Gen3、8 位，转回 Configuration | 16 | 无 |

```powershell
./sim/run.ps1 response_phase -Parameters @{G=4; W=16; RX_OFFSET=14}
./sim/run.ps1 response_phase -Parameters @{G=5; W=32; RX_OFFSET=4; MODE=1; LAG=37}
./sim/run.ps1 response_phase -Parameters @{G=3; W=8; RX_OFFSET=3; MODE=2}
```

另见[独立对端从 PIPE 解码的结果](peer.md#从发送起点核对恢复序列)。

### 进入 RcvrCfg 后的第一组 TS2

Base 5.0 §4.2.6.4.1、§4.2.6.4.4 允许 RcvrLock 在接收八组 TS2 后完成。随后判断电气空闲和切速回退时，只统计进入 RcvrCfg 后接收的 TS2。两阶段比较的速率字段也有区别。[训练状态机](../rtl/phy/pcie_ltssm.sv)在入口让[逐通道观察器](../rtl/phy/pcie_ts_watch.sv)重新计算连续序列。

[模块功能场景](../sim/tb_recovery_entry.sv)连接这两个模块，采用 ×1、32 位 PIPE。RP 与 EP 都从 Gen1 升到 Gen2，由 TS2 完成锁定。新阶段立即收到 EIOS 或连续 32 拍未收到训练序列时，均退回 Gen1。先收到一组新的 TS2，下一拍再收到 EIOS，则均保留 Gen2。

另按 §4.2.3 检查 Gen3 RP 的均衡请求。修正前，旧的 TS2 可在新阶段尚未接收任何一组时触发报告。修正后，在第 8 组新 TS2 到达后上报一次。离开 RcvrCfg 时收到 17 组，在本阶段的首组之后发出 16 组，最后进入 Gen3 L0。该场景用 `eq_accepted` 确认均衡进度。

```powershell
./sim/run.ps1 recovery_entry
./sim/run.ps1 recovery_entry -Parameters @{ROOT=0}
./sim/run.ps1 recovery_entry -Parameters @{EQ_REQUEST=1}
```

### 对端重新通告速率

按 Base 5.0 §6.11，关闭 RP 的自主变速后，EP 仍可重新通告曾经撤回的速率并请求切换。RP 的 Target Link Speed 给出上限。按 §4.2.6.4.4，RP 准备均衡 TS2 时考虑自退出 Detect 以来对端通告过的档位，实际切速则取本轮合格 TS2 的最高共同档。

表 4-6、4-7 要求速率位图连续。RP 响应对端请求时，先找出从低速起连续完成均衡的档位。若可以从当前速率启动下一档均衡，就再开放这一档。依据 §4.2.3，双方仍启用直升 Gen5 且目标为 Gen5 时，从 Gen1、Gen2 或已在 Gen5 的恢复保留该通告。开始一次新均衡后，本轮通告上限保持在实际协商的档位。

[训练模块功能场景](../sim/tb_recovery_entry.sv)连接 ×1 链路状态机和训练序列接收器。表中前两行的最高历史通告不同，最终速率相同。

| 场景 | 结果 |
| --- | --- |
| 对端最高只报过 Gen2，撤回再请求 Gen2 | 普通 TS2，最终 Gen2 |
| 对端曾报 Gen3，撤回后只请求 Gen2 | 按历史准备 Gen3 均衡 TS2，最终 Gen2 |
| 对端重新请求 Gen3，RP 上限分别为 Gen3、Gen5 | 各发出 33 组均衡 TS2，均衡期间通告到 Gen3，各报告一次带宽变化 |
| 已完成 Gen3 和 Gen4 均衡，从 Gen4 回到 Gen1 再请求 Gen4 | 对端请求直接回 Gen4，软件请求经 Gen3 回 Gen4。两条路径复用系数，分别有 2 和 3 次带宽变化 |
| 曾直升 Gen5，关闭直升后降到 Gen1，随后对端请求 Gen4 | 先完成 Gen3 均衡，再到 Gen4，三档均衡记录齐全 |
| 直升后仍在 Gen5，先普通恢复，再执行同速变速握手 | 均保持 Gen5，带宽变化 0 次。软件再切至 Gen2 并返回 Gen5，沿用已保存的系数 |
| 初始目标为 Gen2，仅 EP 报告直升，软件再选择 Gen5 | 完成 Gen3、Gen4、Gen5 三次均衡 |

```powershell
./sim/run.ps1 recovery_entry -Parameters @{RESTORE=5; HISTORY=2}
./sim/run.ps1 recovery_entry -Parameters @{RESTORE=5; HISTORY=3; RETURN_GEN=2}
3,5 | ForEach-Object { ./sim/run.ps1 recovery_entry -Parameters @{RESTORE=$_} }
0,1 | ForEach-Object { ./sim/run.ps1 recovery_entry -Parameters @{RESTORE=5; HISTORY=4; SOFTWARE=$_} }
./sim/run.ps1 recovery_entry -Parameters @{RESTORE=5; HISTORY=5}
0,1 | ForEach-Object { ./sim/run.ps1 recovery_entry -Parameters @{RESTORE=5; HISTORY=5; RETURN_GEN=5; SOFTWARE=$_} }
```

### 对端首次提高速率通告

按 Base 5.0 §4.2.3 第 277 页，EP 的软件可以在确保在途事务安全后，指示 EP 在新一轮 Recovery 中首次通告更高速率。这里 EP 从 RcvrLock 起宣告 Gen3，保持到 RcvrCfg。RP 的均衡判断依 §4.2.6.4.4 使用 Configuration.Complete 和 Recovery.RcvrCfg 中获得的速率支持记录。

当本轮第一次收到连续八组满足条件的 TS2 时，RP 选择双方共同支持的速率。若新档位需要均衡，RP 先发完手上的普通 TS2，再切换到均衡 TS2。第 361 页的计数条件针对带变速位的 TS2。本实现选择从切换格式后重新计数，保证发给对端完整的均衡序列。原来的 RcvrCfg 总超时仍然有效。

[训练模块功能场景](../sim/tb_recovery_entry.sv)在每组的第一个时钟记录发送格式。32 位 PIPE 每组占四拍，分别让接收在四个不同位置完成。第一组输入直接收到八连，第二组在前 32 组中每四组损坏一组，直到第 40 组才满足连续条件。直接在组内切换时，接收相位 1 只能发出 31 组完整的均衡 TS2。按组切换后，八个场景都发出 32 组完整的均衡 TS2，进入 Gen3，报告一次带宽变化。

```powershell
foreach ($history in 1,2) {
    foreach ($phase in 0..3) {
        ./sim/run.ps1 recovery_entry -Parameters @{RESTORE=5; HISTORY=$history; RETURN_GEN=3; RX_BEAT=$phase}
    }
}
```

### 同时收到不同的速率提议

从 v0.176.0 起，每条通道在检查 TS2 时并行计算双方共同支持的最高速率。多条通道同拍满足条件时，有标准 TS2 则优先采用标准 TS2，同类取物理编号最低的通道。选定后保留速率通告，只有相同目标速率的新提议可以更新预设。这是本实现处理冲突通告的选择。连续接收、发送计数、预设等待和预编码条件分别依据 Base 5.0 §4.2.6.4.4 和 §4.2.2.5。

`tb_speed MIXED=1` 给通道 0 较慢的 EQ TS2，通道 1 同时给出标准 TS2。检查速率和带宽事件，较慢通道的预设不得写入目标档。首次进入 Gen5 时，标准 TS2 本身没有请求预编码。Gen1 到 Gen2、Gen3 和 Gen5 各计到 36 组 TS2，Gen2 到 Gen5 计到 44 组并在 EIEOS 后重新计数，Gen3 到 Gen4 和 Gen4 到 Gen5 各计到 132 组。

```powershell
./sim/run.ps1 speed -Parameters @{START=2; TARGET=5; MIXED=1}
./sim/run.ps1 speed -Parameters @{START=3; TARGET=4; MIXED=1}
```

用 Yosys 将整个训练状态机与 v0.175.0 比较，覆盖两种端口角色、五种通道数、三种 PIPE 位宽，最高速率均设为 Gen5。30 组配置的 46,524 个比较点全部通过。单独综合 ×16 主机端口的 32 位训练状态机，通用单元从 4,433 降至 4,424，最长组合路径从 64 级降至 57 级。数据仅描述该模块的通用逻辑结构。

## 均衡期间的 EIEOS 间隔

按 Base 5.0 §4.2.4.3 和 §4.2.6.4.2，接收机评估发送设置期间通过 TS1 请求延长连续训练码流。RP 在阶段 2、EP 在阶段 3 收到同一通道连续两组请求后，重新计数 32 组的常规间隔。独立计数器保证持续请求下每满 65536 个 TS1 仍会发送 EIEOSQ。Gen5 的 EIEOSQ 包含连续两组 EIEOS，已开始的第二组优先于新请求。

`tb_link` 在 Gen3 反接 ×2、Gen4 ×1 和 Gen5 反接 ×4 测量两个方向的连续训练长度并交换数据。`tb_training_interval` 检查 Gen2 的状态选择、Gen5 的最长间隔、双组之间切换请求及恢复常规间隔。`tb_recovery TAIL=1` 在 Gen2 取消切速时留下一个未结束的 TS2，检查其后仍发出两组进入电气空闲的 EIOS。
