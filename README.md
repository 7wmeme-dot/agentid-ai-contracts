# Agent ID ($AI) | 合约源码归档

这是 BNB Smart Chain 上原 $AI 铸造活动的合约源码归档，用于审阅原有 Agent ID 链上准入逻辑。本轮原铸造活动已经结束。本仓库不提供前端、钱包登录、交易入口或部署脚本。

| 合约 | BNB Smart Chain (chain ID 56) |
| --- | --- |
| MintSale | [0xa4bFa31f615F8e2a13dce3d93C0996CC5a56763D](https://bscscan.com/address/0xa4bFa31f615F8e2a13dce3d93C0996CC5a56763D#code) |
| MintToken | [0x2a60AaB19b182B5C4b47fffC066ADA06Ab27924f](https://bscscan.com/address/0x2a60AaB19b182B5C4b47fffC066ADA06Ab27924f#code) |

## Agent ID 集成

MintSale 查询调用地址在 Agent ID 注册合约（0x60b9262456de011f7d15a54cdd8c48baaa8b022f）登记的名称，再核对对应身份的持有人是否为调用地址。核验失败时拒绝铸造。仓库中的 registry 源码是原编译输入的一部分，不代表本项目部署了官方注册合约。

- [历史铸造回执](https://bscscan.com/tx/0xca88baaa81b1e235f8ba2f8ab74a050681138b431c211d913b49bcb8ccfdc72f)
- [MintSale 权限放弃回执](https://bscscan.com/tx/0x2e2f61869c481725797a15c5ab887122bda43d75585b0f85e9877fa3996ea18f)

权限放弃禁用了 MintSale 的部分管理员操作，不意味着所有权限消失。代币铸造受合约 minter 限制。权限以源码和具体链上状态为准。

## 编译输入

原始 Standard JSON 保存于 verification/standard-input.json；其中源路径相对 contracts/。编译器 solc 0.8.24+commit.e11b9ed9；optimizer 开启、200 runs；viaIR 为 true；未覆盖默认 EVM 版本。两个部署使用同一份标准输入，各自的构造参数独立保存在 verification/。源码和依赖保留原许可证标识。

本整理版核对了源码与原包的编译输入；没有重新部署、重编译或发起交易。BscScan 当前验证状态请以各 Code 页为准。
