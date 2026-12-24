# 阶段 1：Linux 服务器初始化与基础管理

本文记录阿里云 ECS 从零初始化 Ubuntu Server、账号权限、双层防火墙、SSH 加固与基线快照的真实实施过程与验证结果。公网 IP 与个人家庭 IP 统一用占位符表示：

- `<ECS_PUBLIC_IP>`：ECS 公网 IP
- `<MY_HOME_PUBLIC_IP>`：本地宽带出口公网 IPv4

## 1. 环境准备与操作系统更换

初始 ECS 镜像为 Windows Server 2022（2 vCPU / 8 GiB / 40 GiB ESSD Entry，地域华东1 杭州）。为符合 Linux 运维项目要求，在阿里云控制台执行了更换操作系统：

- 镜像类型：公共镜像（官方纯净原版，保证可复现）
- 版本：Ubuntu 24.04 64 位 LTS（安装后实测为 `Ubuntu 24.04.5 LTS`，内核 `6.8.0-151-generic`）
- 登录凭证：导入本地生成的 ED25519 公钥作为地域密钥对（控制台绑定到 `root`）
- 结果：公网 IP 未发生变化（注意：非 EIP 公网 IP 在按量实例停机后存在重新分配的可能，变更后需核对）

选型说明：选择 24.04 LTS 而非更新的 26.04 LTS，原因是 24.04 软件源代号（`noble`）在 Docker 等第三方官方仓库与运维教程中沉淀更久、生产版本策略更保守稳定；不使用维护期仅 9 个月的非 LTS 版本。

## 2. SSH 密钥准备与客户端配置

在本地 Windows 生成专用于此 ECS 的密钥对（私钥留在本地，仅上传公钥）：

```bash
ssh-keygen -t ed25519 -f ~/.ssh/linux_ops_aliyun_ed25519 -C "linux-ops-aliyun-ecs"
```

本地 SSH 客户端配置 `~/.ssh/config`（用于防空闲断连与简化命令）：

```sshconfig
Host myecs
    HostName <ECS_PUBLIC_IP>
    User ops
    IdentityFile ~/.ssh/linux_ops_aliyun_ed25519
    IdentitiesOnly yes
    ServerAliveInterval 30
    ServerAliveCountMax 3
```

- `ServerAliveInterval 30`：客户端每 30 秒发送一次心跳包，防止家用路由器/运营商 NAT 空闲会话表老化导致静默断连。
- `IdentitiesOnly yes`：只使用指定私钥，避免 SSH Agent 逐个尝试其他密钥触发 `Too many authentication failures`。

更换系统后清除本地 `known_hosts` 中旧的 Windows 主机指纹（避免 `REMOTE HOST IDENTIFICATION HAS CHANGED!` 误拦截）：

```bash
ssh-keygen -R <ECS_PUBLIC_IP>
```

## 3. 普通用户创建与 `sudo` 提权

以 `root` 首次登录后，创建运维普通用户并加入 `sudo` 组：

```bash
adduser ops
usermod -aG sudo ops
```

关键点：`-a`（append）确保只**追加** `sudo` 附加组而不清空原有附加组。随后为新用户单独部署公钥并收紧权限：

```bash
mkdir -p /home/ops/.ssh
cp /root/.ssh/authorized_keys /home/ops/.ssh/authorized_keys
chown -R ops:ops /home/ops/.ssh
chmod 700 /home/ops/.ssh
chmod 600 /home/ops/.ssh/authorized_keys
```

验证（另开新终端，保留旧 root 会话兜底）：

```text
$ whoami
ops
$ sudo whoami
[sudo] password for ops:
root
```

## 4. UFW 本机防火墙配置

配置原则：先添加放行规则，再启用防火墙；默认拒绝外部主动连接、允许服务器主动出站。

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 22/tcp comment 'SSH'
sudo ufw allow 80/tcp comment 'HTTP-Nginx'
sudo ufw allow 443/tcp comment 'HTTPS'
sudo ufw enable
sudo ufw status verbose
```

真实执行输出：

```text
Status: active
Logging: on (low)
Default: deny (incoming), allow (outgoing), disabled (routed)
New profiles: skip
To                         Action      From
--                         ------      ----
22/tcp                     ALLOW IN    Anywhere                   # SSH
80/tcp                     ALLOW IN    Anywhere                   # HTTP-Nginx
443/tcp                    ALLOW IN    Anywhere                   # HTTPS
22/tcp (v6)                ALLOW IN    Anywhere (v6)              # SSH
80/tcp (v6)                ALLOW IN    Anywhere (v6)              # HTTP-Nginx
443/tcp (v6)               ALLOW IN    Anywhere (v6)              # HTTPS
```

启用后从本机发起全新 SSH 会话测试返回 `NEW_SSH_VIA_UFW_OK`，确认未自锁。

## 5. 阿里云安全组入方向收敛（外层第一道门）

遵循“先加精确规则、验证连通、再删宽泛旧规则”的顺序，在控制台完成收敛：

| 状态 | 协议/端口 | 来源 | 处置说明 |
|---|---|---|---|
| 改前 | TCP 22 (`SSH`) | `0.0.0.0/0` | 旧系统默认规则，改后删除 |
| 改前 | TCP 3389 (`RDP`) | `0.0.0.0/0` | Windows 远程桌面遗留，系统已换 Linux，直接删除 |
| 改前 | ICMP | `0.0.0.0/0` | 保留用于 ping 存活与网络排障 |
| 改后 | TCP 22 (`SSH`) | `<MY_HOME_PUBLIC_IP>/32` | 新增 `SSH-only-my-ip`，仅允许当前公网 IP 连接 |

注意：家庭宽带公网 IP 为动态分配，若后续 SSH 连接报 `timed out`（而非 `Permission denied`），优先排查：① 本地代理是否开启 TUN/全局模式导致出口 IP 改变；② 家庭宽带是否重拨更换了公网 IP，需在安全组更新白名单。

## 6. SSH 服务加固（禁止 root 远程直连）

服务器原有生效配置（通过 `/usr/sbin/sshd -T` 查询确认）已关闭密码认证（`passwordauthentication no`），但允许 root 直连（`permitrootlogin yes`）。为统一收敛为“普通用户进门 + sudo 提权”，写入配置分片：

仓库文件：[deploy/ssh/10-ops-hardening.conf](../deploy/ssh/10-ops-hardening.conf)

服务器目标路径：`/etc/ssh/sshd_config.d/10-ops-hardening.conf`，内容：

```ini
PermitRootLogin no
```

安全应用与核验流程（写配置 → 语法测试 → 平滑 reload → `sshd -T` 核验最终生效值）：

```bash
echo 'PermitRootLogin no' | sudo tee /etc/ssh/sshd_config.d/10-ops-hardening.conf
sudo sshd -t && echo "SSH_SYNTAX_OK"
sudo systemctl reload ssh
sudo /usr/sbin/sshd -T | grep permitrootlogin
```

双向验证（本地新窗口，使用 `BatchMode=yes` 禁止交互挂起）：

```bash
ssh -o BatchMode=yes myecs 'echo OPS_LOGIN_OK; whoami'
# 输出：OPS_LOGIN_OK / ops

