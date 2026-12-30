# 版本记录

每个版本对应同名 Git 标签。功能项链接指向当前分支中的场景，复核历史版本时以相应标签中的代码和说明为准。

| 版本 | 已交付功能 | 对应的模块功能测试或说明 |
| --- | --- | --- |
| v0.380.0 | 独立 PIPE 对端逐拍限制返回槽释放量，满队后接收新页，检查 4 KiB 零编码、摘要、毒化首段和 BCM。Gen1 至 Gen5 的 EP 与 RP 共 660 份应答通过 | [十组整页读](docs/peer.md#返回槽满后重新接收整页读) |
| v0.379.0 | 请求端将 52 位应答信息和数据分开存储，按 DW 清除尾部。两种角色六档载荷核对 1,572 份结果，BCM、分段和编号跟踪四组归纳通过，74 个覆盖点全部可达 | [返回槽](docs/transaction.md#返回结果写入和绕回)、[形式验证](docs/transaction.md#请求端返回空间的形式验证) |
| v0.378.0 | 独立 PIPE 对端新增 `--elastic alias`。在两条通道相差 7 个符号时间时，让加扰后的写包连续出现九个 TS1 或 TS2 标识。Gen1、Gen2 两种角色的四组场景均读回正确的 4092 B，包含正反极性以及两组部分接线。 | [加扰后的数据与训练标识相同](docs/peer.md#加扰后的数据与训练标识相同) |
| v0.377.0 | 请求端的形式模型从首尾字节使能独立跟踪每一片的地址和剩余量，扩展到 4096 B 载荷、非末段边界和预留槽数。EP 与 RP 共四组配置通过基础检查和归纳，60 个覆盖点全部可达。 | [请求端的形式验证](docs/transaction.md#请求端返回空间的形式验证) |
| v0.376.0 | EP 事务层新增配置写与内存读同拍握手的功能场景。校验相邻字节写入、RCB 从 64 B 改到 128 B 再改回、两次复用 Tag 1 和 44 份交错返回。 | [同拍改写读完成边界](docs/transaction.md#配置写与读请求同拍改变边界) |
| v0.375.0 | 独立 PIPE 对端新增 `--reads split`。Gen1 至 Gen5 的 EP 和 RP 共十组在暂停取数时填满 64 个预留槽，核对整页读、首尾部分字节、交错返回、Tag 复用和 36 个分段的交付。三组使用接收器优化开发版。 | [整页读的预留空间与分段交付](docs/peer.md#整页读的预留空间与分段交付) |
| v0.374.0 | Gen3 ×2 降到 Gen1 ×1 后保留原重放进度，逐拍核对两种编码、实际重发时刻及包头和数据额度分别恢复的先后顺序。 | [跨编码重放](docs/data-link.md#跨编码重放与两类写入额度) |
| v0.373.0 | 两端按各自的 PIPE 握手换钟，连续两轮热复位和重新枚举后，验证旧数据与旧中止都不会影响新读。 | [热复位与旧应答](docs/integration.md#热复位后接收旧的主机应答) |
| v0.372.0 | 修复 RP 断链后旧应用应答可能被新读误用的问题。保留写入通路，区分旧的中止与当前连接的 CA，覆盖两次断链及 I/O 写。控制归纳与 EP、RP 共 65,664 个载荷比较点通过。 | [返回口约定和功能用例](docs/transaction.md#断链时尚未返回的应用应答)、[完成者证明](formal/completer.sv) |
| v0.371.0 | RP 接收四份不等长完成包，核对首尾字节使能、Tag 复用、32 槽刚好用满和多申请一槽时的等待。 | [应用暂停时的 18 份应答](docs/transaction.md#不等长完成包释放预留槽) |
| v0.370.0 | 验证 P1 分通道应答期间的 Gen2 降速检测，以及换钟时分段读超时与配置重发同时等待的状态。 | [P1 重检测](docs/phy.md#p1-应答期间重新启用端口)、[读超时](docs/transaction.md#换钟期间的分段读超时和配置重发) |
| v0.369.0 | Gen1、Gen2 在本地缩短 SKP 后接收电气空闲序列，9,800 组功能输入覆盖 K 位、单符号损坏和同拍双事件。独立主机补充 Gen5 ×16 初始化和配置请求。 | [电气空闲](docs/phy.md#gen1-和-gen2-的逐通道-skp-补偿)、[独立主机](docs/peer.md#ep-的设备号功能号与未实现寄存器) |
| v0.368.0 | 在截断事件后处理同拍接收的 Control SKP，逐物理通道记录裕量 CRC 和奇偶错误，并在等待电气空闲期间更新活动窗口。 | [接收与恢复](docs/phy.md#同拍第二个-control-skp-事件) |
| v0.367.0 | 独立 PIPE 对端在特性交换和两轮 InitFC 期间分别注入合法、损坏和越界的 ACK 或 NAK，核对状态与首包序号。 | [初始化检查](docs/peer.md#初始化期间的-ack-与-nak) |
| v0.366.0 | 同速重训练期间在 Gen2 的 TS1 和 Gen3 至 Gen5 的 EIEOS、同步头补偿拍送入反向确认，分段测量重放计时。 | [重训计时](docs/peer.md#gen2-至-gen5-的重训练确认时序) |
| v0.365.0 | 独立主机在 Gen1 至 Gen5 直连 EP，核对设备号 31 的配置读取、空寄存器、六笔 UR 及首次写前后的完成者标识。 | [配置访问](docs/peer.md#ep-的设备号功能号与未实现寄存器) |
| v0.364.0 | 在 DL_Feature 和 FC_INIT1 检查 ACK 与 NAK，按收尾拍屏蔽禁用期间的控制包，区分协议错误与坏 CRC。 | [初始化确认窗口](docs/data-link.md#初始化期间的确认窗口)、[功能场景](sim/tb_ack_init.sv) |
| v0.363.0 | 宽度协商超时后允许支持异步检测的 PHY 选用 P2，逐通道保留 Gen1 稳定期间的新活动，并核对 P1 分路应答。 | [检测与换钟](docs/phy.md#宽度协商失败后的接收检测)、[双通道证明](formal/p2.sv) |
| v0.362.0 | 区分 Gen5 ×16 单向断线后的解偏斜满载与溢出，核对断线相差一拍时的通道位图、降宽和唤醒 | [逐通道记录](docs/integration.md#单向断线时逐通道记录满载) |
| v0.361.0 | 独立对端在 RP 首组 TS1 内送入反向 ACK，核对正常确认、重复确认与跨重训的重放计时 | [重训计时](docs/peer.md#重训练开始时收到反向确认) |
| v0.360.0 | EP 读请求在途时改写 BDF，检查错误组合的丢弃、两份逆序完成和待处理状态 | [事务标识](docs/transaction.md#在途读取期间更新设备地址) |
| v0.359.0 | 独立 PIPE 对端在 Gen1 ×2 双向重放 512 笔写，核对 8、16、32 位接口的 RP 重发时刻、重复确认和整段读回 | [重放计时](docs/peer.md#双向重放期间的确认时限) |
| v0.358.0 | EP 核对四种零字节配置写与 BDF 更新，RP 核对首片 BCM 后的中止、预留释放和迟到包 | [配置写](docs/transaction.md#零字节配置写与设备地址)、[分段读中止](docs/transaction.md#首片修改字节计数后中止) |
| v0.357.0 | 按 PIPE 实际发送的 SDS 首拍决定如何转入热复位和链路禁用，并将训练状态机的三类事件放入对应转换分支。 | [SDS 和定向跳转](docs/phy.md#sds-首拍与热复位或禁用) |
| v0.356.0 | 修复 Gen1 ×2 在连续重复写下延误本地重放的问题。直发累计 ACK，核对低 MPS、降宽和双向丢失确认时的发送时限。 | [双向重放](docs/data-link.md#gen1-双向重放时给本地写包留出发送机会) |
| v0.355.0 | Gen2 Link Status 2 跟随有效通道的发射去加重。两轮合规测试均核对当前设置、下一轮预设和各通道的 PIPE 写入。 | [去加重读回](docs/phy.md#gen2-发射去加重的读回) |
| v0.354.0 | 独立 PIPE 对端在 Gen1 至 Gen5 验证 RP 读整页过程中恢复 MPS，核对两次 RAM 读取对应的四个完成包、有效字节和首包发送时刻。 | [整页拆包](docs/peer.md#整页应答途中恢复载荷上限) |
| v0.353.0 | 扩展 EP 与 RP 的读分段证明，覆盖单次取数后重新分包、最长 46 拍移位和每种角色 32,832 位的载荷等价检查 | [完成端控制与数据](docs/transaction.md#完成端如何拆分内存读) |
| v0.352.0 | 独立 PIPE 对端在整页完成包中插入反向短写，逐符号核对五代 ACK 时限、双向数据和额度 | [7 组计时](docs/peer.md#整页读回期间的反向确认) |
| v0.351.0 | Gen1 大包反向传输时提前安排 ACK，合并当拍确认并限制成对流控更新的抢占，覆盖三种 PIPE 位宽、连续短读和重放 | [引脚计时与仲裁上界](docs/data-link.md#gen1-大包后的累计确认) |
| v0.350.0 | 从双 COM 后的 4 或 8 个符号排除训练候选，提前交付已确定的 SKP 和后续数据，保留失锁顺序 | [Gen1 与 Gen2 补偿](docs/phy.md#gen1-和-gen2-的逐通道-skp-补偿) |
| v0.349.0 | 并行计算链路训练中的两路速率，合并扰码种子选择和变速入口条件，150 组参数通过等价检查 | [训练速率记录](docs/phy.md#从连续八组-ts2-记录速率) |
| v0.348.0 | 独立 PIPE 对端在九组链路中检查配置读 UR、CA 的独立记录与 Tag 复用，验证两种角色在 Gen4 和 Gen5 延长均衡后等到全部通道连续两组清零 | [桥状态](docs/peer.md#配置读失败后的桥状态与-tag-复用)、[均衡延长](docs/peer.md#retimer-延长均衡的结束条件) |
| v0.347.0 | 缩短双 COM 的跨通道判定等待，给累计 ACK 和流控更新保留发送机会。Gen1 ×16 同速重训后，返回方向空闲时 ACK 从 64 降至 32 个符号时间，持续写入时为 40。 | [独立对端计时](docs/peer.md#同速重训后的累计确认)、[仲裁证明](docs/data-link.md#训练之后的确认与流控竞争) |
| v0.346.0 | 超出接收槽的带毒写请求和完成包保留 PCI 奇偶错误事件。独立 PIPE 对端核对 ACK、NAK、写保护、状态清除与原请求分段完成。 | [超槽包](docs/peer.md#超过接收槽的毒化包) |
| v0.345.0 | Gen1、Gen2 在完整帧结束与 SKP 到期同拍时直接交接。进入 L1 期间遇到累计 ACK，消除额外一拍空闲，×8、×16 的八种组合最长空闲均为 6 个符号时间。 | [电源管理和确认](docs/data-link.md)、[逐符号检查](sim/tb_pm_gap.sv) |
| v0.344.0 | 独立 PIPE 对端核对 Gen3 至 Gen5 最后一组 SKP 的增删和尾标记，九组配置完成 105 次读写，逐字节核对 13,440 B。 | [高速补偿](docs/peer.md#高速接口上的最后一组-skp) |
| v0.343.0 | Gen3 至 Gen5 区分只剩尾部的 SKP 和 SDS，接纳本地额外插入的一组并保留空拍上的状态，核对扰码和奇偶检查 | [本地补偿](docs/phy.md#gen3-至-gen5-的本地-skp-增减) |
| v0.342.0 | 独立 PIPE 对端在 Gen1/2 分通道补偿到零或六个 SKP，长写包跨过两次调度后连续补发，检查累计应答和整笔读回 | [连续 SKP](docs/peer.md#长写包之后的连续-skp) |
| v0.341.0 | Gen1/2 按通道区分两级 Retimer 与本地 PHY 的 SKP 增减，保留裸 COM 后的数据和真实训练组，覆盖 ×16 同拍双包与队列失锁排空 | [补偿与训练](docs/phy.md#gen1-和-gen2-的逐通道-skp-补偿) |
| v0.340.0 | 记录 Gen1 缓冲电气空闲后两种唤醒方向，以及 Gen4 ×8 缓存溢出、接回线路、休眠和重新枚举的组合验证 | [唤醒](docs/phy.md#电气空闲指示早于接收数据)、[接回与重枚举](docs/integration.md#缓存刚好填满和实际溢出) |
| v0.339.0 | 按 Gen1 EIOS 的四字符边界处理 PIPE 错误，保留跨拍的最后一个字符，消除尾部 EDB 误报 | [接收边界](docs/phy.md#第四个字符上的接收错误)、[有界检查](formal/idle_entry.sv) |
| v0.338.0 | 给 RP 到 EP 的数字通道增加可调延迟，验证 Gen4 ×8 单向断线时缓存刚好填满和实际溢出两种结果 | [缓存边界](docs/integration.md#缓存刚好填满和实际溢出) |
| v0.337.0 | 独立 PIPE 对端在五代双角色下检查前缀拒收、同序号重发、BAR 数据和在途 Tag，跨多拍的请求和中断保持到实际握手 | [前缀与应答顺序](docs/peer.md#不支持的-tlp-前缀) |
| v0.336.0 | 恢复连线后检查软件重训练保持半宽，验证带宽状态和中断清除，Beacon 唤醒并重新检测后恢复全宽 | [重新接线](docs/integration.md#重新接线后的通道宽度) |
| v0.335.0 | Gen1 按各通道有效拍接收空闲前的数据和缓冲错误，识别 EIOS 后屏蔽同拍余字节与后续杂波，重新锁定后恢复。 | [接收与唤醒](docs/phy.md#电气空闲指示早于接收数据)、[按通道复位](docs/phy.md#按通道复位弹性缓冲) |
| v0.334.0 | 双端事务层验证带处理提示的内存读写，检查字节使能、跨 128 字节边界后的成功与中止完成包，以及 10 位 Tag 和属性。 | [处理提示](docs/transaction.md#请求中的处理提示) |
| v0.333.0 | 区分桥下游与本功能的电源切换等待。验证 D3hot 返回 D0 的首拍 BAR 写、MSI 及 RP 本地配置读取。 | [D0 首拍访问](docs/integration.md#返回-d0-后的首次访问) |
| v0.332.0 | Gen1、Gen2 修改型码型接收在符号掉锁时丢弃半段匹配，保留正常暂停期间的历史和已累计的错误数。 | [双通道错误报告](docs/phy.md#修改型码型的锁定和暂停) |
| v0.331.0 | RP 响应对端先发的同速恢复、L1 唤醒及升速请求。按目标速率执行软件均衡，低档反提议保留已训练系数。 | [软件均衡](docs/phy.md#从对端发起的恢复中执行软件均衡)、[唤醒和中断](docs/integration.md#从-l1-唤醒后发起重训练) |
| v0.330.0 | 独立 PIPE 对端对齐双方第 32 组尾拍，逐档核对升速期间的 TS2、EIEOS 和 EIOS。 | [外部间隔检查](docs/peer.md#升速时核对首个-ts2-的间隔) |
| v0.329.0 | 修正 Recovery.RcvrCfg 首个 TS2 与本端第 32 组相遇时的 EIEOS 间隔，检查两种角色和两种相位。 | [恢复期间隔](docs/phy.md#恢复时的首个-ts2-与-eieos) |
| v0.328.0 | 并行判定 DLLP 校验和交付，合并反接编号减项，调整 TS 对齐条件。Gen5 ×16 结构最长路径缩短一级。 | [接收路径等价验证](docs/data-link.md#dllp-校验和接收路径) |
| v0.327.0 | 修复双端台架对解偏斜器的旧信号引用，按当拍是否出队区分块边界失配与缓存溢出。 | [丢失 SKP](docs/phy.md#双端丢失-skp-的检查) |
| v0.326.0 | 独立 PIPE 对端通过 Control SKP 和配置读回核对连续清错、延迟停止与七次 PHY 写入。 | [独立清错场景](docs/peer.md#连续清错和停止的独立核对) |
| v0.325.0 | 裕量清错等待本次 PHY 写应答和零报告，处理停止、连续请求、换速和断链的交接。 | [应答顺序与形式验证](docs/phy.md#清错与停止的应答顺序) |
| v0.324.0 | 通过独立 PIPE 对端检查两种端口收到损坏 SKP 后的同速恢复、通道记录、完成包标识与内存数据 | [独立对端检查](docs/peer.md#skp-中途损坏后的同速恢复) |
| v0.323.0 | 保留坏 SKP 之前的完整数据，阻断截断处的下一块，按已接收标记记录迟到的物理通道错误 | [SKP 接收顺序](docs/phy.md#skp-损坏与先前数据的交付) |
| v0.322.0 | 在最后一组 TS2 结束时先发送已排期的标准 SKP，保持 Gen4 和 Gen5 的 Control SKP 与 SDS 相邻 | [发送排期](docs/phy.md#训练结束时的-skp-排期) |
| v0.321.0 | 在解偏斜缓冲区并行判定溢出和队首冲突，覆盖五种通道数与三种位宽的状态及输出等价检查 | [解偏斜缓存](docs/phy.md#解偏斜缓存的顺序与容量) |
| v0.320.0 | 并行判断 Gen1 和 Gen2 的有序集起点与待补 IDL，缩短字节保留路径，核对三种 PIPE 位宽的输出与下一拍状态 | [控制器组合路径](docs/phy.md#控制器组合路径) |
| v0.319.0 | 从原始状态位验证两种端口的失败完成包，覆盖越界 Tag 和正在等待发送的 CRS 重发，清除形式模型中总线号的组合环路警告 | [32 Tag 验证](docs/transaction.md#失败完成包的格式检查) |
| v0.318.0 | 让 Gen1/2 收包错误与对应符号一起解偏斜，保留前一包、为中断的包发 NAK，避免重复设置已清除的 Lane Status | [物理接收](docs/phy.md#gen1-和-gen2-的接收错误定位)、[独立验证](docs/peer.md#写包边界和通道错误) |
| v0.317.0 | 分开判断 NAK 和重放到期，缩短符号边界到发包口的组合路径，三种 PIPE 位宽共通过 129,540 个等价点 | [重放判定](docs/data-link.md#并行判定-nak-和重放到期) |
| v0.316.0 | 先检查失败完成包的带数据格式，避免 Tag 或请求者 ID 不符时漏报 Malformed，保持排队中的配置重试 | [格式与重试](docs/transaction.md#失败完成包的格式检查) |
| v0.315.0 | 检查 Gen5 ×8 和 ×16 在 EDS 前连续收包、坏包重发、EDB 作废与应用取走数据后的额度归还 | [接收场景](docs/data-link.md#数据块末尾的接收与重发) |
| v0.314.0 | 按旧固件兼容建议设置 L0s 退出延迟，覆盖两端能力读回和公共时钟位 | [L0s 和公共时钟](docs/transaction.md#l0s-和公共时钟) |
| v0.313.0 | 按实际 PIPE 字节验证发送系数提交、跨速率时钟切换与确认延迟下的就绪时刻 | [系数就绪的形式验证](docs/phy.md#写确认与系数就绪的形式验证) |
| v0.312.0 | 完整带毒包超过 MPS 时仍记录传统 PCI 奇偶错误，保留格式错误处理及在途读 | [超限带毒包](docs/transaction.md#超出-mps-的带毒数据) |
| v0.311.0 | 独立 PIPE 对端核对主机读回中途下调载荷上限，覆盖 Gen1 ×1、Gen4 ×2 及 Gen5 ×16 | [从应用读到线上分段](docs/peer.md#主机读回途中降低载荷上限) |
| v0.310.0 | 均衡应答按 404h 提交时刻等待设置稳定，写确认较晚时仍正确拒绝或接受后续同值请求 | [两条通道的应答时序](docs/phy.md#等到发送系数生效再更新应答) |
| v0.309.0 | 主机降低载荷上限后复用已读数据生成多份完成包，按组包时的上限分段并验证请求端同拍准入 | [主机在读请求中途调整 MPS](docs/transaction.md#主机在读请求中途调整-mps) |
| v0.308.0 | 核对 Gen3 和 Gen5 缩宽后的逐通道均衡设置、评分次数及双端读回 | [运行中通道丢失](docs/integration.md#运行中通道丢失) |
| v0.307.0 | 验证设备端配置读写完成包在背压下保持完整的 10 位 Tag、身份和长度 | [配置读写与状态证明](docs/transaction.md#保留配置阶段的接收错误) |
| v0.306.0 | 按通道等发送系数生效后再回报，保持前一组 TS1 的拒绝位、预设与系数一致 | [均衡时序](docs/phy.md#等到发送系数生效再更新应答)、[独立对端](docs/peer.md#实测第一组均衡回报) |
| v0.305.0 | 根端口按入队时的桥窗口判定上行读与 I/O，保留每笔请求的路由结果 | [满队与地址证明](docs/transaction.md#排队的上行读写与总线主控位)、[独立对端](docs/peer.md#排队期间改写桥地址窗口) |
| v0.304.0 | 并行计算 DLLP 校验与 TLP 发送许可，保持发送顺序和帧格式 | [仲裁与六档载荷证明](docs/data-link.md#控制包校验与数据包仲裁并行) |
| v0.303.0 | 切速时等每通道发送系数写完并生效，迟到确认跨过 Detect 时保护 Gen1 首组训练序列 | [PIPE 消息与双端计时](docs/phy.md#切速期间的发送系数与写确认) |
| v0.302.0 | 发送端共用加扰结果，接收端消去成对异或，缩短通道数据路径 | [六组等价检查与结构比较](docs/phy.md#gen3-至-gen5-的加扰与预编码) |
| v0.301.0 | 重放末帧内收到重复 NAK 时保留计时，允许宽接口在无重试请求时同拍接入新包 | [重放时序与验证](docs/data-link.md#降宽后在重放途中再次超时) |
| v0.300.0 | 将双角色四入口队列证明扩展到 256 B，逐槽核对入队 MPS 与出队时的长度分类 | [队列证明](docs/data-link.md#接收队列的形式验证) |
| v0.299.0 | 记录异宽反接链路的队列与唤醒实测，以及 32 Tag 配置重试改型的综合结果 | [反接与唤醒](docs/integration.md#反接链路上的窗口变化和唤醒)、[配置重试](docs/transaction.md#配置重试期间改写总线编号) |
| v0.298.0 | EP 返回旧速率后先恢复调好系数，收到新的均衡请求再选合法起始预设并保持跨态 TS1 内容 | [返回旧速率](docs/phy.md#返回旧速率后由对端重新发起均衡) |
| v0.297.0 | 带毒配置写和 AtomicOp 返回 UR 时记录不可纠正错误，同拍的独立 Posted 错误仍按各自使能上报 | [带毒 UR](docs/transaction.md#带毒配置写或-atomicop-同时触发-ur) |
| v0.296.0 | EP 写入沿用到达时的内存使能与 BAR0，应用暂停期间保持队头并按先后顺序完成配置写 | [EP 地址与排序](docs/transaction.md#设备端排队写入与-bar0-变化) |
| v0.295.0 | 两套事务层联合检查 D3hot、桥热复位、两档均衡请求独立清除与基本复位 | [配置保留](docs/transaction.md#两端配置的电源与复位顺序) |
| v0.294.0 | 按 Configuration.Complete 本状态首个有效 TS2 重启 EIEOS 间隔，排除前态末拍延迟上报的序列 | [EIEOS 间隔](docs/phy.md#重新配置时的首个-ts2-与-eieos) |
| v0.293.0 | 按实际发送首拍计入完整 TS1 与 TS2，覆盖部分通道超时、节流空拍和端点继承的接收资格 | [初次建链](docs/phy.md#初次建链时的完整训练序列) |
| v0.292.0 | 完成包和 Non-Posted 请求按入队时的载荷上限处理，配置降档后保留在途 Tag 和正确的奇偶状态 | [接收队列](docs/data-link.md#排队期间的载荷上限) |
| v0.291.0 | 按缩宽后保留通道的连续两组 TS1 区分管理与自主变化，核对独立中断使能和写 1 清除 | [缩宽中断](docs/transaction.md#缩宽时的两组-ts1-与中断) |
| v0.290.0 | EP 按入队时的 MPS 检查排队写入，降档期间保持合法请求并区分毒化与超长包 | [设备端接收](docs/transaction.md#设备端排队期间变更-mps) |
| v0.289.0 | 恢复时只计首组请求之后完整发送的 TS2，独立对端核对 EIOS 后的空拍和本轮 SDS | [恢复应答](docs/phy.md#恢复训练时只计完整的-ts2) |
| v0.288.0 | 保留 L1 协商期间写入的重训练命令，区分 L2 关机、唤醒途中断链和重连后的新请求，按实际完成时刻通知主机 | [休眠与重训练](docs/integration.md#休眠握手期间写入重训练命令) |
| v0.287.0 | 发送 NAK 后保留重复包的累计 ACK。Gen5 ×16 同拍接收坏包和重复包，核对暂停恢复后两份应答与四笔竞争写入的顺序 | [接收与发送次序](docs/data-link.md#坏包与重复包同时到达) |
| v0.286.0 | 按均衡阶段实际等待拍计算双端仿真预算，断链时同步清除训练次数。验证 99 μs 往返延迟下的逐代均衡、重新枚举和 DMA | [长延迟均衡](docs/integration.md#长延迟均衡和唤醒后的重新训练) |
| v0.285.0 | 根端口收到 CRS 后按最新总线窗口重发。同一笔配置访问可切换 Type 或本地结束，保留其他在途 Tag。通过并发场景及 32 Tag 证明 | [改写总线编号](docs/transaction.md#配置重试期间改写总线编号) |
| v0.284.0 | 完整带毒写请求同时触发格式错误时保留 PCI 奇偶记录，按包选择错误上报。EP 与 RP 的 18 个场景覆盖摘要长度、跨页和同拍独立错误 | [带毒写请求](docs/transaction.md#毒化写请求和格式错误) |
| v0.283.0 | 按块尾剩余空间安排 EDS。允许 LCRC 和 EDS 同拍发完，下一块立即插入 SKP，核对三种 PIPE 位宽和独立对端的三笔写入 | [同拍收尾](docs/data-link.md#同一拍发送包尾和-eds) |
| v0.282.0 | 链路降宽后整轮重放跨过超时时限时，发完当前帧就从最早未确认的包重发。256 槽场景中两轮间隔从 37,789 降至 27,117 个符号时间 | [重放途中再次超时](docs/data-link.md#降宽后在重放途中再次超时) |
| v0.281.0 | PCLK 切换时分别累计普通请求和配置访问的期限，验证配置重发与应用超时分离 | [混合请求、真实时间与计时证明](docs/transaction.md#换钟期间的完成超时) |
| v0.280.0 | 支持带 P2 异步检测能力的 PHY，从持续 Beacon 或 Polling 信号恢复，保留 P1 空闲路径 | [握手、复位和重试](docs/phy.md#p2-异步接收检测)、[双端唤醒与重新枚举](docs/integration.md#持续载波下的重新建链) |
| v0.279.0 | 链路已在最高速率时区分同速写入、屏蔽管理通知和真实升降速，核对 INTx 和 MSI | [主机端带宽中断](docs/integration.md#重写当前速率与真实变速的中断) |
| v0.278.0 | 均衡等待覆盖快钟和跨门限的 TS1，长往返延迟下为 PHY 评分保留时间 | [稳定门限和补偿空拍](docs/phy.md#均衡等待的时钟偏差与补偿空拍) |
| v0.277.0 | 为接收端裕量步进预留时钟偏差与状态更新时间，慢钟下在 100 ms 内结束准备 | [步进时限与迟到应答](docs/phy.md#裕量步进的准备期限) |
| v0.276.0 | 两类流控更新同时待发时，给第二份保留一次优先机会，避免再等一整包数据 | [更新延迟与调度证明](docs/data-link.md#两类额度同时用尽时的更新延迟) |
| v0.275.0 | 增强环回进入均衡时清除当前速率的旧结果，保留其他速率的状态 | [逐级升速到 Gen5 后进入环回](docs/phy.md#增强环回清除本速率的均衡结果) |
| v0.274.0 | 均衡首拍清除命令与当前速率的请求，防止高字节写入重复触发均衡 | [配置接口与 MSI](docs/transaction.md#均衡开始时的命令与中断) |
| v0.273.0 | 热复位期间分别切换两端 PIPE 时钟，验证从 Disabled 到首次检测的分通道应答 | [异速热复位](docs/phy.md#热复位期间两端分别切换时钟)、[P1 形式验证](docs/phy.md#从-disabled-到首次接收检测的形式验证) |
| v0.272.0 | 为训练时限预留 PCLK 偏差，区分异速下的电气活动和数据有效 | [时钟预算与测量](docs/phy.md#时钟偏差与训练计时) |
| v0.271.0 | 设备在 D3hot 连续配置读之间仍可进入 L1，先交付写完成包再暂停新包 | [电源状态轮询](docs/integration.md#在-d3hot-连续读电源状态) |
| v0.270.0 | 主机断链时若写入队列全满，等腾出接收空间后再训练，按时发出首组 InitFC1 | [连续两次断链](docs/integration.md#连续两次断链) |
| v0.269.0 | 禁用后用 Gen1 的同步采样判定空闲，逐通道识别唤醒并等待全部 P1 应答 | [单通道唤醒与检测](docs/phy.md#进入-p1-前的通道检查) |
| v0.268.0 | 按首次共同速率决定 EP 是否等待下行首包，均衡失败回退后仍保持正确顺序 | [控制包启动顺序](docs/phy.md#均衡失败后仍由主机先发控制包) |
| v0.267.0 | 五代 ×16 接收场景逐项拒收 132 种前缀及格式编码，检查相邻读包、累计确认与额度 | [三包连续接收](docs/data-link.md#连续三包中只拒收中间一包) |
| v0.266.0 | Gen3 至 Gen5 均衡应答按每条通道实际发出的 TS1 保留预设编号 | [预设拒绝和系数应答](docs/phy.md#系数应答沿用上一次发出的预设编号) |
| v0.265.0 | 完成包与原请求不符时保留完整毒化载荷的 PCI 奇偶记录，核对两种端口的 24 个错误包 | [多种错误同时出现](docs/transaction.md#完成包同时出现多种错误) |
| v0.264.0 | 区分 Detect 最短驻留与一致性测试的空闲上下限，覆盖物理换钟和确认错开的情况 | [实测时间与平台预算](docs/phy.md#detect-和一致性测试期间换钟) |
| v0.263.0 | 在线重配置期间忽略保留位，保留 Gen5 增强行为和均衡状态 | [配置空间 1ACh](docs/phy.md#在线重配置期间的增强控制字段) |
| v0.262.0 | 形式验证两种端口取用合格 TS2 的速率，覆盖通道错峰、同拍更新和超时保留 | [速率记录证明](docs/phy.md#从连续八组-ts2-记录速率) |
| v0.261.0 | 热复位后等对端发送结束再进入 P1，验证双方自然恢复到 L0 | [反接 ×4 和 ×8](docs/phy.md#热复位后等待对端空闲) |
| v0.260.0 | 独立 PIPE 主机覆盖 Gen1 至 Gen5 的写入背压、读结果排序和额度归还 | [五组传输结果](docs/peer.md#写入受阻时返回读结果) |
| v0.259.0 | 配置重试等待发送时清除相应在途标志，电源管理继续等访问结束 | [配置重试与在途状态](docs/transaction.md#配置重试期间的在途状态) |
| v0.258.0 | 首次配置和恢复时，从连续 8 组匹配 TS2 记录速率，隔离随后零散的通告 | [速率与均衡](docs/phy.md#从连续八组-ts2-记录速率) |
| v0.257.0 | Recovery.Speed 换钟时按新旧周期分别保证空闲下限与 1 ms 上限，覆盖确认晚到和降频许可压在最后一拍的情况。 | [换钟确认](docs/phy.md#换钟确认晚于实际切换) |
| v0.256.0 | 记录 Gen5 ×16 完整主机等待、两类流控更新和电源管理结果，以及 Gen1 ×2 三段 100 ms 的连续断链交付。 | [全宽链路](docs/integration.md#gen5-全宽端口的完整等待)、[连续两次断链](docs/integration.md#连续两次断链) |
| v0.255.0 | 按完成包入队时刻判断超时，应用按较早的 Posted 写入顺序接收结果。RP 跨断链保留已校验的配置响应。 | [期限与交付](docs/transaction.md#按到达时间判定超时)、[连续两次断链](docs/integration.md#连续两次断链) |
| v0.254.0 | 补录三组历史场景的完整主机等待、双向写入和逐笔中断。Gen4 ×4 和 Gen5 ×8 还完成了断电重启及第二轮枚举。 | [长时主机仿真](docs/peer.md#完整等待后交替写入和中断) |
| v0.253.0 | 独立 PIPE 对端注入 00 和 11 同步头，核对两笔写入、同速恢复、无额外 NAK 和 32 字节连续读回。 | [同步头与恢复](docs/peer.md#未定义同步头与同速恢复) |
| v0.252.0 | EDS 后部分通道收到数据块时，将对应物理引脚记录到 Lane Error Status，保留原有恢复请求。 | [混合块的通道记录](docs/phy.md#eds-后只有部分通道收到数据块) |
| v0.251.0 | RP 把应用的配置访问总期限和每次重发的完成超时分开，等待重发期间避免误报，已发出的请求保留原 Tag。 | [配置重试的两种期限](docs/transaction.md#配置重试的两种期限) |
| v0.250.0 | 环回进入时从有效空闲采样起留足 2 ms，升频确认延迟多个时钟也按较短周期计时。 | [环回换钟](docs/phy.md#进入环回时等待换钟) |
| v0.249.0 | 热复位收到应答或等到超时后，发完最后一组 TS1 和对应速率的 EIOSQ，再进入 Detect。 | [热复位计时与发送](docs/phy.md#热复位计时) |
| v0.248.0 | 按通道对齐顺序报告未定义同步头，保留前一块收齐的包。独立的弹性缓冲故障仍立即处理。 | [同步头和接收顺序](docs/phy.md#通道错开时收到未定义同步头) |
| v0.247.0 | 中止休眠时记住单拍恢复请求，为 PHY 留足进入和保持电气空闲的时间。等待窗内收到对端 EIOS 仍完成休眠。 | [五代双端检查](docs/integration.md#对端还未进入空闲时中止休眠) |
| v0.246.0 | 环回退出时保持受测通道到首个有效空闲拍，从该拍起留足 2 ms。 | [环回退出时序](docs/phy.md#在发送空拍中退出环回) |
| v0.245.0 | Gen5 ×16 下并行计算控制包、收包边界和通道选择，EP 与 RP 的最长通用组合路径均从 56 级降到 54 级。 | [收发组合路径](docs/data-link.md#发送仲裁与接收定界的组合路径) |
| v0.244.0 | 独立 PIPE 对端首次从 Gen1 提议 Gen3。逐通道核对普通与均衡 TS2 的切换、数据链路保持和配置读，覆盖 ×4 和反相 ×1。 | [设备端首次通告 Gen3](docs/peer.md#设备端首次通告-gen3) |
| v0.243.0 | 对端首次在 Recovery 提高通告时，根据新收到的八连 TS2 启动均衡。等待本地序列发完再切换格式，八种到达时序均发出完整响应。 | [首次提高速率通告](docs/phy.md#对端首次提高速率通告) |
| v0.242.0 | 外部 ASPM 请求被 Recovery 打断时，RP 撤销尚未交给数据链路的拒绝，已交接的消息继续按原序号重放。 | [拒绝消息与重放](docs/data-link.md#恢复打断低功耗拒绝) |
| v0.241.0 | RP 响应对端恢复的速率通告时，按历史与当前上限准备均衡 TS2。保留连续已均衡档位，直升 Gen5 后同速恢复继续通告 Gen5。 | [对端重新通告速率](docs/phy.md#对端重新通告速率) |
| v0.240.0 | 收到 EQ TS2 的保留预设编号时，RP 按本地 P4 发送 Phase 1，EP 保留原号回显。用双角色模型检查动态 PHY 系数和全部 16 个编号。 | [保留预设编号](docs/phy.md#收到保留预设编号时的选择) |
| v0.239.0 | 双端验证训练期间写入的发送电压。Gen3 ×2 两条通道在 64 ns 提交，Gen5 ×4 四条通道在首次启动和断电重启时均为 32 ns。 | [逐通道提交时间](docs/phy.md#发送电压设置) |
| v0.238.0 | 双方已协商缩放时，即使 VC0 初始化倍率全为零，也检查后续 UpdateFC 的倍率字段。同拍的正确更新仍可生效。 | [初始化倍率为零时的更新](docs/data-link.md#初始化倍率为零时的更新) |
| v0.237.0 | 发送电压仅在进入 Polling.Configuration 时清零，保留随后按字节写入的档位。五种代际上限的 RP 功能场景和 50 种配置的读回与输出证明通过。 | [发送电压设置](docs/phy.md#发送电压设置) |
| v0.236.0 | 保留 Retimer 先应答时尚未送往本地 PHY 的广播清错请求，返回 L0 后先清错再启动后续测量。补齐 eq_feedback 脚本的 PIPE 消息总线依赖。 | [广播清错](docs/phy.md#广播清错与本地停止交错)、[模块运行脚本](sim/run.ps1) |
| v0.235.0 | 均衡评分或评估窗口结束与第二次拒绝同拍时保留应答。按 PIPE 顺序报告无效请求并重评上一个有效设置。 | [均衡反馈](docs/phy.md#对端拒绝与评估窗口结束) |
| v0.234.0 | 根端口按 Posted 顺序处理关机应答后再确认进入 L2/L3 Ready。补充双端 D3hot、D0 切换与完整主机等待。 | [关机顺序](docs/integration.md#关机应答与先到的写请求)、[桥电源切换](docs/integration.md#双端桥电源切换) |
| v0.233.0 | 接收静默计时从首次 L0 开始，发送暂停时保留更新次序。独立对端在两档 PCLK 下均观察到 240 μs 恢复、重新训练、升速及配置读回。 | [静默超时](docs/data-link.md#控制包静默后的自动恢复)、[首次 L0](docs/peer.md#首次进入-l0-后的静默) |
| v0.232.0 | 区分厂商定义消息的合法路由与未定义组合，保留毒化数据的奇偶错误记录。288 组事务层场景及两类状态独立清除通过。 | [消息路由与错误上报](docs/transaction.md#厂商定义消息的路由和毒化数据) |
| v0.231.0 | 翻译请求的 UR 保留 RO 并清零 No Snoop，普通读仍回送两项属性。按地址宽度、请求类型和属性检查 16 组完整包头。 | [未支持的地址翻译请求](docs/transaction.md#未支持的地址翻译请求) |
| v0.230.0 | 按实际发包时的队尾排除旧完成包，覆盖超时后的 Tag 复用、CRS 重发和满队列同拍出入。EP 与 RP 的 32 Tag 证明均通过。 | [发包与收包顺序](docs/transaction.md#发出新请求前已经收到的完成包) |
| v0.229.0 | 根端口进入 D3hot 后在本地处理下游访问和等待重发的配置请求，保留在途读的完成路径。 | [桥电源状态与下游请求](docs/transaction.md#根端口处于-d3hot-时的下游请求) |
| v0.228.0 | P1 接收检测期间，所有通道保持同一请求，逐路采样结果，最后一条应答后才处理已排队的 P0 命令。 | [多通道接收检测](docs/phy.md#多通道接收检测)、[时序证明](formal/pipe.sv) |
| v0.227.0 | 并行处理通道重排、预编码、环回退出与接收包头。Gen5 ×16 两种角色的最长通用组合路径从 61 级降至 56 级，五代环回命中 24 个覆盖点。 | [综合条件与结果](docs/phy.md#控制器组合路径)、[环回证明](formal/loop_exit.sv) |
| v0.226.0 | 增强环回按通道选择发送预设，切速后读取新系数。均衡过程中第二组匹配的拒绝与 PHY 好评同拍时继续尝试下一项。 | [环回预设](docs/phy.md#受测通道与干扰通道的发送预设)、[拒绝与评分](docs/phy.md#对端拒绝与本端评分同时到达) |
| v0.225.0 | 逐通道确认 P1 和 P2 期间保留本地与远端唤醒。Gen5 ×4 反向接线验证单拍唤醒、Beacon、重新枚举与 BAR、DMA 读写。 | [进入低功耗时的唤醒](docs/integration.md#进入-p1-或-p2-时的唤醒) |
| v0.224.0 | 合并双向重放时的重复 ACK，给到期重传留出发送机会 | [双向重放](docs/data-link.md#双向重放期间的重复确认)、[发送顺序](docs/data-link.md#控制包和数据包的发送顺序) |
| v0.223.0 | 根端口为直连总线上缺失的设备返回本地 UR，并由外部主机逐个探测 | [配置路由](docs/transaction.md#直连总线上的配置访问)、[外部主机](docs/peer.md#外部主机枚举双端控制器) |
| v0.222.0 | 修正训练时的连续控制请求判定和禁用序列计数，验证三种位宽下的切速时限 | [连续请求](docs/phy.md#同一通道上的连续控制请求)、[禁用序列](docs/phy.md#禁用后重新检测)、[切速计时](docs/phy.md#切换速率时的电气空闲窗口) |
| v0.221.0 | 同时超时时暂缓复用接收队列中仍有旧完成包的 Tag，其他 Tag 继续发出新请求 | [标签复用](docs/transaction.md#同时超时后的-tag-复用)、[双端超时](docs/integration.md#两笔读请求同时超时) |
| v0.220.0 | 按 PIPE 实际有效边沿核对切速空闲窗口，补足最短等待并预留返回首拍的时间 | [切速时序](docs/phy.md#切换速率时的电气空闲窗口) |
| v0.219.0 | 防止持续高等级错误阻塞其他待发消息，正确拒绝含非零页内字段的地址翻译请求 | [消息调度](docs/transaction.md#连续错误的消息调度)、[翻译请求](docs/transaction.md#未支持的地址翻译请求) |
| v0.218.0 | 修正均衡超时后重新升速、对端与软件同时请求测试模式、环回掉锁后的退出计数 | [均衡重试](docs/phy.md#均衡超时后的再次升速)、[测试模式](docs/phy.md#对端和软件同时要求进入测试模式)、[环回](docs/phy.md#环回从端) |
| v0.217.0 | 按数据流先后处理 EDS 和非法有序集，保留已完成的 TLP 与 DLLP，合并同一事件的错误上报 | [接收顺序](docs/phy.md#eds-后的非法有序集)、[同速恢复](docs/peer.md#eds-后非法有序集与完整恢复) |
| v0.216.0 | L1 唤醒后等实际重训练完成再通知主机，EP 重新建链时恢复只读通道预设 | [唤醒与重训练](docs/integration.md#从-l1-唤醒后发起重训练)、[通道预设](docs/phy.md#重新建链后的通道预设) |
| v0.215.0 | PIPE 按代际保存对端 FS/LF，修正应答延迟时的评估启动和终止顺序，切换裕量位置时清零采样计数 | [均衡与延迟应答](docs/phy.md#延迟确认时的均衡控制)、[步进计数](docs/phy.md#新测量位置的采样计数) |
| v0.214.0 | RP 为排队的 Non-Posted 请求保存接收时的总线主控位，验证在途读和 I/O 写的完成状态 | [排队与配置切换](docs/transaction.md#排队的上行读写与总线主控位) |
| v0.213.0 | 在进入 RcvrCfg 时重新判定 TS2，修正换速回退与均衡请求过早上报 | [入口时序](docs/phy.md#进入-rcvrcfg-后的第一组-ts2) |
| v0.212.0 | 区分最后一拍到达的合法 NAK 与真正的重放超时，逐位宽核对重复 ACK、无效 NAK、序号回绕和扩展时限 | [重放截止拍](docs/data-link.md#nak-恰好在重放期限到达) |
| v0.211.0 | 按独立逐位模型核对 Gen3 至 Gen5 加扰状态及数据块收发，加入 Gen5 预编码、变长 SKP 和 Gen4 休眠定时记录 | [加扰与预编码](docs/phy.md#gen3-至-gen5-的加扰与预编码)、[双端时钟](docs/integration.md#双端仿真的时钟周期) |
| v0.210.0 | 在收齐 SKP 尾部后比较并清除奇偶值，损坏或中断时保留累计值。覆盖 45 组合法格式及 12 种损坏情形 | [完整尾部与错误寄存器](docs/phy.md#截断-skp-后的奇偶检查) |
| v0.209.0 | 修复 8 位 PIPE 在 SKP 截断后误报奇偶错误，覆盖正常停拍与重新对齐，归纳核对三种接口位宽 | [通道错误记录](docs/phy.md#截断-skp-后的奇偶检查) |
| v0.208.0 | 双端仿真跟随生效的 PCLK 产生时钟，逐拍检查 L0 周期，并核对主机等待与 L1 定时的仿真时间 | [时钟与主机等待](docs/integration.md#双端仿真的时钟周期) |
| v0.207.0 | 独立 PIPE 对端可直接驱动预编译的本机程序，训练前核对 18 项设置。共用一个 ×8 RP 覆盖五代速率，×16 EP 仅接高八条通道 | [编译与运行](docs/peer.md#复用已编译的仿真程序)、[独立对端](sim/peer.py) |
| v0.206.0 | 缩短请求校验和包头解析路径，逐位核对块尾 EDS。Gen5 ×16 交错发送整页写入和中断，双向 DMA 有效载荷分别为 60.84、60.38 GB/s | [块尾与定界](docs/data-link.md#位于块尾的数据流结束标记)、[大包结果](docs/integration.md#全宽链路上的-4-kib-写入和中断) |
| v0.205.0 | 简化 EP 的 DMA 和中断写仲裁，检查空闲就绪信号及 4 GiB 两侧的 MSI 写入。Gen5 ×16 每方向 4,097 笔写，EP 同时穿插 4,097 次中断 | [发送队列与两种地址](docs/transaction.md#低地址与高地址中断写入)、[仲裁证明](formal/posted.sv) |
| v0.204.0 | 基本复位后由外部主机再次枚举、分配 BAR 和 MSI，逐笔验证复位前后中断。补入 v0.192.0 在 Gen5 ×1 计满 100 ms 退出 L1 的双端记录 | [断电后重新枚举](docs/peer.md#断电后由主机重新枚举)、[L1 计时](docs/integration.md#l1-中的-100-ms-计时) |
| v0.203.0 | 针对 Gen4、Gen5 测量中途降速，允许软件在 Gen1 至 Gen3 原子撤回旧命令。验证两端重新升速时 SDS 前的 Control SKP 和最近一次 Retimer 协商状态 | [降速后撤回裕量命令](docs/phy.md#降速后撤回裕量命令)、[配置空间证明](docs/transaction.md#逐通道配置寄存器) |
| v0.202.0 | 双端 PHY 模型按 PCLK 累积实际采样位数，检查三步裕量测量、误码清除及停采后读回。Gen4 每步 10 ms，Gen5 每步 5 ms | [按实际速率累计裕量样本](docs/phy.md#按实际速率累计裕量样本) |
| v0.201.0 | 记录 v0.161.0 的 Gen5 ×16 双端完整等待。外部主机在一亿拍后枚举，两个方向各写 128 KiB，核对 64 份读完成数据 | [等待时间](docs/integration.md#gen5-全宽端口的完整等待)、[枚举结果](docs/peer.md#全宽链路等待一亿拍后枚举) |
| v0.200.0 | 修复 EP 在建链时丢失 Configuration 接收错误的问题。验证 Type 0 完成包读回、重新建链后的状态清除和物理引脚定位 | [配置状态](docs/transaction.md#保留配置阶段的接收错误)、[独立对端](docs/peer.md#本地上报和下游错误转发) |
| v0.199.0 | 排除 PIPE 标记出错的训练序列，保留上一组的有效计数。检查首尾跨拍、每拍出错、停拍及两种角色的 Polling | [错误边界](docs/phy.md#带有接收错误的训练序列)、[TS1 和 TS2 注错](docs/peer.md#polling-的连续训练序列) |
| v0.198.0 | 兼容 PIPE 5.1 两组 Gen3 和 Gen4 摆幅地址，读写共用译码。验证成组提交和全双工回复时限，完成混合地址的 Gen5 ×16 EP 与 ×8 RP 收发 | [地址解释](docs/phy.md#由-phy-提供均衡参数)、[提交与读回](docs/phy.md#消息总线的提交与读回)、[逐通道验证](docs/peer.md#动态-phy-预设) |
| v0.197.0 | 记录 ×16 端口只接 ×1、×2、×4 或 ×8 时的 40 组独立建链与收发结果。覆盖两种角色和 Gen1 至 Gen5 | [各档 ACK 时间与接线](docs/peer.md#只连接部分通道的-40-组收发结果) |
| v0.196.0 | 修复 EP 在原引脚上反向改号时重复旧 TS1 的问题。两个端口角色和五种宽度通过编号选择与状态转换的归纳证明 | [编号规则](docs/phy.md#同组引脚重新编号)、[独立改号](docs/peer.md#训练期间更改编号顺序) |
| v0.195.0 | 独立 PIPE 对端区分物理端口与实际接线，核对两轮检测、端接、速率、引脚编号和活动宽度 | [部分接线](docs/peer.md#宽端口只接部分通道) |
| v0.194.0 | 主机按枚举所得向量区分 RP 与 EP 通知，检查降宽、恢复速率和均衡请求，补齐五代运行中通道丢失记录 | [中断来源](docs/peer.md#区分设备和根端口的-msi)、[单向断线](docs/integration.md#运行中通道丢失) |
| v0.193.0 | 用独立对端检查 275 条消息、四路 INTx 和 PME 排队，证明两种端口的消息解码与错误通知 | [消息路由](docs/peer.md#消息路由和中断引脚)、[形式验证](formal/messages.sv) |
| v0.192.0 | 外部主机逐次接收 MSI，核对五档速率双向连续写的交替顺序、4 KiB 整包和 Gen5 ×16 的 4,097 次中断 | [传输与中断](docs/peer.md#双向写入时连续接收-msi) |
| v0.191.0 | 并行选择 DMA 写和 MSI，验证协议消息优先级、2,304 组写入条件和五代单包头额度下的交替发送 | [发送仲裁](docs/transaction.md#dma-写与-msi-共用发送队列)、[独立对端](docs/peer.md#连续写入时的累计确认) |
| v0.190.0 | 核对单向丢失半数通道后的接收错误、重新编号和数据保持，记录 Gen4 ×2 主机端 L1 定时退出 | [降宽](docs/integration.md#运行中通道丢失)、[L1](docs/integration.md#l1-中的-100-ms-计时) |
| v0.189.0 | 区分 D3hot 下接收 TLP 与其他来源的错误。立即记录状态，按来源选择通知时机并合并同类事件 | [上报规则](docs/transaction.md#d3hot-期间的错误上报)、[独立对端](docs/peer.md#d3hot-中立即上报和延后通知) |
| v0.188.0 | 简化 Gen5 预编码字节选择，并行判断 SDP 和 EDB，检查 48 处 X/Z 后的有效包，顶层最长组合路径缩到 62 级 | [收发路径](docs/data-link.md#预编码旁路和收包定界)、[定界检查](sim/tb_token_edges.sv) |
| v0.187.0 | 用独立对端验证两种端口在 L1 有待发包时自主唤醒、D3hot 写保护和零 NPH 时的发送时机 | [十组链路](docs/peer.md#有待发请求时主动退出-l1)、[电源管理](docs/integration.md#停钟与唤醒) |
| v0.186.0 | 按 PHY 的 L1 直流阻抗配置 100 ms 恢复。仅在实际 Gen3 至 Gen5 速率计时，保持默认低功耗行为 | [L1 定时恢复](docs/integration.md#l1-中的-100-ms-计时)、[状态转移证明](formal/l1.sv) |
| v0.185.0 | 双角色覆盖 50 种链路组合和两组普通流控。分别耗尽四类额度，检查零额度重放、非法倍率和损坏的更新 | [PIPE 额度](docs/peer.md#分别耗尽包头和数据额度)、[数据链路](docs/data-link.md#发送额度与低功耗门槛) |
| v0.184.0 | 配置空间交叉验证两种角色、Gen1 至 Gen5、五种宽度和六种最大载荷，逐项核对能力链、带宽通知与复位 | [300 种组合](docs/transaction.md#配置空间的参数组合)、[配置模块](sim/tb_config.sv) |
| v0.183.0 | 独立 PIPE 对端核对 ACK 有效范围、校验错误和同拍倒退。四份完成包只重发最后两份，再验新序号和 128 B 读回 | [九组链路](docs/peer.md#确认窗口与重放范围)、[重放](docs/data-link.md#同拍多份确认) |
| v0.182.0 | 接收 DLLP 静默 240 μs 后自动恢复链路，七档时钟计时证明和五代 PIPE 故障恢复通过。两端常规空闲与扩展同步保持 L0 | [流控](rtl/dl/pcie_flow.sv)、[定时行为](docs/data-link.md#控制包静默后的自动恢复)、[独立对端](docs/peer.md#静默与同速恢复) |
| v0.181.0 | 并行判断坏包标志和重放期限，接收定界器 39,525 个比较点通过，三种位宽完成重放计时证明 | [接收](rtl/dl/pcie_rx_framer.sv)、[重放](rtl/dl/pcie_replay.sv)、[组合路径](docs/data-link.md#接收校验与重放期限的组合路径) |
| v0.180.0 | 独立 PIPE 对端检查本地错误和下游转发，覆盖 216 种开关组合、54 次通知和 36 次 NAK 恢复 | [参考端](sim/peer.py)、[本地上报和下游错误转发](docs/peer.md#本地上报和下游错误转发) |
| v0.179.0 | 分开计算字节和块编码的有序集，三种位宽比较通过。在 Gen5 ×16 的 16 位接口上验证 4 KiB 长包和前包确认重叠 | [接收识别](rtl/phy/pcie_os_rx.sv)、[识别与重放测试](docs/phy.md#有序集识别与训练) |
| v0.178.0 | 接收定界器只在相邻三个字节位置额外判断逻辑空闲。15 组解析比较通过，×16 的通用单元减少 112 个 | [接收定界器](rtl/dl/pcie_rx_framer.sv)、[包边界与截断](docs/data-link.md#一拍内多个包的提交) |
| v0.177.0 | 在两种角色的 32 Tag 证明中按 TD 检查完成包长度，区分长度和位置错误，验证有效尾包才释放请求 | [请求端证明](formal/requester.sv)、[验证范围和命令](docs/transaction.md#请求端返回空间的形式验证) |
| v0.176.0 | 并行计算各通道的 TS2 协商速率，30 组状态机比较通过。×16 直升后逐档重做均衡并在每档双向读写 | [训练状态机](rtl/phy/pcie_ltssm.sv)、[并行选速](docs/phy.md#同时收到不同的速率提议)、[变速测试](sim/tb_speed.sv) |
| v0.175.0 | 独立 PIPE 对端覆盖六档最大载荷和 TLP 摘要，核对 48 个长度错误、在途请求保留以及 16,256 B 数据读回 | [对端](sim/peer.py)、[八组链路](docs/peer.md#带摘要的请求和完成包)、[事务层](docs/transaction.md#tlp-摘要与实际长度) |
| v0.174.0 | 在 L0 按通道复位溢出或欠载的 PHY 弹性缓冲，合并同拍块对齐请求。两端六种链路共注入 36 次错误，观察到 24 次复位 | [控制器](rtl/pcie_controller.sv)、[总线](rtl/phy/pcie_pipe_bus.sv)、[双端验证](docs/phy.md#按通道复位弹性缓冲) |
| v0.173.0 | 独立 PIPE 对端模拟弹性缓冲调整和逐通道延迟，八种链路经过 55 组 SKP，写入并读回 7,040 B | [接收模型](sim/peer.py)、[场景与结果](docs/peer.md#弹性缓冲与通道延迟) |
| v0.172.0 | 按协商宽度并行选择收发通道排列，覆盖 537 组映射、15 种双向等价检查与 Gen5 ×16 跨序号回绕 | [收发通道重排](docs/phy.md#收发通道重排)、[RTL](rtl/phy/pcie_lane_map.sv) |
| v0.171.0 | 在 PIPE 上区分重复序号与缺包，核对单缺口 NAK、作废包、独立 LCRC 错误与实际写入次数 | [序号边界](docs/peer.md#重复序号与缺包的判定)、[序号收取](rtl/dl/pcie_sequence_rx.sv) |
| v0.170.0 | 独立对端发送 80 个毒化内存、配置与 I/O 写请求，核对 UR、ERR_NONFATAL、系统错误引脚和原始数据 | [毒化请求](docs/peer.md#毒化写入与错误报告)、[独立对端](sim/peer.py) |
| v0.169.0 | 简化解偏斜缓存占用与训练计数清除逻辑，验证 15 种组合的逐符号顺序、满载收发与通道冲突 | [解偏斜缓存](docs/phy.md#解偏斜缓存的顺序与容量)、[证明](formal/deskew.sv) |
| v0.168.0 | 独立主机经 PIPE 枚举设备、分配 BAR0 并核对非零 MSI，补齐双端主机在远端唤醒前的配置头编程 | [独立枚举](docs/peer.md#通过独立-pipe-对端枚举设备)、[双端枚举](docs/peer.md#外部主机枚举双端控制器) |
| v0.167.0 | 独立 PIPE 对端可按代际配置 PCLK，核对同频握手、升降频、有效数据间隔与 EIOS 后的换钟 | [选频与实测](docs/peer.md#逐代设置-pclk)、[数字 PHY](sim/tb_peer.sv) |
| v0.166.0 | 独立对端按每通道 8、16、32 位 PCLK 收发，覆盖跨拍包头、电气空闲起点、切钟与同步头补偿 | [逐拍验证](docs/peer.md#每条通道的位宽)、[对端](sim/peer.py) |
| v0.165.0 | 简化接收包头定位和跨拍定界，在 15 种通道与位宽组合核对解析结果，补充不确定空闲符号后的收包检查 | [接收定界](docs/data-link.md#一拍内多个包的提交)、[边界场景](sim/tb_token_edges.sv) |
| v0.164.0 | 修复重新进入 L0 后新裕量测量沿用旧门限的问题。保留同速 Recovery 的运行门限，检查新步进的默认值、停止条件和准备时限 | [门限规则](docs/phy.md#重新进入-l0-后的误码门限)、[形式验证](formal/margin.sv) |
| v0.163.0 | 修复迟到的毒化完成包漏记 PCI 奇偶错误。EP、RP 分别检查状态使能和写一清除，独立 PIPE 对端用满 32 个 Tag，逐份核对 66 个分片的毒化标记 | [奇偶错误](docs/transaction.md#毒化完成包和奇偶错误)、[在途读](docs/peer.md#32-笔在途读和返回背压) |
| v0.162.0 | 合并控制包仲裁条件，简化发送定界。三种位宽验证发送顺序，15 种接口组合证明定界器等价，Gen5 ×16 双向各完成 1 MiB 写入与故障恢复 | [发送顺序](docs/data-link.md#控制包和数据包的发送顺序)、[双端传输](docs/integration.md#双向持续写入) |
| v0.161.0 | 参考端可直接发送 InitFC1 或交换零特性，核对有效位、普通额度上限和逐份归还。覆盖五代链路、两种角色、整页重发、双向写和休眠唤醒 | [普通流控](docs/peer.md#与普通流控对端互通)、[对端](sim/peer.py) |
| v0.160.0 | 连续破坏四次确认，验证重试计数回绕、恢复期间缓存保留、恢复后按原序号重发且只写一次。三种 PIPE 位宽独立证明重试计数和发送暂停 | [线路注错](docs/data-link.md#在-pipe-数据线上注错)、[证明](formal/replay.sv) |
| v0.159.0 | 独立 PIPE 对端双向跨过序号和两类 Posted 额度回绕。在 4095 处注错、双向重发并用满八份额度，Gen2 ×1 RP 与 Gen5 ×4 EP 整页读回一致 | [双向回绕](docs/peer.md#序号和流控额度同时回绕)、[对端](sim/peer.py) |
| v0.158.0 | 重放证明使用独立时间戳，核对 8、16、32 位接口发包、确认、暂停、重试和同步模式切换下的计时与超时 | [重放证明](docs/data-link.md#发送重放的形式验证)、[时间戳参考](formal/replay.sv) |
| v0.157.0 | 加快接收定界器的整包检查，逐字节核对有效区并一次检查所有尾部填充位，在 4 KiB 配置下核对 882 组流与 3,654 个 TLP | [接收测试](docs/data-link.md#已执行的模块功能测试)、[定界与截断](sim/tb_framer_cut.sv) |
| v0.156.0 | 独立 PIPE 对端在 4 KiB 完成包中途确认上一包，核对整页内容、TC3 与 TC7、重放间隔、跨 DW 写掩码和四倍额度余数 | [逐包计时](docs/peer.md#在长完成包中途确认上一包)、[独立对端](sim/peer.py) |
| v0.155.0 | 修正上一笔 ACK 落在新长包开头或中间时过早重发，区分同拍旧尾与新包完成，测量 4 KiB 写入首次重传的首符号 | [重放计时](docs/data-link.md#长包和确认重叠时的重放计时)、[定时功能测试](sim/tb_replay_timing.sv)、[时序归纳](formal/replay.sv) |
| v0.154.0 | 简化额度与发送空闲判断，外部主机驱动 Gen5 ×8、16 位 PIPE 完成资源分配、额度用尽时写入、双向读写、MSI 和休眠唤醒 | [发送仲裁](docs/data-link.md#发送仲裁)、[主机枚举](docs/peer.md#外部主机枚举双端控制器) |
| v0.153.0 | 明确未握手请求的切换规则，双端用尽 Non-Posted 包头额度后分别让写入通过受阻的配置写和内存读，核对 Cookie 和返回空间 | [应用接口](docs/transaction.md#发起端的写入优先通行)、[双端场景](docs/integration.md#后到写入先完成) |
| v0.152.0 | 训练末期收到软件禁用时保持 DL_Inactive，前往禁用或热复位时暂停自动提速，核对两种时钟下的热复位等待和重连后的逐代均衡 | [禁用和热复位](docs/integration.md#训练末期的软件禁用和热复位)、[状态证明](formal/flow.sv) |
| v0.151.0 | 并行判断接收侧跨拍 SDP 与 EDB 错误，核对 15 种宽度组合的下一状态、解析结果和异常通道 | [接收定界器](docs/data-link.md#一拍内多个包的提交)、[异常位置](sim/tb_token_edges.sv) |
| v0.150.0 | 并行判断请求路由和公共字段，复用本地 UR 与在途请求的字节信息，核对断链后 64 个应答槽写满与同拍复用 | [请求端](docs/transaction.md#链路断开)、[断链与队满](sim/tb_disconnect.sv) |
| v0.149.0 | 用真实队列和流控电路证明 RP 带旧包反复重连时的容量与归还额度，覆盖 128 B 和 4096 B 最大载荷、丢失流控包和任意接收暂停 | [重连额度证明](docs/data-link.md#带旧包重连的额度证明)、[形式模型](formal/restart.sv) |
| v0.148.0 | 32 位训练符号修正与饱和计数并行，逐位核对三种位宽，独立对端验证 Gen5 ×8 双向预编码和连续写入 | [发送编码](docs/phy.md#训练序列直流平衡的形式验证)、[直流平衡证明](formal/balance.sv) |
| v0.147.0 | 返回 L0 时优先更新 Posted 和 Non-Posted 额度，核对外部接口首符号和排队的 4 KiB 写入 | [发送调度](docs/data-link.md#返回-l0-后的额度更新)、[独立对端计时](docs/peer.md#从-l1-返回后的额度更新时间) |
| v0.146.0 | RP 保留已接收的上行写，连续两次断链后按序交付九笔，重建额度并区分旧消息 | [双端重连](docs/integration.md#连续两次断链)、[接收队列证明](formal/queues.sv)、[流控窗口](sim/tb_fc_window.sv) |
| v0.145.0 | RP 按写入到达时的权限、地址窗口和最大载荷交付，避免主机改配置时丢写或误放行 | [接收时的配置](docs/transaction.md#接收时的配置)、[接收队列证明](formal/queues.sv) |
| v0.144.0 | 由外部主机扫描双端 RTL、配置桥和 BAR、逐字节读写 MSI 地址并接收真实中断写包 | [枚举程序](sim/host_probe.py)、[五代主机枚举](docs/peer.md#外部主机枚举双端控制器) |
| v0.143.0 | 并行识别 STP 包头和上一包结尾，保留首字节未知时后续空闲字节的诊断 | [接收定界器](rtl/dl/pcie_rx_framer.sv)、[同拍包提交](docs/data-link.md#一拍内多个包的提交) |
| v0.142.0 | 在接收锁定阶段直接判断均衡重做，区分保留 P5/P6 的普通重训练和从 P4 重做 | [重新均衡](docs/phy.md#同速重训练和重新均衡)、[双端仿真](sim/tb_controller.sv) |
| v0.141.0 | 设备端禁用后识别单通道退出电气空闲，处理首个 EIOS 与退出沿或 2 ms 超时重合 | [禁用后重新检测](docs/phy.md#禁用后重新检测)、[通道状态机](sim/tb_lane_numbers.sv) |
| v0.140.0 | 按对齐后的共同 Idle 判断 L0，排除各通道交错空闲和 SDS 前的零数据块 | [五代独立对端](docs/peer.md#共同空闲与数据流起点)、[Gen5 ×16 双端](docs/integration.md#逐代均衡和共同空闲) |
| v0.139.0 | 合并并行接收槽位，保留首个定界错误前的完整包，缩短 EDS 和包起点判断路径 | [接收定界器](rtl/dl/pcie_rx_framer.sv)、[十五组位宽比对](docs/data-link.md#一拍内多个包的提交) |
| v0.138.0 | 简化最高共同速率选择，覆盖第 7 号通道撤回实时请求后保留的 32 种速率通告 | [公用函数](rtl/pcie_pkg.sv)、[测试模式](sim/tb_compliance.sv) |
| v0.137.0 | 缩短逐通道均衡和裕量寄存器的读路径，证明两种角色、五种宽度和五个代际上限的字段与写入行为 | [通道表](docs/transaction.md#逐通道配置寄存器)、[配置空间证明](formal/config.sv) |
| v0.136.0 | 保留已安排的 SKP，Idle 等待超时后用 EDS 结束数据流，再用 EIEOS 重启训练 | [调度冲突](docs/peer.md#skp-与数据流结束重合)、[超时重试](docs/peer.md#空闲超时后的数据流结束) |
| v0.135.0 | 等待对端 Idle 期间保持时钟补偿，区分周期 Control SKP 和起始序列，等待完整空闲块后进入 L0 | [独立对端记录](docs/peer.md#等待对端空闲时的时钟补偿)、[链路训练](rtl/phy/pcie_ltssm.sv) |
| v0.134.0 | 等待升速的请求在当前训练结束，保留软件一次命令按计划经过多个均衡档位的能力 | [状态机](rtl/phy/pcie_ltssm.sv)、[双端逐通道核对](docs/integration.md#双端重训练) |
| v0.133.0 | 普通升速失败后按实际失败速率限制重试，跨换频等待 200 ms，支持对端重新通告与均衡豁免 | [变速计时](rtl/phy/pcie_ltssm.sv)、[训练对端](sim/tb_recovery.sv)、[各场景记录](docs/integration.md#升速失败后的等待) |
| v0.132.0 | 直升 Gen5 后由软件关闭旁路、回到 Gen1，逐代重新均衡并核对每条活动通道的评估次数和双向读写 | [双端控制器](sim/tb_controller.sv)、[重训练步骤与记录](docs/phy.md#直升后逐代重新均衡) |
| v0.131.0 | 用独立的余额模型证明 VC0 六类额度的扣减、更新、回绕以及低功耗前的发包门槛 | [发送额度证明](formal/credits.sv)、[方法与结果](docs/data-link.md#发送额度与低功耗门槛) |
| v0.130.0 | 共用计时器逐通道观察 L0 的 SKP 和 Recovery.RcvrCfg 的 TS1、TS2，保留变速时等待全部通道空闲的规则 | [通道静默及在线缩宽](sim/tb_rewidth.sv)、[双端故障](sim/tb_link.sv)、[边界条件](docs/phy.md#接收静默与切速回退) |
| v0.129.0 | 逐一证明五种通道数、140 种时钟组合和两种切速握手，核对控制器 Gen1 升至 Gen2 时的降频及计时 | [全部配置](formal/pipe_matrix.py)、[外部输入模型](formal/pipe.sv)、[双端控制器](sim/tb_controller.sv) |
| v0.128.0 | Loopback.Entry 忽略相邻训练序列的链路号与通道号变化，保持受测通道的物理扰码种子 | [环回功能](sim/tb_loopback.sv)、[入口](docs/phy.md#环回从端) |
| v0.127.0 | 核对 RP 热复位的应答和 2 ms 超时，在 Gen5 原速率触发双端热复位与禁用，验证重新枚举和读写 | [分通道应答](sim/tb_lane_numbers.sv)、[确认保持](sim/tb_recovery.sv)、[双端控制器](sim/tb_controller.sv) |
| v0.126.0 | 在普通接收路径保留损坏成 COM 或 SKP 的 EIOS 候选，按剩余两枚 IDL 判断，提前对齐跨拍训练序列 | [接收场景](sim/tb_os_events.sv)、[有界检查](formal/idle_entry.sv)、[低功耗握手](docs/peer.md#独立对端发起休眠和唤醒) |
| v0.125.0 | 逐符号识别 Gen1 和 Gen2 环回退出序列，保留紧邻多余 COM 的有效 EIOS 起点 | [环回功能](sim/tb_loopback.sv)、[滑动窗口证明](formal/loop_exit.sv) |
| v0.124.0 | 在同一通道收齐两组增强环回 TS1 才启动 Gen5 单通道均衡，覆盖非零物理通道 | [loopback](sim/tb_loopback.sv)、[进入条件](docs/phy.md#环回从端) |
| v0.123.0 | 按合规请求条件区分 Polling.Active 的两类 TS1，允许有效 TS1 和 TS2 的无关控制位变化 | [计数归纳证明](formal/polling.sv)、[独立 PIPE 对端](docs/peer.md#polling-的连续训练序列) |
| v0.122.0 | 以独立输入模型证明三种 PIPE 位宽下 ×16 命令、换钟、供电、逐通道检测、块起点与补偿拍 | [PIPE 时序归纳](formal/pipe.sv)、[可达场景](docs/phy.md#时钟与有效数据拍) |
| v0.121.0 | 分开记录对端最新通告和当前连接的历史能力，软件重训练时即便最终保持原速也按目标发起协商 | [tb_recovery](sim/tb_recovery.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.120.0 | 主机端合并训练期间的重复重训练请求，首次返回 L0 就报告管理状态与中断，保留独立自主带宽事件 | [tb_config](sim/tb_config.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.119.0 | 同一次 Recovery 内切速后保持发送电压设置，下一次从 L0 或 L1 进入时重新采样，并逐通道核对 PIPE 提交时限 | [tb_controller](sim/tb_controller.sv)、[电压设置](docs/phy.md#发送电压设置) |
| v0.118.0 | 逐通道检查直升 Gen5 所需的连续八组 TS2，区分最后七组和八组支持声明，并单独记录最新增强控制字段 | [独立对端](sim/peer.py)、[功能测试说明](docs/peer.md#直升-gen5-的协商) |
| v0.117.0 | 端点的热复位计时器只由对应通道新收到的匹配 TS1 对重启，避免其他通道的训练把旧请求延长 | [tb_lane_numbers](sim/tb_lane_numbers.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.116.0 | EP 在 L2 用逻辑通道 0 发出 Beacon，等主机响应并停止 Beacon 后离开 P2，验证重新枚举和双向读写 | [tb_controller](sim/tb_controller.sv)、[独立对端](sim/peer.py)、[接入说明](docs/integration.md#设备端发起唤醒) |
| v0.115.0 | 主机端在发送接口提前给出 ready 时保留配置重试，按实际发送的 Tag 核对 32 笔读写的重发与取消 | [tb_requester](sim/tb_requester.sv)、[形式验证](formal/requester.sv) |
| v0.114.0 | 分开检查两组关闭加扰请求与八组建链条件。逐通道保留编号匹配的有效请求，按速率和检测能力核对 Retimer 标志 | [独立对端](sim/peer.py)、[形式验证](formal/training.sv) |
| v0.113.0 | EP 按软件设置的读完成边界分配返回空间。按 Tag 锁存 64 或 128 B 边界，默认深度下支持两笔按 128 B 分段的整页读 | [tb_requester](sim/tb_requester.sv)、[tb_controller](sim/tb_controller.sv)、[独立对端](sim/peer.py)、[形式验证](formal/requester.sv) |
| v0.112.0 | 将仅有低地址或字节数不符的内存读完成包作为意外包丢弃，保留原请求。检查分段后每个 Tag 的剩余字节数 | [tb_requester](sim/tb_requester.sv)、[tb_tl](sim/tb_tl.sv)、[peer.py](sim/peer.py)、[形式验证](formal/requester.sv) |
| v0.111.0 | 修正端点均衡第三阶段的退出次数，保留第一阶段提前结束的 8 组判据。独立对端核对两条路径的设置和状态 | [tb_loopback](sim/tb_loopback.sv)、[peer.py](sim/peer.py)、[tb_peer](sim/tb_peer.sv) |
| v0.110.0 | 加扰控制与帧数据并行处理，分代更新均衡状态，提前读取块起点并隔离首个帧错误之后的位置 | [tb_codec_words](sim/tb_codec_words.sv)、[tb_framer_cut](sim/tb_framer_cut.sv)、[tb_loopback](sim/tb_loopback.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.109.0 | Gen4 和 Gen5 分别设定 PHY 接收端的时间与电压测量范围、步数。Gen4 支持只测时间，越界步进返回 NAK | [tb_margin](sim/tb_margin.sv)、[tb_margin_bus](sim/tb_margin_bus.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.108.0 | 按同拍先后顺序结束特性交换和锁存额度，保留随后收到的 InitFC2。核对两种更新周期和 8 个位置的并行接收 | [tb_flow](sim/tb_flow.sv)、[tb_dl_priority](sim/tb_dl_priority.sv)、[形式验证](formal/flow.sv) |
| v0.107.0 | 并行选择链路控制包，简化三类 TLP 的轮询和暂停路径。检查非法字节使能和跨页请求，覆盖最长发送帧 | [tb_dl](sim/tb_dl.sv)、[tb_dl_priority](sim/tb_dl_priority.sv)、[tb_tx_stream](sim/tb_tx_stream.sv)、[形式验证](formal/completer.sv) |
| v0.106.0 | 对合法页内读的分段、字节使能、完成包头与 CA 做时序归纳，核实零字节读、整页和中止路径可达 | [证明](formal/completer.sv)、[Yosys 脚本](formal/completer.ys) |
| v0.105.0 | 全零字节使能的 I/O 读写在控制器内直接完成，避免触发外设副作用。检查 I/O、内存和 UR 完成信息 | [tb_windows](sim/tb_windows.sv)、[peer.py](sim/peer.py) |
| v0.104.0 | 对端拒绝均衡预设时按 PIPE 时序置 InvalidRequest，再评估上次有效预设。独立对端逐通道核对请求顺序和持续时间 | [tb_equalizer](sim/tb_equalizer.sv)、[tb_pipe_bus](sim/tb_pipe_bus.sv)、[tb_dynamic](sim/tb_dynamic.sv)、[peer.py](sim/peer.py) |
| v0.103.0 | 从首个实际发出的 TS1 开始均衡计时，等两组新的有效回报再评估。开放往返延迟预算 | [tb_equalizer](sim/tb_equalizer.sv)、[tb_dynamic](sim/tb_dynamic.sv)、[tb_controller](sim/tb_controller.sv)、[peer.py](sim/peer.py) |
| v0.102.0 | 在 Recovery.Idle 接收 SDS 前中继器发出的有效裕量回报，保留 Usage Model，DL_Down 优先复位 | [tb_margin](sim/tb_margin.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.101.0 | 在两种配置头实现 0Ch 的 Cache Line Size，核对字节使能、D3hot 保留和复位范围 | [tb_config](sim/tb_config.sv)、[tb_tl](sim/tb_tl.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.100.0 | 独立对端按多项式核对每条通道的 Control SKP，检查裕量命令、错误隔离和物理通道编号 | [peer.py](sim/peer.py)、[pipe_blocks.py](sim/pipe_blocks.py)、[tb_peer](sim/tb_peer.sv) |
| v0.99.0 | 超过误码门限后等 PHY 提交最终读数，再报告结束。准备时限包含上一次停止的等待时间，同速 Recovery 期间继续更新状态 | [tb_margin](sim/tb_margin.sv)、[tb_margin_bus](sim/tb_margin_bus.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.98.0 | 接收控制字符与数据解扰并行，按逐位参考模型证明 Gen1 和 Gen2 在任意字节位置的加扰、解扰和状态推进 | [形式验证](formal/legacy.sv)、[tb_os_events](sim/tb_os_events.sv)、[tb_controller](sim/tb_controller.sv)、[peer.py](sim/peer.py) |
| v0.97.0 | 将训练字的直流平衡计数移出发送数据路径，按符号核对三种位宽的饱和和修正阈值 | [tb_codec_words](sim/tb_codec_words.sv)、[形式验证](formal/balance.sv)、[物理层](docs/phy.md) |
| v0.96.0 | 修复 L1 期间数据奇偶值提前清零，核对唤醒后的 Control SKP 和 Recovery.Speed 的初始化 | [tb_codec](sim/tb_codec.sv)、[独立对端](docs/peer.md)、[物理层](docs/phy.md) |
| v0.95.0 | 同一个 IDL 或 EDB 中记录全部出错通道，核对反接后的配置读回、逐位清除和独立的奇偶校验记录 | [tb_token_edges](sim/tb_token_edges.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.94.0 | 提前计算各位置的定界条件，优化包头定位，检查密集收包与首错前的交付顺序 | [tb_framer_cut](sim/tb_framer_cut.sv)、[数据链路层](docs/data-link.md) |
| v0.93.0 | 并行解码同拍电源管理 DLLP，保持最早请求的目标状态，独立记录确认和 ASPM 请求 | [tb_dl_priority](sim/tb_dl_priority.sv)、[数据链路层](docs/data-link.md) |
| v0.92.0 | 并行选取空闲、重试和超时的 Tag，覆盖五种容量、交错复用和满表同时到期 | [tb_requester](sim/tb_requester.sv)、[形式验证](formal/requester.sv)、[独立对端](docs/peer.md) |
| v0.91.0 | 修正 DMA 写和 MSI 竞争发送额度时的抢占与长期等待，检查背压保持和单份额度下的连续交替发送 | [tb_tl](sim/tb_tl.sv)、[peer](sim/peer.py)、[事务接口](docs/transaction.md) |
| v0.90.0 | 分开应用侧 Posted 写与读和 I/O 的握手，修复读阻塞导致后到写被卡住的问题，支持同拍接收两路请求 | [接口变更](docs/transaction.md)、[tb_completer](sim/tb_completer.sv)、[tb_windows](sim/tb_windows.sv)、[peer](sim/peer.py) |
| v0.89.0 | 对 EP 和 RP 的请求端做时序归纳，核对 32 个 Tag 的预留、释放和 64 个返回槽的总占用 | [requester.sv](formal/requester.sv)、[requester.ys](formal/requester.ys) |
| v0.88.0 | 双端模拟 L2/L3 Ready 后关机和 PME_Turn_Off 超时，验证停钟复位、二次上电、重新枚举及双向读写 | [tb_controller](sim/tb_controller.sv)、[接入说明](docs/integration.md) |
| v0.87.0 | 以实际协商的速率保存均衡预设，按最新合格的 Gen5 EQ TS2 更新预编码请求，隔离其他速率的迟到提议 | [tb_speed](sim/tb_speed.sv)、[peer](sim/peer.py)、[物理层](docs/phy.md) |
| v0.86.0 | 请求端即时使用本拍释放的完成槽，核对 32 个在途 Tag、64 份暂存结果、跨请求乱序分片和断链原位应答 | [tb_requester](sim/tb_requester.sv)、[peer](sim/peer.py)、[tb_peer](sim/tb_peer.sv) |
| v0.85.0 | 用逐包对照模型证明四个并行输入的接收顺序、满队列处理与任意槽数据保持 | [queues.sv](formal/queues.sv)、[queues.ys](formal/queues.ys) |
| v0.84.0 | 修正 v0.34.0 的过度过滤。VC0 接收合法 TC0 至 TC7 内存请求，保留 TC 和扩展 Tag，按消息码检查 TC0 约束 | [tb_traffic](sim/tb_traffic.sv)、[tb_rx_limits](sim/tb_rx_limits.sv)、[tb_tl](sim/tb_tl.sv)、[peer](sim/peer.py) |
| v0.83.0 | 双端模型保留主机枚举与 D3hot 的完整等待时间，按每代实际 PCLK 计数，核对复位、低功耗和唤醒 | [tb_controller](sim/tb_controller.sv)、[接入说明](docs/integration.md) |
| v0.82.0 | 跨训练状态检查连续 TS2，保留最近完成的 Retimer 检测结果，在重新协商和广播裕量命令中核对状态 | [tb_controller](sim/tb_controller.sv)、[peer](sim/peer.py) |
| v0.81.0 | 新增 PIPE 逐通道 RXTermination，按角色和协商状态控制端接，统一 L2 停钟时与恢复时的物理通道选择 | [tb_lane_numbers](sim/tb_lane_numbers.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.80.0 | 通道分配区分静默、旧 TS2 和有效编号，处理反接、重新编号及撤回，按收到首个方案的时间容纳迟到通道 | [tb_lane_numbers](sim/tb_lane_numbers.sv)、[tb_rewidth](sim/tb_rewidth.sv)、[tb_controller](sim/tb_controller.sv)、[peer](sim/peer.py) |
| v0.79.0 | 将重放时序归纳扩展到每拍 8 份输入，验证任意 LCRC 下的缓存内容保持 | [形式验证](formal/replay.sv)、[模型生成](formal/replay.ys)、[执行步骤](docs/data-link.md) |
| v0.78.0 | 分开处理接收停顿和有序集边界，区分未完成 TLP 被打断与普通帧错误 | [stream_rules](sim/tb_stream_rules.sv)、[数据链路层](docs/data-link.md) |
| v0.77.0 | 并行合并 ACK 和 NAK，检测同拍的越界、倒退与跨序号回绕 | [replay](sim/tb_replay.sv)、[数据链路层](docs/data-link.md) |
| v0.76.0 | 独立 PIPE 对端验证读完成包在途时的两字节改写与重放、10 位 Tag、非整 DW 读回 | [peer.py](sim/peer.py)、[使用和结果](docs/peer.md) |
| v0.75.0 | 以选定的 Gen1 PCLK 核对部分通道的 12 ms 等待，验证 ×2 对 ×1 及 ×8 对 ×16 的二次检测与变速 | [controller](sim/tb_controller.sv)、[周期与结果](docs/integration.md) |
| v0.74.0 | 有序集按当前符号位置识别，超长 SKP 保持报错，核对 EIOS 的全部 K 标记组合 | [os_events](sim/tb_os_events.sv)、[逻辑物理层](docs/phy.md) |
| v0.73.0 | 整拍预编码和训练序列直流平衡，按活动通道汇总训练事件、速率与均衡请求 | [tb_codec_words](sim/tb_codec_words.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.72.0 | 发送端同拍衔接前后两帧，检查 EDS 和恢复，测量每向 1 MiB 的 Gen5 ×16 写入 | [tx_stream](sim/tb_tx_stream.sv)、[controller](sim/tb_controller.sv)、[独立对端](docs/peer.md)、[吞吐](docs/integration.md) |
| v0.71.0 | 合并忙时累计确认和额度更新，保障持续接收期间 PM 请求的发送机会及空闲上限 | [dl_priority](sim/tb_dl_priority.sv)、[数据链路层](docs/data-link.md) |
| v0.70.0 | 双端连续写入计时，覆盖 Gen5 ×1 至 ×16 和三种包长，独立 PIPE 对端核对双向写入时的累计确认 | [controller](sim/tb_controller.sv)、[peer.py](sim/peer.py)、[周期与吞吐](docs/integration.md)、[确认时限](docs/peer.md) |
| v0.69.0 | 修正 4 KiB 接收窗口靠近末尾的短包提取，核对有效字节及未用高位 | [framer_cut](sim/tb_framer_cut.sv)、[数据链路层](docs/data-link.md) |
| v0.68.0 | 用时序归纳证明 4 槽发送缓存的接纳、累计确认、重放次序和存储内容保持 | [形式验证](formal/replay.sv)、[运行入口](formal/replay.ys) |
| v0.67.0 | Gen5 ×2 单向断线，完整等待锁定超时，退速降宽并恢复至 Gen5 ×1，保留原有数据 | [controller](sim/tb_controller.sv)、[运行与结果](docs/integration.md) |
| v0.66.0 | 以实际周期核对 140 种时钟组合和两种握手，双端 Gen5 ×16 固定 4 GHz 参数完成逐代训练、传输与恢复 | [clock_plans](sim/tb_clock_plans.sv)、[逻辑物理层](docs/phy.md) |
| v0.65.0 | 用时序归纳证明 1、2、4 个接收槽的序号、重复、损坏及累计 ACK/NAK 行为 | [形式验证](formal/sequence.sv)、[运行入口](formal/sequence.ys) |
| v0.64.0 | 按定界符计算包边界，处理同拍好包与坏包、跨拍包头及提前作废 | [framer_cut](sim/tb_framer_cut.sv)、[数据链路层](docs/data-link.md)、[独立参考端](docs/peer.md) |
| v0.63.0 | 独立 PIPE 对端验证两种角色的 D3hot、L1 及唤醒、反复确认间隔、关机消息和 L2/L3 Ready | [peer.py](sim/peer.py)、[tb_peer](sim/tb_peer.sv)、[使用说明](docs/peer.md) |
| v0.62.0 | 收发共用通道映射，分开处理起始位置和反向接线，覆盖全部通道数和位宽组合 | [lane_map](sim/tb_lane_map.sv)、[逻辑物理层](docs/phy.md) |
| v0.61.0 | Gen1、Gen2 按字节推进扰码，Gen3 以上按整拍计算扰码及下一状态，Gen5 并行预编码 | [codec_words](sim/tb_codec_words.sv)、[逻辑物理层](docs/phy.md) |
| v0.60.0 | 将解偏斜输出与当拍写入数量分开，覆盖满缓冲连续收发、通道冲突和恢复 | [deskew_full](sim/tb_deskew_full.sv)、[逻辑物理层](docs/phy.md) |
| v0.59.0 | 单向断线后从 ×2 恢复为 ×1，保持数据链路，检查已有数据、带宽中断和远程唤醒 | [controller](sim/tb_controller.sv)、[控制器接入](docs/integration.md) |
| v0.58.0 | 合并有序集接收窗口，顺序报告同拍结束的训练及短有序集，报告缺尾的 SKP | [os_events](sim/tb_os_events.sv)、[独立参考端](docs/peer.md) |
| v0.57.0 | 并行处理序号和 DLLP 校验，明确复位均衡拒绝反馈，覆盖全部序号及双向 4 KiB 传输 | [sequence_space](sim/tb_sequence_space.sv)、[controller](sim/tb_controller.sv) |
| v0.56.0 | 保留初始预设编号并采用 P4，拒绝反馈保持到新请求连续匹配两次 | [dynamic](sim/tb_dynamic.sv)、[独立参考端](docs/peer.md) |
| v0.55.0 | PIPE 动态预设表、每通道 FS 和 LF、可配 FOM 阈值与变速后生效等待 | [dynamic](sim/tb_dynamic.sv)、[独立参考端](docs/peer.md) |
| v0.54.0 | 按实际通道数选择逐字节或逐 DW 定界，定位跨拍包头与提前作废后的非法符号 | [token_edges](sim/tb_token_edges.sv)、[spans](sim/tb_spans.sv) |
| v0.53.0 | 每拍按包并行计算 LCRC 与 DLLP CRC，保留跨拍余数和作废包语义 | [spans](sim/tb_spans.sv)、[数据链路层](docs/data-link.md) |
| v0.52.0 | 从 PIPE 帧首尾测量 ACK 及重放时限，核对重复 ACK 与扩展同步 | [peer.py](sim/peer.py)、[tb_peer](sim/tb_peer.sv) |
| v0.51.0 | ×8、×16 连续帧、合法作废包、错误作废包、累计确认和紧随写入的读回 | [peer.py](sim/peer.py)、[tb_peer](sim/tb_peer.sv) |
| v0.50.0 | 独立多通道 PIPE 对端，逐通道编号、反接、条带化与加扰器，含 Gen5 ×16 EP | [peer.py](sim/peer.py)、[pipe_blocks.py](sim/pipe_blocks.py)、[tb_peer](sim/tb_peer.sv) |
| v0.49.0 | 独立 Gen5 ×1 PIPE 对端，直升和逐级均衡、四种收发预编码组合、成对 EIEOS | [peer.py](sim/peer.py)、[pipe_blocks.py](sim/pipe_blocks.py)、[tb_peer](sim/tb_peer.sv) |
| v0.48.0 | 独立 Gen4 ×1 分级升速、标准和控制 SKP、带 PCLK 换钟的空闲时间 | [peer.py](sim/peer.py)、[pipe_blocks.py](sim/pipe_blocks.py)、[tb_peer](sim/tb_peer.sv) |
| v0.47.0 | 独立 Gen3 ×1 PIPE 对端，P6 均衡、加扰、SKP、配置动态编号及双向传输 | [peer.py](sim/peer.py)、[pipe_blocks.py](sim/pipe_blocks.py)、[tb_peer](sim/tb_peer.sv) |
| v0.46.0 | 独立 Gen2 ×1 PIPE 对端，核对升速、空闲时长与训练序列 | [peer.py](sim/peer.py)、[tb_peer](sim/tb_peer.sv) |
| v0.45.0 | 独立 Gen1 ×1 PIPE 对端，双角色从 Detect 训练到枚举和双向数据 | [peer.py](sim/peer.py)、[tb_peer](sim/tb_peer.sv) |
| v0.44.0 | 参考端作为设备，核对主机配置路由、CRS 重试、I/O、乱序返回和 DMA | [peer.py](sim/peer.py)、[tb_peer](sim/tb_peer.sv) |
| v0.43.0 | 用外部 TLP 和 DLLP 模型驱动设备端，检查两类定界、配置、双向重发和流控 | [peer.py](sim/peer.py)、[tb_peer](sim/tb_peer.sv) |
| v0.42.0 | 按已配置的 MPS 合并读应答，支持单包 4 KiB 完成和 128 字节自然边界分段 | [tb_segments](sim/tb_segments.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.41.0 | 在双端控制器上同时发送两笔最大长度写包，核对 3 DW 和 4 DW 包头及完整读回 | [tb_controller](sim/tb_controller.sv) |
| v0.40.0 | 共用主机内存窗口译码，设备回指本端口时隔离主机内存，配置改变后立即重新判断 | [tb_windows](sim/tb_windows.sv)、[tb_completer](sim/tb_completer.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.39.0 | 对齐裕量测量的启动、停止和清零应答，两端同时改变测量位置 | [tb_margin](sim/tb_margin.sv)、[tb_margin_bus](sim/tb_margin_bus.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.38.1 | 规范与实现对照、主机访问时序、×16 激励按符号时间排布及 4 DW 地址边界 | [核对表](docs/requirements.md)、[接入说明](docs/integration.md)、[tb_burst](sim/tb_burst.sv)、[tb_aspm](sim/tb_aspm.sv) |
| v0.38.0 | 主机拒绝未启用的 ASPM L1 请求，保留同拍合法的电源管理消息 | [tb_aspm](sim/tb_aspm.sv)、[tb_pm](sim/tb_pm.sv)、[tb_tl](sim/tb_tl.sv) |
| v0.37.0 | 接收队列满时保留已交付包的进度，按线序接收剩余容量内的包 | [tb_traffic](sim/tb_traffic.sv)、[tb_burst](sim/tb_burst.sv) |
| v0.36.0 | 低功耗确认同拍停止发新包，重训练后恢复协商并放行延迟请求 | [tb_pm](sim/tb_pm.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.35.0 | 低功耗双向电气空闲握手、P2 停钟与恢复、保留关机准备阶段的链路状态 | [tb_pipe](sim/tb_pipe.sv)、[tb_recovery](sim/tb_recovery.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.34.0 | 丢弃没有映射的流量类别，同拍保留 TC0 数据和顺序 | [tb_traffic](sim/tb_traffic.sv)、[tb_rx_limits](sim/tb_rx_limits.sv) |
| v0.33.0 | 桥接读应答的 BCM 字节数处理、配置重试期间的过期应答隔离 | [tb_requester](sim/tb_requester.sv) |
| v0.32.0 | Gen3 接收预设提示、分通道捕获与配置读回、区分 Gen5 直升 | [tb_controller](sim/tb_controller.sv)、[tb_eq_cache](sim/tb_eq_cache.sv) |
| v0.31.0 | PME 溢出时继续交付配置读应答、同拍释放和接收待处理事件 | [tb_pme](sim/tb_pme.sv)、[tb_tl](sim/tb_tl.sv) |
| v0.30.0 | 恢复前逐通道确认块对齐、错误封锁、传输中同步头损坏与数据重发 | [tb_alignment](sim/tb_alignment.sv)、[tb_stream_rules](sim/tb_stream_rules.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.29.0 | 逐通道接收极性纠正、TS2 才显现的反接、两端完成纠正时间不同 | [tb_controller](sim/tb_controller.sv) |
| v0.28.0 | 均衡期间延长训练码流、限制最大间隔、保持电气空闲序列完整 | [tb_training_interval](sim/tb_training_interval.sv)、[tb_link](sim/tb_link.sv)、[tb_recovery](sim/tb_recovery.sv) |
| v0.27.0 | 部分通道完成速率协商，按通道计数 TS2、选择预设与切速参数 | [tb_speed](sim/tb_speed.sv)、[tb_eq_cache](sim/tb_eq_cache.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.26.0 | L0 静默恢复、切速失败回退、接收锁定超时与通道号核对 | [tb_link](sim/tb_link.sv)、[tb_recovery](sim/tb_recovery.sv)、[tb_rewidth](sim/tb_rewidth.sv) |
| v0.25.0 | 主机端口独立的 MSI 和传统中断、PME 排队、带宽与均衡事件通知 | [tb_tl](sim/tb_tl.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.24.0 | 按端口角色预留读响应、双向整页读取和小型 BAR 边界检查 | [tb_requester](sim/tb_requester.sv)、[tb_completer](sim/tb_completer.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.23.0 | 启动速率限制、带宽变化原因与通知、在线缩宽时保留通道种子 | [tb_rewidth](sim/tb_rewidth.sv)、[tb_config](sim/tb_config.sv)、[tb_recovery](sim/tb_recovery.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.22.0 | 长包后的连续时钟补偿、各通道独立增减补偿符号及接收对齐 | [tb_skip_schedule](sim/tb_skip_schedule.sv)、[tb_skew](sim/tb_skew.sv) |
| v0.21.0 | 两端不同的速率、通道与预编码设置，均衡评估取消、重启和重新选取预设 | [tb_controller](sim/tb_controller.sv)、[tb_pipe_bus](sim/tb_pipe_bus.sv) |
| v0.20.0 | 双向流控额度缩放、普通额度回落、完整 4 KiB 写包的发送与接收 | [tb_fc_window](sim/tb_fc_window.sv)、[tb_flow](sim/tb_flow.sv)、[tb_max_packet](sim/tb_max_packet.sv) |
| v0.19.0 | 重发期间的 ACK / NAK 处理、传统编码的传输中断、从 L1 恢复时的锁定检查 | [tb_replay](sim/tb_replay.sv)、[tb_stream_rules](sim/tb_stream_rules.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.18.0 | 按角色报告错误、同拍多类错误、毒化数据与消息类型检查 | [tb_tl](sim/tb_tl.sv) |
| v0.17.0 | 锁定读、原子请求的异常完成、配置探测值与分段完成匹配 | [tb_completer](sim/tb_completer.sv)、[tb_requester](sim/tb_requester.sv) |
| v0.16.0 | 识别非法包类型与超长包，按完整性、序号和事务格式分层处理 | [tb_rx_limits](sim/tb_rx_limits.sv) |
| v0.15.0 | 有序集与数据流的边界、错误通道定位、链路恢复后的读写 | [tb_stream_rules](sim/tb_stream_rules.sv)、[tb_frame](sim/tb_frame.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.14.0 | 自主均衡完成后启动链路层、按速率保存设置、自动清除均衡请求 | [tb_eq_cache](sim/tb_eq_cache.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.13.0 | 按速率选择独立的 PIPE 时钟、同频切速握手 | [tb_controller](sim/tb_controller.sv) |
| v0.12.1 | 调整环回判断信号的声明顺序，解决 v0.12.0 在 Icarus 与 slang 的编译问题 | 顶层展开与后续版本的双端功能测试 |
| v0.12.0 | 逐通道错误与两级 Retimer 状态、均衡请求、Gen2 去加重、Root 错误报告 | [tb_lane_status](sim/tb_lane_status.sv)、[tb_controller](sim/tb_controller.sv)、[tb_tl](sim/tb_tl.sv) |
| v0.11.0 | 断链时的请求收尾、状态通知、EP 配置复位与完成超时控制 | [tb_disconnect](sim/tb_disconnect.sv) |
| v0.10.0 | Loopback Slave、Gen5 单通道均衡、相邻通道测试码型和环回退出 | [tb_loopback](sim/tb_loopback.sv) |
| v0.9.0 | Polling.Compliance、两代基本与修改型码流、抖动码型、锁定和误码状态 | [tb_pattern](sim/tb_pattern.sv)、[tb_compliance](sim/tb_compliance.sv) |
| v0.8.1 | 同速重训练、重新协商速率、热复位、禁用与重新建链、异常重试上限 | [tb_recovery](sim/tb_recovery.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.8.0 | 四层集成、逐通道裕量测量、PCI-PM、双端枚举和内存读写 | [tb_margin](sim/tb_margin.sv)、[tb_pm](sim/tb_pm.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.7.0 | 请求、完成、分段读、超时、消息、配置和应用接口 | [tb_requester](sim/tb_requester.sv)、[tb_completer](sim/tb_completer.sv)、[tb_tl](sim/tb_tl.sv) |
| v0.6.0 | Type 0/1 配置寄存器、64 位 BAR、MSI、扩展能力、直接协商 Gen5 均衡 | [tb_config](sim/tb_config.sv)、[tb_link](sim/tb_link.sv) |
| v0.5.0 | VC0 流控、序号、确认与重发、按类别分队列、两端数据链路互连 | [tb_replay](sim/tb_replay.sv)、[tb_flow](sim/tb_flow.sv)、[tb_dl](sim/tb_dl.sv) |
| v0.4.0 | 两代编码的 TLP/DLLP 成帧、同拍多包接收、校验、撤销包和数据流结束 | [tb_frame](sim/tb_frame.sv) |
| v0.3.1 | 按 PIPE 5.1 §2 修正 Gen5 时钟方向，加入多通道切频握手和逐通道消息总线模块 | [tb_pipe](sim/tb_pipe.sv)、[tb_pipe_bus](sim/tb_pipe_bus.sv)、[tb_link](sim/tb_link.sv) |
| v0.3.0 | 端口间训练、通道反转与对齐、升降速、均衡 | [tb_link](sim/tb_link.sv)、[tb_detect](sim/tb_detect.sv)、[tb_equalizer](sim/tb_equalizer.sv) |
| v0.2.0 | 逐通道加扰、解扰、Gen5 预编码、直流平衡、训练序列、时钟补偿序列编解码 | [tb_codec](sim/tb_codec.sv)、[tb_os](sim/tb_os.sv) |
| v0.1.0 | PIPE 接收检测、功耗和速率切换、并行接口节拍 | [tb_pipe](sim/tb_pipe.sv) |
