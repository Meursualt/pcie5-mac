# 用独立参考端验证链路层和事务层

[Python 端](../sim/peer.py)使用 [cocotbext-pcie 0.2.16](https://pypi.org/project/cocotbext-pcie/0.2.16/) 的 TLP、DLLP 对象和 DLLP CRC。Python 根据 Base 5.0 §3.6、§4.2.1.2 和 §4.2.2.3 另外构造链路序号、LCRC 和定界符。独立端与 [SystemVerilog 测试环境](../sim/tb_peer.sv) 在每个有效 PIPE 周期按每通道 8、16 或 32 位交换数据和控制标志。可综合文件清单保持独立。

## 运行

在项目根目录使用 Python 3.10 或更高版本。默认方式需要 PATH 中的 Icarus 编译器与 vvp 运行时，Windows 上还需要 PowerShell 7。可在独立的 Python 环境中安装仿真依赖。

```sh
python -m pip install cocotbext-pcie==0.2.16
python sim/peer.py --gen 5
python sim/peer.py --gen 5 --root-port
```

`--gen` 可以选择 1 至 5。Gen1 和 Gen2 交换数据字节和 K 标志，Gen3 至 Gen5 交换定界 Token 和数据。软件端依次在每拍第 0、1、2、3 字节开始送包，部分包头跨越拍边界。运行时保留 Python 断言。脚本自行编译并启动仿真器。

### 复用已编译的仿真程序

宽链路可以先把 [tb_peer](../sim/tb_peer.sv) 编译为本机程序，再用 `--model` 指定它的路径。Python 只负责驱动独立对端。同一程序可以切换速率、注入条件和业务场景。首次使用和改动 RTL 后都要用当前源码编译。未指定 `--model` 时仍自动编译并启动 Icarus。

下面在带有 Verilator 和 C++20 编译器的环境中生成 ×8 主机端口，随后共用它执行五种速率。每条命令单独启动一次仿真。

```sh
mkdir -p build
verilator --binary --timing -Wno-fatal --replication-limit 131072 --top-module tb_peer \
  --Mdir build/peer8 -GROOT_PORT=1 -GPIPE=1 -GLANES=8 -GALL_RATES=1 \
  -f rtl/files.f sim/pipe_sideband.sv sim/tb_peer.sv
model=build/peer8/Vtb_peer
python sim/peer.py --model "$model" --pipe --root-port --lanes 8 --all-rates --gen 1 --messages
python sim/peer.py --model "$model" --pipe --root-port --lanes 8 --all-rates --gen 2 --sequence
python sim/peer.py --model "$model" --pipe --root-port --lanes 8 --all-rates --gen 3 --ack-window
python sim/peer.py --model "$model" --pipe --root-port --lanes 8 --all-rates --gen 4 --elastic --invert
python sim/peer.py --model "$model" --pipe --root-port --lanes 8 --all-rates --gen 5 --precode tx --traffic --invert
```

本机验证使用 Verilator 5.055 定时模型。五组依次检查了 33 个消息包、序号空洞和作废、两份完成包的重发、10 组变长 SKP 与 1,280 B 数据，以及两向各 96 笔连续写入。最后一组的最长确认延迟是 49 个符号时间，测试上限为 163。

训练前，程序通过 `+params` 单独读回 18 项编译参数，再与本轮设置逐项比较。若用 8 个 Tag 的程序执行需要 32 个 Tag 的 `--reads tags`，会报告 `tb_peer TAGS=8, expected 32`。时钟设置也参与比较，包括表示自动选频的 0。旧版程序缺少参数回报时会提示重新编译。这里只核对编译选项，换版时请同时更新程序和脚本。

一个 ×16 端口也可以只接 8 至 15 号物理通道。以下两组复用同一 EP 模型，经过两次接收端检测和完整 12 ms 间隔，均协商为 Gen5 ×8。在 128 B 和 64 B 读完成边界下各核对 66 个分片、2 份迟到结果和 Tag 复用。

```sh
verilator --binary --timing -Wno-fatal --replication-limit 131072 --top-module tb_peer \
  --Mdir build/peer16 -GPIPE=1 -GLANES=8 -GPINS=16 -GFIRST_PIN=8 -GTAGS=32 \
  -GREVERSE=1 -GDYNAMIC=1 -GPRECODE=1 -f rtl/files.f sim/pipe_sideband.sv sim/tb_peer.sv
model=build/peer16/Vtb_peer
python sim/peer.py --model "$model" --pipe --gen 5 --port-lanes 16 --first-pin 8 --lanes 8 \
  --reverse --dynamic --reads --invert --direct no-eq --precode rx --rcb-128
python sim/peer.py --model "$model" --pipe --gen 5 --port-lanes 16 --first-pin 8 --lanes 8 \
  --reverse --dynamic --reads --renumber --precode both
```

## 通过独立 PIPE 对端枚举设备

`--enumerate` 让 [PciHostBridge 的配置访问](../sim/host_probe.py)经过 [Python 对端](../sim/peer.py)发往单独的 RTL Endpoint。主机把直连总线设为 02h，只向设备号 0 发送 Type 0 配置请求。每次访问按偏移和长度生成字节使能，接收完成包后核对 Tag、状态、设备号和返回长度。参考端负责训练、加扰、定界、序号、校验和确认。

主机自动发现 `02:00.0`，读取两条能力链，分配 4 KiB 的 64 位可预取 BAR0，打开内存译码与总线主控，配置 MSI。随后读取 Link Status，核对实际速率和宽度。主机在分配出的 BAR0 偏移 780h 写入 128 B 并完整读回。验证中预留了向量 0。EP 必须在地址 `0xfee00000` 发送数据为 2 的一笔 32 位 MSI 写入，交给主机中断地址空间后，只有目标向量的事件置位。

```sh
python sim/peer.py --pipe --enumerate --width 8 --gen 5 --lanes 2 --precode tx --reverse --dynamic
python sim/peer.py --pipe --enumerate --width 16 --gen 5 --lanes 16 --pclk-khz 500000 500000 1000000 1000000 --all-rates --precode rx --invert --reverse --direct edge
```

本版在 Gen1 ×1、Gen2 ×2、Gen3 ×4、Gen4 ×8 和 Gen5 ×16 完成了独立枚举、BAR0 数据与非零 MSI 验证。增加配置头 0Ch 字节读写后，Gen5 ×2 的 8 位接口与 Gen5 ×16 的 16 位接口均在枚举程序内执行了 76 次 Type 0 访问。此计数截止到读取 Link Status 之前，另外的链路训练、特性与均衡状态查询单独计算。

## 外部主机枚举双端控制器

[host_probe.py](../sim/host_probe.py) 使用 cocotbext-pcie 0.2.16 的 `PciHostBridge`、`PciDevice` 和 `MsiRegion` 直接操作 [tb_controller](../sim/tb_controller.sv)。两端都运行本项目的 RTL，使用各自的 PIPE 接口和数字 PHY。主机程序控制枚举与资源分配。若需由独立对端产生物理层和数据链路层的符号，见下文的 `peer.py --pipe`。

主机总线只接入 `00:01.0` 这一个 RP，访问它时走本地配置接口。模型扫描到桥后写入总线号，在下游发现 `01:00.0`。下游配置读写用真实的 Type 0 请求和完成包穿过链路。测试检查以下行为。

- 读回两侧的厂商 ID、设备 ID、头类型、端口类型、标准能力链与按速率排列的扩展能力链。
- 探测 EP 的 64 位可预取 BAR0，核对大小为 4 KiB，基址为 `0x1_90000000`。主机设置桥的转发窗口并开启内存译码和总线主控。
- 在 RP 与 EP 分别检查 Cache Line Size 上电初值为零，逐字节写入 16，读回整个配置头 DWORD 核对 Header Type 保持不变。
- 保持 MSI 关闭，向 64 位 MSI 地址的高 DWORD 逐字节写入 `12h`、`34h`、`56h`、`78h`。每次都读回整个 DWORD，检查其他三个字节保持原值。分配向量并启用 MSI 后再次检查地址。
- 用上述结果运行 BAR 读写、DMA 和中断。主机模型接收 EP 的真实写包，默认检查分配给设备的向量事件仅到达一次，启用连续中断时[逐笔检查事件](#双向写入时连续接收-msi)。当前主机资源池给 EP 分配地址 `0xfee00000`、数据 `0x20`。

从 v0.223.0 起，主机在完成枚举并记录访问次数后，额外探测直连总线设备 1 至 31，以及设备 0 的功能 7。测试平台检查前 31 笔由 RP 立即返回本地 UR，后一笔经链路由 EP 返回 UR。主机在 32 次读中都得到 `FFFFFFFFh`。随后向设备 31 的 Command 写零，再读回设备 0 的 Command，确认内存译码和总线主控仍然开启。

从 v0.314.0 起，主机还在读取 `06Ch` 时检查两端的 ASPM 通告和 [L0s 兼容设置](transaction.md#l0s-和公共时钟)。一次 Gen5 RP 与 Gen4 EP 的反接 ×4 枚举协商到 Gen4，16 位 PIPE 的 PCLK 为 1 GHz。主机完成 71 次本地访问和 76 次 Type 0 访问，BAR0 分配至 `0x1_90000000`。随后双向各传 9,472 B，核对两笔并发 4 KiB 读的 64 份完成包和 38 次设备中断，并通过 D3hot 期间轮询、唤醒与重新枚举。

反接的 Gen3 ×2、16 位 PIPE 在 1 GHz 完成上述扫描，随后双向各写入 4,224 B，外部主机收到 34 个设备中断。复现参数为 `HOST_ENUM=1 N=2 G=3 W=16 F1=250000 F2=500000 F3=1000000 REVERSE=1 EP_INVERT=1 RP_INVERT=2 POWER=0 POSTED_BYPASS=1 STREAM_MSI=1 WRITE_COUNT=33 TRACE=1`。

在 Windows 上从仓库根目录执行。先加 `-CompileOnly` 生成镜像，随后由 Python 启动并驱动仿真。

```powershell
./sim/run.ps1 controller -CompileOnly -Parameters @{HOST_ENUM=1; G=1; N=1; W=32; POWER=0}
python sim/host_probe.py
```

Linux 下可用 Verilator 运行同一组端口。将程序路径作为参数传给 Python。

```sh
mkdir -p build
verilator --binary --timing -Wno-fatal --top-module tb_controller --Mdir build/host \
  -GHOST_ENUM=1 -GG=5 -GN=4 -GW=32 -GREVERSE=1 -GRP_INVERT=5 -GEP_INVERT=10 \
  -GPOWER=0 -GWRITE_COUNT=128 -GPOSTED_BYPASS=1 -f rtl/files.f \
  sim/pipe_channel.sv sim/pipe_sideband.sv sim/tb_controller.sv
python sim/host_probe.py build/host/Vtb_controller
```

下表按一次下游请求和对应的完成包合计一次配置访问，统计到枚举程序完成并交还控制权为止。Windows 数字仿真使用 Icarus 或 Verilator。默认场景压缩主机等待时间，`HOST_TIMING=1` 按[主机等待周期](integration.md#主机软件的等待时间)逐拍执行。

| 速率 | 通道 | 每通道 PIPE | RP 本地访问 | EP 配置访问 | 附加场景 |
| --- | ---: | ---: | ---: | ---: | --- |
| Gen1 | ×1 | 32 位 | 64 | 70 | Icarus，首次分配资源 |
| Gen2 | ×2 | 16 位 | 64 | 70 | 反接、反相、中断 L1 协商并唤醒、L2 唤醒 |
| Gen3 | ×4 | 8 位 | 65 | 71 | 反相、两笔并发 4 KiB 读的 64 份返回 |
| Gen4 | ×8 | 16 位 | 67 | 73 | 反接、反相、地址窗口检查、双向各 16 KiB 写入 |
| Gen5 | ×4 | 32 位 | 68 | 74 | 反接、反相、写请求越过停顿的读、双向各 16 KiB 写入 |
| Gen5 | ×8 | 16 位 | 68 | 74 | 反接、反相、NPH 用尽、两笔并发整页读、双向各 64 KiB 写入、MSI 和 L1/L2 唤醒 |
| Gen5 | ×16 | 16 位 | 71 | 77 | 逐级升速并每次握手，双向各 64 KiB 写入，远端 Beacon 后重新枚举与双向读写 |

前六行记录增加 Cache Line Size 操作前的测量值。v0.168.0 起，每端多执行初值读、单字节写和整字读各一次。×16 的 RP 到 EP 连续写入用了 2,717 拍，反向 2,603 拍。两笔 4 KiB 读取共交付 64 份返回。EP 通过物理引脚 15 的 Beacon 唤醒后，测试平台重新配置设备，并通过 BAR0 和 DMA 各完成一次写入和读回。对应的 Verilator 参数如下。

```sh
-GHOST_ENUM=1 -GG=5 -GN=16 -GW=16 -GREVERSE=1 -GRP_INVERT=21845 -GEP_INVERT=17035 -GF1=500000 -GF2=500000 -GF3=1000000 -GF4=1000000 -GALL_RATES=1 -GSEQUENTIAL=1 -GPOSTED_BYPASS=1 -GSTRESS=1 -GPOWER=1 -GREMOTE_WAKE=1 -GWRITE_COUNT=512
```

v0.154.0 的 ×8 场景选用每通道 16 位，最低 PCLK 500 MHz。Gen5 的 PCLK 为 2 GHz。在仿真模型中 RP 发往 EP 的 512 笔写入耗时 5,237 拍，反向为 5,218 拍。两笔 4 KiB 读共收到 64 份完成包。沿用上面的 Verilator 命令，将配置换成以下选项。

```sh
-GHOST_ENUM=1 -GG=5 -GN=8 -GW=16 -GFLOOR=500000 -GREVERSE=1 -GRP_INVERT=180 -GEP_INVERT=59 -GPOSTED_BYPASS=1 -GSTRESS=1 -GPOWER=1 -GWRITE_COUNT=512
```

### 断电后由主机重新枚举

`HOST_ENUM=1` 配合 `POWER=1`，可让同一主机在基本复位后重新发现 RP 和 EP。每次 `HOST_SCAN` 都新建主机桥，重新分配总线号、桥窗口、4 KiB BAR0、总线主控权限和中断向量。配置通道按字节使能读写，一条全零记录结束当轮扫描。原先第一次枚举就关闭输入，第二次上电在核对 BDF 和 BAR0 时会失败。

主机保留 MSI 分配器。第一次给 EP 分配的数据为 20h，第二次变为 60h，地址仍为 `0xfee00000`。复位后的首个中断须命中新向量，随后在两个方向分别写入和读回 128 B。表中访问次数按每轮独立统计，两轮相同。中断次数累计两轮，含复位后的首个 EP 中断。

| 链路和每通道位宽 | 断电条件 | 每轮 RP 本地访问 / EP 配置访问 | EP / RP 中断 |
| --- | --- | ---: | ---: |
| Gen1 ×1，32 位 | 正常应答，L2 时停钟 | 67 / 73 | 2 / 0 |
| Gen1 → Gen3 → Gen1 ×4，8 位 | 调速后正常应答 | 68 / 74 | 259 / 2 |
| Gen5 ×2，16 位 | 阻塞关机应答 1 ms | 71 / 77 | 131 / 0 |
| Gen5 ×16，32 位 | 降速撤回裕量命令，升速后正常应答 | 71 / 77 | 1,027 / 0 |

后三组为反接。`POWER_CYCLE=1` 等待正常应答和 L2/L3 Ready，再停 PCLK 并施加基本复位。`POWER_CYCLE=2` 在 EP 端堵住一笔写入，后续 PME_Turn_Off 已到达，但主机尚未收到 PME_TO_Ack。Gen5 ×2 以 2 GHz 计满 2,000,000 拍再复位。以上四组保留协议过程，缩短了主机常规等待时间。完整计时见[控制器接入](integration.md#l1-中的-100-ms-计时)。

```powershell
./sim/run.ps1 controller -CompileOnly -Parameters @{HOST_ENUM=1; POWER=1; POWER_CYCLE=1; G=1; N=1; W=32}
python sim/host_probe.py
```

在前面的 Verilator 命令里，以下参数可替换从 `-GHOST_ENUM` 到 `-GPOSTED_BYPASS` 的整段，分别复现表中后三组。

```text
-GHOST_ENUM=1 -GPOWER=1 -GPOWER_CYCLE=1 -GG=3 -GN=4 -GW=8 -GREVERSE=1 -GBOOT_SPEED=1 -GMANAGE=6 -GF1=1000000 -GF2=1000000 -GALL_RATES=1 -GSTRESS=1 -GWRITE_COUNT=257 -GSTREAM_MSI=1
-GHOST_ENUM=1 -GPOWER=1 -GPOWER_CYCLE=2 -GG=5 -GN=2 -GW=16 -GREVERSE=1 -GEP_INVERT=1 -GRP_INVERT=2 -GPM_RESTART=1 -GSTRESS=1 -GWRITE_COUNT=129 -GSTREAM_MSI=1
-GHOST_ENUM=1 -GPOWER=1 -GPOWER_CYCLE=1 -GG=5 -GN=16 -GW=32 -GREVERSE=1 -GEP_INVERT=43690 -GRP_INVERT=21845 -GMANAGE=4 -GF1=250000 -GF2=250000 -GF3=500000 -GF4=500000 -GALL_RATES=1 -GSTRESS=1 -GWRITE_COUNT=1025 -GSTREAM_MSI=1 -GPOSTED_BYPASS=1 -GRETRY_EQ=1
```

### 全宽链路等待一亿拍后枚举

v0.161.0 的 Gen5 ×16 双端仿真使用 32 位 PIPE 和反向接线。每次变速都握手，Gen1、Gen2、Gen3、Gen4、Gen5 的 PCLK 分别为 250、250、500、500、1000 MHz。按[完整的主机等待时间](integration.md#gen5-全宽端口的完整等待)执行后，得到以下结果。

| 检查项 | 结果 |
| --- | --- |
| 主机访问 | 68 次 RP 本地访问，74 次下游 Type 0 访问，发现 `00:01.0` 下的 `01:00.0` |
| 资源与中断 | BAR0 基址 `0x190000000`，大小 4 KiB。MSI 写入 `0xfee00000`，数据 `0x20` |
| 双向写入 | 每向 1,024 笔，每笔 128 B。RP → EP 为 2,925 拍，EP → RP 为 2,841 拍。按 1 GHz 折算分别为 44.81 和 46.14 GB/s |
| 顺序与分段 | 双向均有写请求通过缺少 NPH 额度的阻塞请求。两笔同时在途的 4 KiB 读按 128 B 边界共核对 64 份完成数据 |

写入计时口径见[双向持续写入](integration.md#双向持续写入)。访问次数对应当时的主机脚本，后续版本增加了配置字段检查。以下选项可替换上面的 Verilator 示例参数。

```sh
-GHOST_ENUM=1 -GHOST_TIMING=1 -GG=5 -GN=16 -GW=32 -GREVERSE=1 -GEP_INVERT=43801 -GRP_INVERT=17035 -GPOWER=0 -GPOSTED_BYPASS=1 -GWRITE_COUNT=1024 -GF1=250000 -GF2=250000 -GF3=500000 -GF4=500000 -GALL_RATES=1 -GSEQUENTIAL=1 -GCHECK_HINTS=1 -GSTRESS=1
```

### 双向写入时连续接收 MSI

`STREAM_MSI=1` 时，EP 和 RP 同时连续提交 `WRITE_COUNT` 笔内存写，EP 保持中断申请，直到应用接口接纳相同数量的通知。接收应用每 7 拍暂停 2 拍。RP 逐包检查 EP 的 DMA 写与 MSI 严格交替，从 DMA 开始。另一方向独立核对全部写入。该顺序用于验证本控制器的[轮换策略](transaction.md#dma-写与-msi-共用发送队列)。

主机程序把每笔 MSI 写送入 `MsiRegion`，核对已分配的向量和本次事件，随后清除事件再等下一笔。总数包含连续传输前的一次中断。以下五组使用数字通道、压缩的主机等待时间和独立的枚举程序。时钟周期从各自首笔 DMA 的本地握手算起，RP → EP 到最后一笔内存写被接收，EP → RP 到最后一笔 MSI 被接收。每向写入量只列 DMA 字节。

| 写入阶段 | 每通道位宽 | 每包字节 | 每向写入量 | 主机收到的 EP 中断 | RP → EP 周期 | EP → RP 周期 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Gen1 ×1 | 8 | 128 | 8,320 B | 66 | 10,972 | 12,273 |
| Gen2 ×2 | 16 | 128 | 16 KiB | 129 | 5,332 | 5,955 |
| Gen3 ×4 | 32 | 128 | 48 KiB | 385 | 4,209 | 4,564 |
| Gen4 ×8 | 32 | 4,096 | 512 KiB | 129 | 16,978 | 17,100 |
| Gen5 ×16 | 32 | 128 | 512 KiB | 4,097 | 11,568 | 18,507 |

Gen2 ×2 在连续传输后自主升至 Gen5，再由软件要求降至 Gen1。测试平台另核对两笔 RP 本地 MSI。Gen5 ×16 使用 71 次 RP 寄存器访问和 77 次 Type 0 访问完成初次枚举。连续传输后，两笔 4 KiB 读共返回 64 份完成包。所有组合都从 L2 唤醒、重新枚举并读回两侧数据。

下列每行替换上方 Verilator 命令中的一组参数，执行时由 `python sim/host_probe.py` 启动生成的程序。4 KiB 最大载荷场景加上 `--replication-limit 131072`。

```sh
-GN=1 -GW=8 -GG=1 -GSTREAM_MSI=1 -GWRITE_COUNT=65 -GSTRESS=1 -GEP_INVERT=1 -GPOSTED_BYPASS=1 -GPOWER=1 -GHOST_ENUM=1 -GREMOTE_WAKE=1
-GN=2 -GW=16 -GG=5 -GBOOT_SPEED=2 -GMANAGE=6 -GSTREAM_MSI=1 -GWRITE_COUNT=128 -GSTRESS=1 -GREVERSE=1 -GEP_INVERT=2 -GRP_INVERT=1 -GPOSTED_BYPASS=1 -GPOWER=1 -GHOST_ENUM=1 -GREMOTE_WAKE=1 -GALL_RATES=1
-GN=4 -GW=32 -GG=3 -GSTREAM_MSI=1 -GWRITE_COUNT=384 -GSTRESS=1 -GREVERSE=1 -GEP_INVERT=11 -GRP_INVERT=5 -GPOSTED_BYPASS=1 -GPOWER=1 -GHOST_ENUM=1 -GREMOTE_WAKE=1
-GN=8 -GW=32 -GG=4 -GSTREAM_MSI=1 -GWRITE_COUNT=128 -GREVERSE=1 -GRP_INVERT=165 -GEP_INVERT=90 -GPOSTED_BYPASS=1 -GPAYLOAD=4096 -GPOWER=1 -GHOST_ENUM=1 -GREMOTE_WAKE=1 -GWINDOW_GUARD=1
-GHOST_ENUM=1 -GG=5 -GN=16 -GW=32 -GREVERSE=1 -GEP_INVERT=43801 -GRP_INVERT=17035 -GPOWER=1 -GPOSTED_BYPASS=1 -GWRITE_COUNT=4096 -GF1=250000 -GF2=250000 -GF3=500000 -GF4=500000 -GALL_RATES=1 -GSEQUENTIAL=1 -GCHECK_HINTS=1 -GSTRESS=1 -GSTREAM_MSI=1 -GREMOTE_WAKE=1
```

### 完整等待后交替写入和中断

以下三组均使用反接、每通道 32 位的 PIPE，外部主机按相应 Git 标签运行 `sim/host_probe.py`。这些版本按当时生效的 PCLK 档位和周期总数计算等待时间。从 v0.208.0 起，双端模型还会[核对实际的仿真时间](integration.md#双端仿真的时钟周期)。

| 代码版本与链路 | 每次枚举前等待 100 ms | 每向 DMA 写入 | RP → EP 周期 | EP → RP 周期 | 主机收到的 EP 中断总数 |
| --- | ---: | ---: | ---: | ---: | ---: |
| [v0.204.0](https://github.com/Meursualt/pcie5-mac/tree/v0.204.0) Gen4 ×4 | 50,000,000 拍，共 2 次 | 1,025 × 128 B | 11,196 | 12,181 | 1,027 |
| [v0.204.0](https://github.com/Meursualt/pcie5-mac/tree/v0.204.0) Gen5 ×8 | 100,000,000 拍，共 2 次 | 4,097 × 128 B | 22,230 | 26,722 | 4,099 |
| [v0.202.0](https://github.com/Meursualt/pcie5-mac/tree/v0.202.0) Gen5 ×16 | 100,000,000 拍，共 1 次 | 4,097 × 128 B | 11,561 | 18,566 | 4,098 |

传输周期按上节的起止握手计数。每笔 EP 写之后有一笔 MSI，主机还在每轮枚举后接收一次 MSI。三组均发现 `01:00.0`，为 4 KiB BAR0 分配 `0x190000000`。两端在 NPH 用尽时都能发出写请求，两笔并发的 4 KiB 读共核对 64 个分段。每组还分别完成三轮接收端裕量采样。

Gen4 ×4 在 L1 计满 50,000,000 拍后保持 Gen4 和 D3hot，唤醒后两类 UpdateFC 在两拍内开始发送。关机应答超时 1 ms 后复位。Gen5 ×8 降至 Gen1 时取消裕量操作，回到 Gen5 后核对控制状态，随后正常关机。这两组重新上电后都完成了第二轮枚举、BAR 访问和 DMA。Gen5 ×16 这一组关闭电源管理。

按表中顺序选取一行替换上方 Verilator 参数，控制器、测试平台和主机脚本都使用该行对应的标签。

```sh
-GN=4 -GG=4 -GW=32 -GHOST_ENUM=1 -GHOST_TIMING=1 -GPOWER=1 -GPOWER_CYCLE=2 -GPM_RESTART=1 -GL1_TIMER_PORT=0 -GREVERSE=1 -GF1=250000 -GF2=250000 -GF3=500000 -GALL_RATES=1 -GRP_INVERT=9 -GEP_INVERT=6 -GWRITE_COUNT=1025 -GSTREAM_MSI=1 -GSTRESS=1 -GPOSTED_BYPASS=1 -GMARGIN_DWELL=1 -GCHECK_HINTS=1 -GTRACE=1
-GN=8 -GG=5 -GW=32 -GHOST_ENUM=1 -GHOST_TIMING=1 -GPOWER=1 -GPOWER_CYCLE=1 -GREVERSE=1 -GMANAGE=4 -GF1=250000 -GF2=250000 -GF3=500000 -GF4=500000 -GALL_RATES=1 -GRP_INVERT=85 -GEP_INVERT=170 -GWRITE_COUNT=4097 -GSTREAM_MSI=1 -GSTRESS=1 -GPOSTED_BYPASS=1 -GMARGIN_DWELL=1 -GRETRY_EQ=1 -GTRACE=1
-GN=16 -GG=5 -GW=32 -GHOST_ENUM=1 -GHOST_TIMING=1 -GPOSTED_BYPASS=1 -GSTRESS=1 -GREVERSE=1 -GRP_INVERT=21845 -GEP_INVERT=43690 -GPOWER=0 -GWRITE_COUNT=4097 -GSTREAM_MSI=1 -GMARGIN_DWELL=1 -GTRACE=1 -GF1=62500 -GF2=250000 -GF3=250000 -GF4=500000 -GALL_RATES=1 -GSEQUENTIAL=1 -GCHECK_HINTS=1
```

### 区分设备和根端口的 MSI

`HOST_ENUM=1` 时，主机给两个功能各分配一个向量。当前模型中两者都写 `0xfee00000`。RP 的数据为 `0x00`，EP 为 `0x20`。EP 通过链路发内存写，RP 直接使用主机侧 `root_msi_write`。主机按来源核对地址和数据，交给中断模型，再检查仅对应的事件置位并清除。每次链路事件都要求在软件检查状态时已收到恰好一次通知。最终再分来源核对总数。

| 操作 | EP 通知 | RP 通知 |
| --- | ---: | ---: |
| Gen1 ×2 降至 ×1 | 33 | 1 |
| Gen2 ×4 降至 Gen1 ×2，软件恢复 Gen2 ×2 | 257 | 2 |
| Gen2 ×2 降至 Gen1 ×1，恢复 Gen2 ×1，再升到 Gen5 ×1 并降回 Gen1 ×1 | 258 | 4 |
| Gen3 ×4 升至 Gen5 ×4，软件降至 Gen1 ×4 | 385 | 2 |
| Gen5 ×2 枚举后启用均衡请求通知，普通重训练后再执行重新均衡 | 81 | 1 |

`MANAGE=6` 使用枚举所得的 RP 向量。未接入外部主机时，仍检查手工设置的 64 位地址 `0x1_fee01000` 和数据 `0xcafe`。`MANAGE=5`、`8`、`9` 在进入对应步骤前关闭 RP 的 MSI，分别用 INTx 检查自主调速、重训练期间再次请求以及对端速率上限。EP 继续使用自己的 MSI。

下面三组参数搭配本页的外部主机命令，分别对应表中后三行。

```sh
-GN=2 -GG=5 -GW=32 -GBOOT_SPEED=2 -GMANAGE=6 -GLANE_LOSS=1 -GHOST_ENUM=1 -GSTREAM_MSI=1 -GWRITE_COUNT=257 -GSTRESS=1 -GREVERSE=1 -GRP_INVERT=2 -GEP_INVERT=1 -GPOSTED_BYPASS=1 -GPOWER=1 -GREMOTE_WAKE=1 -GTRACE=1
-GN=4 -GW=32 -GG=5 -GSTREAM_MSI=1 -GWRITE_COUNT=384 -GSTRESS=1 -GREVERSE=1 -GEP_INVERT=11 -GRP_INVERT=5 -GPOSTED_BYPASS=1 -GPOWER=1 -GHOST_ENUM=1 -GREMOTE_WAKE=1 -GBOOT_SPEED=3 -GMANAGE=6
-GN=2 -GG=5 -GW=32 -GHOST_ENUM=1 -GSTREAM_MSI=1 -GEQ_CHANGE=1 -GEQ_REPAIR=1 -GRETRY_EQ=1 -GSEQUENTIAL=1 -GREVERSE=1 -GRP_INVERT=1 -GEP_INVERT=2 -GWRITE_COUNT=80 -GSTRESS=1 -GPOSTED_BYPASS=1 -GPOWER=0 -GTRACE=1
```

## 设备端场景

1. 参考端发起 Data Link Feature Exchange、InitFC1 和 InitFC2。分别核对六种额度的初始值、缩放、UpdateFC 增量与最后回收值。
2. 用 10 位 Tag 访问 Type 0 配置空间，读取设备标识、探测 BAR0、设置 64 位地址、MPS 和 MSI。首个读完成包先收到 NAK，参考端要求以原序号和原内容重发。
3. 在写请求中翻转一个有效载荷位。检查 RTL 发回 NAK，再发送原包和同序号副本。通过实际写入次数与额度回收检查去重。
4. 写入 512、256、128 字节和部分字节，发起偏移 3 字节、长度为 1021 字节的读。检查分段完成的低位地址、Byte Count、完整内容与越界读的 UR。
5. 参考端只给一份 Posted 包头额度。设备发出第一笔 MSI 后，即使已收到 ACK，第二笔仍要等待 UpdateFC。最后设备主动发出 DMA 读请求，参考端返回数据，检查应用接口交付。

参考端从首次配置读开始跟踪 Completer ID。首次配置写以前，总线号和设备号应为零。BAR 探测写将总线号设为 7，随后写入基址时再改为 2，核对后续完成包、MSI 和 DMA 的标识。

设备端基本场景包含 22 个主机侧新 TLP 和 20 个设备侧新 TLP。重发沿用原序号。最终 Posted 头部和数据的累计通告值为 13 和 346，Non-Posted 为 24 和 17。

## 主机端口场景

加上 `--root-port` 后，实际运行的 RTL 是 Root Port。参考端驱动本地配置、请求接口以及下游设备的数据流。已分别在 Gen2 和 Gen5 的 ×1 数据接口完成以下操作。

1. 配置 Type 1 总线号、I/O 窗口和两种内存窗口。直连设备使用 Type 0 配置读，后方总线使用 Type 1 配置写。
2. 首个配置读返回 CRS。检查重发请求的完整包头，随后返回正常标识。另一功能返回 UR，应用读到全 1 和失败状态。
3. 完成 I/O 读写和 64 位地址内存写。扣住唯一的 Non-Posted 头额度，确认下一笔内存读保持等待。归还额度后，同时保有两笔未完成的读请求。后发的请求先得到应答，分别检查两笔的 Cookie、低位地址、Byte Count、状态和数据。
4. 参考设备向主机内存发起 256 B 读写，双向注入重发条件，再向同一下游窗口发起读请求并检查 UR。

每端各发出 11 个新 TLP。Posted 头部和数据累计通告值为 9 和 272，Non-Posted 为 10 和 8。

两种角色均使用非对齐读验证 UR 的请求者、完成者、Tag、Byte Count 和 Lower Address。对照 Base 5.0 表 2-39，参考端直接保存原始字节偏移 17 和 41 作为预期值。实测 0.2.16 的 `get_lower_address()` 在这两个首字节偏移为 1 的例子中给出 16 和 40，因此这里独立检查该字段。

在 PIPE 的 RP 基本场景中，参考端暂停应用对读与 I/O 的接收，依次发送字节使能全零的 I/O 读、I/O 写和内存读，检查完成状态、长度、地址、Byte Count、Tag 和数据。仅由控制器完成握手，接收应用始终保持暂停。

### EP 的设备号、功能号与未实现寄存器

`--cfg-aborts` 在 EP 模式下使用独立主机直接驱动 PIPE。Base 5.0 §7.3.1 要求非 ARI 端点处理 Type 0 配置读时忽略设备号。一般的 RP 会在本地结束设备号 1 至 31 的直连请求，这里由参考端主动送到 EP。按 §2.2.9 检查每份完成包的 Completer ID，按 §7.3.3 区分未实现寄存器和错误的配置目标。

| 独立主机发出的请求 | EP 的应答及后续状态 |
| --- | --- |
| 首次配置写前，用设备号 31 读 000h | 返回 00051234h，Completer ID 为 0000h |
| 以 0200h 为目标，向未实现的 F04h 写入全 1 | 成功完成，捕获 0200h。再用设备号 31 读 F04h 得零，读 004h 得 00100000h |
| 把 004h 的 Command 设为 0006h，向功能 7 读 F04h、读 004h、向 004h 写零 | 三笔均返回 UR，随后用设备号 31 读 004h 仍得 00100006h |
| 改用总线 3 的 Type 1 请求，重复两读一写 | 三笔均返回 UR，004h 和 Completer ID 保持不变 |

六笔失败请求各用不同的 10 位 Tag。对每份完成包检查请求者、完成者、Tag、字节计数和低地址，并等候 P、NP 额度全部归还。Gen1、Gen2 采用 ×4 反接和 16 位 PIPE，两个速率都使用 500 MHz。Gen3 至 Gen5 先用 ×1、32 位 PIPE。Gen5 再用 ×16 反接、极性翻转和双向预编码，直达 32 GT/s 后读写。六组均通过。

```powershell
python sim/peer.py --pipe --cfg-aborts --gen 1 --lanes 4 --width 16 --reverse --pclk-khz 500000 500000 0 0 --dlf skip --idle-guard
python sim/peer.py --pipe --cfg-aborts --gen 2 --lanes 4 --width 16 --reverse --pclk-khz 500000 500000 0 0 --invert --idle-guard
python sim/peer.py --pipe --cfg-aborts --gen 3 --lanes 1 --width 32 --delay-idle --invert
python sim/peer.py --pipe --cfg-aborts --gen 4 --lanes 1 --width 32 --poll-variation --dlf plain --invert
python sim/peer.py --pipe --cfg-aborts --gen 5 --lanes 1 --width 32 --precode off --direct --dlf skip --invert
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --reverse --dynamic --precode both --invert --direct --dlf plain --cfg-aborts
```

### 配置读失败后的桥状态与 Tag 复用

根据 Base 5.0 §2.3.1、§2.3.2、§6.2.3.2.5 和表 7-11，`--root-port --cfg-aborts` 用独立 EP 检查 RP 作为请求者时的处理。应用先读不存在的功能 1，参考端返回 UR。应用再读功能 0 的偏移 008h，参考端返回 CA。两次线上完成都没有数据。本控制器向应用返回相应的错误状态、零长度和全 1 读值。最后应用重新读取 008h，成功得到 `0xff000001`。三笔请求逐笔结束。根据当前最低空闲 Tag 优先的分配方式，三次都用同一个 Tag。

| 操作 | 01Ch 高半字 Secondary Status |
| --- | --- |
| 打开 SERR、设备错误报告和根端口系统错误报告 | `0000` |
| 收到 UR | `2000` |
| 再收到 CA | `3000` |
| 向位 12 写 1 | `2000` |
| 向位 13 写 1，随后成功读回 | `0000` |

每一步都核对 01Ch 低半字的 I/O 窗口保持 `1111`、004h 和 068h 保持原值、Root Control 保持 `7`。六组均通过，每组线上各发出三份新请求和三份完成包。最后一组只接通 ×16 端口的引脚 8 至 15，两次接收检测相隔 12 ms，最后按 Gen5 ×8 工作。

```sh
python sim/peer.py --pipe --root-port --gen 1 --lanes 1 --width 8 --cfg-aborts
python sim/peer.py --pipe --root-port --gen 2 --lanes 2 --width 32 --cfg-aborts --invert
python sim/peer.py --pipe --root-port --gen 3 --lanes 16 --width 32 --cfg-aborts --all-rates
python sim/peer.py --pipe --root-port --gen 4 --lanes 8 --width 16 --cfg-aborts --eq-extend --dynamic --reject
python sim/peer.py --pipe --root-port --gen 5 --lanes 4 --width 32 --cfg-aborts --eq-extend --invert --direct
python sim/peer.py --pipe --gen 5 --port-lanes 16 --lanes 8 --first-pin 8 --width 32 --root-port --invert --dynamic --all-rates --eq-extend --cfg-aborts
```

### 排队期间改写桥地址窗口

`--np-windows` 从 PIPE 训练开始检查 RP。参考设备先发一笔 12 字节的写，主机暂停交付。随后设备在桥窗口变更前后，向相同的两处内存和两处 I/O 地址各发一组请求，Tag 为 100h 至 107h。每笔等到链路 ACK。软件在队列释放前恢复最初的窗口。

参考端先检查应用尚未完成写入，读与 I/O 请求也未交付，额度保持原值。解除暂停后，依次核对前三份带数据的成功完成、一份 I/O 写成功完成及四份 UR。主机侧同时记录被接受的地址、读写方向与数据。应恰好发生一次原始写入和四次获准访问。最后检查所有额度归还且没有多余完成包。

| 配置 | 训练与收发结果 |
| --- | --- |
| Gen5 ×2，32 位 | 从 Gen1 直升 Gen5，两个方向都启用预编码 |
| Gen4 ×4，16 位 | ×8 端口仅接物理通道 4 至 7，两轮接收器检测间隔 12 ms，Link Status 为 ×4 |
| Gen5 ×16，32 位 | 动态预设、输入反相，经 Gen3、Gen4 到达 Gen5，两个方向均启用预编码 |

三组都收到 9 个请求，发出 8 个完成包。P 的头部和数据累计额度为 9 和 257，NP 为 16 和 10。要用 `--model` 复现，请用配套版本的 [tb_peer](../sim/tb_peer.sv) 编译，仿真输出中增加了应用侧实际接收的读与 I/O 请求。

```sh
python sim/peer.py --pipe --root-port --gen 5 --lanes 2 --direct full --np-windows
python sim/peer.py --pipe --root-port --gen 4 --lanes 4 --port-lanes 8 --first-pin 4 --width 16 --pclk-khz 250000 500000 500000 1000000 --all-rates --invert --np-windows
python sim/peer.py --pipe --root-port --gen 5 --lanes 16 --all-rates --dynamic --invert --np-windows
```

### 主机读回途中降低载荷上限

`--read-resize` 使用[独立 Python 对端](../sim/peer.py)扮演 EP，经 PIPE 写入 512 B 已知数据。再以 10 位 Tag `3A5h` 读取偏移 5 至 510 的 506 个字节。台架只延迟 RAM 应答，看到应用已接受从偏移 4 开始、长度 127 DW 的命令后，将 RP 的 Device Control MPS 从 512 B 改成 128 B，读回并释放数据。

参考端按线上包头和有效字节独立比对。首尾各有一个字节被屏蔽。四个完成包都回送原 Tag 和正确的请求者、完成者 ID。

| 包序 | 载荷长度 B | Byte Count | Lower Address | 对比的字节偏移 |
| --- | ---: | ---: | ---: | --- |
| 1 | 124 | 506 | 5 | 5–127 |
| 2 | 128 | 383 | 0 | 128–255 |
| 3 | 128 | 255 | 0 | 256–383 |
| 4 | 128 | 127 | 0 | 384–510 |

Gen1 ×1、Gen4 ×2 和 Gen5 ×16 使用 v0.310.0 的 RTL。每组仅观察到一次应用读、一次应用写，P 和 NP 的累计头部与数据额度分别为 9 / 288 和 9 / 8。最后一包确认后继续收取至少一份完整载荷的传输时间，检查额外的完成包或访问。Gen4 只接四通道端口的引脚 2、3，经过两轮检测和 12 ms 等待训练为 ×2。Gen5 ×16 使用动态预设，直接从 Gen1 提速。

```sh
python sim/peer.py --pipe --root-port --gen 1 --lanes 1 --width 8 --read-resize
python sim/peer.py --pipe --root-port --gen 5 --lanes 16 --direct full --dynamic --all-rates --invert --read-resize
python sim/peer.py --pipe --root-port --gen 4 --lanes 2 --width 16 --port-lanes 4 --first-pin 2 --invert --read-resize
```

`--model` 需配套的 [tb_peer](../sim/tb_peer.sv)。应用请求的观测字段现含真实 DW 数，RAM 返回可以单独暂停。更多读命令、缓存和寄存器同拍场景见[事务层用例](transaction.md#主机在读请求中途调整-mps)。

### 整页应答途中恢复载荷上限

`--read-resize page` 让 RP 先收一笔 4096 B 的写，再回答两笔读。独立对端在应用接受每笔读命令后暂停 RAM 返回，写入较小的 MPS 并读回。放行后第一个 PCLK 让控制器接收数据，第二个 PCLK 就把 MPS 恢复到 4096 B。即使该拍无有效 PIPE 数据，主机写入也按时执行。对端在发送 ACK 前确认首包起始符的采样时间晚于放行时刻。窄接口跨拍接收首个 DW 时从第一拍计时。

| Tag、TC、属性 | 放行时 MPS | 载荷 B | Byte Count | Lower Address | 对比的字节偏移 |
| --- | ---: | ---: | ---: | ---: | --- |
| 3A5h、3、RO | 128 | 128 | 4096 | 0 | 0–127 |
| | | 3968 | 3968 | 0 | 128–4095 |
| 3A6h、7、No Snoop | 2048 | 2044 | 4090 | 5 | 5–2047 |
| | | 2048 | 2047 | 0 | 2048–4094 |

首笔覆盖 Byte Count 的全零编码。后一笔从偏移 4 的 DW 起取数，屏蔽最前和最后一个字节，首包送出 511 DW。两笔均只读一次 RAM，第二包直接用缓存余量。对端同时核对成功状态、BCM、两端 ID、Tag、TC、属性、有效数据及流控归还。

以下五组分别使用 v0.353.0 的 RTL。Gen1、Gen2 和 Gen3 分别在 250 MHz、500 MHz 和 2 GHz 的 PCLK 下运行。Gen4 使用普通流控，Gen5 的发送和接收均启用预编码。

```sh
python sim/peer.py --pipe --root-port --read-resize page --gen 1 --lanes 2 --width 32 --pclk-khz 250000 0 0 0 --dlf skip
python sim/peer.py --pipe --root-port --read-resize page --gen 2 --lanes 4 --width 16 --pclk-khz 0 500000 0 0 --all-rates
python sim/peer.py --pipe --root-port --read-resize page --gen 3 --lanes 1 --width 8 --pclk-khz 0 0 2000000 0 --all-rates
python sim/peer.py --pipe --root-port --read-resize page --gen 4 --lanes 8 --width 16 --dlf plain --dynamic
python sim/peer.py --pipe --root-port --read-resize page --gen 5 --lanes 16 --width 32 --dynamic --invert --direct full
```

## 与普通流控对端互通

`--dlf` 选择参考端启动时发送的内容。依据为 Base 5.0 §3.3、§3.4.2 与 §7.7.4。两种普通流控模式都检查每个 InitFC 和 UpdateFC 的缩放字段为 00b。EP 用线上配置读、RP 用本地寄存器读检查偏移 108h，区分收到零特性与完全跳过交换的情况。

| 对端模式 | 参考端启动动作 | 受测端远端特性状态 | 4 KiB 最大载荷下首次通告的 PD |
| --- | --- | --- | ---: |
| `scaled`，默认 | 协商缩放 | 双方支持缩放，按各自缓存选倍率 | 2,048，编码 512 × 4 |
| `plain` | 交换特性，支持位全零 | 80000000h | 2,047 |
| `skip` | 直接发送 InitFC1 | 00000000h | 2,047 |

Gen1 ×1 EP 跳过交换，Gen5 ×2 RP 协商零特性。两者完成 4 KiB 写后，累计 PD 均从 2,047 上升到 2,303。再做四笔跨 DW 的两字节写，每次加一，最终为 2,307。两轮[长完成包中途确认](#在长完成包中途确认上一包)的重发间隔在 Gen1 上均为 27,001 个符号时间，在 Gen5 上均为 27,427 个符号时间。

普通流控还覆盖下列不同场景。表中的确认用时从最早未确认的包尾量到累计 ACK 首符号。

| 受测端 | 对端模式 | 检查结果 |
| --- | --- | --- |
| Gen1 ×16 EP 反接、反相 | `plain` | 每向 96 笔写，最长确认用时 24 / 48 个符号，单份额度下交替发出 DMA 与 MSI 各 16 笔 |
| Gen2 ×2 EP 反接、反相 | `plain` | L1 返回后第 0 和 4 个符号时间发出两类更新，随后经 L2 发出 Beacon |
| Gen4 ×8 EP 反接、反相 | `skip` | TC0 至 TC7 整页读、并发写和两份完成包重放 |
| Gen5 ×16 RP 反相 | `skip` | 每向 96 笔写，最长确认用时 45 / 144 个符号，37 次 UpdateFC-P |

```sh
python sim/peer.py --pipe --gen 1 --lanes 1 --invert --timing overlap --dlf skip
python sim/peer.py --pipe --gen 5 --lanes 2 --root-port --direct full --dynamic --precode rx --timing overlap --dlf plain
python sim/peer.py --pipe --gen 5 --lanes 16 --root-port --precode tx --traffic --dlf skip --invert
```

### 分别耗尽包头和数据额度

`--credit-window` 用 PIPE 对端分别限制包头和数据额度。最大载荷为 128 B。独立对端按 Base 5.0 §2.6 表 2-44、§2.6.1.1、§3.4.2 和 §3.6.2.2 计算额度。它按下表分别指定四个字段的倍率。

| 类型 | InitFC 字段 | 倍率 | 初始可用额度 | 被阻塞的操作 |
| --- | ---: | ---: | ---: | --- |
| PH | 1 | 4 | 4 | 第 5 笔内存写 |
| PD | 2 | 16 | 32 | 只补 PH 后的第 33 笔内存写 |
| NPH | 1 | 16 | 16 | 第 17 笔需要完成包的请求 |
| NPD | 1 | 4 | 4 | 主机端第 5 笔 I/O 写 |

内存写每笔 1 DW。用完最初的四份 PH 后，参考端发送 NAK。逐份核对重放内容与序号，然后发 ACK，继续挂起下一笔写入。只有收到有效的 UpdateFC 后才应恢复发送。即使确认已到、旧包已从重放队列释放，发起端还要等待对端归还额度。每次补四份 PH，直到耗尽 PD。只补 PH 时继续等待，补回 PD 后再发四笔。整个过程同时检查应用端握手数和实际发出的包。

- 对端先返回其他 VC 的更新，再返回 CRC 错误的更新。前者忽略，后者只报告一次 Bad DLLP。
- 在协商了缩放的链路上，分别改变各类额度的倍率，并给出即使按倍率 1 也足以放行的数值。检查 Flow Control Protocol Error、致命错误状态和写 1 清除。发送倍率正确的更新后，逐一核对恢复的请求、完成包和应用结果。
- 两种角色各发 17 笔需要完成包的请求。RP 前五笔使用 I/O 写，其余使用内存读。EP 全部使用内存读。两条普通流控链路直接通告表内初始可用值。

```sh
python sim/peer.py --pipe --credit-window --gen 5 --lanes 16 --width 32 --root-port --invert --direct full --precode both
python sim/peer.py --pipe --credit-window --gen 5 --lanes 16 --width 32 --reverse --invert --direct full --precode both
python sim/peer.py --pipe --credit-window --gen 1 --lanes 1 --width 8 --root-port --dlf skip
python sim/peer.py --pipe --credit-window --gen 5 --lanes 2 --width 16 --reverse --dlf plain --dynamic
```

两种角色各在 Gen1 至 Gen5、×1 至 ×16 的 25 种组合上完成协商和传输。×2 用每通道 8 位，×4 用 16 位，×1、×8、×16 用 32 位。均反转输入极性，多通道 EP 再反接通道。Gen5 直升并开启双向预编码。另有两组普通流控。52 条链路合计处理 1,872 笔原始内存写、208 笔重放、884 笔需回复的请求，其中 130 笔是 I/O 写。被拒收的更新中，52 份损坏 CRC，175 份改变倍率。

## 从 PIPE 开始独立建链

默认场景从已解扰的 ×1 数据流开始。加上 `--pipe` 后，Python 改为连接整个 `pcie_controller` 的 Original PIPE 端口。默认使用 Gen1 ×1、每通道 32 位。测试 PHY 对接收端检测和电源命令返回 PhyStatus。参考端以自身发出的 TS1、TS2 和收到的有序集决定训练进度。PHY 通过 K 标志区分控制字符。独立加扰器使用附录 C.1 的初值和 §4.2.1.3 的输出递推关系。

```sh
python sim/peer.py --pipe
python sim/peer.py --pipe --root-port
python sim/peer.py --pipe --invert
python sim/peer.py --pipe --root-port --invert
```

参考端仅通告 Gen1，RTL 仍具备 Gen5 能力。实测 EP 在 Polling 发送 1029 个 TS1 和 19 个 TS2，接受链路号 53、通道号 0。RP 发送 1024 个 TS1 和 19 个 TS2，分配链路号和通道号 0。两种角色在训练期间都观察到 13 个 SKP 有序集，后续分别执行上面的全部事务交互。

`--invert` 用互补的 TS 标识模拟接收差分对接反。PHY 模型等到 RxPolarity 命令经过 20 拍才返回纠正后的符号。两个角色都在 Polling 结束前完成纠正，后续事务仍逐包核对。正常极性时也会检查误翻转。

### Polling 的连续训练序列

按 §4.2.4.1、§4.2.6.2.1 和 §4.2.6.2.3，参考端反复发 7 个普通 TS1 和一个要求进入合规模式的 TS1。发满 1056 组，确认对方仍处于 Polling.Active。之后让 Compliance Receive 保持 0，逐组切换 Loopback，确认八组有效 TS1 可以推进训练。随后对双 PAD 的 TS2 也交替改变 Loopback。

从 v0.199.0 起，在 TS1 和 TS2 两个阶段开始交替改变 Loopback 之前，各加入 25 组训练序列，每 8 组的第一组带有 PIPE 接收错误，最后一组也带错。字节保持正确，仅在对应拍置 RxStatus 为 111。TS1 只改逻辑通道 0，TS2 覆盖全部活动通道，分别核对 Polling.Active 的全通道要求和 Polling.Configuration 的任一通道要求。每段最多只有七组连续有效序列，确认设备保持在原阶段。见[接收端处理](phy.md#带有接收错误的训练序列)。

```sh
python sim/peer.py --pipe --poll-variation
python sim/peer.py --pipe --poll-variation --root-port --gen 5 --lanes 2 --invert --direct edge --precode tx
```

加入上述错误注入前，Gen1 ×1 EP 和 Gen5 ×2 RP 在 Polling 阶段分别发出 1064 和 1062 个 TS1，各发出 19 个 TS2。RP 直升 Gen5，在极性反转、单向预编码下完成配置与双向重发。[形式验证](../formal/polling.sv)用独立的 8 位记录核对两类 TS1 和两个 Polling 阶段的 TS2。首拍复位，Symbol 6 的比较目标任意，控制位、间隔和中断可变。基础检查与时序归纳通过，四个连续 8 组的场景均在第 9 步到达。

以下反向接线的 Gen5 ×16 EP 场景先逐级完成 Gen3、Gen4、Gen5 均衡，然后发出 5 个 L1 和 5 个 L2/L3 Ready 请求，两段中的最长空闲均为 3 个符号时间。参考端观察到逻辑通道 0 发出 Beacon，PHY 从 P2 返回 P0。

```sh
python sim/peer.py --pipe --gen 5 --lanes 16 --reverse --dynamic --poll-variation --direct short --precode both --power
```

新版检查覆盖下列 7 组独立建链。每组都收到 35 个 Polling TS2。Gen5 ×16 EP 反接改号后，双向各写 96 笔，ACK 最长等待 48 个符号时间，上限为 144。另一次 ×16 检查确认识别到一级 Retimer。Gen5 ×8 RP 在零包头额度下完成 4 次重放。

```sh
python sim/peer.py --pipe --gen 1 --width 32 --lanes 1 --poll-variation --dlf skip --sequence
python sim/peer.py --pipe --gen 2 --lanes 2 --width 16 --root-port --poll-variation --invert --dlf plain --traffic
python sim/peer.py --pipe --gen 3 --lanes 2 --width 8 --reverse --poll-variation --renumber --phase1-only --credit-window
python sim/peer.py --pipe --gen 4 --lanes 4 --width 16 --root-port --dynamic --poll-variation --messages --invert
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --invert --poll-variation --renumber --dynamic --reverse --precode both --traffic
python sim/peer.py --pipe --gen 5 --lanes 8 --width 32 --root-port --dynamic --poll-variation --precode rx --reject --all-rates --credit-window
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --invert --poll-variation --renumber --dynamic --reverse --precode both --retimers
```

### 训练期间更改编号顺序

`--renumber` 用于多通道 EP。主机先给出降序编号，等到 EP 回送两组匹配的 TS1，再在原来的通道上改为升序，等两组新 TS1 后才发送 TS2。配合 `--reverse` 可交换 EP 引脚上看到的两次方向。修正前，Gen1 ×2 用例在改号后还收到了 130 组旧顺序的 TS1，等待新编号超时。

以下六组用例均已完成改号和建链。后续分别检查包序号、连续收发、消息路由、流控停发与重放、休眠唤醒、逐通道裕量测量。最后一组由 Gen1 直接升至 Gen5，双向开启预编码，在第 15 号物理引脚注入控制块校验错误。

```sh
python sim/peer.py --pipe --gen 1 --lanes 2 --width 16 --renumber --reverse --invert --sequence
python sim/peer.py --pipe --gen 2 --lanes 8 --width 32 --renumber --reverse --traffic --dlf skip
python sim/peer.py --pipe --gen 3 --lanes 2 --width 8 --renumber --poll-variation --phase1-only --messages
python sim/peer.py --pipe --gen 4 --lanes 8 --width 32 --renumber --reserved --credit-window
python sim/peer.py --pipe --gen 5 --lanes 4 --width 16 --renumber --reverse --dynamic --precode tx --power
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --renumber --invert --reverse --dynamic --direct full --precode both --margin
```

### 宽端口只接部分通道

`--port-lanes` 指定控制器实现的物理通道总数，缺省与 `--lanes` 相同。`--lanes` 指定接通的连续通道数，`--first-pin` 指定其中编号最低的引脚，默认从 0 开始。加 `--reverse` 时，独立主机把编号顺序反接到受测 EP。`--invert` 单独模拟差分极性反转。

例如，下方第一条命令使用 ×16 RP，实际只接引脚 8 至 15。参考端读到 Link Capabilities 的最大宽度为 ×16，Link Status 为 ×8。第二条命令只连接 ×16 EP 的引脚 15，链路按 ×1 工作，逐代完成均衡，分别拒绝一次 P7 请求后以 P6 工作。

```sh
python sim/peer.py --pipe --gen 5 --port-lanes 16 --lanes 8 --first-pin 8 --width 32 --root-port --invert --dynamic --all-rates --credit-window
python sim/peer.py --pipe --gen 5 --port-lanes 16 --lanes 1 --first-pin 15 --dynamic --reject --invert --messages
```

按 Base 5.0 §4.2.6.1–3，接线不满时执行两次接收器检测。测试平台在中间的 12 ms 窗口（标称计时 12.192 ms）内保持输入，逐拍运行状态机，检查实际时间，随后再交互。未连接的引脚没有有效输入，保持发送空闲，仍参与时钟握手。进入 L0 后逐拍核对活动位图、协商宽度和端接。RP 保留全部端接，EP 只保留已连接的端接。电源管理用例在进入低功耗前读出宽度。

| 物理端口 | 连接引脚 | 实际链路 | 另外核对的内容 |
| --- | --- | --- | --- |
| ×4 RP | 1 | Gen1 ×1 | 每向 96 笔写，最长 ACK 等待 44 个符号时间，上限 237 |
| ×2 RP | 0 | Gen2 ×1 | 每向 96 笔写，最长 ACK 等待 56 个符号时间，上限 288 |
| ×2 EP | 1 | Gen3 ×1 | 按物理引脚取均衡系数、双向重传、配置与 DMA |
| ×4 EP | 1 至 2 | Gen3 ×2 | 反接、错误预设、物理通道表读回、DMA 和 MSI |
| ×8 EP | 6 至 7 | Gen4 ×2 | 反接，时间、电压裕量和控制 SKP 错误定位到引脚 7 |
| ×16 RP | 8 至 11 | Gen4 ×4 | 时间、电压裕量和控制 SKP 错误定位到引脚 11 |
| ×4 RP | 2 至 3 | Gen4 ×2 | L1 唤醒，L2 停钟和逻辑通道 0 上的 Beacon |
| ×8 EP | 3 至 4 | Gen5 ×2 | 16 位 PIPE 反接，L1 退出后 2 和 6 个符号时间启动两类更新，从引脚 4 发出 Beacon |
| ×16 EP | 15 | Gen5 ×1 | 引脚 15 作为逻辑通道 0，核对 22 条管理消息 |
| ×16 EP | 12 至 15 | Gen5 ×4 | 反接、直升、双向预编码、错误消息与两路写入竞争 |
| ×16 RP | 8 至 15 | Gen5 ×8 | 36 笔写、零包头额度下 4 次重放、17 笔 Non-Posted 请求 |

×2 端口的两个用例使用 Icarus。较宽端口也用 Verilator 5.055 定时模型驱动同一套 PIPE 交互。以下为重现接线条件的部分命令。

```sh
python sim/peer.py --pipe --gen 3 --lanes 1 --port-lanes 2 --first-pin 1 --dynamic --invert
python sim/peer.py --pipe --gen 2 --lanes 1 --port-lanes 2 --root-port --dlf plain --traffic
python sim/peer.py --pipe --gen 3 --port-lanes 4 --lanes 2 --first-pin 1 --reverse --reserved --invert --dynamic
python sim/peer.py --pipe --gen 4 --port-lanes 8 --lanes 2 --first-pin 6 --dynamic --reverse --margin
python sim/peer.py --pipe --gen 4 --port-lanes 16 --lanes 4 --first-pin 8 --root-port --dynamic --margin
python sim/peer.py --pipe --gen 4 --lanes 2 --port-lanes 4 --first-pin 2 --width 32 --root-port --invert --power --dlf plain
python sim/peer.py --pipe --gen 5 --lanes 2 --port-lanes 8 --first-pin 3 --reverse --width 16 --invert --dynamic --precode both --power
python sim/peer.py --pipe --gen 5 --port-lanes 16 --lanes 4 --first-pin 12 --width 32 --reverse --invert --dynamic --direct full --precode both --traffic
```

#### 只连接部分通道的 40 组收发结果

独立参考端对 EP 和 RP 各做 20 次从 Detect 开始的建链。每种接线分别运行 Gen1 至 Gen5，均完成两次检测、中间的 12 ms 等待、宽度读回和双向收发。下表的数值为连续写入时最长的 ACK 等待时间 / 参考端基准上限，单位为符号时间。计时从这一组里最早尚未确认的包尾开始。每条通道 32 位，MPS 为 128 字节。

| 角色和实际宽度 | 物理引脚 | 连接 | Gen1 | Gen2 | Gen3 | Gen4 | Gen5 |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| EP ×1 | 15 | 正接 | 43/237 | 52/288 | 69/333 | 66/333 | 69/333 |
| EP ×2 | 7 至 8 | 反接 | 32/128 | 44/179 | 57/224 | 57/224 | 57/224 |
| EP ×4 | 3 至 6 | 反接并改号 | 28/73 | 36/124 | 50/169 | 50/169 | 50/169 |
| EP ×8 | 8 至 15 | 正接并改号 | 24/67 | 36/118 | 47/163 | 47/163 | 48/163 |
| RP ×1 | 7 | 正接 | 44/237 | 56/288 | 69/333 | 63/333 | 66/333 |
| RP ×2 | 14 至 15 | 正接 | 32/128 | 44/179 | 56/224 | 55/224 | 57/224 |
| RP ×4 | 9 至 12 | 正接 | 28/73 | 37/124 | 51/169 | 53/169 | 51/169 |
| RP ×8 | 3 至 10 | 正接 | 28/67 | 36/118 | 49/163 | 46/163 | 49/163 |

两个方向各发送 3,840 个单 DW 写请求。参考端按顺序检查控制器发出的地址和数据，另外发出 120 个 128 字节读请求，逐字节核对写入内容。连续写入期间合计收到 2,024 个累计 ACK 和 2,115 个 UpdateFC-P。20 组 EP 用例还在一次只给一个 Posted 头部额度的条件下，各验证一条错误通知、16 笔 DMA 写和 16 笔 MSI 写的交错发送。

全部用例使用 `--pipe --traffic --port-lanes 16 --width 32 --invert`，按表添加 `--lanes`、`--first-pin` 以及对应的 `--root-port`、`--reverse` 或 `--renumber`。Gen1 加 `--dlf skip`，Gen2 加 `--dlf plain`，Gen5 加 `--precode tx`。EP ×2 和 RP ×8 使用 v0.195.0。EP ×4、×8 使用 v0.196.0 开发期间的改号逻辑，首尾编号用直接索引读取。其余四种接线使用 v0.196.0 的首尾掩码实现。以下命令分别重现 EP 改号和 RP 跳过特性交换的接线。

```sh
python sim/peer.py --pipe --width 32 --traffic --port-lanes 16 --lanes 4 --first-pin 3 --invert --reverse --gen 5 --precode tx --renumber
python sim/peer.py --pipe --width 32 --traffic --port-lanes 16 --lanes 8 --first-pin 3 --invert --root-port --gen 1 --dlf skip
```

### 每条通道的位宽

`--width` 选择每拍每条通道传输的数据位，`--lanes` 选择通道数。默认按[原生 PCLK](../README.md#pipe-参数)逐拍交换信号。每个有效拍承载 1、2 或 4 个符号，单次应用请求只在一个时钟沿提交。×1 和 ×2 的单个 DW 可以跨多拍，参考端按线上顺序保存符号及各自的 K 标志。Gen3 起每 64 个有效拍留出一次数据传输的时间补偿同步头，按各方向的块起点独立计数。

```sh
python sim/peer.py --pipe --width 8 --gen 3 --lanes 1 --root-port --power
python sim/peer.py --pipe --width 8 --gen 5 --lanes 2 --invert --reverse --precode both --power
python sim/peer.py --pipe --width 16 --gen 5 --lanes 16 --root-port --direct full --dynamic --precode tx --page
```

按 §4.2.4.3 和 §4.2.6.4.3，成功协商后从双方均满足电气空闲条件时起计，至少保持 800 ns。旧编码下收到 COM 和三个 IDL 中任意两个就认可 EIOS。8 位接口发送完好的 EIOS 时，在第三个符号之后开始计算接收侧空闲，最后一个 IDL 仍须发完。新编码下，前四个符号符合 EIOS 即认可。时钟交接可能发生在其余 12 个符号期间。测试 PHY 按仿真时间检查，Python 对端按实际 PCLK 的周期累计，精度为 0.25 ns。

| 受测端与位宽 | 原生时钟下的验证结果 |
| --- | --- |
| Gen1 ×1 EP，8 位 | 极性纠正、配置、DMA、双向重放。写入至 ACK 间隔 3 个符号时间，重放间隔 27,001 个符号时间 |
| Gen2 ×2 EP，16 位 | 反接，切速空闲 808 ns，完成 D3hot、L1、D0 和 L2 唤醒 |
| Gen3 ×1 RP，8 位 | 从 Gen1 切速空闲 802 ns。退出 L1 后 P、NP 的 UpdateFC 分别在第 0、8 个符号时间开始 |
| Gen4 ×2 RP，8 位 | Gen3 和 Gen4 在通道 0 均拒绝 P7，最终采纳 P6。各方向 96 笔写入，最长确认延迟为 48 个符号时间，上限 224 |
| Gen5 ×2 EP，8 位 | 反接并反相，双向预编码。逐级进入 Gen3、Gen4、Gen5 的共同空闲分别为 802、801、800.5 ns，退出 L1 后两类 UpdateFC 在第 1、5 个符号时间开始 |
| Gen5 ×4 EP，16 位 | 保持 32 个活动 Tag，暂停交付 64 个响应，复用 Tag，核对 66 份返回并丢弃 2 份过期响应 |
| Gen5 ×8 EP，8 位 | 反接、极性反转、接收预编码。有效作废包、损坏作废包的 NAK、连续 8 笔写入和读回均符合预期，重放间隔 27,423 个符号时间 |
| Gen5 ×16 RP，16 位 | 直接升速，按通道获取系数表。TC0 至 TC7 的整页读中重放两份完成包，按字节使能写入越过暂停的读，ACK 延迟为 66 个符号时间，上限 182 |

### 逐代设置 PCLK

`--pclk-khz` 按顺序指定 Gen1 到 Gen4 的 PCLK，单位为 kHz。每项填 0 可自动取原生频率，Gen5 随位宽决定。可选值见[频率表](../README.md#pipe-参数)。两种速率的 PCLK 相同时，默认直接向 PHY 发出换速命令，添加 `--all-rates` 可要求 PHY 在每次换速时都执行时钟握手。

例如，32 位 PIPE 在 Gen1 使用 250 MHz 时每 4 拍交换一次数据，Gen2 保持 250 MHz 时每 2 拍一次。参考端在空拍撤销 RxDataValid，独立跟踪反向的 TxDataValid。同步头补偿会占用完整的一次传输时间。应用请求与返回、错误报告及换钟握手仍逐个时钟沿处理。EIOS 一经识别便保持接收侧的空闲判定，直到看到 RxElecIdle。切换 Rate 后仍可完成前一速率的空闲序列。

```sh
python sim/peer.py --pipe --width 32 --lanes 2 --gen 2 --pclk-khz 250000 250000 0 0 --reverse --invert --timing normal
python sim/peer.py --pipe --width 16 --gen 3 --pclk-khz 125000 500000 1000000 0 --delay-idle --invert --timing normal
python sim/peer.py --pipe --width 8 --gen 5 --pclk-khz 4000000 4000000 4000000 4000000 --all-rates --root-port --power
```

| 受测端 | 已执行的数字仿真 |
| --- | --- |
| 32 位 ×2 EP | Gen1 到 Gen2 保持 250 MHz。写入确认间隔 9 个符号时间，重放间隔 27,001 个符号时间 |
| 16 位 ×1 EP | Gen1 直升 Gen3，固定 500 MHz，双向各写 96 次，另交错发送 16 次 DMA 写与 16 次 MSI |
| 8 位 ×1 RP | Gen1 到 Gen2 从 1 GHz 降到 500 MHz，空闲 804 ns。完成 L1、D0 和 L2 唤醒 |
| 16 位 ×1 EP | Gen3 运行在 1 GHz。延迟对端 Idle 时，时钟补偿间隔为 6,046、6,044 个符号时间，重放间隔 27,423 个符号时间 |
| 32 位 ×4 EP | Gen3 运行在 500 MHz。暂停返回接收时占满 32 个 Tag、64 个响应槽，取走两份后复用首个 Tag |
| 32 位 ×2 RP | Gen1、Gen3、Gen4、Gen5 依次采用 250、500、500、1,000 MHz。按通道获取系数，三次切换空闲分别为 804、804、802 ns |
| 8 位 ×1 RP | 固定 4 GHz，每次换速握手。从 Gen1 的每 16 拍一次数据到 Gen5 的原生节拍，三次切换空闲均为 800.5 ns，完成 L1、D0 和 L2 唤醒 |
| 8 位 ×2 EP | Gen1、Gen3、Gen4、Gen5 依次采用 1、1、4、4 GHz，反接并拒绝 P7。三次均回到 P6，整页读中重放两份完成包，按字节写入的确认间隔为 245 个符号时间，上限 385 |

### Gen2 切换速率

```sh
python sim/peer.py --pipe --gen 2 --invert
python sim/peer.py --pipe --gen 2 --root-port
```

先完成 Gen1 的数据链路初始化。主机发起速率切换后，参考端按 §4.2.6.4 检查能力位、连续训练序列和 EIOS。计数从发完各阶段第一组 TS2 开始，要求切换前至少 32 组，切换后至少 16 组，遇到 EIEOS 重新计数。数字 PHY 检查双方都进入电气空闲后才改 Rate，完成 PclkChangeOk、外部换钟、PclkChangeAck 和 PhyStatus 握手。仿真时钟由 62.5 MHz 切到 125 MHz，按仿真时间和协议周期分别检查空闲时长。两种角色均观察到 816 ns 共同空闲，随后收到 5 GT/s EIEOS 和新速率的训练序列。回到数据流后继续执行相应角色的全部事务。

### 从发送起点核对恢复序列

[独立 PIPE 对端](../sim/peer.py)按 COM 或块头记录每组起始时刻，只统计在对端首组 TS2 结束后才开始的完整响应。原来按尾部统计时，一组跨界的 TS2 会多算一次。改用起点后，Gen3 返回 Idle 的一个场景暴露出只有 15 组完整响应，现由[训练状态机](phy.md#恢复训练时只计完整的-ts2)补足。

EIOS 结束后，按当前 PCLK 分频和块头补偿等待下一次有效传输。该拍应已拉高 TxElecIdle。EP 从 Gen1 升至 Gen3 时，EIOS 尾部后有三拍无效，第四拍才进入空闲。共同空闲测得 830 ns。后续从 Gen3 升至 Gen4、再升至 Gen5 分别为 1417 ns 和 1126 ns。三次切速前分别解出 32、128、128 组完整 TS2。RP 在 32 位接口上解出 33、129、129 组，随后 32 个 Tag 完成 66 段读返回的核对。

EP 在 Gen5 停收 DLLP 后，经 960005 个符号时间进入同速恢复，门限为 960000。对端检查本次恢复发出的 SDS，并读回原有的 128 B 数据。

```sh
python sim/peer.py --pipe --gen 5 --lanes 4 --width 16 --reverse --renumber --precode rx --invert --dynamic --all-rates --pclk-khz 500000 500000 1000000 1000000 --timing silence
python sim/peer.py --pipe --gen 5 --lanes 4 --width 32 --root-port --precode both --vary-precode --dynamic --all-rates --pclk-khz 250000 250000 500000 500000 --reads
```

### Gen3 块编码和均衡

```sh
python sim/peer.py --pipe --gen 3 --invert
python sim/peer.py --pipe --gen 3 --root-port --invert
```

主机在交换首个 DLLP 前发起升速。参考端独立识别 128b/130b 块头，每传输 64 个有效数据字插入一拍间隙。[块编解码器](../sim/pipe_blocks.py)用多项式长除法计算掩码，逐字节核对训练序列的直流平衡，并依据数据流计算 SKP 中的奇偶位和加扰器状态。参考端在双方都跨过一次数据流中的 SKP 后开始事务。

在均衡的 Phase 2 或 Phase 3 中，参考端持续请求 P6 至少 1 μs。检查对端的 TS1 反馈和 PHY 收到的三个系数 5、35、0，并检查另一个方向的接收评估发生一次。两种角色实测升速共同空闲 808 ns。独立对端接入 EP 时另读两次配置，核对 8 GT/s、×1 和各阶段成功状态，实测双方分别发出 24 和 22 个新 TLP，Non-Posted 额度累计为 26 和 17。

### 设备端首次通告 Gen3

独立 EP 在初次训练中仅通告 Gen1，与受测 RP 完成流控初始化。模拟软件确认没有在途事务后，EP 在进入 Recovery.RcvrLock 时首次通告 Gen3，同时请求切速。依据为 Base 5.0 §4.2.3 第 277 页和 §4.2.6.4.4。相应的[训练模块用例](phy.md#对端首次提高速率通告)还能控制连续序列中的错误以及收发相位。

参考端逐通道解析收到的训练序列，在每组的起始字符 COM 到达时，记录自己已经完整发出的 TS2 数。RP 开始第一组均衡 TS2 时，EP 已完整发完至少八组。两种接线下，线上均测到 17 组普通 TS2，随后连续 32 组预设为 P4 的均衡 TS2。每个场景在 EP 发出首组 TS2 后都收到 40 组带变速位的 TS2，这部分包含在前述总数内。

| 接线与 PIPE | 切速时电气空闲 | 返回数据流 |
| --- | --- | --- |
| ×4，32 位 | 824 ns | 接受 P6，完成均衡和配置读 |
| ×1，16 位，差分反相 | 820 ns | 在 SDS 前忽略 4 个全零数据块，接受 P6，完成配置读 |

切速期间同时检查 LinkUp 和 DL_Active。到 Gen3 L0 后检查每条活动通道的最终系数、实际宽度和速率，再完成一次下游配置读。两端下一次发送的 TLP 序号均为 1。

```sh
python sim/peer.py --pipe --root-port --gen 3 --lanes 4 --late-gen3
python sim/peer.py --pipe --root-port --gen 3 --lanes 1 --width 16 --late-gen3 --idle-guard --invert
```

### 升速时核对首个 TS2 的间隔

`--rc-interval` 用于逐级升速的 RP。参考端从 PIPE 收发字节还原训练序列，在发起变速前对齐双方的数据块和同步头空拍。模拟对端较晚取得接收锁定，连续确认 8 组 TS2 后才送出第一组 TS2。测试直接比较两端完整有序集的尾拍，要求对端这组 TS2 恰好和 RP 第 32 组训练序列一起结束。

参考端检查 RP 后续的全部训练序列和 EIOS，并逐档记录检查完成的速率。目标为 Gen4 时要检查 Gen3 的间隔，目标为 Gen5 时还要检查 Gen4。升速后核对链路状态、宽度和数据链路初始化。在 Gen5 ×2、32 位 PIPE 上，修正前的 RP 紧跟第 32 组多发一个 EIEOS。修正后，两次升速都在对齐点之后发出 129 组 TS2，每 32 组之间插入一个 EIEOS，共 4 个，最后一个 TS2 后直接发 EIOS。

以下三种配置分别覆盖 8、16 和 32 位 PIPE。[模块场景](phy.md#恢复时的首个-ts2-与-eieos)另检查 Gen2 的符号和 Gen5 的成对 EIEOS。

```sh
python sim/peer.py --pipe --root-port --gen 4 --width 8 --lanes 1 --invert --all-rates --rc-interval
python sim/peer.py --pipe --root-port --gen 5 --width 16 --lanes 4 --dynamic --precode rx --rc-interval
python sim/peer.py --pipe --root-port --gen 5 --width 32 --lanes 2 --invert --dlf plain --rc-interval
```

### Gen4 分级升速

```sh
python sim/peer.py --pipe --gen 4 --invert
python sim/peer.py --pipe --gen 4 --root-port
```

先完成 Gen3 均衡，使用 EDS 结束当前数据流，再从 Gen3 进入 Gen4。复核 Base 5.0 §4.2.4.3 与 §4.2.6.4.3，在接收 EIOS 的第 0 至 3 个符号之后开始认定接收方空闲。两种角色均在首个对端切速 TS2 后又发送 128 组 TS2，共同空闲 804 ns 后进入 16 GT/s，第二次完成 P6 均衡。

检查 Control SKP 后立即发送 SDS，数据流内标准和控制 SKP 交替。按 §4.2.7.2 在标准 SKP 后继续累积奇偶位，控制 SKP 后清零。参考端核对 No Command 的载荷、CRC 和奇偶位。设备端另读 Gen4 均衡与本地奇偶错误寄存器，双方分别发出 26 和 24 个新 TLP，Non-Posted 累计通告值为 28 和 17。

### Gen5 升速与独立方向的预编码

```sh
python sim/peer.py --pipe --gen 5 --direct --invert
python sim/peer.py --pipe --gen 5 --root-port --direct --precode tx
python sim/peer.py --pipe --gen 5 --precode rx
python sim/peer.py --pipe --gen 5 --root-port --invert --precode off
```

默认依次进行 Gen3、Gen4 和 Gen5 均衡。`--direct` 在 Polling 和 Configuration 通告最高速率均衡旁路，从 Gen1 直接升到 Gen5，只在 32 GT/s 执行均衡。两种路径都在 1 GHz PCLK 上完成 Gen5 训练，测得切入 Gen5 时的共同空闲为 802 ns。

`--precode` 从受测控制器看方向，`tx` 仅发送端开启，`rx` 仅接收端要求对端开启，`both` 两者开启，`off` 全关。Gen5 PIPE 默认 `both`。参考端独立检查 EQ TS2 的请求位、TS1 的发送状态、每块起点的前一位和实际收发字节。校验成对的 EIEOS 以及 32 GT/s 的 SDS 和 SKP 标识。接入 EP 时还读取 32 GT/s 状态和通道均衡寄存器，双方分别发出 28 和 26 个新 TLP，Non-Posted 累计通告值为 30 和 17。

`--vary-precode` 在 Gen5 变速协商中先发 12 组相反的预编码请求，随后改用目标值，最后 7 组再次反转。分别在反接 ×2 EP 直升、×4 RP 逐代升速和反接 ×16 EP 逐代升速中，核对最终方向为仅接收、双向、全关。三组场景都使用动态 PHY 预设。

```sh
python sim/peer.py --pipe --gen 5 --lanes 2 --direct --reverse --vary-precode --precode rx --dynamic --reads
python sim/peer.py --pipe --gen 5 --lanes 4 --root-port --invert --dynamic --precode both --vary-precode --page
python sim/peer.py --pipe --gen 5 --lanes 16 --vary-precode --precode off --reverse --invert --reserved --dynamic
```

### 直升 Gen5 的协商

按 Base 5.0 §4.2.6.3.6，直升要求每条活动通道的连续 8 组 TS2 都给出 01b 或 10b。端口单独记录最近一组训练序列的增强控制字段，见配置空间 1ACh 位 7 至 6。仅靠这个字段的最终读数无法确定此前 8 组的内容。

| 参考端选项 | 在最后一条逻辑通道上的操作 | 观测到的均衡 |
| --- | --- | --- |
| `--direct short` | 最后 7 组才通告 01b | Gen3、Gen4、Gen5 |
| `--direct edge` | 最后 8 组通告 01b | 仅 Gen5 |
| `--direct no-eq` | 以 10b 通告可免除均衡 | 本端回报 01b，双方仅执行 Gen5 均衡。1ACh 位 10 置位 |

前两项让其他通道更早给出 01b。参考端检查切换前的速率标志和预设，再核对每个速率实际经过的训练阶段与读回状态。

```sh
python sim/peer.py --pipe --gen 5 --lanes 2 --root-port --direct short --dynamic --precode tx
python sim/peer.py --pipe --gen 5 --lanes 2 --root-port --direct edge --invert --precode rx
python sim/peer.py --pipe --gen 5 --lanes 2 --direct no-eq --reverse --invert --dynamic
python sim/peer.py --pipe --gen 5 --lanes 2 --root-port --direct no-eq --precode tx --reject
```

### 第一阶段提前结束均衡

```sh
python sim/peer.py --pipe --gen 5 --lanes 2 --dynamic --reverse --phase1-only
python sim/peer.py --pipe --gen 5 --lanes 4 --direct --invert --reverse --phase1-only --precode tx
python sim/peer.py --pipe --gen 5 --lanes 1 --dynamic --invert
```

前两组由独立根端口在第一阶段发出 EC=00。检查端点保留 P4、没有向 PHY 发起接收评估、未发送 EC=10 或 EC=11，参与均衡的速率读回 3h。第三组走完整过程，核对 P6、评估次数及状态 Fh。三组均完成配置、重放和 DMA。

逐级升速时，参考端从开始发出 EC=00 的 TS1 计数，到收到首个 EC=00 应答为止。第一组在 Gen3、Gen4、Gen5 分别发送了 11、11、12 组。第三组分别为 5、5、6 组。线上计数包含收发延迟。控制器内部的 8 组和 2 组判据由[回环功能测试](phy.md#端点结束均衡的条件)单独检查。

### 关闭加扰

`--disable-scramble` 让参考端改变 Configuration.Complete 期间 TS2 的第 5 号符号位 3。参考端直接按预期结果选择是否加扰，并从 PIPE 数据判断 Idle、DLLP 和 TLP。

| 参数值 | 发送的请求 | Gen1 和 Gen2 的预期结果 |
| --- | --- | --- |
| `single`、`alternate` | 仅一次，或隔一组发送一次 | 继续加扰 |
| `partial`、`foreign` | 最后一条通道缺少请求，或请求的链路号有误 | 继续加扰 |
| `pair`、`held` | 较早发送连续两组，或一直发送 | 关闭加扰 |
| `mixed` | 连续两组，期间 Retimer 标志改变 | 关闭加扰，端点的 Link Status 2 报告 0 级 Retimer |

```sh
python sim/peer.py --pipe --disable-scramble alternate
python sim/peer.py --pipe --root-port --disable-scramble mixed
python sim/peer.py --pipe --gen 2 --lanes 2 --invert --disable-scramble pair --reads --rcb-128
python sim/peer.py --pipe --gen 5 --lanes 2 --reverse --invert --direct --disable-scramble pair
```

### Retimer 检测

`--retimers` 在 EP 的 PIPE 接口依次发送 1、7、7、8 组 Gen1 TS2，每段报告的 Retimer 数量分别为 0、1、2、1。最后一段达到连续 8 组之前，检查 EP 是否提前进入 Idle。升速后读取 08Ch 的两项检测能力和 090h 的结果，期望一级。Gen5 ×2 反接及反相时，还检查了直接升速、双向预编码、重发、BAR、MSI 与 DMA。

```sh
python sim/peer.py --pipe --gen 5 --lanes 2 --reverse --invert --direct --retimers
```

### Retimer 延长均衡的结束条件

按 Base 5.0 §4.2.6.4.2.1.3、§4.2.6.4.2.2.3 和 §4.3.7.2，`--eq-extend` 在控制器各通道通过评估后，继续发送带 Retimer Equalization Extend 的 TS1。故障注入时，其他通道的标志已清零，最后一条逻辑通道四次只清零一组就再次置位。脚本按通道更新奇偶位，检查控制器保持当前阶段。

最后只让第 31 和第 32 组 TS1 在全部通道清零，随后按周期插入 EIEOS，Gen5 使用一对。观察期间重新置位延长标志，排除第 3 组清零才放行的情况。脚本解码下一阶段第一份 TS1 后回看它的首拍，确认它晚于清零对的末拍。本场景固定参考端的 EIEOS 位置。表中计数统计从各通道评估完成、开始延长检查起，到最终清零对之前控制器发出的同阶段 TS1。

| 被测端 | PIPE 配置 | 维持的阶段 | 实测 TS1 组数 |
| --- | --- | --- | --- |
| EP | Gen4 ×2，16 位，反接，保留预设 | 2 | 27 |
| EP | Gen5 ×4，32 位，反接，拒绝 P7 后重选 | 2 | Gen4 为 27，Gen5 为 26 |
| EP | Gen5 ×1，16 位，仅接 ×4 端口引脚 3 | 2 | Gen4 为 28，Gen5 为 26 |
| RP | Gen4 ×8，16 位，拒绝 P7 后重选 | 3 | 27 |
| RP | 直升 Gen5 ×4，32 位，反相 | 3 | 26 |
| RP | Gen5 ×8，32 位，仅接 ×16 端口引脚 8 至 15 | 3 | Gen4 为 27，Gen5 为 26 |

EP 三组都在 Link Status 2 读到一级 Retimer，随后完成双向重放、配置和 DMA。RP 三组继续执行[配置读错误与逐位清除](#配置读失败后的桥状态与-tag-复用)，对应命令在该节末尾。

```sh
python sim/peer.py --pipe --gen 4 --lanes 2 --width 16 --reverse --retimers --eq-extend --invert --reserved
python sim/peer.py --pipe --gen 5 --lanes 4 --width 32 --eq-extend --reverse --invert --dynamic --reject --retimers
python sim/peer.py --pipe --gen 5 --port-lanes 4 --lanes 1 --first-pin 3 --width 16 --invert --dynamic --reject --all-rates --eq-extend --retimers
```

### 多通道 PIPE

`--lanes` 可选 1、2、4、8、16，默认 1。独立参考端按逻辑通道顺序拆分和还原每个符号时间的数据。Gen1 和 Gen2 检查 END 后的 PAD 及 K 标志，Gen3 起每条通道单独使用其编号模 8 对应的种子、直流平衡与奇偶状态。发送和接收都要逐通道检查训练编号。各通道的 PHY 消息总线和系数检查独立。

设备端可以使用 `--reverse` 在物理边界反向连接。主机端负责给通道编号，由参考设备按收到的编号响应。`--invert` 模拟所有接收差分对接反，可以跟通道反向连接组合。

```sh
python sim/peer.py --pipe --gen 1 --lanes 2 --reverse --invert
python sim/peer.py --pipe --gen 2 --lanes 8 --root-port --invert
python sim/peer.py --pipe --gen 3 --lanes 4 --reverse
python sim/peer.py --pipe --gen 5 --lanes 2 --root-port --direct --precode rx
python sim/peer.py --pipe --gen 5 --direct --lanes 16 --reverse --invert
```

Gen5 ×16 的基本场景在所有 16 条通道上完成 P6 评估，独立端向设备端发出 28 个新 TLP，收到 26 个，核对两种方向的重发、配置空间、BAR、MSI 和 DMA。

### 动态 PHY 预设

```sh
python sim/peer.py --pipe --gen 5 --lanes 4 --reverse --invert --dynamic
python sim/peer.py --pipe --gen 5 --root-port --lanes 2 --dynamic --invert --precode rx --timing normal
```

测试 PHY 对奇偶物理通道提供不同的全摆幅、低频摆幅和预设系数。参考端按布线顺序还原物理通道号，逐一核对 Phase 0、Phase 1 和 P6 反馈。上述两种角色实测在 Gen3、Gen4、Gen5 分别共同空闲 1172、804、802 ns。测试 PHY 在 Gen3 的查询耗时增加了空闲时间。

从 v0.198.0 起，测试 PHY 在偶数引脚用 RX Status 地址，在奇数引脚用 TX Status 地址上报 Gen3、Gen4 的两项摆幅参数。Gen5 均用 00Ch、00Dh。[地址对照和复位时序](phy.md#由-phy-提供均衡参数)列出了这两套写法的依据。

```sh
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --dynamic --reverse --renumber --invert --reject --precode both --all-rates --traffic
python sim/peer.py --pipe --gen 5 --lanes 8 --port-lanes 16 --first-pin 7 --root-port --width 32 --dynamic --reject --precode tx --all-rates --invert --credit-window
```

两个用例都在 Gen3、Gen4、Gen5 依次拒绝一次 P7，核对再次选择 P6 后的实际系数。×16 EP 在反接改号后完成双向预编码、每方向 96 次写和读回，最长 ACK 等待 48 个符号时间，参考端上限 144。×16 RP 接通引脚 7 至 14，按 ×8 工作，完成 36 次写、4 次零头部额度下的重放和 17 个 Non-Posted 请求，含 5 个 I/O 写。

### 保留预设与拒绝反馈

```sh
python sim/peer.py --pipe --gen 3 --reserved
python sim/peer.py --pipe --gen 5 --reserved --direct --dynamic --lanes 2 --reverse
python sim/peer.py --pipe --gen 5 --lanes 2 --reserved --dynamic --precode tx --invert
```

参考主机在初始 EQ TS2 中发送保留编码 15，检查设备的 Phase 0 拒绝位、反馈编号和实际系数。随后又请求保留编码 13，先核对拒绝结果，再发送合法 P6 并检查调整生效。逐级切速时还会读回 Gen3 和 Gen4 的预设记录。

### 实测第一组均衡回报

v0.306.0 的参考端发送连续 P6 请求，取第二组的最后一拍和首次接收 P6 应答的首拍。以完整 PIPE 控制器为对象，在动态系数表和对端拒绝 P7 的条件下测量。反接 ×4、每通道 16 位的 EP 在 Phase 3 依次用时 310 ns（Gen3）、293 ns（Gen4）和 280.5 ns（Gen5）。×2、每通道 8 位的 RP 直接升至 Gen5，在 Phase 2 用时 276.25 ns。

脚本检查回报前至少经过 256 ns，捕获过早回报。404h 提交、写确认和首个应答的时刻由[消息总线场景](phy.md#等到发送系数生效再更新应答)直接测量。实际引脚时限另行验证。EP 场景随后双向各写入 96 笔，RP 场景继续检查桥窗口切换。

```sh
python sim/peer.py --pipe --gen 5 --lanes 4 --width 16 --reverse --dynamic --invert --reserved --reject --dlf plain --traffic
python sim/peer.py --pipe --root-port --gen 5 --lanes 2 --width 8 --direct full --all-rates --dynamic --reject --invert --np-windows
```

### 对端拒绝均衡请求

`--reject` 让逻辑通道 0 获得三次低于门限的 PHY 评分，并由对端拒绝下一次请求。参考端解码线上 TS1，检查预设编号依次为 P4、P5、P6、P7、P6。每次请求持续至少 1 μs，最后一次按收到下一阶段首个 TS1 的时间核对，其余通道保持 P4。拒绝用 TS1 的 Reject Coefficient Values 位表达，重评步骤见[物理层说明](phy.md)。

```sh
python sim/peer.py --pipe --gen 5 --lanes 4 --reverse --direct --reject --reserved --precode rx --power
python sim/peer.py --pipe --gen 5 --lanes 8 --root-port --dynamic --reject --precode tx --invert --traffic
```

### 等待对端空闲时的时钟补偿

`--delay-idle` 在目标速率继续发送 TS2，让受测端停留在 Configuration.Idle 或 Recovery.Idle。依据 Base 5.0 §4.2.6.3.6、§4.2.6.4.5、§4.2.7.3，此时应维持时钟补偿。对端等受测端开始发送空闲数据后，按收到的 PIPE 数据记录 SKP 的时间。32 位 PIPE 每拍为 4 个符号时间，包含同步头补偿周期。Gen1 和 Gen2 的调度间隔为 1280 个符号时间，Gen3 至 Gen5 为 372 个块，含同步头的平均间隔为 6045 个符号时间。按原生 PCLK 采样，8 位时为 6045，16 位时为 6044 或 6046，32 位时为 6044 或 6048。测试要求每个场景至少三组。

数据链路层在等待期间提供 Idle 和 EDS，正常 TLP、DLLP 等进入 L0 后才发送。Gen3 以上在每组 SKP 之前检查块末尾的 EDS。Gen4 和 Gen5 的周期性 Control SKP 与开头紧接 SDS 的 Control SKP 分开处理。收到对端首个 Idle 后，Gen1 和 Gen2 按实际符号数计数。Gen3 以上先等当前块尾结束，再发完一个完整的空闲块。测试环境扣掉 EDS 占用的符号，核对进入 L0 前至少已发送 16 个 Idle。

| 目标链路 | 等待期间的 SKP 组数 | 相邻间隔，单位为符号时间 |
| --- | ---: | --- |
| Gen1 ×1 RP | 3 | 1280、1280 |
| Gen1 ×8 反接 EP | 3 | 1280、1280 |
| Gen2 ×4 RP | 3 | 1280、1280 |
| Gen3 ×2 RP | 3 | 6044、6044 |
| Gen4 ×1 RP | 4 | 6044、6044、6048 |
| Gen4 ×2 反接 EP | 3 | 6048、6044 |
| Gen5 ×4 RP 和 ×2 反接 EP | 各 3 | 6044、6048 |

```sh
python sim/peer.py --pipe --delay-idle --gen 4 --lanes 2 --reverse --invert --reserved --reject
python sim/peer.py --pipe --delay-idle --gen 5 --lanes 4 --root-port --invert --direct edge --precode tx --dynamic
```

### 共同空闲与数据流起点

按 Base 5.0 §4.2.2.3、§4.2.6.3.6 和 §4.2.6.4.5，进入 L0 要求所有活动通道连续 8 个符号时间同时收到 Idle。接收端先对齐通道，再逐个符号时间检查数据和 K 位。有效数据中途打断时重新计数，已经凑齐 8 个后保留资格。时间窗口可以从一拍中间开始，也可以在一拍中间结束。Gen3 及以上从收到有效 SDS 之后开始处理数据流。

`--idle-guard` 在 Gen1 和 Gen2 安排 64 个符号时间的交错空闲。每条通道都收到过连续 8 个 Idle，所有通道同时空闲的时刻为零。Gen3 至 Gen5 则在 SDS 前插入四个全零数据块。参考端每拍查看控制器的 `in_l0` 输出，期间保持在训练阶段，补上真正的空闲数据后继续配置、双向重发与 DMA。修复前，Gen1 ×2 与 Gen3 ×1 均因上述输入提前进入 L0。

| 目标速率和宽度 | 受测角色 | 附加条件 | 对端发出 / 控制器发出的 TLP 数 |
| --- | --- | --- | ---: |
| Gen1 ×2 | RP | 交错空闲 | 14 / 14 |
| Gen2 ×4 | EP | 反接、反相 | 22 / 20 |
| Gen3 ×1 | RP | SDS 前注入零数据 | 14 / 14 |
| Gen4 ×8 | RP | 分通道读取 PHY 均衡表 | 23 / 15 |
| Gen5 ×4 | EP | 反接、反相、直接升速、双向预编码 | 28 / 26 |

```sh
python sim/peer.py --pipe --gen 1 --lanes 2 --root-port --idle-guard
python sim/peer.py --pipe --gen 2 --lanes 4 --reverse --invert --idle-guard
python sim/peer.py --pipe --gen 3 --lanes 1 --root-port --idle-guard
python sim/peer.py --pipe --gen 4 --lanes 8 --root-port --dynamic --idle-guard
python sim/peer.py --pipe --gen 5 --lanes 4 --reverse --direct full --invert --idle-guard
```

[tb_skew](../sim/tb_skew.sv) 为反接的四条通道分别改变时延、停拍和 SKP 长度，在连续 7 个 Idle 时用一条通道打断，随后把第 8 个有效 Idle 移到一拍的各个符号位置。[tb_deskew_full](../sim/tb_deskew_full.sv) 在 ×2 的 8 位、×8 的 16 位和 ×16 的 32 位接口上检查连续读写、缓冲区回绕、空闲标志、K 位和通道标记冲突。

### 包尾和时钟补偿相邻的三笔写入

[独立 PIPE 对端](../sim/peer.py)使用 Gen3 至 Gen5 的 ×2、32 位 EP，在 372 块的调度间隔附近放入三笔 DMA 写。它在解扰、重组各通道并重算 LCRC 后，核对第二笔的 LCRC 位于前两个符号时间、EDS 位于同一拍的后两个符号时间。接下来逐通道检查一组完整 SKP，核对第三笔写的地址、数据、序号和确认。

三笔实测载荷为 108、104、108 B。按进入当前速率后收到的有效 PIPE 传输计数，Gen3、Gen4、Gen5 的包尾与 EDS 分别同处第 2,988、4,476 和 5,964 拍，SKP 各在四拍后结束。Gen5 另以反接、极性反转、双向预编码和每次切速均握手运行，第三笔请求的受理和起发均晚于实际收到的 SKP 最后一拍。

```powershell
python sim/peer.py --pipe --gen 3 --lanes 2 --width 32 --skp-tail
python sim/peer.py --pipe --gen 4 --lanes 2 --width 32 --skp-tail
python sim/peer.py --pipe --gen 5 --lanes 2 --width 32 --skp-tail --precode both --reverse --invert --all-rates
```

### SKP 与数据流结束重合

Base 5.0 §4.2.2.3.2 规定 Gen3 至 Gen5 的数据流内发送 SKP 前，最后一个 DW 发送 EDS。若本端已为 SKP 发出 EDS，随后又收到退出请求，发送端先履行这次 SKP，然后插入带 EDS 的数据块，再发 EIEOS。同步头补偿导致的一拍暂停会保留尚未发出的 SKP。

[tb_skip_schedule](../sim/tb_skip_schedule.sv) 的 `STOP=1` 模式在 Gen3、Gen4、Gen5 各尝试退出时遇到第一组或第二组 SKP，分别插入或省略一拍暂停。检查首个 EDS、SKP 类型、中间数据块、最终 EDS、每条通道上的整组 EIEOS 以及下一组 TS1。Gen5 验证连续两组 EIEOS。×1 的 8 位、×2 的 16 位、×16 的 32 位组合各 12 例，合计 36 例。8 位 ×1 每次将四拍拼成最后一个 DW。

```powershell
./sim/run.ps1 skip_schedule -Parameters @{STOP=1; N=1; W=8}
./sim/run.ps1 skip_schedule -Parameters @{STOP=1; N=16; W=32}
```

### 空闲超时后的数据流结束

按 Base 5.0 §4.2.6.3.6、§4.2.6.4.5，Gen3 以上在 Idle 超时后需要重新锁定时，先等待发送端发完 EDS，再用 EIEOS 重新对齐。该次重试仍计入状态机的重试次数。

`tb_recovery IDLE_EXIT=1` 在 250 MHz 等待 508,000 拍，检查带时钟余量的 2 ms 边界。随后额外延迟发送端的暂停许可，核对请求保持、EIEOS 指令、重试次数和 Gen3 恢复。加入时钟余量之前，独立对端在 Gen3 ×1 上让 RP 等待，实测经过 2,000,020 ns 和 331 组 SKP，观察到 EDS、EIEOS 以及重新训练后的 SDS。恢复后双向各交换 14 个 TLP，包含两端重发、配置访问和 DMA。

```sh
python sim/peer.py --pipe --gen 3 --lanes 1 --root-port --idle-timeout
```

### 写包边界和通道错误

`--rx-disparity` 在 Gen1 或 Gen2 完成训练、配置和流控初始化后发送两笔带正确序号和校验码的写入，只改变 PIPE 的 Disparity Error 指示。第一次在 STP 之后或同拍的另一条通道报错。对端等待 NAK，用原序号重发并等到 ACK。第二次在 END 后的首拍空闲报错，检查只收到 ACK。最后核对所有写入次数、额度和读回的数据。

在每通道 32 位、原生时钟的 RP 上，首次报错的下一拍写 128h 清除 Lane Error Status。主机先检查写入前的旧值，恢复后再读零。若错误标记经过接收队列后重复上报，同一个位会再次置起。其余情况下，分别核对错误物理通道、Device Status 和各自的写 1 清除。

原生时钟下，32 位 ×2、×4 和 ×8 还执行第三笔写入。奇数逻辑通道迟一拍，对端在通道 0 的 SKP 上报错。此时写入的 END 刚到达末条通道。Gen2 ×2 RP 和反接并翻转极性的 Gen2 ×4 EP 均在第三次恢复后只确认该写一次，分别读回 36 B 和 24 B。

```sh
python sim/peer.py --pipe --gen 1 --lanes 1 --width 8 --rx-disparity
python sim/peer.py --pipe --gen 2 --lanes 2 --width 16 --root-port --rx-disparity
python sim/peer.py --pipe --gen 2 --lanes 2 --width 32 --root-port --rx-disparity
python sim/peer.py --pipe --gen 2 --lanes 4 --width 32 --reverse --invert --rx-disparity
```

### 坏 SKP 与写入重放

`--bad-skp` 让奇数逻辑通道晚送一个有效数据拍，将通道 0 上的第一个 K.SKP 改为 K.COM，保留 `RxStatus=000`。控制器须从收到的字符中识别出错位置。

对端先截去写入帧的最后一拍，收到 NAK 后确认应用尚未写入，再用原序号完整重发。第二笔写入在坏 SKP 之前已发完，控制器需要保留慢通道带来的 END。对端收到 ACK 后再发一遍第二笔，检查再次 ACK 且没有重复写入。每次恢复后核对物理通道状态、设备状态及流控额度。

`--bad-skp disparity` 保留 SKP 的全部字符，在逻辑通道 0 设置 `RxStatus=111`。第一笔写入的最后一拍跟在坏 SKP 后，携带原来的 LCRC 和 END。旧实现会把两段拼成一次成功写入并归还额度。现在对端先收到 NAK，完整重发后才看到写入。第二笔写入的 END 在 SKP 之前，重复发送时只需再次确认。Gen2 ×2 RP 和使用物理通道 4 至 7 的反接 Gen2 ×4 EP 均通过内存读回和状态核对。

在 `--bad-skp train` 下，先把一组 SKP 缩短一个符号，同拍余下的位置放一个逻辑空闲字符。下一组 SKP 报错时所有通道同步，后面直接接 Gen1 的 TS1 或 Gen2 的退出序列和 TS1。此前收到的 END 只占最后一拍的第一列，后面已无数据可以补齐。对端在发送重复包之前先核对原包已交付一次，再确认重复包只产生 ACK。缺少尾部时则要求先 NAK，再重发。以下 ×2、×4、×8 场景覆盖两种角色。

帧长均为 64 字节。EP 两笔合计 80 字节，RP 两笔合计 88 字节。从偏移 64 处发起读请求，逐笔检查两个 CplD 的 Tag、低地址、剩余字节数和数据。

```sh
python sim/peer.py --pipe --bad-skp --gen 1 --lanes 4 --width 32 --reverse --invert --pclk-khz 250000 0 0 0
python sim/peer.py --pipe --bad-skp --gen 2 --lanes 8 --width 32 --root-port --invert --dlf plain
python sim/peer.py --pipe --bad-skp --gen 2 --lanes 2 --width 32 --root-port --invert --all-rates --pclk-khz 250000 250000 0 0
python sim/peer.py --pipe --bad-skp --gen 1 --lanes 2 --width 32 --root-port --dlf skip
python sim/peer.py --pipe --bad-skp disparity --gen 2 --lanes 2 --width 32 --root-port --invert --all-rates --pclk-khz 250000 250000 0 0
python sim/peer.py --pipe --bad-skp disparity --gen 2 --lanes 4 --port-lanes 8 --first-pin 4 --width 32 --reverse --invert --dlf plain --pclk-khz 250000 250000 0 0
python sim/peer.py --pipe --bad-skp train --gen 1 --lanes 4 --width 32 --reverse --invert --dlf plain --pclk-khz 250000 0 0 0
python sim/peer.py --pipe --bad-skp train --gen 2 --lanes 2 --width 32 --invert --pclk-khz 250000 250000 0 0 --dlf scaled
python sim/peer.py --pipe --bad-skp train --gen 1 --lanes 2 --width 32 --root-port --dlf skip
python sim/peer.py --pipe --bad-skp train --gen 2 --lanes 8 --width 32 --root-port --invert --dlf plain
```

### 弹性缓冲与通道延迟

`--elastic` 在 L0 开始时给每条通道安排不同的到达时间。Gen1、Gen2 的通道轮流延迟 0、1 个有效数据拍。Gen3 至 Gen5 依次延迟 0、1、2、3 个有效数据拍。PCLK 高于最低频率时，每个数据拍之间仍保留原有的空拍。接收的同步头和 RxStatus 随各自的数据移动。

按 Base 5.0 §4.2.7、§4.3.6.7 和 PIPE 5.1 §8.14，参考端先选定各条通道共同的线上长度，再模拟本地 PHY 的补偿。开始 5 组在 PIPE 依次呈现 5、1、4、2、3 个 SKP 单位。每个单位在 Gen1、Gen2 为一个符号，在更高速率为 4 个符号。接收状态只表示本地 PHY 的动作。Gen1/2 再让两级 Retimer 留下 5 个和 1 个 SKP，仅在最后一条逻辑通道上增加、减少一个，得到 6 个 SKP 或只剩 COM。Gen4 和 Gen5 交替发送标准和控制 SKP，两种格式分别覆盖全部七种长度。

每组之后写入再读回 128 B，核对完整数据、请求与完成方 ID、Tag、写入次数、奇偶校验、NAK 和额度。全程保持 L0 和数据链路激活，最后逐通道核对队列长度回到起始值。

```sh
python sim/peer.py --pipe --elastic --gen 2 --lanes 2 --width 8 --root-port --pclk-khz 500000 1000000 0 0 --invert
python sim/peer.py --pipe --elastic --gen 3 --lanes 4 --width 8 --reverse --dynamic --phase1-only
python sim/peer.py --pipe --elastic --gen 5 --lanes 16 --width 32 --reverse --invert --precode both --direct full
```

最初的五种长度在设备端覆盖 Gen1 ×4、Gen2 ×4、Gen3 ×4、Gen4 ×8 和 Gen5 ×16，主机端覆盖 Gen1 ×1、Gen2 ×2 和 Gen5 ×4，合计 55 组补偿序列、7,040 B。扩展到七种长度后，Gen1 ×4 16 位主机端与 Gen2 ×16 反接 32 位设备端各写入并读回 896 B。

#### 高速接口上的最后一组 SKP

在 Gen3 至 Gen5，参考端让两级 Retimer 先把每条通道的 SKP 前缀调整到 5 组或 1 组。本地 PHY 只在最后一条逻辑通道再加、减 1 组。参考端从该通道实际送往 PIPE 的数据拍重新计数，核对以下两种情况。

* 增加后，24 个 SKP 字节之后才出现尾标记，标记所在拍报告 `RxStatus=001`。
* 删除后，前缀长度为零。尾标记与 `RxStartBlock`、`RxStatus=010` 同拍到达。

Gen3 核对标准 SKP 的 `E1h` 尾标记。Gen4 和 Gen5 轮流发标准、控制 SKP，第二轮交换顺序，使 `E1h` 和 `78h` 都经过七种长度。

| 速率 | 每通道 8 位 | 每通道 16 位 | 每通道 32 位 | 组数 | 写入并读回 |
| --- | --- | --- | --- | ---: | ---: |
| Gen3 | ×4 EP | ×1 RP | ×2 EP | 21 | 2,688 B |
| Gen4 | ×2 RP | ×8 EP | ×4 RP | 42 | 5,376 B |
| Gen5 | ×1 RP | ×4 EP | ×16 EP | 42 | 5,376 B |

九组配置共完成 105 次补偿后的读写。Gen5 ×16 同时启用通道反接、极性翻转和双向预编码。

```sh
python sim/peer.py --pipe --elastic --gen 3 --lanes 1 --width 16 --root-port --pclk-khz 0 0 1000000 0
python sim/peer.py --pipe --elastic --gen 4 --lanes 4 --width 32 --root-port --all-rates
python sim/peer.py --pipe --elastic --gen 5 --lanes 4 --width 16 --reverse --dynamic --precode rx
```

#### 长写包之后的连续 SKP

`--elastic pair` 在 Gen1/2 使用 ×1 或 ×2 和 4 KiB 最大载荷。在下次调度前 4 个符号时间启动内存写。按 Base 5.0 §4.2.7.3，包内跨过两个调度时点，发完 END 紧接着发送两组 SKP，再立即发读请求。此时两级 Retimer 让每组只保留一个 SKP，本地 PHY 在最后一条逻辑通道上再删去第二组的最后一个 SKP。

在 32 位接口，参考端还从实际送出的数据拍检查 `COM SKP COM`、对应的 K 标记和 `RxStatus=010`。第 4 个字符在 ×1 是 STP，在 ×2 是另一条通道上 STP 同期的数据字符。核对累计 ACK、写入次数、读回的每个字节、完成包的请求方和完成方 ID、Tag、Byte Count、地址低位以及最终流控余额。

| 模型 | 传输 | 确认的数据 |
| --- | --- | ---: |
| Gen2 ×1，32 位 RP | 3DW 写包 | 2048 B |
| Gen1 ×2，16 位 EP | 反接，4DW 写包 | 4096 B |
| Gen1 ×2，32 位 EP | ×4 端口的物理通道 2、3 反接，完整等待 12 ms | 4096 B |
| Gen2 ×2，32 位 RP | 250 MHz，3DW 写包少一个 DW，使 END 落在最后一个字节 | 4092 B |

```sh
python sim/peer.py --pipe --elastic pair --gen 2 --lanes 1 --width 32 --root-port
python sim/peer.py --pipe --elastic pair --gen 1 --lanes 2 --width 32 --reverse --port-lanes 4 --first-pin 2
python sim/peer.py --pipe --elastic pair --gen 2 --lanes 2 --width 32 --root-port --pclk-khz 250000 250000 0 0
```

#### 加扰后的数据与训练标识相同

`--elastic alias` 在 Gen1 或 Gen2 使用 ×2 和每通道 32 位的 PIPE。独立对端先写 4092 B，按上节方法连续发送两组 SKP，紧接着在同页内覆盖 128 B，再读回整个 4092 B 区间。两笔写都用 3 DW 头。第二笔写的地址和数据按加扰器从 COM 复位后的输出选择。

参考端在 SKP 增减和通道延迟生效后，连续采集五拍。以首拍第一个符号的位置为 0，同时核对两条逻辑通道。

- 通道 1 的位置 0 至 3 是 `COM SKP COM D`，`RxStatus=010`。第二个 COM 后的位置 9 至 17 是九个相同的训练标识，来自地址字段和载荷。检查 K 位，确认它们都是数据字符。
- 通道 0 的位置 6 至 10 是 `COM SKP COM SKP STP`。包起点比通道 1 位置 3 的数据晚到 7 个符号时间。接收器要等到足够的信息来区分训练和数据。

| 角色与速率 | 端口接线 | 通道 1 的重复值 | 读回 |
| --- | --- | --- | ---: |
| EP Gen1 | ×4 的引脚 2、3 反接，翻转极性 | 4Ah，TS1 | 4092 B |
| RP Gen1 | ×2，正接 | 45h，TS2 | 4092 B |
| EP Gen2 | ×2，反接 | B5h，反相 TS1 | 4092 B |
| RP Gen2 | ×8 的引脚 0、1 正接 | BAh，反相 TS2 | 4092 B |

四组均保持 L0，确认两笔写入和一次整段读回，逐字节比对覆盖后的内容，核对累计确认及最终流控额度。两组部分接线都经历两次接收检测，间隔 12 ms，协商宽度为 ×2。EP Gen1 使用 v0.377.0 的 RTL，其余三组使用接收器优化开发版。

```sh
python sim/peer.py --pipe --elastic alias --gen 1 --lanes 2 --width 32 --port-lanes 4 --first-pin 2 --reverse --pclk-khz 62500 250000 0 0 --poll-variation --invert
python sim/peer.py --pipe --elastic alias --gen 1 --lanes 2 --width 32 --root-port --poll-variation --dlf skip
python sim/peer.py --pipe --elastic alias --gen 2 --lanes 2 --width 32 --reverse --pclk-khz 250000 250000 0 0 --idle-guard --dlf plain
python sim/peer.py --pipe --elastic alias --gen 2 --lanes 2 --width 32 --root-port --port-lanes 8 --first-pin 0 --delay-idle --dlf skip
```

#### 缩短和延长的 SKP 与读写交错

`--elastic cross` 仍使用 Gen1 或 Gen2 ×2、每通道 32 位。在独立对端的发送方向检查经过延迟和补偿后的实际 PIPE 字，每条通道独立核对 K 位和 `RxStatus`。读写双方都启用加扰。

1. 写入 4092 B 后，紧接两组 SKP。通道 1 同拍给出 `END COM SKP COM`，后一个 COM 后的数据恰好含九个连续的训练标识。通道 0 的 `COM SKP COM STP` 落在第三拍的四个位置。两条通道的删除报告分别在第一和第三拍。紧随其后的 128 B 写入覆盖同一页的一部分。
2. 读取整段 4092 B。长完成包仍在返回时，参考端在两条通道都增加一个 SKP。通道 0 的 COM 在第二拍末尾，六个 SKP 跨入第四拍，最后两个 SKP 和下一笔写的 STP 同拍。这笔写从页内偏移 F80h 起覆盖 64 B。
3. 记录第三笔写被应用接收时，对端已经收集的完成包字节数，要求此刻还没有发到覆盖区域。先核对整段旧内容，再用另一个 Tag 读回新写的 64 B。检查三笔写、两笔读、累计 ACK、七组 SKP 补偿、各通道剩余延迟及最终流控额度。

| 被测端 | 工作 PCLK | 训练标识 | 第三笔写入时已收集的字节 | 流控 |
| --- | ---: | --- | ---: | --- |
| Gen1 EP | 62.5 MHz | 4Ah | 864 | 缩放 |
| Gen1 RP，×4 的引脚 2、3 | 250 MHz | 45h | 912 | 普通 |
| Gen2 EP，反接 | 250 MHz | B5h | 888 | 普通、缩放各一次 |
| Gen2 RP | 125 MHz | BAh | 856 | 跳过特性交换 |

Gen1 RP 与 Gen2 EP 使用开发中的接收优化和 v0.383.0 休眠逻辑。另两组在 v0.385.0 休眠逻辑上完成。每组逐字节核对 4156 B。

```sh
python sim/peer.py --pipe --elastic cross --gen 1 --lanes 2 --width 32 --invert --poll-variation --pclk-khz 62500 250000 0 0
python sim/peer.py --pipe --elastic cross --gen 1 --lanes 2 --width 32 --root-port --port-lanes 4 --first-pin 2 --pclk-khz 250000 0 0 0 --dlf plain
python sim/peer.py --pipe --elastic cross --gen 2 --lanes 2 --width 32 --reverse --pclk-khz 250000 250000 0 0 --dlf plain
python sim/peer.py --pipe --elastic cross --gen 2 --lanes 2 --width 32 --reverse --pclk-khz 250000 250000 0 0 --invert
python sim/peer.py --pipe --elastic cross --gen 2 --lanes 2 --width 32 --root-port --invert --dlf skip --pclk-khz 62500 125000 0 0
```

### 连续帧和作废包

×8 和 ×16 会继续执行一组连续传输。先单独发送 EDB 和取反后的 LCRC，等待 256 个符号时间，核对没有 ACK、NAK 或内存写入。再只改变一个 LCRC 位，确认控制器返回上一正确序号的 NAK 并报告 Bad TLP。

接着连续发送八笔写请求，在其中插入一个作废包，最后紧接一笔读请求。检查最终序号得到累计确认、返回 32 字节内容、内存恰好写入八次，且作废包没有消耗额度。这一步另计九个参考端新 TLP 和一个受测端新 TLP。对应 Base 5.0 §2.6、§3.6、§4.2.1.2 和 §4.2.2.3。

```sh
python sim/peer.py --pipe --gen 2 --lanes 16 --root-port
python sim/peer.py --pipe --gen 5 --lanes 8 --reverse --direct --precode tx
python sim/peer.py --pipe --gen 5 --lanes 16 --root-port --invert --precode both
```

### 从线路符号测量 ACK 和重放

选择 `--timing normal` 或 `--timing extended` 增加一组计时交换。后者设置 Link Control 的 Extended Synch 位。参考端用 512 B MPS，在普通数据流中发出单 DW 写入，从写包的末符号量到 ACK 的首符号。随后读回数据，扣住控制器首个完成包的确认，在计时窗口中途重复确认上一序号，确认控制器仍按原定时间重发，且新旧包逐字节一致。

计时用 Base 5.0 的 Symbol Time，包含 128b/130b 的同步头补偿周期。测量依据 §3.6.2、§3.6.3 和表 3-7 至 3-9。截止时已有帧在发送时，允许它先传完。等待期间继续发送有限额度的 UpdateFC。

| 受测角色和参数 | 同步 | ACK 实测 / 上限 | 重放实测 | 允许窗口 |
| --- | --- | ---: | ---: | ---: |
| EP Gen1 ×1 | 普通 | 11 / 559 | 27001 | 24000 至 31000 |
| EP Gen1 ×1 | 扩展 | 11 / 559 | 90001 | 80000 至 100000 |
| RP Gen2 ×2 | 普通 | 11 / 340 | 27001 | 24000 至 31000 |
| EP Gen4 ×2 反向、动态预设 | 普通 | 21 / 385 | 27421 | 24000 至 31000 |
| EP Gen4 ×4 反向 | 扩展 | 12 / 250 | 91411 | 80000 至 100000 |
| RP Gen5 ×1 直升 | 扩展 | 11 / 655 | 91405 | 80000 至 100000 |
| RP Gen5 ×8 直升，仅接收预编码 | 普通 | 12 / 182 | 27426 | 24000 至 31000 |
| EP Gen5 ×16 直升，关闭预编码 | 普通 | 9 / 182 | 27423 | 24000 至 31000 |
| RP Gen5 ×16 逐代均衡，反相和双向预编码 | 普通 | 11 / 182 | 27423 | 24000 至 31000 |
| RP Gen5 ×16 逐代均衡，动态预设和双向预编码 | 扩展 | 17 / 182 | 91407 | 80000 至 100000 |
| EP Gen5 ×16 逐代均衡，反接、反相、保留预设与双向预编码 | 普通 | 9 / 182 | 27427 | 24000 至 31000 |

### 重训练开始时收到反向确认

`--timing retrain` 在 Gen1 下使用 ×1 或 ×2、每通道 32 位、62.5 MHz 和 128 B MPS。RP 发出一笔单 DW 写后，主机置位 Link Control 的 Retrain Link。参考端在 RP 第一组 TS1 开始后 4 个符号时间发送反向 ACK，整份 ACK 在该组结束前发完。按 Base 5.0 §4.2.6.4.1，RP 进入 Recovery.RcvrLock 后仍须接收反向训练序列到来前的有效包。

- 第一轮确认序号 0。重连后继续观察至少 31,004 个符号时间，RP 没有超时或重发。
- 第二轮让序号 1 的写包在对端交付前丢失，只重复确认序号 0。对端按 Extended Synch 发送至少 1,024 组 TS1，RP 保持普通模式。重连后出现一次超时，重发序号仍为 1，包头和载荷与首发一致。

按 §3.6.2.1，以首发 END 和重发 STP 为边界，只累计 L0 中的符号时间。两次重训练都从新一轮 L0 起单独检查双方的 UpdateFC。下表最后一列为 RP 两类 UpdateFC 的起发间隔，均从 L0 起算，1 μs 对应 250 个符号时间。

| 链路 | 重训前 | 扣除的重训时长 | 重训后 | 两段 L0 合计 | P / NP |
| --- | ---: | ---: | ---: | ---: | ---: |
| Gen1 ×1 | 12,008 | 16,764 | 14,993 | 27,001 | 0 / 8 |
| Gen1 ×2 | 12,008 | 16,764 | 14,993 | 27,001 | 0 / 4 |

两段 L0 之和落在 24,000 至 31,000 的重放窗口内。若重复确认清零了计时器，或训练期间继续计时，这个场景都会越过窗口。

```powershell
python sim/peer.py --pipe --root-port --timing retrain --gen 1 --lanes 1 --width 32 --dlf skip --poll-variation
python sim/peer.py --pipe --root-port --timing retrain --gen 1 --lanes 2 --width 32 --invert --poll-variation --idle-guard --dlf skip
```

### Gen2 至 Gen5 的重训练确认时序

同一选项还支持 Gen2 ×1、×2 和 Gen3 至 Gen5 ×4。每条通道使用本速率的原生 32 位 PIPE 时钟，MPS 为 128 B。通过 Link Control 2 固定当前目标速率，再发起同速重训。

- Gen2 先检查完整的 EIEOS，再从首组 TS1 的 COM 计时。参考端在第 4 个符号时间后开始反向确认，整包位于这组 TS1 内。扩展训练期间每 32 组 TS1 插入 EIEOS，SKP 独立计数。
- Gen3 至 Gen5 的 ×4 链路在一个 32 位 PIPE 拍里传送 16 字节。参考端用最后一拍发出 4 字节空闲、8 字节 DLLP 和 4 字节 EDS。首轮确认的 SDP 在 RP 首组 EIEOS 起点之后 1 个符号时间。第二轮重复确认放在 RP 的 EDS 之后、首组 EIEOS 之前的同步头补偿拍。参考端直接观察 TxDataValid，分别检查两次落点。Gen5 还检查两组连续的 EIEOS。

第一轮均未出现重发。第二轮在原包结束至重发开始之间，按原生时钟统计时间，计入同步头补偿拍，仅扣除离开 L0 的区间。表中单位为符号时间。P / NP 表示重新进入 L0 后两类 UpdateFC 的起发间隔，双方都在 1 μs 内发起更新。

| 速率与宽度 | 重训前 | 扣除的重训时长 | 重训后 | 两段 L0 合计 | P / NP |
| --- | ---: | ---: | ---: | ---: | ---: |
| Gen2 ×1 | 12,008 | 17,312 | 14,993 | 27,001 | 0 / 8 |
| Gen2 ×2 | 12,008 | 17,308 | 14,993 | 27,001 | 0 / 4 |
| Gen3 ×4 | 12,046 | 17,572 | 15,377 | 27,423 | 0 / 4 |
| Gen4 ×4 | 12,082 | 17,588 | 15,341 | 27,423 | 0 / 4 |
| Gen5 ×4 | 12,062 | 18,124 | 15,361 | 27,423 | 0 / 4 |
| Gen5 ×4，使用 ×8 端口的引脚 4 至 7 | 12,066 | 18,124 | 15,357 | 27,423 | 0 / 4 |

最后一组还按实际引脚做两轮接收检测，等待 12 ms 后协商 ×4。Gen1 至 Gen5 的 PCLK 分别为 250、125、500、500 和 1,000 MHz。这组同时检查升速时 PCLK 降低、保持不变和提高三种情况。

```powershell
python sim/peer.py --pipe --root-port --timing retrain --gen 2 --lanes 1 --width 32 --dlf plain --invert --poll-variation
python sim/peer.py --pipe --root-port --timing retrain --gen 2 --lanes 2 --width 32 --dlf skip --idle-guard --delay-idle
python sim/peer.py --pipe --root-port --gen 3 --lanes 4 --width 32 --timing retrain --dlf skip --delay-idle --invert
python sim/peer.py --pipe --root-port --gen 4 --lanes 4 --width 32 --timing retrain --poll-variation --idle-guard --dlf plain
python sim/peer.py --pipe --root-port --gen 5 --lanes 4 --width 32 --timing retrain --precode both --invert --idle-guard --dlf skip
python sim/peer.py --pipe --root-port --gen 5 --lanes 4 --port-lanes 8 --first-pin 4 --timing retrain --width 32 --precode both --pclk-khz 250000 125000 500000 500000 --all-rates --invert --dlf plain
```

### 双向重放期间的确认时限

`--ack-window duplex` 在 Gen1 ×2 下检查 RP。独立物理层对端先训练并完成流控初始化，读回 4096 B 的 MPS 设置。RP 发出一笔单 DW 写，对端向相反方向发出 512 笔各 4 字节的写。模拟双向丢失确认，期间继续更新流控额度。对端随后用原来的序号和数据逐包重发。RP 应在这批重复写结束前重发自己的写包，且只出现一次重放超时。

同向计时从原包 END 到重发 STP，按帧内的符号位置计算。按 Base 5.0 §3.6.2.1、§3.6.3.1 表 3-7，正常重放窗口为 24,000 至 31,000 个符号时间，确认上限为 2,081 个符号时间。若截止时刻已有包在发送，检查其结束后的第一个发送机会。

跨方向确认按 PIPE 有效采样沿核对。这个突发里的 8 B DLLP 和 24 B 写包都占整数个 ×2 PIPE 字，收到 END 的字和发出 SDP 的字可能在不同的 PCLK 相位有效。台架给每个重复包找采样时刻更晚的首个累计 ACK，允许一份 ACK 同时覆盖多个包。下表两项时间均以符号时间为单位。

| 每通道位宽 | Gen1 PCLK | 接线 | RP 重放间隔 | 最长 END 至 ACK 采样间隔 |
| --- | ---: | --- | ---: | ---: |
| 8 位 | 500 MHz | 0、1 | 27,002 | 5.5 |
| 16 位 | 500 MHz | 0、1 | 27,005 | 5.5 |
| 32 位 | 62.5 MHz | 0、1 | 27,009 | 12 |
| 32 位 | 250 MHz | ×4 端口的 2、3 | 27,001 | 7 |

四组均收到 512 份序号为 511 的重复确认。应用端每组只接收 512 次写入，对端读回整段 2 KiB，核对每个字节、完成包字段和两类流控额度。×4 端口在两次检测之间还经历了 12 ms 等待。[数据链路层场景](data-link.md#gen1-双向重放时给本地写包留出发送机会)另行检查了重发期间降低 MPS 的情况。

```powershell
python sim/peer.py --pipe --gen 1 --lanes 2 --width 32 --root-port --ack-window duplex --poll-variation --invert --dlf plain
python sim/peer.py --pipe --gen 1 --lanes 2 --width 8 --root-port --ack-window duplex --pclk-khz 500000 0 0 0 --idle-guard --dlf skip
python sim/peer.py --pipe --gen 1 --lanes 2 --width 16 --root-port --ack-window duplex --pclk-khz 500000 0 0 0 --poll-variation --all-rates --dlf plain --invert
python sim/peer.py --pipe --gen 1 --lanes 2 --width 32 --root-port --ack-window duplex --dlf skip --invert --idle-guard --poll-variation --pclk-khz 250000 0 0 0 --port-lanes 4 --first-pin 2
```

### 同速重训后的累计确认

依据 Base 5.0 §3.6.3.1 表 3-7 和表 3-8，从接收写包的 END 到发出对应累计 ACK 的 SDP，按各自在 PIPE 拍内的位置计时。两种模式都将 MPS 设为 128 B 并读回检查，每条通道 32 位，使用原生 PCLK，保持接收数据连续有效。

`--ack-window recovery` 先送一笔 24 B 写，再从对端发起同速重训。重训前，两组补偿各增加两个符号，给各条通道的参考队列留出四个符号。第三组由 Retimer 和本地 PHY 各减一个 SKP。于是控制器在同一拍收到 `COM SKP COM Link` 和删除报告 `010`。后一个 COM 已经属于 TS1。Gen2 还在这组 SKP 前发送 EIEOS。恢复后第四组补偿用完参考队列的积压，再发写包，直接测量接收引脚上的 END。

Gen1 ×16 EP 在改动前从 12 增至 64 个符号时间，超过 48 的上限。现在 Gen1 ×16 EP 和 Gen2 ×16 RP 在空闲返回方向均从重训前的 12 变为重训后的 32。两次写入均读回核对。

`--ack-window busy` 连续做三轮。第一轮逻辑通道 0 在 TS1 前保留两个 SKP，直接进入有序集解析器。其他通道各少一个 SKP。后两轮每条通道都报告删除，检查队列持续工作时的延迟。每轮由控制器反向发送 32 笔单 DW 写，对端在收到两笔后发出被测写包，并在此后持续确认反向流量。要求 ACK 的前一拍出现写包，后一拍也应有写包，或先出现一份已解码的 DLLP 后紧接写包。最后一次读回核对四笔正向写入的内容、完成包长度、Byte Count 和 Lower Address。

| 配置 | 重训前 | 第一轮 | 第二轮 | 第三轮 | 表中上限 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Gen1 ×8 EP，反接 | 12 | 44 | 44 | 44 | 67 |
| Gen1 ×16 EP | 12 | 40 | 40 | 40 | 48 |
| Gen2 ×8 RP | 12 | 56 | 56 | 56 | 118 |
| Gen2 ×16 RP | 12 | 56 | 56 | 56 | 99 |

表中单位为符号时间。四种配置均覆盖正常极性和极性翻转。对端另按实际发送区间判断截止时已有包占用链路的情况。表中实测值均在基础时限内。

```sh
python sim/peer.py --pipe --ack-window recovery --gen 1 --lanes 16 --width 32
python sim/peer.py --pipe --ack-window busy --gen 1 --lanes 8 --width 32 --reverse --invert
python sim/peer.py --pipe --ack-window busy --gen 1 --lanes 16 --width 32
python sim/peer.py --pipe --ack-window busy --gen 2 --lanes 16 --width 32 --root-port --invert
```

### 整页读回期间的反向确认

`--ack-window maximum` 让控制器发送一笔 4096 B 的完成包，同时接收反向 64 B 的内存写。独立 PIPE 对端先写满一页，等应用端采样整页读请求后，暂缓存储器应答。在反向短写包尾前一个有效传输拍放行应答。控制器应先返回整页旧数据，随后读回新写的 64 B。对端逐字节核对两次读回，检查请求者和完成者 ID、Tag、TC、状态、Byte Count、Lower Address、LCRC 和流控额度。

对端在前一次 SKP 上增加一个符号或一组符号，下一次再删除。它跟踪短写的最后一个编码字节经过弹性缓冲的过程，从该字节送到控制器的时刻计到 ACK 起点。Gen1 和 Gen2 同时检查 K.END。Gen3 至 Gen5 的插入空拍计入经过时间。×8 和 ×16 允许同一符号时间里，低编号通道送完 CplD，高编号通道紧跟 ACK。帧解析器仍按线上字节顺序检查两者的交界。

以下结果用表 3-7 至 3-9 的符号时间计量。每个场景均要求短写结束时 CplD 已经起发，且完成包尾先于 ACK 或与之共用最后一行。

| 受测端 | 速率和宽度 | 每通道位宽 | PCLK | ACK 等待 / 上限 |
| --- | --- | ---: | ---: | ---: |
| EP | Gen1 ×1 | 32 | 62.5 MHz | 4125 / 4143 |
| RP | Gen1 ×1 | 16 | 500 MHz | 4130.5 / 4143 |
| RP | Gen2 ×4 | 8 | 500 MHz | 1029 / 1101 |
| RP | Gen3 ×2 | 16 | 500 MHz | 2089 / 2177 |
| EP | Gen3 ×2 反向 | 8 | 2 GHz | 2090 / 2177 |
| EP | Gen4 ×8 | 16 | 1 GHz | 521 / 630 |
| EP | Gen5 ×16 反向 | 32 | 1 GHz | 258 / 630 |

Gen1 ×1 的 500 MHz 配置每四个 PCLK 传一拍，每个 PCLK 为半个符号时间。Gen4 和 Gen5 两组实测均在同一行完成 CplD 到 ACK 的交接。Gen5 ×16 同时启用了双向预编码。缩放与未缩放流控、跳过特性交换的复核命令如下。

```sh
python sim/peer.py --pipe --ack-window maximum --gen 1 --lanes 1 --width 32
python sim/peer.py --pipe --ack-window maximum --gen 1 --lanes 1 --width 16 --root-port --pclk-khz 500000 0 0 0 --dlf plain
python sim/peer.py --pipe --ack-window maximum --gen 2 --lanes 4 --width 8 --root-port
python sim/peer.py --pipe --ack-window maximum --gen 3 --lanes 2 --width 16 --root-port --dlf plain
python sim/peer.py --pipe --ack-window maximum --gen 3 --lanes 2 --width 8 --reverse --pclk-khz 0 0 2000000 0 --dlf skip
python sim/peer.py --pipe --ack-window maximum --gen 4 --lanes 8 --width 16
python sim/peer.py --pipe --ack-window maximum --gen 5 --lanes 16 --width 32 --reverse
```

### 在长完成包中途确认上一包

`--timing overlap` 让受测端和对端协商流控缩放，将最大有效载荷设为 4 KiB。独立对端先写满一页，再分别发出 4 字节读和 4 KiB 读。它先扣住短完成包的确认，直到从 PIPE 收到长完成包的开头或约一半时才发回 ACK。用线上首尾符号确认 ACK 确实落在长包内。随后重复一次旧确认，继续通告流控额度，等受测端重发长完成包。

对端核对原包的 Fmt/Type、请求者与完成者 ID、Tag、TC、状态、Byte Count、Lower Address、整页数据和 LCRC。重发必须使用相同序号和相同报文。下表每格为两次测量，单位为符号时间。普通模式允许区间为 24,000 至 31,000。Gen3 以上的实测包含同步头补偿。

| 受测端 | 上一包 ACK 比长包结束早 | 长包结束到重发 STP |
| --- | ---: | ---: |
| RP Gen1 ×1 | 3,977 / 2,058 | 27,001 / 27,001 |
| RP Gen2 ×4 | 992 / 515 | 27,004 / 27,004 |
| RP Gen3 ×8 | 503 / 262 | 27,426 / 27,422 |
| EP Gen4 ×2 | 2,015 / 1,046 | 27,427 / 27,427 |
| EP Gen5 ×16，逐代均衡、双向预编码 | 250 / 133 | 27,427 / 27,423 |

在上面的计时用例基础上，脚本还在页内四处写入两个跨 DW 的字节，再用 TC3、TC7 读取。每笔小写实际消耗一份 Posted 数据额度。初始实际额度为 2,048，发送方看到的通告字段为 512，倍率为 4。大包归还后实际额度为 2,304。前 3 笔小写只推进包头额度，第 4 笔使对端看到的数据额度增加到 2,308。整页回读同时核对修改位置和周围字节。增加小写后的三组测量如下。

| 受测端 | 上一包 ACK 比长包结束早 | 长包结束到重发 STP |
| --- | ---: | ---: |
| EP Gen1 ×1 | 3,977 / 2,058 | 27,001 / 27,001 |
| RP Gen5 ×2，反相 | 2,015 / 1,046 | 27,427 / 27,427 |
| EP Gen5 ×16，直升、反接、反相、动态预设、发送预编码 | 250 / 129 | 27,427 / 27,427 |

```sh
python sim/peer.py --pipe --gen 1 --lanes 1 --timing overlap
python sim/peer.py --pipe --gen 5 --root-port --lanes 2 --invert --timing overlap
python sim/peer.py --pipe --gen 5 --lanes 16 --direct full --reverse --dynamic --invert --precode tx --timing overlap
```

### 写入受阻时返回读结果

`--posted-order` 用独立的 PIPE 主机给 EP 写入 4 B，同时让 EP 应用暂停接收这笔写。随后 EP 发出 DMA 读，主机返回带数据的完成包。主机核对这个完成包已获 ACK，EP 内部的请求已结束，应用仍未取走写入或读结果，写入占用的 Posted 额度也仍未归还。

恢复接收后，先交付一次写入，再交付对应的 DMA 读结果。主机另外以 10 位 Tag `1ABh` 读回刚写入的地址，检查请求者、完成者、Tag、字节数、低地址和数据，并通过配置读确认 Device Status 的在途位已清零。这里使用 TC0 和默认排序属性，依据为 Base 5.0 §2.4.1、§3.4.2 和表 7-21。

| EP 连接 | 每条通道 PIPE 位宽 | 对端设置 | 写包结束至收到归还额度的 UpdateFC-P |
| --- | --- | --- | --- |
| Gen1 ×4 | 16 | 反接，跳过特性交换 | 252 ns |
| Gen2 ×1 | 32 | 反相 | 260 ns |
| Gen3 ×2 | 8 | 反接、反相 | 81 ns |
| Gen4 ×8 | 16 | 反接、反相，普通流控 | 31 ns |
| Gen5 ×16 | 32 | 反接，双向预编码 | 17 ns |

以上为 v0.257.0 控制器和本用例的 PIPE 仿真结果，按符号时间换算，取整到 ns。区间包括等待确认、DMA 读往返、应用暂停和控制包接收。五组都只交付一次写入，Posted 报头与数据的累计上限分别从 8 和 256 增至 9 和 257。

```sh
python sim/peer.py --pipe --gen 1 --lanes 4 --width 16 --reverse --dlf skip --posted-order
python sim/peer.py --pipe --gen 2 --lanes 1 --width 32 --invert --posted-order
python sim/peer.py --pipe --gen 3 --lanes 2 --width 8 --reverse --invert --posted-order
python sim/peer.py --pipe --gen 4 --lanes 8 --width 16 --reverse --invert --dlf plain --posted-order
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --reverse --precode both --posted-order
```

### 返回槽满后重新接收整页读

`--reads refill` 把最大载荷和最大读请求设成 4096 B，使用 8 个 Tag 和 64 个返回槽。独立 PIPE 对端先用一份带摘要的完成包返回整页。发送前检查 Length 和 Byte Count 的线上编码都为零，应用端应分别读到 1024 DW 和 4096 B。

1. 应用暂停取数。对端再按读完成边界（RCB）发回 63 份数据，至此占满 64 个返回槽。
2. 应用提出新的整页读并开始取数。台架逐个 PCLK 统计实际交付，达到下表所列数量立即暂停。请求获准时再核对累计数。这样即使相邻两个 PIPE 有效拍之间隔了多个时钟，也能验证所需槽数。
3. 对端用两份带摘要的完成包返回新页。首段设置毒化标志，复用原来存放整页的槽。对 RP 还模拟 PCI-X 桥的首段 BCM，将线上字节计数设为 128 B。应用仍应得到 4096 B 的剩余总数。
4. 逐份核对 66 份结果的应用编号、完整数据、有效长度、剩余字节、低地址、状态、末段与毒化标志。检查高位没有残留旧数据或摘要，并检查流控额度和确认。

| RCB | 新读获准时已取走 | 首段 | 末段 |
| --- | ---: | ---: | ---: |
| 64 B | 64 份 | 64 B | 4032 B |
| 128 B | 32 份 | 128 B | 3968 B |

以下十组均使用 v0.379.0 的 RTL，共检查 660 份结果。Gen2 RP 启用四条物理通道，只连接其中两条。Gen5 两个端口均使用 ×16，EP 反接并启用双向预编码，RP 接收端启用预编码，对端只在最后 8 组训练序列通告旁路。

| 速率 | EP 通道、每通道位宽、RCB | RP 通道、每通道位宽、RCB |
| --- | --- | --- |
| Gen1 | ×1、32 位、64 B | ×8、16 位、128 B |
| Gen2 | ×4、32 位、128 B | ×2、32 位、128 B |
| Gen3 | ×4、32 位、64 B | ×8、16 位、128 B |
| Gen4 | ×2、8 位、64 B | ×8、8 位、128 B |
| Gen5 | ×16、32 位、128 B | ×16、32 位、128 B |

```powershell
python sim/peer.py --pipe --reads refill --gen 1 --lanes 1 --width 32 --pclk-khz 250000 0 0 0 --invert
python sim/peer.py --pipe --reads refill --gen 1 --lanes 8 --width 16 --root-port --pclk-khz 250000 500000 0 0 --poll-variation --dlf plain
python sim/peer.py --pipe --reads refill --gen 2 --lanes 4 --width 32 --reverse --rcb-128 --delay-idle --invert
python sim/peer.py --pipe --reads refill --gen 2 --lanes 2 --width 32 --root-port --port-lanes 4 --invert --delay-idle
python sim/peer.py --pipe --reads refill --gen 3 --lanes 4 --width 32 --poll-variation --delay-idle --invert --dlf plain
python sim/peer.py --pipe --reads refill --gen 3 --lanes 8 --width 16 --root-port --all-rates --invert --idle-guard
python sim/peer.py --pipe --reads refill --gen 4 --lanes 2 --width 8 --reverse --dynamic --eq-extend --invert
python sim/peer.py --pipe --reads refill --gen 4 --lanes 8 --width 8 --root-port --eq-extend --dlf skip
python sim/peer.py --pipe --reads refill --gen 5 --lanes 16 --width 32 --precode both --reverse --dynamic --direct --rcb-128 --invert
python sim/peer.py --pipe --reads refill --gen 5 --lanes 16 --width 32 --root-port --dynamic --all-rates --direct edge --precode rx --dlf skip
```

### 整页读的预留空间与分段交付

`--reads split` 使用 8 个 Tag 和 64 个返回槽。独立对端把 MRRS 设为 4096 B，MPS 设为 512 B。控制器发出页对齐的 1024 DW 读，首、尾字节使能分别为 8h、1h，有效字节共 4090 个。按 64 B 的读完成边界（RCB）预留一整页，或按 128 B 的边界预留两整页，都会用完 64 个槽。此时还有空闲 Tag。再申请 1 DW，应连续 8 拍保持等待。

随后应用暂停接收结果，申请偏移 207Ch 的 131 DW 读。对端按 1、2、4、1 倍 RCB 循环分片。双页时轮流发送两页的片段，保留第二页的最后一片，直到看到控制器复用第一页的 Tag 0 发出新请求。新请求有 518 个有效字节，其四个完成包的载荷如下。

| RCB | 第一片 | 第二片 | 第三片 | 第四片 |
| --- | ---: | ---: | ---: | ---: |
| 64 B | 68 B | 64 B | 384 B | 8 B |
| 128 B | 132 B | 128 B | 256 B | 8 B |

各组均在 36 个完成包送入后才让应用取数。逐份检查请求标识、原始 DW 数据、长度、Byte Count、Lower Address、完成状态和末片标记，再核对两类流控额度。首尾未使能字节也随原始 DW 到达接口，应用依据原请求的字节使能取用数据。

| 速率 | EP 通道、每通道位宽、RCB | RP 通道、每通道位宽、RCB |
| --- | --- | --- |
| Gen1 | ×1、8 位、64 B | ×4、16 位、128 B |
| Gen2 | ×1、8 位、64 B | ×2、32 位、128 B |
| Gen3 | ×2、32 位、128 B | ×4、16 位、128 B |
| Gen4 | ×8、16 位、128 B | ×8、8 位、128 B |
| Gen5 | ×16、32 位、64 B | ×16、32 位、128 B |

本轮十组均通过。Gen2 EP、Gen4 EP 和 Gen5 RP 使用调整过 SKP 识别和队列写入的接收器开发版，其余七组使用 v0.374.0 的 RTL。如使用 `--model`，请用当前 [tb_peer](../sim/tb_peer.sv) 重新编译。单独指定 `--reads` 仍运行下节的 32 Tag 场景。

```powershell
python sim/peer.py --pipe --reads split --gen 1 --lanes 1 --width 8 --pclk-khz 500000 500000 0 0 --invert --dlf plain
python sim/peer.py --pipe --reads split --root-port --gen 1 --lanes 4 --width 16 --pclk-khz 500000 500000 0 0 --invert --dlf skip
python sim/peer.py --pipe --reads split --gen 2 --lanes 1 --width 8 --pclk-khz 500000 500000 0 0 --invert --poll-variation
python sim/peer.py --pipe --reads split --root-port --gen 2 --lanes 2 --width 32 --idle-guard --delay-idle
python sim/peer.py --pipe --reads split --gen 3 --lanes 2 --width 32 --rcb-128 --idle-guard
python sim/peer.py --pipe --reads split --root-port --gen 3 --lanes 4 --width 16 --dynamic --reject --invert
python sim/peer.py --pipe --reads split --gen 4 --lanes 8 --width 16 --reverse --dynamic --invert --eq-extend --rcb-128
python sim/peer.py --pipe --reads split --root-port --gen 4 --lanes 8 --width 8 --eq-extend --all-rates --invert
python sim/peer.py --pipe --reads split --gen 5 --lanes 16 --width 32 --reverse --dynamic --precode both --direct --invert
python sim/peer.py --pipe --reads split --gen 5 --lanes 16 --width 32 --root-port --dynamic --eq-extend --invert --all-rates
```

### 32 笔在途读和返回背压

`--reads` 将请求端设为 32 个 Tag。先收齐 32 个内存读，确认所有普通 Tag 各使用一次。RP 各请求读取 256 B，按 128 B 分片，EP 缺省各读取 128 B，按 64 B 分片。加上 `--rcb-128` 时，独立主机通过配置写设置端点 Link Control 位 3 并读回确认。此时 EP 各读取 256 B，按 128 B 分片。对端先按请求倒序返回各笔前一半，再按照另一种排列返回后一半。应用端暂缓取数，使 64 份结果占满队列。第 33 笔请求始终保持有效，检查空间不足时仍然等待。

v0.112.0 追加两份带有效 Tag 的迟到完成包。第一份在首段到达前只改变字节数，第二份在尾段到达前只改变低地址。两份都应得到链路层确认，并由事务层丢弃。Gen5 ×4 EP 以 64 B 和 128 B 分段各执行一次。Gen3 ×2 RP 使用 128 B 分段。三组均收齐 66 份正确结果，在取走第二份时复用 Tag 0。

```sh
python sim/peer.py --pipe --gen 5 --lanes 4 --dynamic --reverse --reads --direct --precode rx
python sim/peer.py --pipe --gen 3 --lanes 2 --root-port --reads --invert
```

应用恢复取数后，对端完成第 33 笔请求。每份结果都核对应用编号、状态、载荷长度、剩余字节数、低地址、末包标记和完整载荷。Gen2 ×2 RP、Gen3 ×4 RP 和反接的 Gen5 ×8 EP 都在第二份结果交付时接纳了新读，复用 Tag 0。每次仿真共核对 66 份结果。另在 Gen1 ×1 RP、Gen4 ×4 EP、Gen5 ×2 EP 和 Gen5 ×16 RP 上验证了并发读、满队列等待与重用。依据为 Base 5.0 §2.2.6、§2.2.9、§2.3.1.1 和 §2.3.2。

```sh
python sim/peer.py --pipe --gen 5 --lanes 4 --dynamic --reverse --reads --rcb-128 --precode both --phase1-only
python sim/peer.py --pipe --gen 2 --lanes 2 --root-port --reads
python sim/peer.py --pipe --gen 3 --lanes 4 --root-port --dynamic --invert --reads
python sim/peer.py --pipe --gen 5 --lanes 8 --reverse --direct --reserved --precode rx --reads
python sim/peer.py --pipe --gen 5 --lanes 16 --root-port --direct --precode rx --dynamic --reads
```

从 v0.163.0 起，第二份迟到包设置毒化标记。参考端在第 33 个请求发出后读取 PCI 状态，检查两项奇偶错误，写 1 清除并读回。随后向这笔有效读请求返回毒化的首段和正常的尾段，核对全部 66 份应用应答的 `rsp_poisoned`、内容和顺序。只有第 65 份应答带毒化标记，两个状态位再次置位。Gen1 ×1 RP、Gen3 ×2 EP、Gen5 ×8 EP 和 Gen5 ×16 RP 均通过该检查，分别覆盖跳过特性交换、默认缩放和协商普通额度。

```sh
python sim/peer.py --pipe --gen 3 --lanes 2 --reverse --dynamic --reads
python sim/peer.py --pipe --gen 5 --lanes 8 --invert --reverse --direct full --reads --rcb-128 --precode tx --dlf plain
python sim/peer.py --pipe --gen 5 --lanes 16 --root-port --dynamic --reads --precode both --direct full
```

#### 变更后的定界器和请求端

v0.206.0 的独立对端在以下四条链路上分别占满 32 个 Tag，暂停应用接收直到积压 64 份结果。每组都在取走两份后复用 Tag 0，正确交付 66 份分片并丢弃两份迟到结果。四组还核对了 PCI 状态和各分片的毒化标记。

| 受测端口 | 每通道位宽 | 每份分片 | 训练条件 |
| --- | ---: | ---: | --- |
| EP，Gen2 ×1 | 8 | 64 B | 反相，逐代握手 |
| EP，Gen4 ×4 | 8 | 64 B | 反接，拒绝一次 P7 |
| RP，Gen5 ×8 | 16 | 128 B | 两向预编码，拒绝一次 P7 |
| EP，Gen5 ×16 | 32 | 128 B | 反接并重新编号，动态预设，仅接收预编码 |

另在 Gen3 ×2、32 位 PIPE 的 RP 上验证整页读。对端要求重发两份完成包。并发掩码写在 248 个符号时间得到确认，测试上限是 385。后续读取核对修改过的字节，重发内容仍与原包一致。

```sh
python sim/peer.py --pipe --gen 2 --lanes 1 --width 8 --reads --invert --pclk-khz 500000 1000000 1000000 2000000 --all-rates
python sim/peer.py --pipe --gen 4 --lanes 4 --width 8 --reads --invert --dynamic --reverse --reject --pclk-khz 1000000 1000000 2000000 4000000 --all-rates
python sim/peer.py --pipe --gen 5 --lanes 8 --width 16 --reads --root-port --dynamic --reject --precode both --pclk-khz 500000 500000 1000000 1000000 --all-rates
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --reads --rcb-128 --renumber --reverse --dynamic --invert --direct edge --precode rx --pclk-khz 250000 250000 500000 500000 --all-rates
python sim/peer.py --pipe --gen 3 --lanes 2 --width 32 --page --root-port --dynamic --invert --pclk-khz 250000 250000 500000 500000 --all-rates
```

### 消息路由和中断引脚

`--messages` 让独立对端单独设置消息码、路由、数据格式、TC、毒化位和载荷。每笔消息要求正确的链路 ACK、Posted 包头及数据额度回收，核对 Device Status、写 1 清除和实际通知。另检查应用内存写入计数保持为零。依据为 Base 5.0 §2.2.8、§2.3.1、§5.3.3.3.1 和 §6.1。

- 两种端口都收到表 2-31 中的七个忽略消息、带数据和无数据的 Vendor Defined Type 1 消息，再检查 Type 0、未定义码和错误路由。每条链路独立完成训练与流控初始化。
- 每个 EP 接收 22 条消息。向槽功率限制写入 `0xcdabfe5a`，只有低 10 位 `0x25a` 进入 Device Capabilities 的位 27 至 18。毒化、错误 TC、错误长度、格式或路由均保持原值，正常写零后恢复。另检查 Unlock 和 PM_Active_State_Nak。
- 每个 RP 接收 33 条消息。本地 INTx 被屏蔽时仍能逐个置位、重复和撤销下游 INTA 至 INTD。错误 TC、错误路由和带数据的撤销请求保持四根引脚原值。随后在屏蔽期间送入三个来源的 PM_PME，核对两个记录位置、溢出时的额度、解除屏蔽后的中断以及清除后再次收到第三个来源。

十条链路共处理 275 条待测消息。以下命令给出各自的宽度、代际、接线与预编码设置。

```sh
python sim/peer.py --pipe --messages --gen 1 --lanes 1 --width 32 --invert --dlf plain
python sim/peer.py --pipe --messages --gen 1 --lanes 1 --width 16 --invert --root-port --dlf skip
python sim/peer.py --pipe --messages --gen 2 --lanes 2 --width 16 --reverse --invert --poll-variation
python sim/peer.py --pipe --messages --gen 2 --lanes 2 --width 8 --root-port --invert --dlf plain
python sim/peer.py --pipe --messages --gen 3 --lanes 4 --width 8 --reverse --dynamic --invert --dlf skip
python sim/peer.py --pipe --messages --gen 3 --lanes 4 --width 32 --root-port --dynamic
python sim/peer.py --pipe --messages --gen 4 --lanes 8 --width 32 --invert --dynamic --reject
python sim/peer.py --pipe --messages --gen 4 --lanes 8 --width 16 --root-port --all-rates --invert
python sim/peer.py --pipe --messages --gen 5 --lanes 16 --width 32 --direct full --precode both --reverse --dynamic --invert
python sim/peer.py --pipe --messages --gen 5 --lanes 16 --width 32 --root-port --precode tx --dynamic --invert
```

[消息模块的形式验证](../formal/messages.sv)在首拍复位后同时检查两种角色。参考表按完整消息码和包头首字节列出组合。输入路由、TC、载荷、旧连接标记和接收许可可逐拍变化。检查错误类别、INTx 引脚、PME 来源、槽功率、远端错误、EP 待发级别和发出的 16 字节错误包头。基础检查和时序归纳通过。四个覆盖点包括旧连接的撤销消息、旧 PME、最大功率字段后的畸形请求，以及三种错误同时排队且最高级别在发送时再次出现。包长与链路校验由前级负责。

### 本地上报和下游错误转发

自 v0.200.0 起，`--errors` 先在 Gen1 Configuration 的一组带编号 TS1 上把逻辑通道 0 的 RxStatus 置为 111。测试平台只在预定的错误拍接受这个可纠正错误。完成建链后，检查 Lane Error Status 的物理通道位图和 Device Status 的可纠正错误位，分别写 1 清除再读回。EP 通过配置 TLP 访问，RP 通过本地寄存器口访问。此时错误消息上报尚未开启。

七组用例均读到预期的 00012810h，清除后为 00002810h。Gen3 ×2 反接对应物理引脚 1，Gen5 ×16 反接对应引脚 15，Gen5 ×8 的 RP 使用 ×16 端口的引脚 3 至 10，记录在引脚 3。七组随后合计检查 168 种错误控制组合、51 次消息或系统通知和 36 次 NAK 恢复。

```sh
python sim/peer.py --pipe --gen 1 --lanes 1 --errors
python sim/peer.py --pipe --gen 1 --lanes 2 --root-port --errors --poll-variation
python sim/peer.py --pipe --gen 3 --lanes 2 --width 16 --errors --poll-variation --reverse --invert
python sim/peer.py --pipe --gen 2 --lanes 1 --width 8 --errors --dlf skip
python sim/peer.py --pipe --gen 4 --lanes 4 --width 32 --errors --dynamic --invert
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --errors --dynamic --invert --precode both --poll-variation --reverse
python sim/peer.py --pipe --gen 5 --port-lanes 16 --lanes 8 --first-pin 3 --width 32 --root-port --errors --dynamic --precode tx --poll-variation
```

`--errors` 按 Base 5.0 §6.2.6、图 6-3 和 §6.2.8.1 分开检查端口自己检出的错误和主机从下游收到的错误消息。测试关闭某一类别时开启另外两类，检查门控是否串扰。每轮先清除并读回相关状态，再注入一次事件。

- 在内存写的 LCRC 中翻转一位。检查单次 NAK、序号保持、坏包计数和重传后只写一次。可纠正错误只受对应类别开关控制。
- 另一笔写设置 TD 但缺少摘要，外层 LCRC 正确。链路层应确认，事务层应阻止写入并记录致命错误。SERR 使能也能打开这一类报告。
- 设备端按实际发出的 TLP 核对 ERR_COR 或 ERR_FATAL 的消息码、请求方、路由和完整包头。主机端按系统错误引脚核对 Root Control 对应位。
- 对主机端另从下游送入 ERR_COR、ERR_NONFATAL 和 ERR_FATAL，分别组合桥转发、主端口 SERR、错误类别报告和系统错误开关。检查 Primary Status、Secondary Status、Device Status 及系统错误脉冲。收到的消息保持本地 Device Status 原值。

```sh
python sim/peer.py --pipe --errors --gen 1 --lanes 1
python sim/peer.py --pipe --errors --gen 4 --lanes 8 --root-port --dynamic --invert --dlf plain
python sim/peer.py --pipe --errors --gen 5 --lanes 4 --width 8 --root-port --precode rx --direct full --dynamic --dlf skip
python sim/peer.py --pipe --errors --gen 5 --lanes 16 --reverse --invert --direct full --precode both --dynamic
```

设备端的 Gen1 ×1、Gen2 ×2、Gen5 ×16 各检查 8 种组合，收到 5 份预期消息。主机端的 Gen3 ×2、Gen4 ×8、Gen5 ×4 各检查 64 种组合，观察到 13 次预期系统错误。合计 216 种组合、54 次通知和 36 次 NAK 恢复。所有用例最终核对额度归还。

### 不支持的 TLP 前缀

`--prefix` 读取 Device Capabilities 2，确认支持三位 Fmt，未通告端到端前缀。参考端先写入 `keep`，再发带 Local 和 End-End 两个前缀的写请求，尝试把数据改成 `lost`。同一序号在线上出现三次。

| 线上内容 | 预期链路应答 | 接收端检查 |
| --- | --- | --- |
| 正常撤销 | 无 ACK 或 NAK | 等过确认窗口，无坏包报告 |
| LCRC 错误 | NAK 前一序号 | 记录一次坏包 |
| LCRC 正确，带前缀 | ACK 当前序号 | 事务层报告 Malformed TLP，写入次数仍为 1 |

带前缀的读请求也被拒收，随后用正常请求读回 `keep`。EP 额外检查带前缀的配置写和配置读，BAR0 保持原值。两端各主动发起一次读请求，先收到带前缀的完成包，再收到沿用原 Tag 的正确完成包。前一包到达后请求仍在途，应用最终只收到一次 `good`。各次错误都核对 Device Status 和写 1 清除，最后核对流控额度。

```sh
python sim/peer.py --pipe --prefix --gen 1 --lanes 2 --width 8 --pclk-khz 500000 1000000 0 0 --all-rates --reverse
python sim/peer.py --pipe --prefix --gen 5 --lanes 16 --width 32 --reverse --invert --all-rates --vary-precode
python sim/peer.py --pipe --prefix --gen 5 --lanes 1 --width 8 --root-port --invert --pclk-khz 1000000 1000000 2000000 2000000 --all-rates
```

Gen1 至 Gen4 的 EP 各用反接 ×2、8 位 PIPE，RP 各用 ×4、32 位 PIPE。Gen5 的 EP 用反接 ×4 和 ×16、32 位 PIPE，RP 用 ×2、16 位及 ×1、8 位 PIPE。12 组均通过。EP 结束时对端和控制器的下一个序号为 25 和 19，RP 为 7 和 2。

在一个符号跨多个 PCLK 时，独立对端保持应用请求或中断有效，直到对应的时钟沿实际握手。Gen1 ×2、8 位、500 MHz 还通过主机枚举，完成 76 次配置访问、128 B 的 BAR0 写入读回和一次 MSI。

### 带摘要的请求和完成包

`--digest BYTES` 同步设置最大载荷能力和生效值，覆盖 128、256、512、1024、2048、4096 B。参考端按 Base 5.0 §2.7.1 置位参与计算的可变字段，生成带摘要的写请求。随后在读请求和完成包中翻转一个 ECRC 位，并按实际内容重新计算外层 LCRC。对端未声明 ECRC 检查，仍须完整返回原始数据。短完成之后的输出高位也要为零。

另对内存写、内存读和带数据的完成包各注入两种大小错误。一次有 TD 且缺少摘要，另一次 TD 为零却附加了一个 DW。每次核对链路 ACK、单次致命错误、Device Status 及写 1 清除。检查无额外写入和回复。错误完成包对应的请求保持在途，最后一份长度正确的完成包沿用原 Tag，只交付一次结果。收尾检查链路坏包、NAK 和流控额度。

```sh
python sim/peer.py --pipe --digest 128 --gen 1 --lanes 1
python sim/peer.py --pipe --digest 512 --gen 3 --lanes 2 --width 8 --reverse --phase1-only --dynamic
python sim/peer.py --pipe --digest 4096 --gen 5 --lanes 2 --root-port --direct full --precode both --invert
python sim/peer.py --pipe --digest 4096 --gen 5 --lanes 16 --reverse --invert --direct full --precode both
```

实测设备端 Gen1 ×1、Gen3 ×2、Gen4 ×8、Gen5 ×16，主机端 Gen1 ×1、Gen2 ×4、Gen4 ×4、Gen5 ×2。合计完整写入并读回 16,256 B，48 个长度错误都在事务层检出。Gen1 ×1 主机端以 16 位 PIPE 跳过链路特性交换，Gen4 ×8 设备端使用普通额度，其余六组使用缩放流控。Gen1 ×1 主机端和 Gen5 两种角色均覆盖单包 4 KiB。

### 毒化写入与错误报告

`--poison` 在源端置位 TLP 的 EP 标志，再计算链路校验。参考 Base 5.0 §2.7.2.2、§6.2、§7.5.3.5 及 PCI-SIG [5.0 协议测试介绍中的毒化配置写示例](https://pcisig.com/sites/default/files/files/PCI-SIG%20PCIe%205.0%20Compliance%20Webinar_1.25.23_FINAL.pdf#page=18)。本项目独立构造请求，按已实现的基础错误报告能力检查行为。

```sh
python sim/peer.py --pipe --gen 5 --lanes 1 --direct full --precode both --poison
python sim/peer.py --pipe --gen 5 --lanes 1 --direct full --precode both --poison --root-port
```

- 先向目标地址正常写入 4 B，随后发送指向相同地址的毒化写入。每次检查应用侧写计数，最后从链路读回初始数据。毒化的配置写另外核对 Cache Line Size 保持原值。I/O 写期间暂停应用侧请求接收，检查请求留在控制器内处理。
- 每个请求核对一次本地非致命错误、设备和 PCI 状态的置位与写 1 清除。带毒化标志的非发布请求收到 UR 完成包。校验正确的毒化包仍被链路层确认，整个过程检查没有 NAK 或坏包事件。
- EP 交叉选择内存写或配置写、命令寄存器 SERR# Enable、设备控制寄存器 Non-Fatal Error Reporting Enable，共 8 种。当两个开关中任一个置位时，逐字节核对发往 RC 的 ERR_NONFATAL。完成包与错误消息可以按任意次序返回。
- RP 交叉选择内存写或 I/O 写、上述两个开关和 Root Control 中的非致命系统错误使能，共 16 种。分别检查 Secondary Status 的奇偶错误、主状态的 Signaled System Error 和主机 `system_error` 输出。

Gen1 ×2、Gen3 ×8、Gen5 ×1 在主机端运行，Gen2 ×2、Gen4 ×4、Gen5 ×1、Gen5 ×16 在设备端运行。共核对 80 个毒化请求，覆盖 8、16 和 32 位接口。

### 超过接收槽的毒化包

`--poison-length` 使用 128 B 硬件载荷上限，单槽可容纳 37 DW。独立对端先写入 4 B，再向同地址发送 140 B 的写包。RP 收到的 3 DW 头写包共 38 DW，恰好比槽多一个 DW。EP 使用 4 DW 头。两端都从线路读回最初的 4 B，应用写计数仍为 1。

| 实际收到的内容 | 数据链路动作 | PCIe 与传统 PCI 状态 |
| --- | --- | --- |
| 在途修改 EP 位，使 LCRC 出错 | NAK，随后接受同序号重发的无毒超长包 | 记录 Bad TLP，重发包触发 Fatal，奇偶错误位保持清零 |
| 带毒超长写，含完整摘要或未声明摘要 | ACK | Fatal 和 Detected Parity Error |
| 清状态后再发上一包，序号重复 | 累计 ACK | 状态仍为零 |
| 保留的 Type 或缺少声明的摘要 | ACK | 只报告 Fatal |
| 读请求的带毒超长 CplD | ACK | Fatal 和 Detected Parity Error，打开奇偶响应时另置 Master Data Parity Error |

两次坏完成包都沿用实际读请求的请求者 ID 和 Tag。清除状态后，对端给同一个请求返回 128 B 和 12 B 两个合法完成包，逐段核对应用的 Cookie、数据、剩余字节和最后一段标记。末段交付后挂单清零。

六组 PIPE 配置包括 Gen1 ×1 和 Gen4 ×1 的 8 位 RP、Gen2 ×16 的 32 位 RP、Gen3 ×2 的 16 位 EP、Gen3 ×8 的 32 位 EP 和 Gen5 ×16 的 32 位 EP。其中 Gen3 ×8 在 ×16 端口的物理通道 8 至 15 上反接，Gen5 ×16 打开双向预编码。

```sh
python sim/peer.py --pipe --poison-length --gen 1 --lanes 1 --width 8 --root-port
python sim/peer.py --pipe --poison-length --gen 3 --lanes 8 --width 32 --port-lanes 16 --first-pin 8 --reverse
python sim/peer.py --pipe --poison-length --gen 5 --lanes 16 --width 32 --reverse --precode both --invert --direct full
```

### 初始化期间的 ACK 与 NAK

`--ack-window init` 通过 PIPE 观察本端发出的特性交换、InitFC1-P 和 InitFC2-P。每次等到本端开始相应阶段，参考端暂缓发送推进下一阶段所需的包。特性交换期间检查尚未发出 InitFC1-P，第一轮初始化期间检查尚未发出 InitFC2-P。所有注入结束前 DL_Active 保持为低。使用 `--dlf skip` 时，参考端直接以 InitFC1-P 结束特性交换，只检查两轮初始化。

每个阶段依次发送四份控制包，下表按 Base 5.0 §3.2.1、§3.6.2.2 检查接收结果。发生错误后留出一拍，检查同一控制包是否重复报错。

| 参考端发送 | 控制器输出 |
| --- | --- |
| ACK FFFh | 无错误，未发出数据包 |
| CRC 损坏的 ACK 000h | 仅报 Bad DLLP |
| CRC 正确的 ACK 000h | 一次 Data Link Protocol Error，Fatal 置位 |
| CRC 正确的 NAK 000h | 一次 Data Link Protocol Error，Fatal 置位 |

完成初始化后，EP 返回配置读完成包，RP 发起一笔单 DW 写。检查本端首个 TLP 的序号为 0，并核对 LCRC、内容、接收额度及 Device Control / Status 合并读值 00052810h。整个过程中没有额外的 NAK。链路层内部的接收许可和跨状态收尾另见[初始化期间的确认窗口](data-link.md#初始化期间的确认窗口)。

EP 在 ×4 反接、16 位 PIPE 上验证 Gen1、Gen3 和 Gen5。RP 在 ×8、32 位 PIPE 上验证 Gen2、Gen4 和 Gen5。Gen2 的两轮流控初始化发生在首次 Gen1 建链时，随后再进入 Gen2。EP 还在 Gen5 ×16 反接、双向预编码、动态预设和延长均衡响应的条件下检查三个阶段，双向首包序号均为零。七组均通过。

```powershell
python sim/peer.py --pipe --gen 1 --lanes 4 --reverse --width 16 --pclk-khz 500000 500000 0 0 --ack-window init --poll-variation --dlf plain
python sim/peer.py --pipe --gen 3 --lanes 4 --reverse --width 16 --pclk-khz 500000 500000 0 0 --ack-window init --dlf skip --invert --delay-idle
python sim/peer.py --pipe --gen 5 --lanes 4 --reverse --width 16 --pclk-khz 500000 500000 0 0 --ack-window init --precode off --invert --idle-guard
python sim/peer.py --pipe --gen 2 --lanes 8 --width 32 --root-port --ack-window init --idle-guard --delay-idle
python sim/peer.py --pipe --gen 4 --lanes 8 --width 32 --root-port --ack-window init --dlf skip --invert --delay-idle
python sim/peer.py --pipe --gen 5 --lanes 8 --width 32 --root-port --ack-window init --precode off --direct --dlf plain
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --reverse --dynamic --precode both --invert --eq-extend --ack-window init
```

### 确认窗口与重放范围

`--ack-window` 用四笔 32 B 读取保留四份连续的未确认完成包，记为 A、B、C、D。序号按 4096 回绕。独立对端从 PIPE 上收取每个包，保存原序号和完整包内容。依据为 Base 5.0 §3.5、§3.6.2.2、§4.2.1.2 和 §4.2.2.3.2。

1. 无待确认包时重复上一次有效 ACK，夹入 NOP 和未知类型。测试还故意把保留字段写 1，再按实际内容计算 CRC，检查接收端忽略这些位。
2. 收齐四包后损坏 ACK D 的 CRC，检查一次 Bad DLLP 且无 NAK。随后分别发送越过 D 的 ACK 和早于窗口起点的 NAK，各产生一次 Data Link Protocol Error。
3. 连发八份 DLLP。前四份是上一次有效 ACK、ACK A、保留类型、重复 ACK A。后四份是 ACK B、ACK A、ACK B、NAK B。中途退回 A 产生第三次协议错误。每个符号时间至多发一个 SDP，×16 用 PAD 或 IDL 填完剩余通道。32 位 PIPE 每拍承载四个符号时间，后四份在同一拍到达。
4. 逐字节核对仅有 C、D 重传。重复两次 ACK D，再用新 Tag 读回全部 128 B。下一份完成包必须使用 D 之后的新序号。分别写 1 清除可纠正和致命错误状态，并核对应用侧实际只写一次。

```sh
python sim/peer.py --pipe --gen 1 --lanes 1 --width 8 --root-port --invert --ack-window
python sim/peer.py --pipe --gen 2 --lanes 16 --width 16 --root-port --invert --ack-window
python sim/peer.py --pipe --gen 3 --lanes 4 --width 32 --root-port --dynamic --ack-window --dlf skip
python sim/peer.py --pipe --gen 4 --lanes 8 --width 32 --reverse --invert --dynamic --reject --ack-window --dlf plain
python sim/peer.py --pipe --gen 5 --lanes 2 --width 8 --invert --reverse --precode rx --direct full --ack-window
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --root-port --direct full --invert --dynamic --precode both --ack-window
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --reverse --direct full --dlf plain --dynamic --precode tx --ack-window
```

实测 RP 的 Gen1 ×1、Gen2 ×16、Gen3 ×4、Gen5 ×16 和 EP 的 Gen1 ×16、Gen2 ×2、Gen4 ×8、Gen5 ×2、Gen5 ×16。九组一共捕获 9 次 Bad DLLP、27 次链路协议错误、18 份重放完成包和 9 份新读结果。

### 重复序号与缺包的判定

`--sequence` 依据 Base 5.0 §3.6.3.1 在 PIPE 上发送有正确 LCRC 的错序包、合法作废包和损坏的包。参考端在每个检查点用“期望值减收到值”对 4096 取余。取余结果为 2048 时仍按重复包确认，2049 时按缺包请求重传。两者的 ACK 或 NAK 都要携带上一个已经接收的序号。与[接收序号的形式模型](data-link.md#接收序号的形式验证)相减的方向相反，半圈的归类一致。

同一缺口内再发错序包，检查没有多余的 NAK。插入重复包后仍应收到累计 ACK。作废包保持序号，损坏其 LCRC 则单独记录坏包。送达缺失的正确包后建立第二个缺口，再损坏一个普通包。最后连发两笔写入并重发最后的序号。每个被丢弃的包都要保持写入计数和接收额度，最后从链路读回连续的 12 B。

```sh
python sim/peer.py --pipe --sequence --gen 1 --lanes 1 --root-port
python sim/peer.py --pipe --sequence --gen 5 --lanes 2 --width 8 --reverse --precode both --dynamic
python sim/peer.py --pipe --sequence --gen 5 --lanes 16 --root-port --direct full
```

验证了 Gen1 ×1 RP、Gen2 ×4 EP、Gen3 ×8 EP、Gen4 ×1 RP、Gen5 ×2 EP 和 Gen5 ×16 RP。每组观察到两次 NAK、四次坏包报告和三笔实际写入。RP 从序号 0 开始时，首个缺口的 NAK 序号为 4095。

### 序号和流控额度同时回绕

`--wrap` 在两个方向同时写入，参考端和控制器的最大载荷均为 128 B。参考端按 Base 5.0 §2.6 表 2-44 给出八份 Posted 包头额度和八份数据额度。控制器接收方向初始提供八个包头和 64 份数据额度。用每笔 1 DW 的写入，让 8 位头部额度、12 位数据额度、12 位包序号分别越过零。初始通告的零表示无限额度，后续 UpdateFC 的零按回绕计数处理。参考端只向前累计，检查每次归还都在已实际接收的包数以内。

在序号 4094、4095、0、1 这一批中，参考端破坏发给控制器的 4095。控制器只接纳 4094，发出一次 NAK 4094。参考端向另一个方向也发 NAK 4094，逐包核对双向重发的顺序和内容。再次注入合法旧包 4095 后，控制器重复 ACK 1，应用侧写入次数保持不变。随后参考端只归还原包的额度，要求控制器在下一次归还前用完全部八份额度，检查重发有无重复扣账。最后用 32 笔 128 B 读核对整页和完成包字段。

| 受测端 | 每向新写入数 | 最后累计归还上限 PH / PD | 下一发送和接收序号 |
| --- | ---: | ---: | ---: |
| Gen2 ×1 RP，极性反转 | 4,106 | 4,114 / 4,170 | 42 |
| Gen5 ×4 EP，反接，双向预编码 | 4,103 | 4,111 / 4,167 | 42 |

设备端在写入前有三次配置访问和三份相应的完成包。根端口在本地通过寄存器设置窗口。表中累计值包含初始额度。

```sh
python sim/peer.py --pipe --gen 2 --lanes 1 --root-port --invert --wrap
python sim/peer.py --pipe --gen 5 --lanes 4 --direct full --reverse --dynamic --precode both --wrap
```

### 连续写入时的累计确认

`--traffic` 在 PIPE 两端同时发起 96 笔单 DW 写入。参考端检查控制器发出的请求者 ID、地址、长度、字节使能和数据，每收到至少 4 笔就发送累计 ACK，收尾时确认剩下的包。反向流量按控制器通告的额度发送，待额度归还后再用三笔 128 B 读请求核对写入结果。

确认时限从**最早尚未确认**的包的最后一个符号算到累计 ACK 的首个符号。按 Base 5.0 §3.6.3.1 表 3-7 至 3-9 选用当前速率、宽度和 128 B MPS 的上限。排除到期时已开始传输的 TLP 或 DLLP 占用的其余时间。重复确认已覆盖的序号，后续包仍按原来的起点计时。

```sh
python sim/peer.py --pipe --gen 2 --lanes 4 --reverse --invert --traffic
python sim/peer.py --pipe --gen 3 --lanes 2 --root-port --traffic
python sim/peer.py --pipe --gen 5 --lanes 16 --reverse --dynamic --traffic --precode both
```

| v0.70.0 受测端 | 累计 ACK | UpdateFC-P | 最长 ACK 等待 / 上限，单位为符号时间 |
| --- | ---: | ---: | ---: |
| EP Gen2 ×4 | 48 | 68 | 28 / 124 |
| RP Gen3 ×2 | 59 | 76 | 37 / 224 |
| EP Gen5 ×16 | 30 | 55 | 28 / 144 |

v0.72.0 起，参考端在每拍内记录上一帧的结束位置。后继帧从非零通道开始时，须紧贴上一帧。经过逻辑空闲后，首字节应回到通道 0。Gen1 ×4 RP 和反接的 Gen5 ×4 EP 分别观察到 51 和 57 次同拍衔接，最长 ACK 等待为 35 / 73 和 50 / 169 个符号时间。

```sh
python sim/peer.py --pipe --gen 1 --lanes 4 --root-port --traffic
python sim/peer.py --pipe --gen 5 --lanes 4 --reverse --dynamic --invert --traffic --precode rx
python sim/peer.py --pipe --gen 2 --lanes 16 --reverse --invert --traffic
```

Gen2 ×16 的 EP 在反接并反相的情况下完成每向 96 笔连续写入与读回，观察到 23 个累计 ACK 和 33 个 UpdateFC-P，最长 ACK 等待为 36 个符号时间，表列上限为 99。

在 EP 上，`--traffic` 还会耗尽 Posted 包头与数据额度，排入 DMA 写，8 拍后再提交 MSI。参考主机送入一份 CRC 错误的 ACK，随后每次只归还一个包头。首份包头必须用于 ERR_COR，两路应用的接受计数仍为零。消息没有数据，归还消息的包头时无需再增加数据额度。之后交替收到 16 笔 32 位地址 DMA 写和 16 笔 64 位地址 MSI 写。逐笔核对请求者、格式、地址、数据和应用侧握手数，最后读回可纠正错误状态。

| 加入消息竞争的 EP 用例 | 每通道位宽 | 累计 ACK | UpdateFC-P | 双向连续写期间最长 ACK 等待 / 上限，单位为符号时间 |
| --- | ---: | ---: | ---: | ---: |
| Gen1 ×1 | 32 | 79 | 71 | 45 / 237 |
| Gen2 ×2 | 16 | 60 | 61 | 35 / 179 |
| Gen3 ×4 | 8 | 60 | 60 | 41 / 169 |
| Gen4 ×8 | 32 | 43 | 54 | 48 / 163 |
| Gen5 ×16 | 32 | 21 | 39 | 48 / 144 |
| Gen5 ×8 | 16 | 70 | 71 | 42 / 163 |

```sh
python sim/peer.py --pipe --traffic --gen 1 --lanes 1 --width 32 --invert --dlf skip
python sim/peer.py --pipe --traffic --gen 2 --lanes 2 --width 16 --reverse --poll-variation
python sim/peer.py --pipe --traffic --gen 3 --lanes 4 --width 8 --dynamic --invert --reverse --dlf plain
python sim/peer.py --pipe --traffic --gen 4 --lanes 8 --width 32 --reverse --invert --reject --dynamic
python sim/peer.py --pipe --traffic --gen 5 --lanes 16 --width 32 --direct full --precode both --reverse --dynamic --invert
python sim/peer.py --pipe --traffic --gen 5 --lanes 8 --width 16 --direct full --precode both --dynamic --reverse --invert
```

### 在完成包传输中重发整页读的开头

`--page` 将 MPS 设为 512 B。参考端先写入 8 个不同的 512 B 分组，再用 10 位 Tag 读取整页。首份完成包已收到、后一份仍在发送时，参考端改写页内偏移 133、134 的两个字节，并发送 NAK 要求重发首份完成包。检查原先已经开始的包正常收尾，重放从原序号开始，头、数据、序号及 LCRC 和原包一致。

第二次从偏移 125 开始读 3970 B，使用另一个 10 位 Tag。检查请求者和完成者 ID、Tag、状态、Byte Count、Lower Address、分片边界和有效字节。预期首份载荷 388 B，之后七份各 512 B。首尾各有一个未使能的字节。从 v0.90.0 起，在应用接收首个读分段前暂停该接口，然后用同一 TC 发起一笔写，替换页内偏移 136 至 139 的 4 个字节。等写入生效、信用归还且读请求仍然有效时，放行原先的读。检查首段同时包含本次 4 个新字节和之前改写的 2 个字节。依据为 Base 5.0 §2.2.6.2、§2.2.9、§2.3.1.1、§2.4 和 §3.6.2–3。

分开握手后的独立对端测试覆盖 Gen1 ×1 EP、直升 Gen5 ×2 RP、逐代升速 Gen5 ×8 EP。三组都在暂停读服务期间观察到写入并读回更新后的数据。

从 v0.84.0 起，整页测试使用 TC0 至 TC7 各写 512 B，用 TC7 读取整页，用 TC3 读取非对齐区间，随后用八种 TC 分别读取各自区域的前 32 B。每次读回均核对数据、TC 和 Tag。下表中 RP Gen1 ×1、EP Gen3 ×4、RP Gen5 ×2 和逐代均衡的 EP Gen5 ×16 已执行该流程。

| 受测端 | 重发完成包数 | 写入 ACK 等待 / 表列上限，符号时间 |
| --- | ---: | ---: |
| EP Gen1 ×1 | 2 | 492 / 559 |
| RP Gen1 ×1 | 2 | 492 / 559 |
| RP Gen2 ×8，反相 | 2 | 65 / 137 |
| EP Gen3 ×2，反接、反相、保留预设 | 2 | 246 / 385 |
| EP Gen3 ×4，反接、反相、动态预设 | 2 | 121 / 250 |
| RP Gen4 ×1，动态预设 | 2 | 500 / 655 |
| RP Gen5 ×2，直升、仅发送预编码 | 2 | 244 / 385 |
| RP Gen5 ×8，反相、动态预设、双向预编码 | 2 | 65 / 182 |
| EP Gen5 ×16，反接、直升、动态预设、仅发送预编码 | 2 | 66 / 182 |
| EP Gen5 ×16，反接、反相、逐代均衡、保留预设、双向预编码 | 2 | 66 / 182 |

```sh
python sim/peer.py --pipe --gen 1 --lanes 1 --page
python sim/peer.py --pipe --gen 2 --lanes 8 --root-port --invert --page
python sim/peer.py --pipe --gen 3 --lanes 2 --reverse --reserved --invert --page
python sim/peer.py --pipe --gen 4 --lanes 1 --root-port --dynamic --page
python sim/peer.py --pipe --gen 5 --lanes 8 --root-port --dynamic --invert --precode both --page
python sim/peer.py --pipe --gen 5 --lanes 16 --reverse --direct --precode tx --dynamic --page
python sim/peer.py --pipe --gen 1 --lanes 1 --root-port --page
python sim/peer.py --pipe --gen 3 --lanes 4 --reverse --dynamic --invert --page
python sim/peer.py --pipe --gen 5 --lanes 2 --root-port --direct --precode tx --page
python sim/peer.py --pipe --gen 5 --lanes 16 --reverse --dynamic --reserved --invert --precode both --page
```

### 逐通道核对接收端裕量命令

`--margin` 适用于 Gen4 和 Gen5。受测端是 EP 时，通过 Configuration TLP 读写配置空间。受测端是 RP 时，直接访问主机侧寄存器，并由参考端提供中继器回报。依次检查能力报告、误码门限、左右时间步进、上下电压步进、恢复默认位置和清除误码。多通道测试将不同方向分给各条通道并行执行。测试关注命令和寄存器，测量驻留时间采用仿真缩短值。

每次换命令前，先确认全部通道完整发出一次预期的 Control SKP，再写入 No Command 并确认。EP 的上行内容始终应为 No Command。RP 的下行内容应与各条通道的控制寄存器一致。参考端按 Base 5.0 §4.2.7.2 的多项式作长除法，独立计算五位 Margin CRC，再核对奇偶位和逐通道原始字节。

两次注错分开进行。第一次翻转两个 CRC 位，保持偶校验成立。第二次仅翻转 Margin Parity。两次都要求旧状态保持，Lane Error Status 只置位实际出错的物理通道，写 1 清除。随后发送正确回报，确认 RP 接收，EP 仍从本地寄存器取得命令。反接的 Gen4 ×4 EP 在逻辑通道 0 注入故障，读到物理通道 3 的错误位，共处理 146 对配置请求和完成包。Gen5 直升的 ×1、×16 RP 分别在物理通道 0、15 区分了两次错误和后续有效回报。

```sh
python sim/peer.py --pipe --gen 4 --lanes 4 --reverse --margin --dynamic --invert
python sim/peer.py --pipe --gen 5 --root-port --direct --margin --precode tx
python sim/peer.py --pipe --gen 5 --lanes 16 --root-port --direct --margin --dynamic --precode both --invert
```

### 连续清错和停止的独立核对

`--margin-chain` 驱动 Gen4 或 Gen5 的 RP。参考端在 Gen1 训练时声明一个 Retimer，先核对 Link Status 2，再读写第一条已连接物理通道的控制寄存器。参考端解析每条通道发来的 Control SKP，随后在上行 Control SKP 中给出广播回报。每次切换都先发 No Command 并读回。

[PHY 消息模型](../sim/pipe_sideband.sv)独立检查 7 次提交。每次都及时返回 Write Ack，只延迟指定的计数或停止回报。下表把地址 001h 和 000h 合在一起列出，高字节是偏移量，独立清错只写低字节。

| 操作 | 寄存器值 | 额外等待 |
| --- | --- | --- |
| 开始时间测量 | 820Fh | 0 |
| 广播清错、本地清错、再次广播清错 | 8207h，三次 | 35、10、35 μs |
| 停止 | 0000h | 28 μs |
| 空闲时广播清错和本地清错 | 0004h，两次 | 40、0 μs |

软件每隔 14 μs 检查一次。两次写入本地命令 `5511h` 后，第一次读到状态 `9C38h`，第二次读到 `5511h`。测量中的本地写只需 10 μs 就能得到自身回报，因此第一次读回能分辨它是否等过上一笔广播。在 Gen5 ×1、32 位 PIPE、反相接收下，v0.324.0 的 RTL 在第 14 μs 已返回 `55115511h`。换用 v0.325.0 后，首次读回 `9C385511h`，到第 28 μs 读回成功。两次检查都核对命令低半字。

下列场景均使用 v0.325.0 的控制器。部分接线时，目标为物理通道 2，其他通道不得提交测量写。复用 `--model` 时，请用含本版 `pipe_sideband.sv` 的模型，避免缺少延迟和顺序检查。

```sh
python sim/peer.py --pipe --root-port --gen 4 --width 8 --lanes 2 --invert --all-rates --margin-chain
python sim/peer.py --pipe --root-port --gen 4 --width 32 --lanes 2 --port-lanes 4 --first-pin 2 --invert --dynamic --margin-chain
python sim/peer.py --pipe --root-port --gen 5 --width 32 --lanes 1 --invert --all-rates --margin-chain
python sim/peer.py --pipe --root-port --gen 5 --width 16 --lanes 8 --dynamic --precode both --margin-chain
```

### EDS 后非法有序集与完整恢复

按 Base 5.0 §4.2.2.3.3–4（第 265–267 页）和 §4.2.6.4，独立对端向完整 EP 连续发送两笔内存写，依次写入 16 B 和 12 B。第二笔写入的 LCRC 之后紧接 EDS，恰好占据数据块最后一个 DW。对端选择没有 PIPE 停拍的边界，随即在所有通道发送此处禁止的 FTS。

```powershell
python sim/peer.py --pipe --gen 3 --lanes 1 --width 8 --all-rates --invert --eds-order
python sim/peer.py --pipe --gen 5 --lanes 2 --width 16 --direct no-eq --eds-order
```

Gen5 ×2、16 位 PIPE、双向预编码下，接收端保留前一块的两笔写。端点报告一次接收错误并离开 L0，全程保持 LinkUp 和 DL_Active，未发出 NAK。对端完成同速恢复，回到 L0 后两类 UpdateFC 在最初 4 个符号时间内开始发送。随后在后续地址写入 4 B，再读回连续的 32 B。逐字节结果为 00h 至 1Fh，应用总共收到三笔写入。

Gen3 ×1、8 位 PIPE 在反相的接收线上也完成了上述收发和同速恢复。Posted 与 Non-Posted 的 UpdateFC 分别在第 9 和第 1 个符号时间开始发送。

反接 Gen5 ×16、32 位 PIPE 下分别验证两种预编码设置。第一种直接升到 Gen5 并开启双向预编码。第二种由对端通告 No Equalization Needed，本端仍执行 Gen5 均衡，重新编号后只在 EP 接收方向开启预编码。两次均保留两笔原始写入，恢复后收到第三笔写入，32 字节读回一致，Posted 和 Non-Posted 的 UpdateFC 分别在第 0、4 个符号时间开始发送。

```powershell
python sim/peer.py --pipe --lanes 16 --gen 5 --width 32 --all-rates --eds-order --reverse --precode both --invert --direct full
python sim/peer.py --pipe --lanes 16 --gen 5 --width 32 --all-rates --eds-order --reverse --precode rx --direct no-eq --renumber
```

### 写入载荷末尾恰好等于 EDS

在 `--eds-order payload` 中，对端按 Base 5.0 §4.2.2.3.3–4 和 §3.6.3.1 发送两笔相邻的内存写入 A、B。含起始标记和 LCRC 的帧长分别为 40 B、60 B。B 的最后四个载荷字节是 `1F 80 90 00`，恰好占据数据块的最后一个 DW。此处仍在 TLP 内，接收端要把这四个字节作为数据交给应用。

连续传输时，下一块的第一个 DW 是 B 的 LCRC。第二轮将同样的两笔写入放到下一个 SKP 发送位置，省去真正的 EDS，在 B 的载荷和 LCRC 之间插入一组 SKP。逻辑通道 0 增加四个 SKP 符号，各通道依次延迟 0、1、2、3 个有效拍，模拟 PIPE 的时钟补偿和通道偏斜。

| 检查位置 | 对端要求 |
| --- | --- |
| 最慢通道收到 SKP 首字之前 | 保留所有较早的数据，尚无接收错误 |
| 各通道送完 SKP，尚未送出 B 的 LCRC | 已报告一次接收错误 |
| 送完原 LCRC 和真正的 EDS，链路以原速率恢复 | 只有 A 写入应用，流控只归还 A 的额度，NAK 携带 A 的序号 |
| 按原序号重放完整的 B | 收到 B 的 ACK，两笔写入各交付一次，数据及额度与连续传输一致 |

在 EP 上用 64 位地址，两帧共读回 52 B。在 RP 上用 32 位地址，共读回 60 B。每轮都核对完成包的两个 ID、Tag、状态、剩余字节数、低地址和载荷。下列命令还包含 Gen3 每两个 PCLK 传输一个有效字的情况，以及 Gen5 ×16 反接、重新编号和双向预编码。

```sh
python sim/peer.py --pipe --gen 3 --lanes 8 --width 32 --all-rates --reverse --invert --pclk-khz 250000 250000 500000 500000 --eds-order payload
python sim/peer.py --pipe --gen 3 --lanes 16 --width 32 --root-port --invert --pclk-khz 250000 250000 500000 0 --dlf plain --eds-order payload
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --reverse --renumber --invert --all-rates --direct full --precode both --eds-order payload --dlf plain
python sim/peer.py --pipe --gen 3 --lanes 8 --width 32 --root-port --invert --all-rates --eds-order payload
python sim/peer.py --pipe --gen 4 --lanes 8 --width 32 --root-port --all-rates --eds-order payload --dlf plain
python sim/peer.py --pipe --gen 5 --lanes 8 --width 32 --root-port --all-rates --eds-order payload --precode tx --invert --dlf skip
```

### SKP 中途损坏后的同速恢复

[独立对端](../sim/peer.py)用 `--eds-order skp` 在两笔写入和 EDS 后发送标准 SKP。保留逻辑通道 0 的首符号，翻转第二个符号的一位。多通道接收时，先到的错误可能与慢通道上尚未交付的包尾重叠。×2 让另一条通道晚四个符号，×4 及以上按通道号循环延迟 0、1、2、3 个有效拍。×1 用来单独检查损坏与恢复。

对端在发送前确认 Lane Error Status 为零。各通道在自己的 SKP 末尾暂停，等所有通道齐备后再一起发送训练序列。此时控制器可能已经发出本次 Recovery 的首个 EIEOS。参考端从注入前重新计数，保留这次已收到的 EIEOS，检查 Gen5 的两个 EIEOS 连续到达。

用同一 Gen5 ×4 反接场景对照，v0.320.0 恢复后写入次数为 0，v0.323.0 两次写入都已交付。链路按原速率返回 L0，保持 LinkUp 和 DL_Active，未发 NAK。读回 Lane Error Status 时只允许实际出错的物理通道置位。在 8 通道 EP 只接 4 至 7 号引脚且反接时，置位的是第 7 位。

用 Gen3 至 Gen5 的 EP 和 RP 分别核对损坏的 SKP。EP 使用 64 位 BAR 地址，RP 通过本地窗口配置接收 32 位请求。恢复后再写 4 B、读回 32 B，并检查总写入次数和流控额度。最后四项还核对完成包类型、成功状态、请求方和完成方 ID，以及原读请求的 Tag `0x16`。其中 RP 另用 FTS、00 和 11 同步头检查同速恢复。

```powershell
python sim/peer.py --pipe --gen 3 --lanes 2 --width 8 --invert --reverse --dynamic --eds-order skp
python sim/peer.py --pipe --gen 3 --lanes 4 --width 8 --invert --all-rates --eds-order skp
python sim/peer.py --pipe --gen 4 --lanes 2 --width 16 --pclk-khz 500000 500000 1000000 1000000 --all-rates --eds-order skp
python sim/peer.py --pipe --gen 4 --lanes 8 --width 16 --reverse --all-rates --eds-order skp
python sim/peer.py --pipe --gen 5 --lanes 1 --width 32 --eds-order skp --precode rx --direct full
python sim/peer.py --pipe --gen 5 --lanes 4 --port-lanes 8 --first-pin 4 --width 32 --reverse --invert --precode both --direct full --eds-order skp
python sim/peer.py --pipe --gen 5 --lanes 16 --width 32 --reverse --invert --all-rates --direct full --precode both --eds-order skp
python sim/peer.py --pipe --gen 3 --lanes 2 --width 8 --root-port --invert --eds-order skp --pclk-khz 500000 1000000 2000000 2000000
python sim/peer.py --pipe --gen 4 --lanes 4 --width 32 --root-port --all-rates --dynamic --eds-order skp
python sim/peer.py --pipe --gen 5 --lanes 8 --width 16 --root-port --invert --precode both --all-rates --eds-order skp
python sim/peer.py --pipe --gen 3 --lanes 2 --width 8 --root-port --invert --eds-order fts --pclk-khz 500000 1000000 2000000 2000000
python sim/peer.py --pipe --gen 5 --lanes 4 --width 32 --reverse --invert --precode rx --direct full --eds-order skp
python sim/peer.py --pipe --gen 4 --lanes 4 --width 32 --root-port --all-rates --dynamic --eds-order 00
python sim/peer.py --pipe --gen 5 --lanes 8 --width 16 --root-port --invert --precode both --all-rates --eds-order 11
```

### 未定义同步头与同速恢复

`--eds-order` 缺省仍发送 FTS。指定 `00` 或 `11` 时，独立对端在两笔写入和 EDS 后，保留该代际正确的 EIEOS 字节，仅把各通道的同步头改为所选值。00 本身全为零，台架为它独立传递块起始标志。通过 `--model` 复用程序时，需用 v0.253.0 或更新的 `tb_peer` 重新编译才能识别这个标志。

四个功能场景都观察到一次接收错误。前两笔写各交付一次，链路进入 Recovery，在原速率回到 L0，期间未发 NAK。对端继续写入 4 B 并读回 32 B，逐字节核对 00h 至 1Fh。模块级的通道偏斜和中断包另见[接收顺序](phy.md#通道错开时收到未定义同步头)。

```powershell
python sim/peer.py --pipe --gen 3 --lanes 1 --width 8 --invert --eds-order 11
python sim/peer.py --pipe --gen 4 --lanes 2 --width 16 --reverse --eds-order 00
python sim/peer.py --pipe --gen 5 --lanes 8 --reverse --precode both --eds-order 00
python sim/peer.py --pipe --gen 5 --lanes 8 --reverse --precode both --eds-order 11
```

### 首次进入 L0 后的静默

按 Base 5.0 §4.2.3、§2.6.1.2，在首次 Gen1 L0 让 EP 等待下游首个 DLLP。独立对端保持逻辑 Idle 和 SKP，暂缓启动流控和升速。逐拍检查 LinkUp 保持、DL_Active 仍低、发送端保持电气活动。只有 EP 超时并先发出 TS1 后，对端才开始响应。检查双方交换 TS2 后回到 Gen1 L0，再继续升速、两轮流控初始化和配置读回。

| 目标速率与宽度 | 每通道位宽 | Gen1 PCLK | 恢复请求 | 升速后配置读回 |
| --- | ---: | ---: | ---: | ---: |
| Gen3 ×1 | 32 位 | 62.5 MHz | 第 15,000 拍 | 2 次 |
| Gen5 ×2，反接与差分对反相 | 16 位 | 250 MHz | 第 60,000 拍 | 3 次 |

两组都在首次 Gen1 L0 的 240 μs 处请求恢复。第二组选择直升 Gen5、只在接收方向应用预编码，并跳过数据链路特性交换。

```sh
python sim/peer.py --pipe --gen 3 --timing initial-silence
python sim/peer.py --pipe --gen 5 --timing initial-silence --width 16 --lanes 2 --all-rates --pclk-khz 250000 0 0 0 --reverse --invert --direct full --precode rx --dlf skip
```

### 静默与同速恢复

`--timing silence` 先写入 128 B，等额度返回，再发送最后一份 UpdateFC-P。此后对端维持正常的 Idle 数据、同步头补偿与 SKP，故意停止所有 DLLP。参考端从最后一个控制包的尾符号计时。控制器发起 Recovery 后，双方按原速率重训，核对 LinkUp、DL_Active、两类额度更新、原地址数据、写入次数、序号和最终余额。

计时器从控制包到达链路层开始计数。表中按 PIPE 符号时间计量，包含接收流水线和对端按四个符号采样造成的差值。参考端要求实际值落在 240 μs 对应符号数至该值加 64 的区间。[流控模块](data-link.md#控制包静默后的自动恢复)另逐拍检查截止点。

| 速率与角色 | 通道数与每路位宽 | 240 μs 对应符号数 | 实测恢复请求 |
| --- | --- | ---: | ---: |
| Gen1 EP | ×1，32 位 | 60,000 | 60,009 |
| Gen1 RP | ×4，32 位 | 60,000 | 60,011 |
| Gen2 EP | ×2，16 位 | 120,000 | 120,005 |
| Gen3 RP | ×1，32 位 | 240,000 | 240,011 |
| Gen3 EP | ×2，32 位 | 240,000 | 240,009 |
| Gen4 RP | ×1，32 位 | 480,000 | 480,011 |
| Gen5 EP | ×2，32 位 | 960,000 | 960,009 |

独立对端在 Gen1 ×4 和 Gen3 ×2 还按收包起止位置测量反方向的控制包。在停止发送 DLLP 的时间内，两种额度的最大更新间隔都为 30 μs。Gen3 ×2 恢复后继续核对双向 SKP，Gen4、Gen5 恢复后核对普通和控制 SKP 交替。

```sh
python sim/peer.py --pipe --timing silence --gen 1 --lanes 4 --root-port --invert --dlf skip
python sim/peer.py --pipe --timing silence --gen 2 --lanes 2 --width 16 --reverse --invert --all-rates
python sim/peer.py --pipe --timing silence --gen 3 --lanes 2 --reverse --dynamic --invert --phase1-only
python sim/peer.py --pipe --timing silence --gen 4 --lanes 1 --root-port --dynamic --dlf plain
python sim/peer.py --pipe --timing silence --gen 5 --lanes 2 --reverse --invert --dynamic --direct full --precode both
```

### 从 L1 返回后的额度更新时间

`--power` 以受测端第一次置位 `in_l0` 的 PIPE 拍为起点。在数据流中找到 UpdateFC-P 和 UpdateFC-NP 的第一个符号，完成 DLLP 长度和 CRC 检查后记录各自第一次出现的时间。两端都使用每通道 32 位的原生时钟。此测量包含块编码每 16 个块的一拍补偿。

| 角色 | 速率与通道 | P / NP 符号时间 | P / NP 纳秒 |
| --- | --- | ---: | ---: |
| EP | Gen1 ×1 | 0 / 8 | 0 / 32 |
| EP | Gen2 ×2 | 0 / 4 | 0 / 8 |
| EP | Gen3 ×4 | 0 / 4 | 0 / 4 |
| EP | Gen4 ×8 | 4 / 8 | 2 / 4 |
| EP | Gen5 ×16 | 0 / 4 | 0 / 1 |
| RP | Gen1 ×2 | 0 / 4 | 0 / 16 |
| RP | Gen3 ×1 | 0 / 8 | 0 / 8 |
| RP | Gen5 ×8 | 0 / 4 | 0 / 1 |

§5.3.2.2 的 1 μs 建议针对 EP 一侧。RP 的三组是同一调度器在另一种角色下的测量。表中 0 表示与 L0 指示同一拍开始。

```sh
python sim/peer.py --pipe --gen 5 --lanes 16 --power --dynamic --invert --precode rx --reverse
python sim/peer.py --pipe --gen 5 --lanes 8 --power --root-port --direct edge --invert --precode tx
```

### D3hot 中立即上报和延后通知

独立对端用 `--d3-reports` 检查 EP 的[错误通知时机](transaction.md#d3hot-期间的错误上报)。先对设备发起的内存读返回数据，暂缓归还唯一的 NP 包头额度。这让链路可以在 D3hot 保持 L0，仍有一个空闲 Posted 槽可发错误消息。

1. 注入两份损坏的 ACK 和两份超出已发范围的 ACK。逐拍核对 Bad DLLP 和链路协议错误各两次，读取 Device Status 时可纠正与致命状态已置位。保留 Posted 槽。
2. 发来一笔内存写，确认应用写入次数仍为零。检查第一份通知为 ERR_NONFATAL，随后补回单份额度。
3. 通过配置写返回 D0。允许完成包和消息交错到达，按序号验收一份 PMCSR 完成包、一次 ERR_COR 和一次 ERR_FATAL。归还额度后连续读写寄存器，再检查状态写 1 清除及无多余消息。

```sh
python sim/peer.py --pipe --d3-reports --gen 1 --lanes 1 --invert
python sim/peer.py --pipe --d3-reports --gen 2 --lanes 4 --width 16 --reverse --invert --dlf plain
python sim/peer.py --pipe --d3-reports --gen 3 --lanes 2 --reverse --dynamic --dlf skip
python sim/peer.py --pipe --d3-reports --gen 4 --lanes 8 --invert --dynamic --reject
python sim/peer.py --pipe --d3-reports --gen 5 --lanes 16 --direct full --reverse --precode both --dynamic
```

已用上面五组链路检查三种特性交换方式。共收到 10 次 Bad DLLP 和 10 次 Data Link Protocol Error，D3hot 内发送 5 条 ERR_NONFATAL，D0 恢复后分别发送 5 条 ERR_COR 和 5 条 ERR_FATAL。五次被拒绝的内存写均未送到应用。

### 有待发请求时主动退出 L1

`--queued-wake` 按 Base 5.0 §5.3.1.4.1、§5.3.2.1–2 检查电源协商期间到达的业务。参考端先看到受测端进入 P1，然后始终保持接收电气空闲输入，不给本地唤醒脉冲。只有看到受测端先恢复发送，参考端才参与训练。两端保持原速率与数据链路连接。

| 受测端 | 如何制造等待 | 进入 L1 后核对的行为 |
| --- | --- | --- |
| Root Port | 配置写将对端切到 D3hot，保留唯一的 NP 包头额度。重复 PM_Request_Ack 后，应用提交 PMCSR 读 | 即使没有 NPH 也主动退出 L1。回到 L0 后仍等待，正确的 UpdateFC 到达后发出这一笔读。应用收到 0000000Bh，主机再把设备切回 D0 |
| Endpoint | 先写入 4 B，扣住唯一的 Posted 包头额度后切到 D3hot。配置仍可读，新的内存写被拒绝。补回额度后接收 ERR_NONFATAL，再于 PM_Enter_L1 期间发来一笔内存读 | 先完成 L1 协商，然后自行唤醒发出保留的 UR 完成包。返回 D0 后换用新 Tag 读原地址，检查写入数据保持、应用只写一次，以及错误状态的写 1 清除 |

```sh
python sim/peer.py --pipe --queued-wake --gen 1 --width 32 --lanes 1 --root-port
python sim/peer.py --pipe --queued-wake --gen 2 --lanes 2 --width 16 --reverse --invert --dlf plain
python sim/peer.py --pipe --queued-wake --gen 3 --lanes 2 --width 16 --dynamic --root-port --invert
python sim/peer.py --pipe --queued-wake --gen 4 --lanes 8 --width 32 --invert --reverse --dynamic
python sim/peer.py --pipe --queued-wake --gen 5 --lanes 16 --width 32 --direct full --root-port --invert --precode rx
python sim/peer.py --pipe --queued-wake --gen 5 --lanes 16 --width 32 --direct full --reverse --precode both
```

十条链路都由被测控制器先恢复发送。Gen1 和 Gen2 在重复电源管理包之间观测到的最长空闲间隔为零个符号时间，Gen3 至 Gen5 最长为六个。回到 L0 后，P、NP 两类 UpdateFC 最迟在第八个符号时间开始。Gen5 ×16 两种角色均在第 0、4 个符号时间发出 P、NP 的首个符号。

| 速率 | EP 链宽和每通道位宽 | RP 链宽和每通道位宽 |
| --- | --- | --- |
| Gen1 | ×1，32 位 | ×1，32 位 |
| Gen2 | ×2，16 位 | ×4，8 位 |
| Gen3 | ×4，32 位 | ×2，16 位 |
| Gen4 | ×8，32 位 | ×8，32 位 |
| Gen5 | ×16，32 位 | ×16，32 位 |

### 低速休眠确认后紧跟坏 SKP

`--bad-skp pm` 先让设备进入 D3hot。主机将 PM_Request_Ack 的 END 对齐到一拍的最后一列，下一有效拍送入完整的 COM 和三个 SKP，仅在逻辑通道 0 报告 `RxStatus=111`。按 Base 5.0 §3.6.3.1、§4.2.6.7、§5.2、表 8-7 和 PIPE 5.1 §8.19，检查错误与空闲的先后次序。

下表使用每通道 32 位的 EP，记录首次故障到恢复训练之间的 PIPE 引脚。每拍核对 PHY 保持 P0、LinkUp 与 DL_Active 持续有效。P0 时发送端也可以暂时进入电气空闲。

| 代际与连接 | PCLK | 每个有效字的时钟数 | 报错拍仍在 L0 | 后续有效 EIOS | TxElecIdle |
| --- | ---: | ---: | --- | ---: | ---: |
| Gen1 ×2 | 62.5 MHz | 1 | 是 | 0 | 0 ns |
| Gen2 ×4 反接 | 125 MHz | 1 | 是 | 0 | 0 ns |
| Gen2 ×2、×8 端口的 4 至 7 脚反接 | 250 MHz | 2 | 是 | 0 | 0 ns |
| Gen1 ×4 反接、×8 端口的 6 至 7 脚反接 | 250 MHz | 4 | 否 | 1 | 40 ns |

最后一行在故障拍已经离开 L0，首个有效 EIOS 仍在其后。对端检查下个有效拍进入空闲，并在重新发送前留出至少 8 ns 建立和 20 ns 空闲。各组都等到 EP 主动发送 TS1，再以原速率恢复。主机等待新的 PM_Enter_L1 序列，完成进入 P1、唤醒和恢复 D0，检查出错的物理通道、可纠正错误状态和流控额度。全程未收到 NAK。

```sh
python sim/peer.py --pipe --gen 1 --lanes 2 --width 32 --bad-skp pm --dlf skip --invert
python sim/peer.py --pipe --gen 2 --lanes 4 --width 32 --reverse --bad-skp pm --dlf scaled --invert
python sim/peer.py --pipe --bad-skp pm --gen 2 --lanes 2 --width 32 --invert --pclk-khz 250000 250000 0 0 --dlf plain
python sim/peer.py --pipe --bad-skp pm --gen 2 --lanes 4 --port-lanes 8 --first-pin 4 --width 32 --reverse --invert --dlf plain --pclk-khz 250000 250000 0 0
python sim/peer.py --pipe --bad-skp pm --gen 1 --lanes 4 --width 32 --reverse --invert --dlf scaled --pclk-khz 250000 0 0 0
python sim/peer.py --pipe --bad-skp pm --gen 1 --lanes 2 --port-lanes 8 --first-pin 6 --width 32 --reverse --invert --dlf scaled --pclk-khz 250000 0 0 0
```

### 休眠确认与接收错误相遇

Base 5.0 §4.2.2.3.3–4、§4.2.6.5 和 §5.2 要求接收端发现定界错误后停止处理该数据流，报告接收错误，并在 L0 发起恢复。若休眠协商因此中断，发起方回到 L0 后重新发送进入请求。

`--eds-order pm` 使用 Gen3 至 Gen5 的 EP，每个有效 PIPE 拍至少接收 16 B。独立对端保留 PM_Request_Ack 的 CRC，只翻转结束标记 EDS 的位 20。对端按本地发送数据块的位置调整接收有效拍，让确认包与错误相隔不同的时间。它会在每个 PCLK 读取接收错误，并在解码本拍的发送数据前记录 EIOS 是否已经起发。检查包括接收错误先于后续 SKP 收齐、链路与数据链路持续有效、无 NAK、由 EP 主动发出恢复序列，以及重协商后仅用一次正确对齐的确认包完成休眠。

在 Gen5 ×4、32 位 PIPE、反接且接收反相的链路上，D3hot 请求引发了下列六次恢复。前四行的距离按每次四个符号时间调整，0 表示确认包和错误在同一拍出现。

| 送到 EP 的最后一段数据 | 恢复前完整发出的 EIOS 组数 |
| --- | ---: |
| 确认包与坏 EDS 同拍 | 0 |
| 确认包提前 4 个符号时间 | 0 |
| 确认包提前 8 个符号时间 | 0 |
| 确认包提前 12 个符号时间 | 1 |
| EP 已发完 EIOS，最后一条通道带着坏 EDS 的末拍晚到 5 ns | 1 |
| EP 已发完 EIOS，对端同时送入 EIOS、损坏的 SKP，并让末通道缺少标记 | 1 |

5 ns 取自 Base 5.0 表 8-10 的 Gen5 接收通道间偏斜上限。数字模型延后最后一条通道的整个末拍及后续 EIOS，在 1 GHz PCLK 下延后五拍。最后两例都从 P0 启动恢复。EP 最终进入 L1，唤醒后读回 D0。接着对端发出 PME_Turn_Off 并接收 PME_TO_Ack，在 L2/L3 Ready 协商中再注入一次同拍错误，重试后进入 P2。

`--power lock` 用于 RP。对端在 EIOSQ 后先撤销 RxValid，下一拍才拉高 RxElecIdle。台架在这个间隔里核对引脚和两级同步器的值。Gen3 以上进入 L2/L3 Ready 时还会遮住逻辑通道 0 以外的 EIOS。RP 应能凭一条通道的 EIOS 完成协商。用例覆盖 L1、唤醒、P2、接收 Beacon 和返回 P0。

```powershell
python sim/peer.py --pipe --eds-order pm --gen 3 --lanes 4 --width 32 --reverse --port-lanes 8 --first-pin 4 --invert
python sim/peer.py --pipe --eds-order pm --gen 5 --lanes 4 --width 32 --reverse --invert --precode tx
python sim/peer.py --pipe --power lock --root-port --gen 4 --lanes 2 --width 32 --all-rates --invert
python sim/peer.py --pipe --power lock --root-port --gen 5 --lanes 4 --width 32 --invert --dynamic
```

### 独立对端发起休眠和唤醒

`--power` 单独执行 PCI-PM 流程。先写 PMCSR 请求 D3hot。受测端为 EP 时，参考端扣住配置写完成包的 ACK 约 2.5 μs，检查 EP 仍保持工作，再用 NAK 要求重发。受测端为 RP 时，参考端在收到三次 PM_Request_Ack 后继续保持逻辑空闲，逐个符号时间检查 RP 是否持续确认，随后才发 EIOS。

Gen1 的 RP 场景故意损坏单组 EIOS 中的一个控制符号。L1 前的第二个 IDL 改为 COM，L2 前的第一个 IDL 改为 SKP。Gen1 ×2 加上 `--invert --poll-variation` 后，两段各观察到 9 个 PM_Request_Ack。Gen1 ×4 的两段各观察到 8 个 PM_Request_Ack，最大空闲均为 2 个符号时间。两种宽度均进入 P1 和 P2，最终收到 Beacon 并恢复 P0。

参考端检查 L1 对应 PIPE P1。唤醒后重新交换 TS1、TS2，核对原速率、D0 写入和配置访问。随后交换 PME_Turn_Off 与 PME_TO_Ack，按路由和消息码逐字节核对消息头，检查进入 L2/L3 Ready 所需的 P2 和停钟许可。至此逐拍监控 LinkUp 和 DL_Active。依据为 Base 5.0 §2.2.8.2、§5.3.2 与 §5.3.3.2.1。

随后检查 Beacon。EP 场景发出本地唤醒请求，看到通道 0 的 TxElecIdle 拉低后撤销请求，额外等 64 拍再响应。RP 场景从接收侧模拟 Beacon。两种角色都检查 P2 的异步唤醒请求、停钟许可撤销和回到 P0 前的发送电气空闲。完整重新枚举场景见[设备端发起唤醒](integration.md#设备端发起唤醒)。

```sh
python sim/peer.py --pipe --gen 1 --power --root-port --lanes 2 --invert
python sim/peer.py --pipe --gen 3 --power --root-port --lanes 4 --dynamic
python sim/peer.py --pipe --gen 5 --power --root-port --dynamic --lanes 16 --direct --precode both
python sim/peer.py --pipe --gen 5 --lanes 4 --reverse --power --dynamic --invert
```

上述三个 RP 场景在重复确认之间的最长逻辑空闲分别为 0、2、3 个符号时间。Gen5 ×4 EP 的两个请求序列分别观察到 6 次 PM_Enter_L1 和 5 次 PM_Enter_L23，最大空闲都是 2 个符号时间。§5.3.2.1 要求 Gen1、Gen2 的间隔至多为 8 个符号时间，Gen3 至 Gen5 至多为 32 个，其他允许穿插的 DLLP 和 SKP 按规则排除。

从 v0.96.0 起，参考端在 L1 期间保留每条通道的奇偶值，并在恢复时逐字节检查 Control SKP，同时监测受测端接收方向的三个奇偶比较结果。下表使用逻辑通道号，位 0 表示 Lane 0。依据为 §4.2.7.2。

| 受测端 | 发送方向的奇校验通道掩码 | 接收方向的奇校验通道掩码 |
| --- | --- | --- |
| Gen4 ×2 RP，动态预设和反相 | 03h | 02h |
| Gen4 ×4 EP，反接、动态和保留预设 | 07h | 0Eh |
| Gen5 ×4 EP，直升、反接与双向预编码 | 0Fh | 0Ah |
| Gen5 ×16 RP，逐代升速、反相、仅发送预编码 | 5561h | DFE8h |

```sh
python sim/peer.py --pipe --gen 5 --lanes 16 --root-port --dynamic --precode tx --vary-precode --invert --power
```

真实电气参数与互操作仍需硬件验收。Gen1 和 Gen2 PIPE 采用 8b/10b 编解码之后的符号，带通道间时差的场景见[双端 PIPE 说明](integration.md)。
