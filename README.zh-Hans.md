# Pellar — 面向 Agent 的 App Store Connect CLI

Pellar 是开源 macOS 命令行工具，供 Codex、Claude Code 等编程 agent 通过
命令和 JSON 操作 Xcode 归档与导出、TestFlight 上传、App Store 发版和
App Store Connect API。

Pellar 按你确认的计划执行发版操作，并汇报从 Apple 核实到的结果。

[English](README.md) · [安装说明](INSTALL.md) · [Agent Skill](Skills/pellar/SKILL.md)

https://github.com/user-attachments/assets/3cba5e6a-4192-42bd-9fb3-bf2f8a0ae68f

## Agent 快速开始

使用 Pellar 0.66.0 或更新版本。预编译包支持 macOS 13 及以上的 Apple 芯片 Mac。
从源码运行见[安装说明](INSTALL.md#run-from-source)。构建 App 需要 Xcode。

```sh
command -v pellar >/dev/null || brew install bayesianhunter/tap/pellar
pellar version --json
pellar skill --json
pellar guide --topic setup --json
```

读取 `data.path` 指向的 Skill。确定 App 的 Git checkout，再用
`pellar projects list --json` 查找已有项目 ID。新项目按配置指南和
`setup.nextAction` 继续，API 密钥留在本机。

把项目 ID 和 checkout 绝对路径分别填到 `PROJECT_ID` 和 `APP_CHECKOUT`，
再跑 TestFlight 预检。App Store 预检用 `--channel app-store`。

```sh
pellar release --project "$PROJECT_ID" --checkout "$APP_CHECKOUT" \
  --channel testflight --stage preflight --json --non-interactive
```

预检请求做到汇报检查结果和下一步为止。发版请求遵循 Skill 中的确认和恢复规则。

用 `pellar guide --json` 查工作流，`pellar commands --path release --json` 查
发版参数，`pellar api summary --json` 查 App Store Connect API 覆盖。

[命令约定](docs/contract.md) · [安全](SECURITY.md) · [Apache-2.0](LICENSE) · [声明](NOTICE)
