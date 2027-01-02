# VoHive Release

### 复活币已投，重新上线。

VoHive v2（`vohive-rs`）二进制发布仓库与 Linux / OpenWrt 一键安装脚本。

- **Linux / OpenWrt**：使用下方一键脚本自动安装与升级，支持 `amd64`、`arm64`、`armv7` 静态 musl 构建，自动适配 `systemd` 与 OpenWrt `procd`。
- **macOS / Windows**：请直接前往 [Releases](https://github.com/iniwex5/vohive-release/releases) 下载对应桌面安装包（`.dmg` / `-setup.exe`）。

> [!NOTE]
> 当前位于 `installer` 分支。合并到 `master` 后，将命令中的 `installer` 替换为 `master` 即可。

---

## 一、一键安装与升级（Linux / OpenWrt）

使用 `curl`：

```sh
curl -fsSL https://raw.githubusercontent.com/iniwex5/vohive-release/installer/install.sh | sh
```

或使用 `wget`（OpenWrt 默认环境同样适用）：

```sh
wget -O - https://raw.githubusercontent.com/iniwex5/vohive-release/installer/install.sh | sh
```

### 常用参数

使用 GitHub 加速镜像（国内网络推荐）：

```sh
curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/iniwex5/vohive-release/installer/install.sh | sh -s -- --gh-proxy https://ghfast.top
```

安装指定版本（自动兼容 `v2.4.2` / `2.4.2`）：

```sh
curl -fsSL https://raw.githubusercontent.com/iniwex5/vohive-release/installer/install.sh | sh -s -- --version v2.4.2
```

仅安装二进制，跳过系统服务注册：

```sh
curl -fsSL https://raw.githubusercontent.com/iniwex5/vohive-release/installer/install.sh | sh -s -- --no-service
```

自定义安装目录或固定监听地址：

```sh
curl -fsSL https://raw.githubusercontent.com/iniwex5/vohive-release/installer/install.sh | sh -s -- --install-dir /opt/vohive --listen 0.0.0.0:7575
```

仅演练安装流程（不修改系统文件）：

```sh
curl -fsSL https://raw.githubusercontent.com/iniwex5/vohive-release/installer/install.sh | sh -s -- --dry-run
```

全部选项可通过 `sh install.sh --help` 查看，支持以下特性：

- 自动查询 GitHub Releases API 匹配当前架构的 `vohive2-linux-{amd64,arm64,armv7}-musl*-upx` 产物（API 不可达或触发限流时自动回退至 Release 页面解析）。
- 自动校验 Linux ELF 文件头与官方 SHA-256 摘要，并在正式替换前执行 `--version` 自检；升级前自动备份旧版本，服务启动失败时自动回滚。
- 重复执行时若已安装相同版本会自动跳过重复下载（加 `--force` 强制重装）。

---

## 二、目录结构与首次访问

默认安装根目录为 `/opt/vohive`，首次启动时由 `vohive` 自动初始化全部配置与运行文件：

```text
/opt/vohive/
├── bin/
│   └── vohive                # 可执行程序（支持 Web 端原地核心升级）
└── config/
    ├── config.toml           # 配置文件（首次启动自动生成，权限 0600）
    ├── data/
    │   ├── vohive.redb       # 数据库
    │   └── auth/session.key  # 会话密钥
    ├── tls/
    │   ├── cert.pem          # 自动生成的自签 HTTPS 证书
    │   └── key.pem
    └── logs/
        └── app.log           # JSONL 滚动日志
```

- **默认地址**：`https://<设备IP>:7575`（默认双栈监听 `[::]:7575` 并启用自签 HTTPS，首次访问浏览器提示证书风险属正常现象）。
- **默认凭据**：`admin` / `admin`，**首次登录后请立即修改密码**。
- **关于旧版 v1**：VoHive v2 使用 `config.toml` 与 `redb`，不会导入旧版 Go 的 `config.yaml` 或 SQLite 数据。
- **后续升级**：可直接重新运行一键安装脚本，或在 Web 端「系统设置 → 通用 → 核心升级」上传带签名的 Release 二进制完成原地升级。

---

## 三、服务管理

### systemd（Debian / Ubuntu / Armbian / 树莓派等）

```sh
systemctl status vohive
systemctl restart vohive
journalctl -u vohive -f
```

### OpenWrt（procd）

```sh
/etc/init.d/vohive status
/etc/init.d/vohive restart
logread -f
```

> OpenWrt 如遇 HTTPS 下载失败，请先确认已安装 `ca-bundle` 与 `curl`（或 `libustream-openssl` / `libustream-mbedtls`）。

---

## 四、一键卸载

保留配置与数据（仅停止服务并移除程序）：

```sh
curl -fsSL https://raw.githubusercontent.com/iniwex5/vohive-release/installer/uninstall.sh | sh
```

彻底清除程序、服务、配置与全部数据：

```sh
curl -fsSL https://raw.githubusercontent.com/iniwex5/vohive-release/installer/uninstall.sh | sh -s -- --purge
```

清理数据库、日志与证书，但保留 `config.toml`：

```sh
curl -fsSL https://raw.githubusercontent.com/iniwex5/vohive-release/installer/uninstall.sh | sh -s -- --purge --keep-config
```
