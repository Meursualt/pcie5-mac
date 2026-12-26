# 用独立参考端验证链路层和事务层

[Python 端](../sim/peer.py)使用 [cocotbext-pcie 0.2.16](https://pypi.org/project/cocotbext-pcie/0.2.16/) 的 TLP、DLLP 对象和 DLLP CRC。Python 根据 Base 5.0 §3.6、§4.2.1.2 和 §4.2.2.3 另外构造链路序号、LCRC 和定界符。独立端与 [SystemVerilog 测试环境](../sim/tb_peer.sv) 每个周期交换一个 32 位数据字以及控制字符标志。可综合文件清单保持独立。

## 运行

在项目根目录使用 Python 3.10 或更高版本。Icarus 的编译器与 vvp 运行时需在 PATH 内，Windows 上还需要 PowerShell 7。可在独立的 Python 环境中安装仿真依赖。

```sh
python -m pip install cocotbext-pcie==0.2.16
python sim/peer.py --gen 5
```

`--gen` 可以选择 1 至 5。Gen1 和 Gen2 交换数据字节和 K 标志，Gen3 至 Gen5 交换定界 Token 和数据。软件端依次在每拍第 0、1、2、3 字节开始送包，部分包头跨越拍边界。运行时保留 Python 断言。脚本自行编译并启动仿真器。

## 设备端场景

1. 参考端发起 Data Link Feature Exchange、InitFC1 和 InitFC2。分别核对六种额度的初始值、缩放、UpdateFC 增量与最后回收值。
2. 用 10 位 Tag 访问 Type 0 配置空间，读取设备标识、探测 BAR0、设置 64 位地址、MPS 和 MSI。首个读完成包先收到 NAK，参考端要求以原序号和原内容重发。
3. 在写请求中翻转一个有效载荷位。检查 RTL 发回 NAK，再发送原包和同序号副本。通过实际写入次数与额度回收检查去重。
4. 写入 512、256、128 字节和部分字节，发起偏移 3 字节、长度为 1021 字节的读。检查分段完成的低位地址、Byte Count、完整内容与越界读的 UR。
5. 参考端只给一份 Posted 包头额度。设备发出第一笔 MSI 后，即使已收到 ACK，第二笔仍要等待 UpdateFC。最后设备主动发出 DMA 读请求，参考端返回数据，检查应用接口交付。

每次交互包含 22 个主机侧新 TLP 和 20 个设备侧新 TLP。重发沿用原序号。最终 Posted 头部和数据的累计通告值为 13 和 346，Non-Posted 为 24 和 17。

本场景从已解扰的 ×1 数据流开始，侧重两类成帧、协议字段和事务行为。PHY、训练、加扰、均衡与实际协商速率见[双端 PIPE 场景](integration.md)。参考端的建模范围与正式 PCI-SIG 验收相互独立。
