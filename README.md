# Zbit

[简体中文](README.zh-CN.md) · [User guide](docs/USAGE.md) · [Releases](https://github.com/lll1412/zbit/releases)

Zbit is an AI coding agent for your terminal. Describe a bug, review the changes, and see the test results in the same conversation.

![Zbit with a request to make file search find README.md when someone types readme](docs/images/ask.png)

<a name="install--auto-update"></a>
<a name="install-and-update"></a>

## Get started

Run the installer on macOS or Linux, then start Zbit in your project directory.

```sh
curl -fsSL https://raw.githubusercontent.com/lll1412/zbit/main/install.sh | sh
zbit
```

On first launch, [connect a model](docs/USAGE.md#connect-a-model) running on your machine or in the cloud. Then tell Zbit what you want to change.

## What changed?

In this sample project, searching for `readme` missed `README.md`. Zbit changed one line to ignore case. The failing test now passes, along with the other two.

![Zbit shows the one-line change in search.py and the output of python3 -m unittest](docs/images/fix.png)

Follow up with a trickier case.

> Would `STRASSE` also find `Straße.txt`? Add a test to find out.

[Review an edit](docs/USAGE.md#review-an-edit) · [Resume a session](docs/USAGE.md#resume-a-session) · [Build from source](CONTRIBUTING.md) · [RPC](docs/RPC.md) · [Browser gateway](gateway/README.md)
