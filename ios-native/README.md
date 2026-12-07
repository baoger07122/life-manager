# Home OS Native

完全原生 SwiftUI 重写工程，不包含 `WKWebView`。

- 测试 Bundle ID：`com.bao.homeos.native`，可与当前 Capacitor 版并存安装。
- 最新已发布原生版本：`10.31.1 (53)`；[打开 GitHub Pre-release](https://github.com/baoger07122/life-manager/releases/tag/ios-native-v10.31.1)，或[下载未签名 IPA](https://github.com/baoger07122/life-manager/releases/download/ios-native-v10.31.1/HomeOSNative-10.31.1-unsigned.ipa)。文件大小 `5,110,020` 字节，SHA-256 `316924c8fc809f592a349c661b90dfc2279a18004963d5331f40ea0c2deb6c81`。
- 对应 Web 功能基线：`v8.25.1`。
- 本地数据文件：Application Support 下的 `home-os-v1.json`。
- 备份格式与 Web `home-os-v1` JSON 保持兼容。
- 入库正金额保留在原有 `totalPrice`/`unitPrice` 字段；出库成本按日期和创建顺序用移动加权平均重算，数据不足时保持空值并从可计算开销中排除。

GitHub Actions 使用 XcodeGen 生成 Xcode 工程并输出未签名 IPA。

开发、版本和组件准入规则见 `docs/native-rewrite/`。预览阶段不递增正式版本号；只有生成新 IPA 时才更新并发布版本。

当前原生版已进入宠物模块 V2：宠物物品两级分类、品牌库、库存流水、价格历史、用户回购评价、分宠物猫咪评价、猫砂盆预测、宠物事项时间轴、宠物档案、分类设置和首页联动。

## 独立宠物 App：宠物管家

- Bundle ID：`com.bao.petmanager.native`；独立安装和保存数据，启动后直接进入宠物模块，底部只有“宠物”和“设置”。
- 当前版本：`12.7.1 (1)`；[GitHub Pre-release](https://github.com/baoger07122/life-manager/releases/tag/pet-manager-v12.7.1)，[下载未签名 IPA](https://github.com/baoger07122/life-manager/releases/download/pet-manager-v12.7.1/PetManager-12.7.1-unsigned.ipa)。文件大小 `4,673,163` 字节，SHA-256 `3c2bd4b855937cd1ae2aaae04ae2d1199b73490f313674616a1fbeb8c6ec574c`。
- 迁移步骤：在旧 Home OS 的设置中导出 JSON，安装宠物管家，在其设置中选择“从原 App 备份导入”，核对宠物、物品和事项数量后确认；确认新 App 数据正确前保留旧 App。IPA 未签名，安装前需先用自签服务签名。
- 独立数据文件：Application Support 下 `PetManagerNative/pet-manager-v1.json`；导出内容仅包含宠物业务数据。
