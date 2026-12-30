# pcie5-mac

面向 PCI Express 5.0 的开源 SystemVerilog 控制器。设计目标为可配置的 Endpoint 和 Root Port，包含逻辑物理层、数据链路层、事务层与配置空间。下接 Original PIPE PHY，采用低引脚数接口，外部时钟电路同时驱动 MAC 和 PHY。

**当前为开发版本。** [顶层模块](rtl/pcie_controller.sv)已经连通两种端口角色，双端数字仿真覆盖 Gen1 至 Gen5 和 ×1、×2、×4、×8、×16。目标芯片时序、真实 PHY 互操作、PCI-SIG 勘误与正式一致性验收仍待完成。

| 要做的事 | 入口 |
| --- | --- |
| 集成控制器 | [接入顺序、复位和时钟](docs/integration.md)、[综合文件清单](rtl/files.f) |
| 选择带宽 | 用 `LANES` 和 `MAX_GEN` 选择通道数与代际上限，用 `ROOT_PORT` 选择角色。工作时由 RP 的 Link Control 2 选择目标速率，读 `link_width` 和 `gen` 获取协商结果 |
| 连接上层应用 | [事务接口和寄存器行为](docs/transaction.md)、[接收缓冲和重发](docs/data-link.md) |
| 连接 PIPE PHY | [端口映射、切频、均衡与假设](docs/phy.md) |
| 核对协议 | [规范条款、RTL 与功能测试](docs/requirements.md) |
| 接入独立仿真对端 | [Python 参考端、逐通道核对和 Gen5 ×16 用例](docs/peer.md)、[8、16 和 32 位 PIPE](docs/peer.md#每条通道的位宽)、[部分接线](docs/peer.md#宽端口只接部分通道) |
| 枚举单个设备端 | [独立 PIPE 主机、自动分配 BAR0 与 MSI](docs/peer.md#通过独立-pipe-对端枚举设备) |
| 由主机程序枚举双端控制器 | [外部主机](docs/peer.md#外部主机枚举双端控制器)、[枚举脚本](sim/host_probe.py) |
| 查看版本 | [逐版变更与验证记录](CHANGELOG.md) |

从 v0.90.0 开始，应用接收内存写使用 `mem_p_*`，接收需要应答的读和 I/O 请求使用 `mem_np_*`。两路可以同拍接收。已有集成请按[事务接口](docs/transaction.md)分别连接两组握手，保留原有读应答接口。

从 v0.372.0 开始，RP 已交给应用的读和 I/O 命令在断链后仍须返回一次应答。控制器会接收并丢弃这份旧应答，再接纳新请求。EP 随断链取消旧命令。见[断链时的应答约定](docs/transaction.md#断链时尚未返回的应用应答)。

## PIPE 参数

| 参数 | 含义 | 可选值 |
| --- | --- | --- |
| `LANES` | 物理通道数量 | 1、2、4、8、16 |
| `PIPE_WIDTH` | 每条通道每拍的有效数据位数 | 8、16、32 |
| `PCLK_MIN_KHZ` | PHY 输入 PCLK 的最低频率，单位 kHz | 从 62500 开始按 2 倍递增。8、16、32 位模式的上限依次为 4000000、500000、250000 |
| `PCLK_GEN1_KHZ` 至 `PCLK_GEN4_KHZ` | 各代际独立指定 PCLK，单位 kHz | 默认 0，按下限自动选频。非零值须满足下表和时钟下限 |
| `HANDSHAKE_ALL_RATES` | 依 PHY 手册选择切速时的 PclkChangeOk/Ack | 0 仅在 PCLK 改变时握手，1 每次切速均握手 |
| `ASYNC_DETECT` | 从 L2 唤醒时可在 P2 检测接收端 | 默认 0。PHY 声明 `AsynchReceiverDetectSupport` 时可置 1。依靠持续 Beacon 唤醒并重新建链时，两端都需支持并启用。见 [P2 检测握手](docs/phy.md#p2-异步接收检测) |
| `L1_100MS_TIMEOUT` | 按 PHY 在 L1 的接收端直流阻抗选择 | 默认 0。若在 L1 无法满足 2.5 GT/s 的 ZRX-DC 要求，设为 1，实际 Gen3 至 Gen5 在 L1.Idle 的 100 ms 门限到期后进入 Recovery，计入时钟余量时标称为 101.6 ms。见[计时依据](docs/integration.md#l1-中的-100-ms-计时) |
| `DYNAMIC_PRESETS` | Gen3 至 Gen5 的发送均衡系数来源 | 0 用固定全摆幅表，1 通过 PIPE 分速率、分通道读取 P0 至 P10 |
| `MIN_FOM` | 接受当前接收评估结果的最低分 | 8 位，默认 1。按 PHY 对目标误码率给出的分值配置 |
| `EQ_ROUND_TRIP_NS` | 均衡往返延迟预算，含本端逻辑延迟，单位 ns | 默认 500。按实际通道、Retimer 和逻辑延迟设置，当前实现接受 0 至 99000 |
| `GEN4_TIME_STEPS`、`GEN4_TIME_RANGE`、`GEN4_VOLT_STEPS`、`GEN4_VOLT_RANGE` 和相应的 `GEN5_*` | 分速率配置接收器的时间和电压裕量 | 默认每向 32 步、20% UI、50 mV。Gen4 允许仅测时间。见[接收端裕量测量](docs/phy.md#接收端裕量测量) |

下表列出 Original PIPE 支持的 PCLK，单位为 MHz。每个单元格的首项为原生节拍。以 32 位 Gen1 为例，下限选为 125 MHz 时，PCLK 实际选为 250 MHz，每 4 拍传一次数据。Gen5 的时钟由每通道位宽唯一确定。

| 速率 | 8 位 | 16 位 | 32 位 |
| --- | ---: | ---: | ---: |
| Gen1 · 2.5 GT/s | 250、500、1000、2000、4000 | 125、250、500 | 62.5、250 |
| Gen2 · 5 GT/s | 500、1000、2000、4000 | 250、500 | 125、250 |
| Gen3 · 8 GT/s | 1000、2000、4000 | 500、1000 | 250、500 |
| Gen4 · 16 GT/s | 2000、4000 | 1000 | 500 |
| Gen5 · 32 GT/s | 4000 | 2000 | 1000 |

频率是 PHY 接口需求。目标工艺和板级时序需要另外实测。Gen5 ×16 单向扣除 128b/130b 编码后约为 63.02 GB/s，实际有效载荷还受分组开销、流控和实现吞吐量影响。

运行 `./sim/run.ps1 clock_plans` 会逐一核对表中 140 种频率组合和两种切频握手。模型以皮秒为单位驱动 PCLK，检查每个有效拍的位置、块起点、有效周期数和计时频率的切换。运行 `python formal/pipe_matrix.py` 可对 5 种通道数、140 种频率组合、2 种切频策略做 1,400 组时序证明。完整控制器的变频与固定 4 GHz 逻辑场景见[逻辑物理层](docs/phy.md#时钟与有效数据拍)和[独立对端按代际选频](docs/peer.md#逐代设置-pclk)。

## 运行模块功能测试

Windows 下使用 PowerShell 7 和已加入 PATH 的 OSS CAD Suite，可从仓库根目录运行 SystemVerilog 功能测试。独立协议对端通过 [peer.py](sim/peer.py) 启动，可用 `--model` [复用已编译的仿真程序](docs/peer.md#复用已编译的仿真程序)。以下命令运行 Gen5 ×1 双端控制器，包含配置、双向数据、MSI、裕量测量和休眠唤醒。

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
iverilog -g2012 -s tb_link -Ptb_link.N=16 -Ptb_link.REVERSE=1 -o link.vvp -f rtl/files.f sim/pipe_channel.sv sim/pipe_sideband.sv sim/tb_link.sv
vvp link.vvp
```

用带 `read_slang` 的 Yosys 生成模型。接收序号、Gen1 大载荷仲裁、PIPE 换钟、接收检测、消息总线、五代加扰与解扰、Gen5 数据块预编码、Gen3 至 Gen5 的 SKP 奇偶检查、解偏斜缓存、连续 TS2、训练序列的直流平衡、流控接收和发送额度、发送重放、接收队列、请求端的返回空间和完成端的读分段用 `yosys-smtbmc` 和 Bitwuzla 做基础检查与时序归纳。证明范围和 Windows 命令见[物理层](docs/phy.md)、[数据链路层](docs/data-link.md)与[事务接口](docs/transaction.md)。

```sh
mkdir -p build
yosys -s formal/sequence.ys
yosys-smtbmc -s bitwuzla --presat -t 5 build/sequence.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/sequence.smt2
yosys -s formal/ack_service.ys
for model in build/ack_service_x*_w*.smt2; do
  yosys-smtbmc -s bitwuzla --presat -t 20 "$model"
  yosys-smtbmc -s bitwuzla -i -t 16 "$model"
  yosys-smtbmc -s bitwuzla -c -t 18 "$model"
done
yosys -s formal/pipe.ys
yosys-smtbmc -s bitwuzla -t 4 build/pipe.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/pipe.smt2
yosys-smtbmc -s bitwuzla -c -t 80 build/pipe.smt2
yosys -s formal/speed_window.ys
yosys-smtbmc -s bitwuzla --presat -t 4 build/speed_window.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/speed_window.smt2
yosys-smtbmc -s bitwuzla -c -t 10 build/speed_window.smt2
yosys -s formal/pipe_bus.ys
yosys-smtbmc -s bitwuzla -t 4 build/pipe_bus.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/pipe_bus.smt2
yosys-smtbmc -s bitwuzla -c -t 18 build/pipe_bus.smt2
yosys -s formal/pipe_eval.ys
yosys-smtbmc -s bitwuzla -t 13 build/pipe_eval.smt2
yosys-smtbmc -s bitwuzla -i -t 8 build/pipe_eval.smt2
yosys-smtbmc -s bitwuzla -c -t 28 build/pipe_eval.smt2
yosys -s formal/legacy.ys
yosys-smtbmc -s bitwuzla -t 3 build/legacy.smt2
yosys-smtbmc -s bitwuzla -i -t 3 build/legacy.smt2
yosys -s formal/blocks.ys
yosys-smtbmc -s bitwuzla -t 3 build/blocks.smt2
yosys-smtbmc -s bitwuzla -i -t 3 build/blocks.smt2
yosys-smtbmc -s bitwuzla -c -t 18 build/blocks.smt2
yosys -s formal/skp.ys
yosys-smtbmc -s bitwuzla -t 4 build/skp.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/skp.smt2
yosys-smtbmc -s bitwuzla -c -t 23 build/skp.smt2
yosys -s formal/deskew.ys
yosys-smtbmc -s bitwuzla -t 4 build/deskew.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/deskew.smt2
yosys-smtbmc -s bitwuzla -c -t 20 build/deskew.smt2
yosys -s formal/idle_entry.ys
yosys-smtbmc -s bitwuzla -t 16 build/idle_entry.smt2
yosys-smtbmc -s bitwuzla -c -t 16 build/idle_entry.smt2
yosys -s formal/legacy_tail.ys
yosys-smtbmc -s bitwuzla --presat -t 4 build/legacy_tail.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/legacy_tail.smt2
yosys-smtbmc -s bitwuzla -c -t 22 build/legacy_tail.smt2
yosys -s formal/ts_fault.ys
yosys-smtbmc -s bitwuzla -t 36 build/ts_fault.smt2
yosys-smtbmc -s bitwuzla -c -t 36 build/ts_fault.smt2
yosys -s formal/loop_exit.ys
yosys-smtbmc -s bitwuzla -t 3 build/loop_exit.smt2
yosys-smtbmc -s bitwuzla -i -t 3 build/loop_exit.smt2
yosys-smtbmc -s bitwuzla -c -t 55 build/loop_exit.smt2
yosys -s formal/polling.ys
yosys-smtbmc -s bitwuzla -t 4 build/polling.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/polling.smt2
yosys-smtbmc -s bitwuzla -c -t 12 build/polling.smt2
yosys -s formal/width.ys
for lanes in 1 2 4 8 16
do
  yosys-smtbmc -s bitwuzla -t 2 build/width_$lanes.smt2
  yosys-smtbmc -s bitwuzla -i -t 2 build/width_$lanes.smt2
  yosys-smtbmc -s bitwuzla -c -t 3 build/width_$lanes.smt2
done
yosys -s formal/training.ys
yosys-smtbmc -s bitwuzla -t 3 build/training.smt2
yosys-smtbmc -s bitwuzla -i -t 3 build/training.smt2
yosys-smtbmc -s bitwuzla -c -t 12 build/training.smt2
yosys -s formal/margin.ys
for role in ep rp
do
  yosys-smtbmc -s bitwuzla --presat -t 12 build/margin_$role.smt2
  yosys-smtbmc -s bitwuzla -i -t 12 build/margin_$role.smt2
  yosys-smtbmc -s bitwuzla -c -t 18 build/margin_$role.smt2
done
yosys -s formal/pipe_clear.ys
yosys-smtbmc -s bitwuzla --presat -t 18 build/pipe_clear.smt2
yosys-smtbmc -s bitwuzla -i -t 8 build/pipe_clear.smt2
yosys-smtbmc -s bitwuzla -c -t 23 build/pipe_clear.smt2
yosys -s formal/balance.ys
yosys-smtbmc -s bitwuzla -t 3 build/balance.smt2
yosys-smtbmc -s bitwuzla -i -t 3 build/balance.smt2
yosys -s formal/flow.ys
yosys-smtbmc -s bitwuzla -t 2 build/flow.smt2
yosys-smtbmc -s bitwuzla -i -t 2 build/flow.smt2
yosys -s formal/credits.ys
yosys-smtbmc -s bitwuzla -t 4 build/credits.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/credits.smt2
yosys-smtbmc -s bitwuzla -c -t 14 build/credits.smt2
yosys -s formal/schedule.ys
yosys -s formal/multi_tlp.ys
for width in 8 16 32
do
  yosys-smtbmc -s bitwuzla -t 8 build/schedule_$width.smt2
  yosys-smtbmc -s bitwuzla -i -t 8 build/schedule_$width.smt2
  yosys-smtbmc -s bitwuzla -c -t 16 build/schedule_$width.smt2
done
yosys -s formal/replay.ys
for model in replay_8 replay_16 replay
do
  yosys-smtbmc -s bitwuzla -t 4 build/$model.smt2
  yosys-smtbmc -s bitwuzla -i -t 4 build/$model.smt2
  yosys-smtbmc -s bitwuzla -c -t 14 build/$model.smt2
done
yosys -s formal/queues.ys
yosys-smtbmc -s bitwuzla -t 3 build/queues.smt2
yosys-smtbmc -s bitwuzla -i -t 3 build/queues.smt2
yosys-smtbmc -s bitwuzla -c -t 8 build/queues.smt2
yosys-smtbmc -s bitwuzla -t 3 build/queues_rp.smt2
yosys-smtbmc -s bitwuzla -i -t 3 build/queues_rp.smt2
yosys-smtbmc -s bitwuzla -c -t 8 build/queues_rp.smt2
yosys -s formal/restart.ys
for payload in 128 4096
do
  yosys-smtbmc -s bitwuzla -t 10 build/restart_$payload.smt2
  yosys-smtbmc -s bitwuzla -i -t 4 build/restart_$payload.smt2
  yosys-smtbmc -s bitwuzla -c -t 36 build/restart_$payload.smt2
done
yosys -s formal/completer.ys
for model in build/completer.smt2 build/rp_completer.smt2
do
  yosys-smtbmc -s bitwuzla --presat -t 5 "$model"
  yosys-smtbmc -s bitwuzla -i -t 3 "$model"
  yosys-smtbmc -s bitwuzla -c -t 10 "$model"
done
yosys -s formal/completer_payload.ys
yosys -s formal/messages.ys
yosys-smtbmc -s bitwuzla -t 4 build/messages.smt2
yosys-smtbmc -s bitwuzla -i -t 4 build/messages.smt2
yosys-smtbmc -s bitwuzla -c -t 8 build/messages.smt2
yosys -s formal/ep_status.ys
yosys-smtbmc -s bitwuzla -t 5 build/ep_status.smt2
yosys-smtbmc -s bitwuzla -i -t 5 build/ep_status.smt2
yosys-smtbmc -s bitwuzla -c -t 12 build/ep_status.smt2
yosys -s formal/posted.ys
yosys-smtbmc -s bitwuzla -t 3 build/posted.smt2
yosys-smtbmc -s bitwuzla -i -t 3 build/posted.smt2
yosys-smtbmc -s bitwuzla -c -t 5 build/posted.smt2
yosys -s formal/requester.ys
for role in ep rp ep_page rp_page
do
  yosys-smtbmc -s bitwuzla --presat -t 3 build/requester_$role.smt2
  yosys-smtbmc -s bitwuzla -i -t 3 build/requester_$role.smt2
  yosys-smtbmc -s bitwuzla -c -t 9 build/requester_$role.smt2
done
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
