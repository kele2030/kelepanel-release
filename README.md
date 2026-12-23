# SC Panel 安装与在线更新

本仓库仅用于分发 SC Panel 安装包、校验文件及版本说明，不包含主控与客户端的开发源码。

## 下载

请前往 [Releases](https://github.com/kele2030/kelepanel-release/releases) 查看可用发布版本。测试版（Pre-release）不用于生产环境自动升级。

## 主控在线升级

测试环境固定更新源地址（随已验证的候选版本发布自动更新）：

```
https://github.com/kele2030/kelepanel-release/releases/download/testing
```

正式版发布后，生产主控后台的更新源地址可以填写：

```
https://github.com/kele2030/kelepanel-release/releases/latest/download
```

更新源会提供以下 Linux amd64 文件：

- `pnc-panel-latest-linux-amd64.tar.gz`
- `pnc-panel-latest-linux-amd64.tar.gz.sha256`
- `install-controller.sh`

正式版本尚未发布时，此地址不可用于升级。升级前请备份主控数据并核对安装包校验值。
