# Zbit

[English](README.md) · [使用指南](docs/USAGE.zh-CN.md) · [下载与更新](https://github.com/lll1412/zbit/releases)

Zbit 是一款在终端里使用的 AI 编程助手。告诉它哪里出了问题，它会帮你读代码、改文件、跑测试。

![在 Zbit 里输入任务，让它修复搜 readme 找不到 README.md 的问题](docs/images/ask-zh.png)

## 开始使用

在 macOS 或 Linux 上，进入你的项目目录，安装并启动 Zbit。

```sh
curl -fsSL https://raw.githubusercontent.com/lll1412/zbit/main/install.sh | sh
zbit
```

首次启动时，按提示[连接本地或云端模型](docs/USAGE.zh-CN.md#连接模型)，然后直接告诉 Zbit 你想改什么。

## 它改了什么？

在这个示例项目里，搜 `readme` 会漏掉 `README.md`。Zbit 只改了一行，让搜索忽略大小写。原先失败的测试通过了，另外两项也都通过了。

![Zbit 展示 search.py 中改动的一行代码，以及三项测试通过的结果](docs/images/fix-zh.png)

接着让它检查一个更容易漏掉的例子。

> 搜 `STRASSE` 能找到 `Straße.txt` 吗？加个测试验证一下。

[检查改动](docs/USAGE.zh-CN.md#检查改动) · [继续上次的对话](docs/USAGE.zh-CN.md#继续上次的对话) · [从源码构建](CONTRIBUTING.md) · [RPC](docs/RPC.md) · [浏览器网关](gateway/README.md)