ssh -o BatchMode=yes -i ~/.ssh/linux_ops_aliyun_ed25519 root@<ECS_PUBLIC_IP>
# 输出：root@<ECS_PUBLIC_IP>: Permission denied (publickey).（拒绝 root 符合预期）
```

## 7. 基线快照

- 快照名称：`baseline-init-20261224`
- 对象：40 GiB 系统盘（ESSD Entry）
- 属性：开启“极速可用”（创建后立即可用于回滚和创盘，无额外功能费）、永久保留
- 定位：第一阶段初始化完成后的干净回滚点。后续 Docker 部署与故障注入均在拥有快照兜底的前提下进行；日常小错误优先通过配置回滚修复，回滚云盘仅作为灾难恢复手段。

## 8. 加固后基线核验（只读）

完整原始输出见 [phase1-baseline-verification.log](phase1-baseline-verification.log)（已通过 `ops` 非 root 账号执行并脱敏 IP）。摘要：

- 系统：`Ubuntu 24.04.5 LTS`，内核 `6.8.0-151-generic`
- 时区：`Asia/Shanghai (CST, +0800)`，`System clock synchronized: yes`，`NTP service: active`
- 内存：总计 7.4 GiB，`available` 约 6.8 GiB，Swap 0
- 磁盘：根分区 `/dev/vda3`（40G），使用率约 8%
- TCP 监听：仅 `0.0.0.0:22`（sshd）对外监听，53 端口仅绑定本地回环地址（DNS 解析缓存）

## 9. 踩坑记录（真实排障复盘）

### 坑 1：新建 `ops` 用户 SSH 登录报 `Permission denied (publickey)`

- **现象**：给 root 绑定密钥并创建普通用户 `ops` 后，用 `ssh ops@...` 登录被拒绝。
- **排查**：root 登录检查 `id ops`（确认已存在且在 sudo 组）、`ls -ld /home/ops/.ssh`（不存在）以及 `/usr/sbin/sshd -T`（`passwordauthentication no`）。
- **根因**：控制台绑定密钥对只向 root 的 `authorized_keys` 注入公钥；新用户 `ops` 没有公钥名单，同时服务端禁用了密码登录，因此两条路都不通。
- **解决**：将公钥复制到 `/home/ops/.ssh/authorized_keys` 并正确设置属主 `ops:ops` 与权限 `700` / `600`（SSH `StrictModes` 会拒绝属主错误或组/他人可写的公钥文件）。

### 坑 2：Git Bash 中使用 Windows 反斜杠私钥路径报 `Identity file ... not accessible`

- **现象**：终端提示符为 `UCRT64 ... $`（Git Bash）时执行 `ssh -i C:\Users\0\.ssh\linux_ops_aliyun_ed25519 ...`，报 `Identity file C:Users0.sshlinux_ops_aliyun_ed25519 not accessible`，随后报 `Permission denied`。
- **根因**：Git Bash 中反斜杠 `\` 是 shell 转义符，路径中的 `\` 被吞掉，导致私钥文件未加载；后面的 `Permission denied` 只是结果而非根因。
- **解决**：在 Git Bash 中改用正斜杠路径 `~/.ssh/linux_ops_aliyun_ed25519` 或 `"C:/Users/0/.ssh/linux_ops_aliyun_ed25519"`；排查报错按从上往下顺序定位第一条 Warning。

### 坑 3：非交互 SSH 命令的跨平台引号转义问题

- **现象**：在 Windows PowerShell 中向 `ssh` 传包含内层双引号与 `&`、括号等特殊字符的远程 bash 字符串时，PowerShell 剥离内层双引号，导致远端 bash 出现 `syntax error near unexpected token '('` 或 `DISK: command not found`。
- **根因**：Windows PowerShell 调用原生 exe 时的参数引号重组，加上 bash 将未转义的 `&` 解释为后台运行符。
- **解决**：远程一行命令避免依赖嵌套双引号与裸 `&`，或改用单引号 heredoc / 编码脚本块传输；本地脚本串联命令使用 `&&` 并保证引号完整。
