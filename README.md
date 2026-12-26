# pcie5-mac

面向 PCI Express 5.0 的开源 SystemVerilog 控制器。设计目标为可配置的 Endpoint 和 Root Port，包含逻辑物理层、数据链路层、事务层与配置空间。下接 Original PIPE PHY，采用低引脚数接口，外部时钟电路同时驱动 MAC 和 PHY。

**当前为开发版本。** 下表只记录已有的 RTL 和功能验证。完整控制器的一致性仍需按 PCI-SIG 的规范、勘误和测试规范验收。

从 [pcie_controller.sv](rtl/pcie_controller.sv) 和[接入说明](docs/integration.md)开始。综合文件清单见 [rtl/files.f](rtl/files.f)。

| 版本 | 已交付功能 | 对应的模块功能测试 |
| --- | --- | --- |
| v0.1.0 | PIPE 接收检测、功耗和速率切换、并行接口节拍 | [tb_pipe](sim/tb_pipe.sv) |
| v0.2.0 | 逐通道加扰、解扰、Gen5 预编码、直流平衡、训练序列、时钟补偿序列编解码 | [tb_codec](sim/tb_codec.sv)、[tb_os](sim/tb_os.sv) |
| v0.3.0 | 端口间训练、通道反转与对齐、升降速、均衡 | [tb_link](sim/tb_link.sv)、[tb_detect](sim/tb_detect.sv)、[tb_equalizer](sim/tb_equalizer.sv) |
| v0.3.1 | 按 PIPE 5.1 §2 修正 Gen5 时钟方向，加入多通道切频握手和逐通道消息总线模块 | [tb_pipe](sim/tb_pipe.sv)、[tb_pipe_bus](sim/tb_pipe_bus.sv)、[tb_link](sim/tb_link.sv) |
| v0.4.0 | 两代编码的 TLP/DLLP 成帧、同拍多包接收、校验、撤销包和数据流结束 | [tb_frame](sim/tb_frame.sv) |
| v0.5.0 | VC0 流控、序号、确认与重发、按类别分队列、两端数据链路互连 | [tb_replay](sim/tb_replay.sv)、[tb_flow](sim/tb_flow.sv)、[tb_dl](sim/tb_dl.sv) |
| v0.6.0 | Type 0/1 配置寄存器、64 位 BAR、MSI、扩展能力、直接协商 Gen5 均衡 | [tb_config](sim/tb_config.sv)、[tb_link](sim/tb_link.sv) |
| v0.7.0 | 请求、完成、分段读、超时、消息、配置和应用接口 | [tb_requester](sim/tb_requester.sv)、[tb_completer](sim/tb_completer.sv)、[tb_tl](sim/tb_tl.sv) |
| v0.8.0 | 四层集成、逐通道裕量测量、PCI-PM、双端枚举和内存读写 | [tb_margin](sim/tb_margin.sv)、[tb_pm](sim/tb_pm.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.8.1 | 同速重训练、重新协商速率、热复位、禁用与重新建链、异常重试上限 | [tb_recovery](sim/tb_recovery.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.9.0 | Polling.Compliance、两代基本与修改型码流、抖动码型、锁定和误码状态 | [tb_pattern](sim/tb_pattern.sv)、[tb_compliance](sim/tb_compliance.sv) |
| v0.10.0 | Loopback Slave、Gen5 单通道均衡、相邻通道测试码型和环回退出 | [tb_loopback](sim/tb_loopback.sv) |
| v0.11.0 | 断链时的请求收尾、状态通知、EP 配置复位与完成超时控制 | [tb_disconnect](sim/tb_disconnect.sv) |
| v0.12.0 | 逐通道错误与两级 Retimer 状态、均衡请求、Gen2 去加重、Root 错误报告 | [tb_lane_status](sim/tb_lane_status.sv)、[tb_controller](sim/tb_controller.sv)、[tb_tl](sim/tb_tl.sv) |
| v0.12.1 | 调整环回判断信号的声明顺序，解决 v0.12.0 在 Icarus 与 slang 的编译问题 | 顶层展开与后续版本的双端功能测试 |
| v0.13.0 | 按速率选择独立的 PIPE 时钟、同频切速握手 | [tb_controller](sim/tb_controller.sv) |
| v0.14.0 | 自主均衡完成后启动链路层、按速率保存设置、自动清除均衡请求 | [tb_eq_cache](sim/tb_eq_cache.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.15.0 | 有序集与数据流的边界、错误通道定位、链路恢复后的读写 | [tb_stream_rules](sim/tb_stream_rules.sv)、[tb_frame](sim/tb_frame.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.16.0 | 识别非法包类型与超长包，按完整性、序号和事务格式分层处理 | [tb_rx_limits](sim/tb_rx_limits.sv) |
| v0.17.0 | 锁定读、原子请求的异常完成、配置探测值与分段完成匹配 | [tb_completer](sim/tb_completer.sv)、[tb_requester](sim/tb_requester.sv) |
| v0.18.0 | 按角色报告错误、同拍多类错误、毒化数据与消息类型检查 | [tb_tl](sim/tb_tl.sv) |
| v0.19.0 | 重发期间的 ACK / NAK 处理、传统编码的传输中断、从 L1 恢复时的锁定检查 | [tb_replay](sim/tb_replay.sv)、[tb_stream_rules](sim/tb_stream_rules.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.20.0 | 双向流控额度缩放、普通额度回落、完整 4 KiB 写包的发送与接收 | [tb_fc_window](sim/tb_fc_window.sv)、[tb_flow](sim/tb_flow.sv)、[tb_max_packet](sim/tb_max_packet.sv) |
| v0.21.0 | 两端不同的速率、通道与预编码设置，均衡评估取消、重启和重新选取预设 | [tb_controller](sim/tb_controller.sv)、[tb_pipe_bus](sim/tb_pipe_bus.sv) |
| v0.22.0 | 长包后的连续时钟补偿、各通道独立增减补偿符号及接收对齐 | [tb_skip_schedule](sim/tb_skip_schedule.sv)、[tb_skew](sim/tb_skew.sv) |
| v0.23.0 | 启动速率限制、带宽变化原因与通知、在线缩宽时保留通道种子 | [tb_rewidth](sim/tb_rewidth.sv)、[tb_config](sim/tb_config.sv)、[tb_recovery](sim/tb_recovery.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.24.0 | 按端口角色预留读响应、双向整页读取和小型 BAR 边界检查 | [tb_requester](sim/tb_requester.sv)、[tb_completer](sim/tb_completer.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.25.0 | 主机端口独立的 MSI 和传统中断、PME 排队、带宽与均衡事件通知 | [tb_tl](sim/tb_tl.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.26.0 | L0 静默恢复、切速失败回退、接收锁定超时与通道号核对 | [tb_link](sim/tb_link.sv)、[tb_recovery](sim/tb_recovery.sv)、[tb_rewidth](sim/tb_rewidth.sv) |
| v0.27.0 | 部分通道完成速率协商，按通道计数 TS2、选择预设与切速参数 | [tb_speed](sim/tb_speed.sv)、[tb_eq_cache](sim/tb_eq_cache.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.28.0 | 均衡期间延长训练码流、限制最大间隔、保持电气空闲序列完整 | [tb_training_interval](sim/tb_training_interval.sv)、[tb_link](sim/tb_link.sv)、[tb_recovery](sim/tb_recovery.sv) |
| v0.29.0 | 逐通道接收极性纠正、TS2 才显现的反接、两端完成纠正时间不同 | [tb_controller](sim/tb_controller.sv) |
| v0.30.0 | 恢复前逐通道确认块对齐、错误封锁、传输中同步头损坏与数据重发 | [tb_alignment](sim/tb_alignment.sv)、[tb_stream_rules](sim/tb_stream_rules.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.31.0 | PME 溢出时继续交付配置读应答、同拍释放和接收待处理事件 | [tb_pme](sim/tb_pme.sv)、[tb_tl](sim/tb_tl.sv) |
| v0.32.0 | Gen3 接收预设提示、分通道捕获与配置读回、区分 Gen5 直升 | [tb_controller](sim/tb_controller.sv)、[tb_eq_cache](sim/tb_eq_cache.sv) |
| v0.33.0 | 桥接读应答的 BCM 字节数处理、配置重试期间的过期应答隔离 | [tb_requester](sim/tb_requester.sv) |
| v0.34.0 | 丢弃没有映射的流量类别，同拍保留 TC0 数据和顺序 | [tb_traffic](sim/tb_traffic.sv)、[tb_rx_limits](sim/tb_rx_limits.sv) |
| v0.35.0 | 低功耗双向电气空闲握手、P2 停钟与恢复、保留关机准备阶段的链路状态 | [tb_pipe](sim/tb_pipe.sv)、[tb_recovery](sim/tb_recovery.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.36.0 | 低功耗确认同拍停止发新包，重训练后恢复协商并放行延迟请求 | [tb_pm](sim/tb_pm.sv)、[tb_controller](sim/tb_controller.sv) |
| v0.37.0 | 接收队列满时保留已交付包的进度，按线序接收剩余容量内的包 | [tb_traffic](sim/tb_traffic.sv)、[tb_burst](sim/tb_burst.sv) |
| v0.38.0 | 主机拒绝未启用的 ASPM L1 请求，保留同拍合法的电源管理消息 | [tb_aspm](sim/tb_aspm.sv)、[tb_pm](sim/tb_pm.sv)、[tb_tl](sim/tb_tl.sv) |

## PIPE 参数

| 参数 | 含义 | 可选值 |
| --- | --- | --- |
| `LANES` | 物理通道数量 | 1、2、4、8、16 |
| `PIPE_WIDTH` | 每条通道每拍的有效数据位数 | 8、16、32 |
| `PCLK_MIN_KHZ` | PHY 输入 PCLK 的最低频率，单位 kHz | 从 62500 开始按 2 倍递增。8、16、32 位模式的上限依次为 4000000、500000、250000 |
| `PCLK_GEN1_KHZ` 至 `PCLK_GEN4_KHZ` | 各代际独立指定 PCLK，单位 kHz | 默认 0，按下限自动选频。非零值须满足下表和时钟下限 |
| `HANDSHAKE_ALL_RATES` | 依 PHY 手册选择切速时的 PclkChangeOk/Ack | 0 仅在 PCLK 改变时握手，1 每次切速均握手 |

下表列出 Original PIPE 支持的 PCLK，单位为 MHz。每个单元格的首项为原生节拍。以 32 位 Gen1 为例，下限选为 125 MHz 时，PCLK 实际选为 250 MHz，每 4 拍传一次数据。Gen5 的时钟由每通道位宽唯一确定。

| 速率 | 8 位 | 16 位 | 32 位 |
| --- | ---: | ---: | ---: |
| Gen1 · 2.5 GT/s | 250、500、1000、2000、4000 | 125、250、500 | 62.5、250 |
| Gen2 · 5 GT/s | 500、1000、2000、4000 | 250、500 | 125、250 |
| Gen3 · 8 GT/s | 1000、2000、4000 | 500、1000 | 250、500 |
| Gen4 · 16 GT/s | 2000、4000 | 1000 | 500 |
| Gen5 · 32 GT/s | 4000 | 2000 | 1000 |

频率是 PHY 接口需求。目标工艺和板级时序需要另外实测。Gen5 ×16 单向扣除 128b/130b 编码后约为 63.02 GB/s，实际有效载荷还受分组开销、流控和实现吞吐量影响。

## 运行模块功能测试

Windows 下使用 PowerShell 7 和已加入 PATH 的 OSS CAD Suite，可从仓库根目录运行任意一个功能测试。以下命令运行 Gen5 ×1 双端控制器，包含配置、双向数据、MSI、裕量测量和休眠唤醒。

```powershell
./sim/run.ps1 controller -Parameters @{N=1; G=5; STRESS=1}
```

脚本用相对路径调用 Icarus 的预处理器、编译器和运行时，支持中文工作目录。切换工具版本时应使用与新版本配套的 `build/ivl`。

在项目根目录用 Icarus Verilog 选择一个模块运行。下面以 `tb_pipe` 为例，替换命令中的测试名即可运行表中其他模块。

```sh
iverilog -g2012 -s tb_pipe -o tb_pipe.vvp -f rtl/files.f sim/tb_pipe.sv
vvp tb_pipe.vvp
```

双端测试还需加入数字 PHY 模型。例如验证反向接线的 Gen5 ×16 时运行

```sh
iverilog -g2012 -s tb_link -Ptb_link.N=16 -Ptb_link.REVERSE=1 -o link.vvp -f rtl/files.f sim/pipe_channel.sv sim/tb_link.sv
vvp link.vvp
```

[链路层次与验证记录](docs/phy.md)说明测试覆盖、接口约定和 PHY 假设。

[数据链路层](docs/data-link.md)说明流控、重传、包的排列顺序和接收缓冲区要求。

[事务接口](docs/transaction.md)说明应用如何发起请求、返回数据和处理中断。

## 规范依据

- [PCI Express Base Specification 5.0 v1.0](https://pcisig.com/PCIExpress/Specs/Base/_5.0_1.0)，2019-05-22 版本。[2022-01-07 勘误](https://pcisig.com/PCIExpress/Errata/Base/_5.0)待逐项核对。
- [Intel PIPE 5.1](https://www.intel.com/content/dam/www/public/us/en/documents/white-papers/phy-interface-pci-express-sata-usb30-architectures-3.1.pdf)，表 3-1、第 6 章、§8.2、§8.3、§8.6、§8.9、§8.19、§8.26 和第 10 章。
- 通道编解码和有序集对应 Base 5.0 §4.2.1.3、§4.2.2.4–5、§4.2.4、§4.2.7、附录 C。
- 包格式和数据完整性对应 Base 5.0 §3.5、§3.6、§4.2.1.2、§4.2.2.3。
- 配置空间按 Base 5.0 §7.5 至 §7.7 编排。默认 Vendor ID 和 Device ID 仅作为仿真示例，设备集成时应填入分配给产品的值。
- [MIT 许可证](LICENSE)适用于本项目源码。规范文档由各发布方提供。
