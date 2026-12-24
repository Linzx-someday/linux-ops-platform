# linux-ops-platform

Linux 服务器自动化运维与监控平台：基于一台真实的阿里云 ECS（Ubuntu Server 24.04 LTS）从零构建的运维实践项目，覆盖系统初始化与加固、容器化服务部署、监控告警、Shell 巡检与自动化、故障模拟排查以及 MySQL 备份恢复。

> 本仓库按真实实施进度更新：只收录已在目标服务器上执行并验证过的配置、脚本和截图，未完成的模块明确标记为未开始。

## 实验环境

- **云平台**：阿里云 ECS（华东1 杭州），按量付费实例
- **实例规格**：2 vCPU / 8 GiB 内存（系统可见约 7.4 GiB）/ 40 GiB ESSD Entry 系统盘
- **操作系统**：Ubuntu 24.04.5 LTS（内核 6.8.0-151-generic），时区 `Asia/Shanghai`（NTP 已同步）
- **访问方式**：本机 OpenSSH 客户端 + ED25519 密钥认证（禁用密码登录与 root 远程直连）
- **公网安全**：阿里云安全组入方向白名单 + 服务器本机 UFW 双层防火墙

## 技术架构

```mermaid
flowchart LR
    Dev[本地 Windows<br/>SSH 密钥 / Git / 浏览器] -->|SSH 22<br/>IP 白名单| SG[阿里云安全组]
    SG --> UFW[UFW 本机防火墙<br/>默认拒绝入站]
    subgraph ECS[Ubuntu 24.04 LTS ECS]
        UFW --> Ops[系统运维层<br/>ops + sudo / cron / Shell]
        Ops -.-> C[Docker Compose 环境<br/>待阶段 2 部署]
        C -.-> Web[Nginx + MySQL]
        C -.-> Mon[Prometheus + Node Exporter + Grafana]
    end
```

虚线部分为后续阶段计划接入的组件（当前尚未部署）。

## 实施进度

### 阶段 1：Linux 初始化与基础管理（已完成）

- [x] ECS 由 Windows Server 更换为 Ubuntu 24.04.5 LTS（公共镜像全新安装，保持 IP 不变）
- [x] 只读基线盘点：CPU / 内存（区分 `free` 与 `available`）/ 磁盘分区 / 网卡 IP / 监听端口 / 失败服务
- [x] 创建普通用户 `ops` 并加入 `sudo` 组，部署独立 `authorized_keys`（`.ssh` 700、`authorized_keys` 600）
- [x] SSH 密钥登录验证与 `sudo` 提权验证；服务器保持 `PasswordAuthentication no`
- [x] 本机 SSH 客户端配置别名与 `ServerAliveInterval` 防 NAT 空闲断连
- [x] 启用 UFW：默认拒绝入站、允许出站，放行 `22/tcp`、`80/tcp`、`443/tcp`，新会话连通验证通过
- [x] 阿里云安全组收敛：删除旧 `0.0.0.0/0` 的 SSH(22) 与 RDP(3389)，改为仅来源 IP `/32` 放行 SSH(22)，保留 ICMP
- [x] SSH 加固：`PermitRootLogin no` 写入配置分片，`sshd -t` 校验后 `systemctl reload ssh`，双向登录验证通过
- [x] 创建系统盘基线快照 `baseline-init-20261224`（开启极速可用、永久保留）作为后续实验回滚点

### 后续阶段（未开始）

- [ ] 阶段 2：Docker Compose 部署 Nginx + MySQL（网络、端口映射、数据卷持久化）
- [ ] 阶段 3：Prometheus + Node Exporter + Grafana 监控与告警规则验证
- [ ] 阶段 4：Shell 资源巡检、日志清理、文件备份与 `cron` 定时任务
- [ ] 阶段 5：MySQL 自动备份、完整性校验与误删恢复
- [ ] 阶段 6：六类故障模拟、排查记录与恢复验证（至少精做三类闭环）
- [ ] 阶段 7：干净环境从零重部署验收与完整排障文档

## 仓库结构（随实际内容逐步创建）

```text
linux-ops-platform/
├── deploy/
│   └── ssh/                 # sshd 配置分片（服务器初始化加固）
├── docs/
│   ├── phase1-linux-init.md # 阶段 1 实施步骤、原理与踩坑复盘
│   └── phase1-baseline-verification.log  # 加固后只读核验原始日志（IP 已脱敏）
├── screenshots/             # 真实控制台/运行截图
├── .gitignore               # 拦截私钥与敏感文件入库
└── README.md
```

> `monitoring/`、`scripts/`、`backup/`、`fault-injection/` 等目录将在对应阶段产生实际配置与脚本后再加入，避免空目录占位。

## 关键证据截图

安全组收敛前（存在全网放行的 SSH 与旧 RDP 规则）：

![安全组收敛前](screenshots/01-security-group-before.png)

安全组收敛后（SSH 仅允许指定 `/32` 来源 IP）：

![安全组收敛后](screenshots/02-security-group-after.png)

基线快照创建记录：

![基线快照](screenshots/03-snapshot-baseline.png)

## 快速导航

- 详细实施与复现步骤、踩坑记录：[docs/phase1-linux-init.md](docs/phase1-linux-init.md)
- 加固后服务器只读核验原始输出：[docs/phase1-baseline-verification.log](docs/phase1-baseline-verification.log)

## 安全说明

- 仓库中所有文档与日志均对真实公网 IP、个人来源 IP 做占位脱敏处理。
- 私钥仅保存在本地 `~/.ssh/`，通过 `.gitignore` 排除，绝不提交到本仓库。
