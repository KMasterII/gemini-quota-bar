# Gemini Quota · 额度助手

在 Mac 菜单栏查看官方 Antigravity CLI 报告的五小时、每周剩余额度和重置时间。

**[下载 v2.2 · Apple 芯片版](https://github.com/KMasterII/gemini-quota-bar/releases/download/v2.2/Gemini-Quota-2.2-macOS-arm64.zip)**　·　[版本说明与 SHA-256 校验文件](https://github.com/KMasterII/gemini-quota-bar/releases/latest)

适用于 Apple 芯片 Mac，macOS 14 或更高版本。使用本地临时签名，未经 Apple Developer ID 签名和公证。macOS 可能会拦截首次打开，亦可从源码构建。

下载后解压，将 `Gemini Quota.app` 拖入「应用程序」。如需校验，请把压缩包和同版本的 `SHA256SUMS.txt` 放在同一目录，运行 `shasum -a 256 -c SHA256SUMS.txt`。

## 首次使用

1. 在本机安装并登录支持内置 `/usage` 命令的官方 Antigravity CLI。先在终端确认官方 CLI 可以正常显示额度。
2. 打开应用，在菜单栏选择「立即刷新」。如果刚登录或刚切换账号，请以新获取的官方报告为准。
3. 网络不可用或查询失败时，留意面板上的上次读数和更新时间。剩余比例由官方报告提供。

## 工作方式

程序在本机调用 `agy --print /usage --output-format json`，检查返回的命令、模型轮次和用量字段。官方 CLI 需要联网并使用本机已有登录。报告解析器拒绝包含非零轮次或非零用量的结果。部分 CLI 版本或账号可能无法提供全部窗口。

最近一次额度快照位于 `~/Library/Application Support/GeminiQuotaBar/`。安装包不提供账号或登录状态。这是独立的菜单栏工具，与 Google 无隶属关系。

## 离线测试

下面的测试仅解析模拟报告，无需登录或联网。

## 从源码构建

需要安装 Xcode 及对应的 macOS SDK。在项目根目录执行以下命令。

```sh
bash build.sh
swiftc Sources/QuotaSnapshot.swift Sources/OfficialUsageReport.swift scripts/TestReport.swift -o .build/report-test
.build/report-test
```

完成后可在 `.build/Gemini Quota.app` 找到应用。
