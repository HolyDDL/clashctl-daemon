# clashctl-daemon

Linux 代理管理工具，提供命令行和 TUI 两种操作方式。默认通过用户级 systemd 服务运行 Mihomo 内核，支持登录自启和异常自动重启。

## 安装

在普通用户的登录会话中执行，无需 `sudo`。需要可用的用户级 systemd（243 或更新版本）。

```bash
GH_PROXY=https://gh-proxy.org/
curl -fsSL "${GH_PROXY}https://raw.githubusercontent.com/HolyDDL/clashctl-daemon/HEAD/install.sh" | \
  bash -s -- --gh-proxy "$GH_PROXY"
```

默认安装到 `~/.clashctl`。安装完成后，按提示在当前终端加载命令（Bash / Zsh）：

```bash
export CLASHCTL_HOME="$HOME/.clashctl"
source "$CLASHCTL_HOME/scripts/cmd/clashctl.sh"
```

Fish 使用安装提示中的 `.fish` 加载命令。也可以重新打开终端。

如果已克隆本仓库，在源码目录执行 `bash install.sh --local` 即可安装。需要自定义位置时使用：

```bash
bash install.sh --local --install-dir /data/clashctl
```

自定义目录需要当前用户有写入权限，并与源码目录分开。

## TUI 使用

打开终端管理界面：

```bash
clashctl tui
```

首页用方向键或 `j/k` 移动，Enter 打开，数字键直达，`q` 或 Esc 返回。按 `l` 可在 English 和简体中文之间切换，语言选择会自动保存。

- **当前终端代理**　按 `o` 启用，按 `f` 关闭。关闭后内核继续运行。按 `x` 并确认可同时停止内核。代理环境在退出 TUI 时同步到当前终端。
- **订阅与节点**　按 `a` 添加并启用订阅，`s` 切换订阅，`n` 选择节点。列表支持 `/` 搜索，打开时定位到当前使用项（`●`），`▸` 指向键盘选中的行。
- **内核与自启** 管理后台服务与登录自启。**代理端口** 修改 HTTP / SOCKS 监听端口。运行模式和控制面板位于 **设置**。

## 命令行使用

首次使用时添加并启用自己的订阅：

```bash
clashctl sub add --use "<订阅链接>"
clashctl on                      # 启动内核，并为当前终端启用代理
clashctl status                  # 查看状态和代理地址
```

日常启停：

```bash
clashctl off                     # 关闭当前终端代理，保留内核运行
clashctl off --stop              # 关闭当前终端代理并停止内核
clashctl start                   # 仅启动内核，不修改终端代理变量
clashctl stop                    # 仅停止内核，不清除终端代理变量
```

切换订阅、调整配置或排查问题：

```bash
clashctl sub use                 # 交互选择订阅
clashctl sub update --all        # 更新全部订阅
clashctl mixin -e                # 编辑配置，校验后重启生效
clashctl log -n 50               # 查看最近 50 行日志
```

默认代理端口为 `37700`。启动时优先复用已保存的端口，发生占用冲突时自动选择空闲高位端口并保存。浏览器等客户端使用 `clashctl status` 显示的地址；端口变化后，在各终端重新执行 `clashctl on`。

## 卸载

```bash
clashctl uninstall
```

卸载会停止服务、取消自启，删除安装目录及其中的订阅和配置，并清除当前终端的代理变量和命令；需要保留的数据请提前备份。
