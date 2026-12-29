# PCIe 5.0 实现和验证对照

基线为 PCI Express Base Specification Revision 5.0 Version 1.0 和 Intel PIPE 5.1。默认节号指 Base 5.0。这里从协议行为追溯到源码和功能测试，按条款范围组织。测试通过表示所列场景在数字模型中得到预期结果。对外宣称一致性之前，还需完成文末的验收工作。

## 如何复核一项行为

例如核对接收溢出，可先看 §2.6.1.2，再打开 `rx_queues` 查看同一拍内可用槽的计算。在项目根目录运行 `./sim/run.ps1 burst`，对端会在额度耗尽后继续发包。预期结果为接收 4 个读请求、1 个完成包，丢弃多余的 2 个读请求，最后确认到序号 6。

表内链接直接指向文件。执行测试时使用最右栏的短名。带参数的组合见[控制器接入](integration.md)、[物理层](phy.md)、[数据链路层](data-link.md)及[事务接口](transaction.md)。

| 章节 | 核对行为 | RTL | 功能测试 |
| --- | --- | --- | --- |
| §4.2.1.2、§4.2.2.3、§4.2.6.3 | 通道选择、正反向条带和解条带、K 位对齐 | [lane_map](../rtl/phy/pcie_lane_map.sv) | [lane_map](../sim/tb_lane_map.sv)、[controller](../sim/tb_controller.sv) |
| §4.2.6.4.3、PIPE 5.1 §8.6.1 | 在有效 PIPE 边沿测量成功与失败切速的空闲窗口，处理迟到的换钟许可 | [ltssm](../rtl/phy/pcie_ltssm.sv)、[pipe](../rtl/phy/pcie_pipe.sv) | [切速空闲窗口](phy.md#切换速率时的电气空闲窗口)、[pipe_speed_idle](../sim/tb_pipe_speed_idle.sv)、[切速计时证明](../formal/speed_window.sv) |
| PIPE 5.1 表 3-1、§6.1、§8.2–3、§8.6、§8.9、第 10 章 | PCLK 与位宽、[共享检测请求](phy.md#多通道接收检测)、所有通道确认后切频和切换电源状态 | [pipe](../rtl/phy/pcie_pipe.sv) | [pipe](../sim/tb_pipe.sv)、[detect](../sim/tb_detect.sv)、[controller](../sim/tb_controller.sv)、[clock_plans](../sim/tb_clock_plans.sv)、[逐通道应答证明](../formal/pipe.sv)、[全部时钟组合](../formal/pipe_matrix.py)、[逐代设置 PCLK](peer.md#逐代设置-pclk) |
| PIPE 5.1 §6.1.4、第 7 章、§8.17、§8.20、§8.28 | 逐通道消息提交、极性修正、评估应答与中止 | [pipe_bus](../rtl/phy/pcie_pipe_bus.sv) | [提交和应答时限](phy.md#消息总线的提交与读回)、[归纳证明](../formal/pipe_bus.sv)、[pipe_bus](../sim/tb_pipe_bus.sv)、[controller](../sim/tb_controller.sv) |
| PIPE 5.1 §7.1.4、§7.1.9、§8.14、§8.15.3 | 半满缓冲时钟补偿、溢出与欠载、复位和重训练 | [controller](../rtl/pcie_controller.sv)、[pipe_bus](../rtl/phy/pcie_pipe_bus.sv) | [逐通道复位](phy.md#按通道复位弹性缓冲)、[独立对端](peer.md#弹性缓冲与通道延迟) |
| PIPE 5.1 §7.1.7、§7.1.15–17、§7.2.7–21、§8.8、§8.20、§8.28 | 动态系数表、FS/LF、FOM 门限、对端拒绝与重评 | [pipe_bus](../rtl/phy/pcie_pipe_bus.sv)、[equalizer](../rtl/phy/pcie_equalizer.sv) | [地址与时序](phy.md#由-phy-提供均衡参数)、[分速率的对端参数](phy.md#各速率的对端-fs-和-lf)、[延迟确认](phy.md#延迟确认时的均衡控制)、[dynamic](../sim/tb_dynamic.sv)、[独立参考端](peer.md#动态-phy-预设) |
| §4.2.1.3、§4.2.2.4–5、附录 C | 每条通道独立加扰、解扰与 Gen5 预编码 | [lane_codec](../rtl/phy/pcie_lane_codec.sv) | [Gen1 和 Gen2 形式验证](../formal/legacy.sv)、[Yosys 脚本](../formal/legacy.ys)、[Gen3 至 Gen5 的加扰与预编码](phy.md#gen3-至-gen5-的加扰与预编码)、[codec](../sim/tb_codec.sv)、[codec_words](../sim/tb_codec_words.sv)、[link](../sim/tb_link.sv) |
| §4.2.1.1.3、表 4-20、PIPE 5.1 §8.15 | 训练时按出错的接收拍排除受损有序集，保留上一组完整结果 | [os_rx](../rtl/phy/pcie_os_rx.sv)、[phy_rx](../rtl/phy/pcie_phy_rx.sv) | [相邻训练序列](../formal/ts_fault.sv)、[接收错误测试](phy.md#带有接收错误的训练序列)、[完整训练](peer.md#polling-的连续训练序列) |
| §4.2.4.1 | Gen3 至 Gen5 发送训练序列的逐符号直流平衡、饱和与修正 | [lane_codec](../rtl/phy/pcie_lane_codec.sv) | [codec_words](../sim/tb_codec_words.sv)、[形式验证](../formal/balance.sv)、[Yosys 脚本](../formal/balance.ys) |
| §4.2.4、§4.2.7.1–2、§4.2.7.4 | 有序集字节对齐、同拍事件、连续 SKP、EIOS 单符号损坏、截断与恢复 | [os_rx](../rtl/phy/pcie_os_rx.sv) | [os_events](../sim/tb_os_events.sv)、[有界检查](../formal/idle_entry.sv)、[独立对端](peer.md#独立对端发起休眠和唤醒) |
| §4.2.2.2、§4.2.4 | 收发有序集、连续匹配、块边界、反接与解偏斜 | [os_tx](../rtl/phy/pcie_os_tx.sv)、[os_rx](../rtl/phy/pcie_os_rx.sv)、[ts_watch](../rtl/phy/pcie_ts_watch.sv)、[deskew](../rtl/phy/pcie_deskew.sv) | [os](../sim/tb_os.sv)、[alignment](../sim/tb_alignment.sv)、[skew](../sim/tb_skew.sv)、[deskew_full](../sim/tb_deskew_full.sv)、[解偏斜缓存证明](phy.md#解偏斜缓存的顺序与容量) |
| §4.2.5、§4.2.6.1–3 | Detect、Polling、Configuration，初始编号、部分接线、反接、重新编号与撤回 | [ltssm](../rtl/phy/pcie_ltssm.sv)、[phy](../rtl/phy/pcie_phy.sv) | [40 组部分接线](peer.md#只连接部分通道的-40-组收发结果)、[改号用例](peer.md#训练期间更改编号顺序)、[编号和降宽归纳证明](../formal/width.sv)、[Polling 归纳证明](../formal/polling.sv)、[控制位变化](peer.md#polling-的连续训练序列)、[detect](../sim/tb_detect.sv)、[lane_numbers](../sim/tb_lane_numbers.sv)、[link](../sim/tb_link.sv)、[controller](../sim/tb_controller.sv) |
| §4.2.4.9、§4.2.6.3.5、§4.2.6.8–9、§8.4.5.4、PIPE 5.1 第 54 页与 §8.10、§8.12 | 基本复位与逐通道端接、L2 停钟后的 Beacon 收发与唤醒 | [phy](../rtl/phy/pcie_phy.sv)、[ltssm](../rtl/phy/pcie_ltssm.sv)、[controller](../rtl/pcie_controller.sv) | [lane_numbers](../sim/tb_lane_numbers.sv)、[controller](../sim/tb_controller.sv)、[独立对端](peer.md) |
| §4.2.3、§4.2.6.4、§7.7.3 | 同速重训练保留系数，软件要求重新均衡时恢复初始预设并重新评估 | [ltssm](../rtl/phy/pcie_ltssm.sv)、[equalizer](../rtl/phy/pcie_equalizer.sv) | [双端仿真记录](phy.md#同速重训练和重新均衡)、[controller](../sim/tb_controller.sv) |
| §4.2.3、§4.2.6.3.6、§7.7.6.4 | 按通道检查 8 组 TS2 的均衡旁路能力、记录最新增强控制字段 | [ltssm](../rtl/phy/pcie_ltssm.sv)、[config](../rtl/tl/pcie_config.sv) | [独立对端](peer.md#直升-gen5-的协商)、[关闭旁路与重新均衡](phy.md#直升后逐代重新均衡) |
| §4.2.6.4.2.2、§7.5.3.20、§7.7.5–6 | 端点第一及第三阶段的退出次数、跳过调整、按速率读取结果 | [ltssm](../rtl/phy/pcie_ltssm.sv) | [loopback](../sim/tb_loopback.sv)、[独立对端](peer.md#第一阶段提前结束均衡) |
| §4.2.6.4.2、§4.2.6.10 | 增强环回选择受测通道、其余通道 P4、动态系数更新、连续两组拒绝与合格评分同拍 | [equalizer](../rtl/phy/pcie_equalizer.sv)、[ts_watch](../rtl/phy/pcie_ts_watch.sv) | [环回预设](phy.md#受测通道与干扰通道的发送预设)、[eq_loop_lanes](../sim/tb_eq_loop_lanes.sv)、[拒绝优先](phy.md#对端拒绝与本端评分同时到达)、[eq_reject_edge](../sim/tb_eq_reject_edge.sv) |
| §4.2.3、§4.2.6.4、表 8-1 | 端口角色、均衡四阶段、首个 TS1 至接收评估的等待、协商预设和系数、分速率保存结果 | [equalizer](../rtl/phy/pcie_equalizer.sv)、[ltssm](../rtl/phy/pcie_ltssm.sv) | [equalizer](../sim/tb_equalizer.sv)、[eq_cache](../sim/tb_eq_cache.sv)、[复位后的预设](phy.md#重新建链后的通道预设)、[均衡超时后再升速](phy.md#均衡超时后的再次升速)、[training_interval](../sim/tb_training_interval.sv)、[controller](../sim/tb_controller.sv) |
| §4.2.6.4.1、§7.5.3.19、PIPE 5.1 §8.7 | 发送电压档位采样、切速保持和 408h 提交时限 | [ltssm](../rtl/phy/pcie_ltssm.sv)、[pipe_bus](../rtl/phy/pcie_pipe_bus.sv) | [controller](../sim/tb_controller.sv)、[时限](phy.md#发送电压设置) |
| §6.11、§4.2.3、§4.2.6.5 | 普通升速失败后的 200 ms 窗口、重新通告及必经均衡速率 | [ltssm](../rtl/phy/pcie_ltssm.sv) | [recovery](../sim/tb_recovery.sv)、[十一种变速场景](integration.md#升速失败后的等待)、[双端重训练](integration.md#双端重训练) |
| §4.2.4.8、§4.2.6.3–4 | 单向失去半数通道、解偏斜溢出、接收错误上报、降宽与恢复 | [deskew](../rtl/phy/pcie_deskew.sv)、[ltssm](../rtl/phy/pcie_ltssm.sv)、[config](../rtl/tl/pcie_config.sv) | [controller](../sim/tb_controller.sv)、[运行中通道丢失](integration.md#运行中通道丢失) |
| §4.2.4.4、表 4-16、§4.2.6.4–5 | 分通道静默检测、链路恢复、按最近通告自动调速、按历史通告重训练、超时回落、部分通道缺少 TS2、在线缩宽 | [ltssm](../rtl/phy/pcie_ltssm.sv)、[phy_rx](../rtl/phy/pcie_phy_rx.sv) | [speed](../sim/tb_speed.sv)、[并行选速](phy.md#同时收到不同的速率提议)、[recovery](../sim/tb_recovery.sv)、[RcvrCfg 入口](phy.md#进入-rcvrcfg-后的第一组-ts2)、[rewidth](../sim/tb_rewidth.sv)、[link](../sim/tb_link.sv)、[SKP 丢失](phy.md#双端丢失-skp-的检查)、[异速端口](integration.md#带宽设置与通知) |
| §4.2.6.2、§4.2.6.3.1、§4.2.6.10、§4.2.8–12 | 一致性测试状态、测试码型、环回通道选择、编号变化与退出时序 | [ts_watch](../rtl/phy/pcie_ts_watch.sv)、[ltssm](../rtl/phy/pcie_ltssm.sv)、[compliance](../rtl/phy/pcie_compliance.sv)、[pattern](../rtl/phy/pcie_pattern.sv)、[loop_exit](../rtl/phy/pcie_loop_exit.sv) | [pattern](../sim/tb_pattern.sv)、[compliance](../sim/tb_compliance.sv)、[重合请求](phy.md#对端和软件同时要求进入测试模式)、[掉锁](../sim/tb_loop_lock.sv)、[loopback](../sim/tb_loopback.sv)、[退出序列证明](../formal/loop_exit.sv) |
| §4.2.4.1、§4.2.6.3.1、§4.2.6.4.5、§4.2.6.11 | 控制请求在同一物理通道连续生效，Hot Reset 内单独检查编号 | [ts_watch](../rtl/phy/pcie_ts_watch.sv)、[ltssm](../rtl/phy/pcie_ltssm.sv) | [接收判定](phy.md#同一通道上的连续控制请求)、[ts_direct](../sim/tb_ts_direct.sv) |
| §4.2.6.9 | Disabled 时各通道独立退出电气空闲、保存提前的退出沿、EIOS 与超时同拍 | [ltssm](../rtl/phy/pcie_ltssm.sv) | [五种通道数和 Gen5 双端](phy.md#禁用后重新检测)、[发送数量](../sim/tb_disable_boundary.sv)、[lane_numbers](../sim/tb_lane_numbers.sv)、[controller](../sim/tb_controller.sv) |
| 表 4-20、§4.2.6.9、§4.2.6.11、§6.6.1 | 禁用、热复位状态、分通道应答与超时、配置保持及重新枚举 | [ltssm](../rtl/phy/pcie_ltssm.sv)、[config](../rtl/tl/pcie_config.sv) | [lane_numbers](../sim/tb_lane_numbers.sv)、[recovery](../sim/tb_recovery.sv)、[controller](../sim/tb_controller.sv)、[disconnect](../sim/tb_disconnect.sv)、[全宽主机等待](integration.md#gen5-全宽端口的完整等待) |
| §4.2.2.3、§4.2.6.3.6、§4.2.6.4.5 | 等待 SDS、按对齐后的活动通道统计 8 个共同 Idle，排除交错空闲 | [deskew](../rtl/phy/pcie_deskew.sv)、[phy_rx](../rtl/phy/pcie_phy_rx.sv)、[ltssm](../rtl/phy/pcie_ltssm.sv) | [五代独立对端](peer.md#共同空闲与数据流起点)、[skew](../sim/tb_skew.sv)、[deskew_full](../sim/tb_deskew_full.sv) |
| §4.2.2.3.2、§4.2.6.3.6、§4.2.6.4.5、§4.2.7.3 | 等待对端 Idle 时周期性发送 SKP、补充 EDS、确认完整空闲块后进入 L0 | [phy](../rtl/phy/pcie_phy.sv)、[ltssm](../rtl/phy/pcie_ltssm.sv) | [独立对端](peer.md#等待对端空闲时的时钟补偿)、[符号计数](../sim/tb_peer.sv) |
| §4.2.2.3.2、§4.2.6.3.6、§4.2.6.4.5 | 结束数据流时兑现已安排的 SKP、Idle 超时后先发 EDS 再发 EIEOS | [phy_tx](../rtl/phy/pcie_phy_tx.sv)、[ltssm](../rtl/phy/pcie_ltssm.sv) | [调度冲突](peer.md#skp-与数据流结束重合)、[超时重试](peer.md#空闲超时后的数据流结束) |
| §4.2.7 | 长包推迟的 SKP 调度、独立通道补偿和对齐 | [phy_tx](../rtl/phy/pcie_phy_tx.sv)、[phy_rx](../rtl/phy/pcie_phy_rx.sv)、[deskew](../rtl/phy/pcie_deskew.sv) | [skip_schedule](../sim/tb_skip_schedule.sv)、[skew](../sim/tb_skew.sv)、[弹性缓冲与通道延迟](peer.md#弹性缓冲与通道延迟)、[stream_rules](../sim/tb_stream_rules.sv) |
| §4.2.13、§7.7.7、§8.4.4、PIPE 5.1 §8.29 | 按速率查询裕量能力、时间和电压步进、采样与误码计数提交、准备时限、Retimer 回报 | [margin](../rtl/phy/pcie_margin.sv)、[pipe_bus](../rtl/phy/pcie_pipe_bus.sv)、[config](../rtl/tl/pcie_config.sv) | [margin](../sim/tb_margin.sv)、[步进计数](phy.md#新测量位置的采样计数)、[margin_bus](../sim/tb_margin_bus.sv)、[按速率计数](phy.md#按实际速率累计裕量样本)、[降速撤回](phy.md#降速后撤回裕量命令)、[门限与时限](phy.md#重新进入-l0-后的误码门限)、[controller](../sim/tb_controller.sv)、[独立对端](peer.md#逐通道核对接收端裕量命令) |
| §4.2.6.3.5、§7.5.3.18、§7.5.3.20 | 从 Lanenum.Wait 开始计数 TS2、两组关闭加扰请求、Retimer 检测结果与热复位保持 | [ts_watch](../rtl/phy/pcie_ts_watch.sv)、[ltssm](../rtl/phy/pcie_ltssm.sv)、[config](../rtl/tl/pcie_config.sv) | [controller](../sim/tb_controller.sv)、[连续 TS2 证明](../formal/training.sv)、[独立参考端](peer.md#关闭加扰) |
| §4.2.1.2、§4.2.2.3 | 8b/10b 符号及 128b/130b 块的包边界、撤销包和数据流结束 | [tx_framer](../rtl/dl/pcie_tx_framer.sv)、[rx_framer](../rtl/dl/pcie_rx_framer.sv) | [frame](../sim/tb_frame.sv)、[tx_stream](../sim/tb_tx_stream.sv)、[stream_rules](../sim/tb_stream_rules.sv)、[alignment](../sim/tb_alignment.sv) |
| §3.2.1、§4.2.6.4.5、§4.2.6.5 | 配置末期禁用、热复位、自动变速优先级与数据链路启动条件 | [ltssm](../rtl/phy/pcie_ltssm.sv)、[flow](../rtl/dl/pcie_flow.sv) | [训练末期](integration.md#训练末期的软件禁用和热复位)、[状态证明](../formal/flow.sv) |
| §3.2–5、§3.6.2.2、§7.7.4 | DL 状态与特性协商、同拍跨越两阶段 InitFC、UpdateFC 与独立缩放 | [flow](../rtl/dl/pcie_flow.sv)、[dl_pkg](../rtl/dl/pcie_dl_pkg.sv) | [形式验证](../formal/flow.sv)、[普通流控互通](peer.md#与普通流控对端互通)、[flow](../sim/tb_flow.sv)、[fc_window](../sim/tb_fc_window.sv)、[dl_priority](../sim/tb_dl_priority.sv)、[dl](../sim/tb_dl.sv) |
| §3.6.2–3 | LCRC、序号回绕、ACK/NAK、重试缓存和重发定时 | [crc](../rtl/dl/pcie_crc.sv)、[lcrc](../rtl/dl/pcie_lcrc.sv)、[replay](../rtl/dl/pcie_replay.sv)、[sequence_rx](../rtl/dl/pcie_sequence_rx.sv)、[dl](../rtl/dl/pcie_dl.sv) | [spans](../sim/tb_spans.sv)、[replay](../sim/tb_replay.sv)、[重放截止拍](../sim/tb_replay_deadline.sv)、[4 KiB 重放计时](data-link.md#长包和确认重叠时的重放计时)、[PIPE 独立检查](peer.md#在长完成包中途确认上一包)、[确认与重传](peer.md#确认窗口与重放范围)、[双向回绕](peer.md#序号和流控额度同时回绕)、[dl](../sim/tb_dl.sv)、[controller](../sim/tb_controller.sv) |
| §3.6.3.1 | 接收序号的模 4096 比较、重复、损坏、缺口、累计应答和暂停 | [sequence_rx](../rtl/dl/pcie_sequence_rx.sv) | [形式验证](../formal/sequence.sv)、[Yosys 脚本](../formal/sequence.ys)、[独立序号检查](peer.md#重复序号与缺包的判定) |
| §2.6.1.2 | DLLP 长时间静默时请求同速恢复、截止拍重启和全无限额度豁免 | [flow](../rtl/dl/pcie_flow.sv)、[dl](../rtl/dl/pcie_dl.sv) | [七档计时](data-link.md#控制包静默后的自动恢复)、[时序证明](../formal/flow.sv)、[线上测量](peer.md#静默与同速恢复) |
| §2.6.1.2、§3.6.3.1、§5.3.2.1 | 三类 TLP 轮询、累计确认时限、UpdateFC 和 PM 优先级 | [dl](../rtl/dl/pcie_dl.sv)、[flow](../rtl/dl/pcie_flow.sv) | [dl](../sim/tb_dl.sv)、[dl_priority](../sim/tb_dl_priority.sv)、[发送顺序证明](data-link.md#控制包和数据包的发送顺序)、[独立对端](peer.md) |
| §3.6.2.1、§3.6.3.1 | 双向丢失确认时合并重复 ACK，核对重传时限与连续发送机会 | [dl](../rtl/dl/pcie_dl.sv) | [双向重放](data-link.md#双向重放期间的重复确认)、[replay_duplex](../sim/tb_replay_duplex.sv)、[调度证明](../formal/schedule.sv) |
| §3.6.2.1–2 | 任意槽内容保持、发送许可、重放进度、累计确认、三种位宽的重放计时及第四次重试触发的重训练 | [replay](../rtl/dl/pcie_replay.sv) | [形式验证](../formal/replay.sv)、[Yosys 脚本](../formal/replay.ys)、[连续损坏四次确认](data-link.md#在-pipe-数据线上注错) |
| §4.2.2.3.3–4、§3.6.3.1 | EDS 后非法有序集的报错顺序与完整包交付 | [phy_rx](../rtl/phy/pcie_phy_rx.sv)、[rx_framer](../rtl/dl/pcie_rx_framer.sv) | [模块功能测试](phy.md#eds-后的非法有序集)、[独立对端恢复](peer.md#eds-后非法有序集与完整恢复) |
| §4.2.1.2、§4.2.2.3 | 多通道定界、跨拍包头、作废包尾和定界错误的通道 | [rx_framer](../rtl/dl/pcie_rx_framer.sv) | [token_edges](../sim/tb_token_edges.sv)、[块尾 EDS](data-link.md#位于块尾的数据流结束标记)、[framer_cut](../sim/tb_framer_cut.sv) |
| §2.4 表 2-40 A3/A4 | 接收读与 I/O 时允许后到的同 TC 内存写通过，发送端在 NPH 耗尽时仍可提交写入 | [completer](../rtl/tl/pcie_completer.sv)、[rx_queues](../rtl/dl/pcie_rx_queues.sv) | [发起端](integration.md#后到写入先完成)、[completer](../sim/tb_completer.sv)、[windows](../sim/tb_windows.sv)、[controller](../sim/tb_controller.sv)、[独立对端](peer.md) |
| §2.6.1.1、§3.4.2、§5.3.2.1 | 三类包的六份余额、同步更新与发送、低功耗前最小额度 | [flow](../rtl/dl/pcie_flow.sv) | [额度证明](../formal/credits.sv)、[脚本](../formal/credits.ys)、[方法与结果](data-link.md#发送额度与低功耗门槛)、[独立对端逐项耗尽](peer.md#分别耗尽包头和数据额度) |
| §2.9.1、§3.2.1、§3.4.1 | 断链后主机保留已接收的写与消息、设备清空、重连时按空闲位置通告额度 | [rx_queues](../rtl/dl/pcie_rx_queues.sv)、[flow](../rtl/dl/pcie_flow.sv)、[messages](../rtl/tl/pcie_messages.sv) | [两次断链](integration.md#连续两次断链)、[旧包与新额度](data-link.md#带着待交付写入重连)、[队列证明](../formal/queues.sv)、[重连额度证明](data-link.md#带旧包重连的额度证明)、[pme](../sim/tb_pme.sv) |
| §2.4–6、§3.4.2 | 三类接收队列、Posted 顺序、额度耗尽及回绕、同拍溢出 | [rx_queues](../rtl/dl/pcie_rx_queues.sv)、[flow](../rtl/dl/pcie_flow.sv) | [traffic](../sim/tb_traffic.sv)、[burst](../sim/tb_burst.sv)、[max_packet](../sim/tb_max_packet.sv)、[fc_window](../sim/tb_fc_window.sv) |
| §7.5.1.1.3 表 7-3 | RP 收到上行内存和 I/O 请求时保存总线主控位 | [rx_queues](../rtl/dl/pcie_rx_queues.sv)、[tl](../rtl/tl/pcie_tl.sv) | [配置切换](transaction.md#排队的上行读写与总线主控位)、[np_master](../sim/tb_np_master.sv)、[队列证明](../formal/queues.sv) |
| §2.4–6 | 同拍四包的入队与释放、先前 Posted 依赖、队满与内容保持 | [rx_queues](../rtl/dl/pcie_rx_queues.sv) | [形式验证](../formal/queues.sv)、[Yosys 脚本](../formal/queues.ys) |
| §2.2.3、§2.6、§2.7.1 | 摘要长度、数据额度、已确认坏包的事务层处理和在途 Tag | [tlp_pkg](../rtl/tl/pcie_tlp_pkg.sv)、[completer](../rtl/tl/pcie_completer.sv)、[requester](../rtl/tl/pcie_requester.sv) | [独立 PIPE 对端](peer.md#带摘要的请求和完成包)、[接口约定](transaction.md#tlp-摘要与实际长度) |
| §2.2.7–9、§2.3.2、§2.5 | 默认 VC0 上的全部八种 TC、TC0 限制、分片及错误完成回显 | [rx_queues](../rtl/dl/pcie_rx_queues.sv)、[messages](../rtl/tl/pcie_messages.sv)、[tlp_pkg](../rtl/tl/pcie_tlp_pkg.sv) | [traffic](../sim/tb_traffic.sv)、[rx_limits](../sim/tb_rx_limits.sv)、[tl](../sim/tb_tl.sv)、[独立对端](peer.md) |
| §2.2.4.1、§2.3.1、§10.2.2.4 | 区分普通跨页读与未支持的地址翻译请求 | [completer](../rtl/tl/pcie_completer.sv) | [地址翻译请求的 UR](transaction.md#未支持的地址翻译请求)、[translation_ur](../sim/tb_translation_ur.sv) |
| §2.2.2–7、§2.3.1 | 请求类型、长度、字节使能、地址窗口、零字节访问 | [tlp_pkg](../rtl/tl/pcie_tlp_pkg.sv)、[requester](../rtl/tl/pcie_requester.sv)、[completer](../rtl/tl/pcie_completer.sv) | [requester](../sim/tb_requester.sv)、[completer](../sim/tb_completer.sv)、[rx_limits](../sim/tb_rx_limits.sv) |
| §2.2.9、§2.3.1.1、§2.3.2、§2.8–9、§7.5.3.7 | 每个 Tag 的 64 B 或 128 B 边界与分段、迟到完成包、32 个在途 Tag、同拍释放和重用、CRS、超时与断链收尾 | [requester](../rtl/tl/pcie_requester.sv)、[completer](../rtl/tl/pcie_completer.sv) | [requester](../sim/tb_requester.sv)、[segments](../sim/tb_segments.sv)、[同时超时后的 Tag 复用](transaction.md#同时超时后的-tag-复用)、[disconnect](../sim/tb_disconnect.sv)、[controller](../sim/tb_controller.sv)、[独立对端](peer.md) |
| §2.3.1.1、§2.3.2、§2.6、§2.8–9 | 在途请求的剩余字节数、返回空间预留、错位尾包、分段释放和总占用上限 | [requester](../rtl/tl/pcie_requester.sv) | [形式验证](../formal/requester.sv)、[Yosys 脚本](../formal/requester.ys) |
| §2.2.8、§5.3.3、§5.7 | 消息类型与路由、PME 记录及溢出、关机握手和平台超时 | [messages](../rtl/tl/pcie_messages.sv)、[config](../rtl/tl/pcie_config.sv) | [tl](../sim/tb_tl.sv)、[pme](../sim/tb_pme.sv)、[disconnect](../sim/tb_disconnect.sv)、[controller](../sim/tb_controller.sv)、[独立对端](peer.md#消息路由和中断引脚)、[解码与通知证明](../formal/messages.sv) |
| §2.9.1、表 4-20、§6.6、表 7-21、表 7-57 | Configuration 接收错误、设备状态与通道状态的清除时机 | [tl](../rtl/tl/pcie_tl.sv)、[config](../rtl/tl/pcie_config.sv) | [状态保持](transaction.md#保留配置阶段的接收错误)、[配置读回证明](../formal/ep_status.sv)、[引脚注错](peer.md#本地上报和下游错误转发) |
| §2.7.2、§6.2、§7.5.1.1.4、§7.5.1.3.7 | 毒化数据、格式错误、基础错误上报、PCI 奇偶错误和使能位 | [tl](../rtl/tl/pcie_tl.sv)、[config](../rtl/tl/pcie_config.sv) | [tl](../sim/tb_tl.sv)、[完成包与状态位](transaction.md#毒化完成包和奇偶错误)、[毒化写入](peer.md#毒化写入与错误报告)、[下游转发](peer.md#本地上报和下游错误转发)、[rx_limits](../sim/tb_rx_limits.sv)、[controller](../sim/tb_controller.sv) |
| §4.2.6.7.2、§4.2.6.8.1–2、表 8-7、PIPE 5.1 §8.3、§8.10、§8.12 | 逐通道切换 P1、P2 期间的单拍本地唤醒、远端侦听、停钟许可和 Beacon | [ltssm](../rtl/phy/pcie_ltssm.sv)、[pipe](../rtl/phy/pcie_pipe.sv) | [进入低功耗时的唤醒](integration.md#进入-p1-或-p2-时的唤醒)、[pipe_pm_wake](../sim/tb_pipe_pm_wake.sv)、[controller](../sim/tb_controller.sv)、[时序证明](../formal/l1.sv) |
| §4.2.6.7.2 | 按 PHY 直流阻抗和实际速率选择 L1.Idle 的 100 ms 退出 | [ltssm](../rtl/phy/pcie_ltssm.sv)、[phy](../rtl/phy/pcie_phy.sv)、[controller](../rtl/pcie_controller.sv) | [参数与时限](integration.md#l1-中的-100-ms-计时)、[形式证明](../formal/l1.sv)、[recovery](../sim/tb_recovery.sv) |
| §5.3.2.2、§2.6.1.2 | L1 退出时两类有限额度的更新优先级、最大写包等待和 PIPE 首符号计时 | [dl](../rtl/dl/pcie_dl.sv)、[flow](../rtl/dl/pcie_flow.sv) | [最大包](data-link.md#返回-l0-后的额度更新)、[独立计时](peer.md#从-l1-返回后的额度更新时间) |
| §6.2.3.2 | 各已启用错误类别的合并及发送顺序 | [messages](../rtl/tl/pcie_messages.sv) | [消息调度](transaction.md#连续错误的消息调度)、[时序归纳](../formal/messages.sv) |
| §5.3.1.4.1、§6.2.3.2 | D3hot 下区分接收 TLP 与其他错误来源，延后并合并通知 | [controller](../rtl/pcie_controller.sv)、[tl](../rtl/tl/pcie_tl.sv)、[messages](../rtl/tl/pcie_messages.sv) | [通知时机](transaction.md#d3hot-期间的错误上报)、[独立对端](peer.md#d3hot-中立即上报和延后通知)、[tl](../sim/tb_tl.sv)、[超时](../sim/tb_disconnect.sv) |
| §5.2、§5.3.1–2、§4.2.6.7–8 | D0、D3hot、L1 和 L2/L3 Ready，协商打断、停钟和唤醒 | [pm](../rtl/dl/pcie_pm.sv)、[ltssm](../rtl/phy/pcie_ltssm.sv)、[controller](../rtl/pcie_controller.sv) | [pm](../sim/tb_pm.sv)、[recovery](../sim/tb_recovery.sv)、[controller](../sim/tb_controller.sv)、[主动唤醒](peer.md#有待发请求时主动退出-l1)、[独立休眠](peer.md#独立对端发起休眠和唤醒) |
| §5.4.1.2.1、§2.2.8.2、§3.6.2.2 | ASPM 关闭时回复 PM_Active_State_Nak，同拍忽略保留的 DLLP 类型 | [dl](../rtl/dl/pcie_dl.sv)、[pm](../rtl/dl/pcie_pm.sv)、[messages](../rtl/tl/pcie_messages.sv) | [aspm](../sim/tb_aspm.sv)、[tl](../sim/tb_tl.sv) |
| §6.1、§7.7.1 | EP 单向量 MSI、RP 本地 MSI 或 INTA、下游 INTx 转发 | [tl](../rtl/tl/pcie_tl.sv)、[config](../rtl/tl/pcie_config.sv)、[messages](../rtl/tl/pcie_messages.sv) | [tl](../sim/tb_tl.sv)、[Posted 仲裁证明](../formal/posted.sv)、[DMA 与 MSI](transaction.md#dma-写与-msi-共用发送队列)、[连续中断](peer.md#双向写入时连续接收-msi)、[两种地址](transaction.md#低地址与高地址中断写入)、[全宽大包](integration.md#全宽链路上的-4-kib-写入和中断)、[controller](../sim/tb_controller.sv)、[主机枚举](peer.md#外部主机枚举双端控制器)、[断电后重新枚举](peer.md#断电后由主机重新枚举) |
| §2.3.2、§5.3.1、§5.3.1.4.1、§7.3.3 | RP 在 D3hot 时本地处理下游访问，区分 CRS 重试和在途完成包 | [requester](../rtl/tl/pcie_requester.sv)、[config](../rtl/tl/pcie_config.sv)、[tl](../rtl/tl/pcie_tl.sv) | [主机返回行为](transaction.md#根端口处于-d3hot-时的下游请求)、[bridge_pm](../sim/tb_bridge_pm.sv)、[时序证明](../formal/requester.sv) |
| §7.3.1 | 直连设备 1 至 31 在根端口本地返回 UR，设备 0 与下级总线分别发送 Type 0 和 Type 1 | [requester](../rtl/tl/pcie_requester.sv) | [路由表与配置扫描](transaction.md#直连总线上的配置访问)、[外部主机](peer.md#外部主机枚举双端控制器) |
| §7.5.1–3 | Type 0/1 配置头、Cache Line Size 字节使能、EP 的 BAR0、RP 的总线号与转发窗口、链路控制与状态 | [config](../rtl/tl/pcie_config.sv) | [300 种组合](transaction.md#配置空间的参数组合)、[config](../sim/tb_config.sv)、[tl](../sim/tb_tl.sv)、[controller](../sim/tb_controller.sv)、[主机枚举](peer.md#外部主机枚举双端控制器) |
| §2.2.5、§2.2.9、§2.3.1.1 | 字节使能、跨 4 KiB 页、内存读分段、128 B 边界、剩余字节数和中途 CA | [completer](../rtl/tl/pcie_completer.sv) | [形式验证](../formal/completer.sv)、[Yosys 脚本](../formal/completer.ys) |
| §2.2.5、§2.2.9、§2.3.1.1 | 全零字节使能、无副作用读写与完成包字段 | [completer](../rtl/tl/pcie_completer.sv) | [windows](../sim/tb_windows.sv)、[独立对端](../sim/peer.py) |
| §7.5.1.3、§6.12.1.1 | 32 位和 64 位窗口、命令位、单端口回指策略与[逐包配置](transaction.md#接收时的配置) | [tlp_pkg](../rtl/tl/pcie_tlp_pkg.sv)、[completer](../rtl/tl/pcie_completer.sv) | [windows](../sim/tb_windows.sv)、[controller](../sim/tb_controller.sv) |
| §4.2.6.3.6、§4.2.6.4.5、§7.5.3.7–8、§7.7.3.2 | 训练期间再次请求重训练、L1 唤醒后的状态与中断、断链取消和独立清除 | [config](../rtl/tl/pcie_config.sv) | [唤醒和重训练](integration.md#从-l1-唤醒后发起重训练)、 [config](../sim/tb_config.sv)、[controller](../sim/tb_controller.sv) |
| §7.7.3.4、§7.7.5.9、§7.7.6.9、§7.7.7.3–5 | 四组通道表的读回次序、尾部补零、控制字分字节写入与断链复位 | [config](../rtl/tl/pcie_config.sv) | [五十组配置证明](../formal/config.sv)、[脚本](../formal/config.ys)、[方法与结果](transaction.md#逐通道配置寄存器) |
| §4.2.7.2、§7.7.3、§7.7.5–6 | 逐通道预设、均衡请求、两级 Retimer 奇偶错误、带宽事件 | [config](../rtl/tl/pcie_config.sv)、[phy](../rtl/phy/pcie_phy.sv) | [lane_status](../sim/tb_lane_status.sv)、[截断 SKP 后的奇偶检查](phy.md#截断-skp-后的奇偶检查)、[eq_cache](../sim/tb_eq_cache.sv)、[controller](../sim/tb_controller.sv) |

另有[独立参考端](peer.md)，执行 `python sim/peer.py` 从逻辑物理层与数据链路层的接口送入和接收线上字节。添加 `--pipe` 从 Gen1 的 Detect 开始，配合 `--lanes` 指定宽度、`--gen` 指定最终速率，`--width` 指定每通道 8、16 或 32 位，添加 `--root-port` 将受测端切到主机角色。Python 端控制流量、产生错误并核对结果。

## 应用范围

- 每个实例固定为一个 Root Port 或一个单功能 Endpoint，使用固定连接和默认 VC0。本地发起 TC0 请求，完成者接收所有合规 TC 标签。RP 连接一个下游链路，主机处理枚举和地址分配。两端接公共 PCLK 的 Original PIPE PHY。
- 系统选择 1、2、4、8 或 16 条通道，以及 Gen1 至 Gen5 的速率上限。运行时读实际协商结果。逐代 PCLK 选择受 PIPE 5.1 表 3-1 约束。
- 采用基础错误报告、一个 MSI 向量和软件发起的 PCI-PM。当前版本未通告 ASPM、L1 子状态、MSI-X、AER、ECRC 生成及检查、原子操作执行等能力。EP 保持 D3hot 上下文。上层应处理毒化标志和失败状态。
- [能力寄存器](../rtl/tl/pcie_config.sv)和[顶层参数](../rtl/pcie_controller.sv)是评审端口能力的入口。更换 PHY 时需重新核对均衡系数表、消息总线时序、支持的时钟、采样范围和实际可用的功能。

## 仍需验收的工作

| 项目 | 需要的证据 |
| --- | --- |
| 规范版本 | 获取 [PCI-SIG 的 5.0 勘误](https://pcisig.com/PCIExpress/Errata/Base/_5.0)、适用的 ECN、目标形态的附加要求和正式测试规范。逐条登记适用性、RTL 位置及验证结果 |
| 独立协议验证 | 将两种角色分别接入独立 VIP 和参考设备，按所选能力执行协议一致性测试，检查捕获的训练序列、包、异常路径与超时容差 |
| PHY 接入及电气 | 核对真实 PIPE 宏的信号定义、PCLK 切换与停钟唤醒、接收检测、抖动、均衡和通道损耗。在目标板完成各速率的电气与互操作测试 |
| 芯片实现 | 按选定工艺、时钟树、存储器和封装约束完成综合、跨时钟与复位域检查、布局布线、各工艺角时序收敛及持续吞吐测量 |
| 系统流程 | 在主机软件所要求的等待时间下，验证上电、枚举、并发流量、休眠与复位恢复。对外发布认证结论前取得适用的正式测试记录 |

双端 PIPE 仿真共用同一套 RTL。共享的实现错误可能在两端相互抵消。独立参考端、外部向量、错误注入和单侧协议激励用于补充检查。RTL 结构检查针对逻辑连接，芯片的最高可运行频率仍由目标平台的时序报告确定。
