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
    SG -->|HTTP 80| UFW
    subgraph ECS[Ubuntu 24.04 LTS ECS]
        UFW --> Ops[系统运维层<br/>ops + sudo / cron]
        UFW --> C[Docker Compose<br/>ops-bridge-net 桥接网络]
        C --> Web[Nginx 1.27<br/>80:80 端口映射]
        C --> DB[(MySQL 8.0<br/>ops-mysql-data 命名卷)]
        Ops -.-> Mon[Prometheus + Node Exporter + Grafana<br/>阶段 3 待部署]
    end
```

实线部分为已部署并验证运行的组件；虚线部分为后续阶段计划接入的组件（当前尚未部署）。

## 在线演示与部署地址

- 实验环境 Nginx 演示页：`http://120.26.231.71`（当前公网 IP；按量实例未转 EIP 前停机重开 IP 可能变化，以阿里云控制台显示为准）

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

### 阶段 2：服务部署与容器管理（已完成）

- [x] 安装 Docker CE（阿里云 docker-ce 镜像源 + Docker 官方 GPG 公钥验签）与 Compose V2 插件，配置 `ops` 免 sudo 运行并说明权限风险
- [x] 实测 Docker Hub 直连超时，测试多个公共加速站可用性后配置 `daemon.json` `registry-mirrors` 并拉取验证成功
- [x] 编写 `deploy/docker-compose.yml`：Nginx 1.27-alpine + MySQL 8.0（固定版本标签），自定义桥接网络 `ops-bridge-net`
- [x] 数据与权限：MySQL 数据挂命名卷 `ops-mysql-data`；Nginx 静态页绑定挂载设为只读 `:ro`；MySQL 3306 仅绑定 `127.0.0.1`；数据库密码存 `.env`（600）不入库
- [x] 持久化实测：`--force-recreate` 销毁重建 MySQL 容器（ID 变化验证）后，测试库表数据完整保留
- [x] 容器互通实测：同一网络临时客户端容器通过服务名 `mysql` 解析并连接 MySQL 成功
- [x] 分层网络排障与公网访问：通过本机 curl 与外网超时对比定位到安全组未放行 80，开放后公网 HTTP 200 与浏览器访问验证通过

### 后续阶段（未开始）

- [ ] 阶段 3：Prometheus + Node Exporter + Grafana 监控与告警规则验证
- [ ] 阶段 4：Shell 资源巡检、日志清理、文件备份与 `cron` 定时任务
- [ ] 阶段 5：MySQL 自动备份、完整性校验与误删恢复
- [ ] 阶段 6：六类故障模拟、排查记录与恢复验证（至少精做三类闭环）
- [ ] 阶段 7：干净环境从零重部署验收与完整排障文档

## 仓库结构（随实际内容逐步创建）

```text
linux-ops-platform/
├── deploy/
│   ├── ssh/                 # sshd 配置分片（服务器初始化加固）
│   ├── docker-compose.yml   # Nginx + MySQL 编排配置（端口/网络/卷/健康检查）
│   ├── .env.example         # 密码变量模板（真实 .env 不入库）
│   └── html/index.html      # Nginx 自定义静态首页
├── docs/
│   ├── phase1-linux-init.md # 阶段 1 实施步骤、原理与踩坑复盘
│   ├── phase1-baseline-verification.log  # 阶段 1 加固后核验日志（IP 已脱敏）
│   ├── phase2-docker-compose.md          # 阶段 2 设计、部署与实测报告
│   └── phase2-verification.log           # 阶段 2 容器与持久化复核日志
├── screenshots/             # 真实控制台/运行截图
├── .gitignore               # 拦截私钥与 .env 等敏感文件入库
└── README.md
```

> `monitoring/`、`scripts/`、`backup/`、`fault-injection/` 等目录将在对应阶段产生实际配置与脚本后再加入，避免空目录占位。

## 服务启停与复现（阶段 2）

服务器部署目录：`/home/ops/linux-ops-platform/deploy/`（详细说明见 [docs/phase2-docker-compose.md](docs/phase2-docker-compose.md)）：

```bash
cd /home/ops/linux-ops-platform/deploy
docker compose up -d       # 创建网络/卷并后台启动服务
docker compose ps          # 查看运行与健康检查状态
docker compose stop        # 停止本组服务（不删除容器和数据）
docker compose restart     # 重启本组服务
docker compose logs --tail=50 mysql   # 查看 MySQL 最近 50 行日志
```

> 清理环境时切勿执行带 `-v` 的 `docker compose down -v`，它会连命名卷中的数据库数据一起删除。

## 关键证据截图

安全组收敛前（存在全网放行的 SSH 与旧 RDP 规则）：

![安全组收敛前](screenshots/01-security-group-before.png)

安全组收敛后（SSH 仅允许指定 `/32` 来源 IP）：

![安全组收敛后](screenshots/02-security-group-after.png)

基线快照创建记录：

![基线快照](screenshots/03-snapshot-baseline.png)

Nginx 公网 HTTP 页面运行验证（安全组放行 80 后浏览器访问成功）：

![Nginx 公网访问](screenshots/04-nginx-public-http-ok.png)

## 快速导航

- 阶段 1 实施与踩坑：[docs/phase1-linux-init.md](docs/phase1-linux-init.md) ｜ [阶段 1 核验日志](docs/phase1-baseline-verification.log)
- 阶段 2 设计与实测：[docs/phase2-docker-compose.md](docs/phase2-docker-compose.md) ｜ [阶段 2 核验日志](docs/phase2-verification.log)

## 安全说明

- 仓库中所有文档与日志均对真实公网 IP、个人来源 IP 做占位脱敏处理。
- 私钥仅保存在本地 `~/.ssh/`，通过 `.gitignore` 排除，绝不提交到本仓库。
