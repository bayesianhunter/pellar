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

## 从市场寻找产品机会

可以直接问「哪些小工具用户不满意却还在赚钱？」「哪些产品在一个国家已被验证，在另一个国家还没有？」
还没有想法时，也可以只问「有什么值得细看？」告诉 Agent 你能接触哪些用户、能支持哪些语言。
它应当说明为什么选择这个市场，并列出每条线索的依据和反面证据。拆解哪一条由你决定。

公开榜单、搜索样本和竞品调研无需登录。从 `pellar guide --topic market --json`
和[产品发现流程](Skills/pellar/references/discovery.md)开始。没有留存的搜索热度数据，
也没有同意用自己的 Apple Ads 账号做只读调研时，搜索需求保持未知。
跨市场比较每次最多支持五个国家或地区。

## 让 Agent 帮你做 ASO

可以直接问「上个月首次下载的变化主要来自哪些市场和来源？建议我先改一处，告诉我怎么验证。」
没有接入账号也可以先问「在中国区搜这三个词，会看到哪些 App？」

以下流程需要包含 0.68.0 ASO 命令的版本。让 Agent 先用 `pellar guide --topic aso --json`
检查当前版本支持的命令，再按[首次接入指引](Skills/pellar/references/aso-data.md#first-use)操作。

- **看公开搜索结果**无需登录。位置只代表这次 API 返回的顺序。
- **复盘下载**复用 App Store Connect 分析报告。数据缺哪几天，Agent 会告诉你。
- **对照关键词与商店文案**：读取指定版本的名称、副标题和关键词，结合已保存的热度，
  列出未覆盖、未查询和重复的词，以及每个抽样词前几名结果的公开事实。不计算难度分。
- **查关键词相对热度**需要 Apple Ads。首次安装时可配，也能随时对 Agent 说
  「帮我补上 Apple Ads 只读查询，保留现有发版配置」。Agent 用
  `pellar init --goal apple-ads` 检查并引导接入。管理员在
  `Account Settings → User Management` 指定 `API Read Only` 用户。
  该用户在 `Account Settings → API` 登记公钥，在这台 Mac 上复制 Apple
  返回的整段信息，告诉 Agent「已复制，同意 Pellar 读取一次剪贴板」。
  Pellar 将标识存入对应账号。无需编辑文件或发送密钥，Agent 接着验权、试查。

改完商店页后，可以用相同口径再复盘一次。关键词热度不能证明某个词带来了多少下载。

## 自定义产品页

可以说「给美国英语用户做一张主打快速记录的商店页，复用现有截图，把小组件放在首图，送审前让我看文案和顺序」。
获批后可以分别配置自然搜索关键词、创建暂停的搜索广告，或只分享页面链接。
详见[自定义产品页流程](Skills/pellar/references/custom-pages.md)。

## Apple Ads 搜索广告

可以问「上周哪些购买词花费最高？用户实际搜了什么？」用
`pellar guide --topic ads` 查看[投放与复盘流程](Skills/pellar/references/ads.md)。
查报表可用只读身份。管理单市场搜索结果广告时，另选有写权限的身份，
逐项预览并确认。新建时保持暂停，每次启用或增支都需单独授权。

[命令约定](docs/contract.md) · [安全](SECURITY.md) · [Apache-2.0](LICENSE) · [声明](NOTICE)
