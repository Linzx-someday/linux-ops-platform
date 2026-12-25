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
        UFW --> Ops[系统运维层<br/>ops + sudo]
        UFW --> C[Docker Compose<br/>ops-bridge-net 桥接网络]
        C --> Web[Nginx 1.30.9 stable<br/>80:80 端口映射]
        C --> DB[(MySQL 9.7.4 LTS<br/>ops-mysql97-data 命名卷)]
        C --> NE[Node Exporter 1.13.1<br/>127.0.0.1:9100 仅回环]
        NE --> Prom[Prometheus 3.13.7 LTS<br/>127.0.0.1:9090 抓取与告警]
        Prom --> Graf[Grafana 13.4.1 OSS<br/>127.0.0.1:3000 自动加载看板]
    end
    Dev -.->|SSH -L 隧道访问 3000/9090<br/>不对公网开放| Prom
    Dev -.-> Graf
```

上图组件均已部署并在服务器实测运行；Grafana（3000）与 Prometheus（9090）仅绑定 `127.0.0.1`，通过 SSH 本地端口转发（`ssh -L`）安全访问。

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
- [x] 编写 `deploy/docker-compose.yml`：Nginx + MySQL（固定版本标签，已原地升级至 2026-12 最新 `nginx:1.30.9-alpine` 与 `mysql:9.7.4`），自定义桥接网络 `ops-bridge-net`
- [x] 数据与权限：MySQL 数据挂命名卷（升级后用独立新卷 `ops-mysql97-data`，旧卷 `ops-mysql-data` 保留回滚）；Nginx 静态页绑定挂载设为只读 `:ro`；MySQL 3306 仅绑定 `127.0.0.1`；密码存 `.env`（600）不入库
- [x] 持久化实测：`--force-recreate` 销毁重建 MySQL 容器（ID 变化验证）后，测试库表数据完整保留；跨大版本升级（8.0 → 9.7 LTS）通过业务库逻辑备份导出导入验证成功
- [x] 容器互通实测：同一网络临时客户端容器通过服务名 `mysql` 解析并连接 MySQL 成功
- [x] 分层网络排障与公网访问：通过本机 curl 与外网超时对比定位到安全组未放行 80，开放后公网 HTTP 200 与浏览器访问验证通过

### 阶段 3：监控与告警（核心功能已完成）

- [x] 部署 Prometheus 3.13.7 LTS + Node Exporter 1.13.1 + Grafana 13.4.1，监控端口仅绑定 `127.0.0.1`（走 SSH 隧道访问）
- [x] Node Exporter 挂载宿主机 `/host/proc`、`/host/sys`、`/host/root` 验证抓取真实宿主机指标（2 核、7.35 GiB 内存、约 40G 根分区）
- [x] 自研 8 面板核心监控看板（CPU/内存/磁盘/在线状态/CPU 趋势/磁盘趋势/eth0 收发速率/按挂载点动态显示各分区使用率）通过 Provisioning 自动加载并随仓库管理
- [x] 配置 3 条告警规则（磁盘使用率、CPU 使用率、抓取目标失联），通过 `promtool` 校验与 `/-/reload` 热重载加载，确认 `health=ok`
- [x] CPU 高负载故障模拟：双进程并行 + `--cpus=1.8` 配额上限安全压测，实测 `inactive → pending（for 1m 计时）→ firing → 停止后自动恢复 inactive` 完整闭环
- [x] 磁盘使用率告警触发与恢复实测：1GB loop 独立测试盘写满至 92% 触发 `FIRING`（系统盘 `/` 不受影响），删除填充文件后 10 秒内恢复 `INACTIVE`
- [ ] 可选增强（后续视需要补充）：Alertmanager 告警邮件通知送达验证 与 `mysqld_exporter` MySQL 指标采集

### 后续阶段（未开始）

- [ ] 阶段 4：Shell 巡检、日志清理、备份恢复脚本与定时调度（最小权限账号、`flock`、SHA-256 校验、隔离实例恢复演练）
- [ ] 阶段 5：受控故障模拟与六段式排障报告（端口冲突、防火墙访问异常、磁盘不足、MySQL 异常/误删恢复）
- [ ] 阶段 6：本机 VMware 干净 Ubuntu 24.04 环境从零复部署验收与脱稿讲解自测

## 仓库结构（随实际内容逐步创建）

```text
linux-ops-platform/
├── deploy/
│   ├── ssh/                 # sshd 配置分片（服务器初始化加固）
│   ├── docker-compose.yml   # Nginx + MySQL + 监控栈编排配置（端口/网络/卷/健康检查）
│   ├── .env.example         # 密码变量模板（真实 .env 不入库）
│   └── html/index.html      # Nginx 自定义静态首页
├── monitoring/
│   ├── prometheus/
│   │   ├── prometheus.yml   # Prometheus 抓取目标与规则文件配置
│   │   └── rules/host_alerts.yml  # 磁盘/CPU/目标失联告警规则
│   └── grafana/
│       ├── dashboards/linux-core-dashboard.json  # 7 面板核心监控看板
│       └── provisioning/    # Grafana 数据源与看板自动加载配置
├── docs/
│   ├── phase1-linux-init.md # 阶段 1 实施步骤、原理与踩坑复盘
│   ├── phase2-docker-compose.md          # 阶段 2 设计、部署与实测报告
│   ├── upgrade-2026-12-stack.md          # 组件原地升级至 2026-12 新版记录与踩坑复盘
│   ├── upgrade-2026-12-verification.log  # 升级后版本/数据/监控实测日志
│   └── phase3-cpu-alert-test.log         # CPU 告警触发→恢复原始时间线日志
├── fault-injection/
│   └── disk-alert-lab.sh    # 磁盘告警演练脚本（loop 隔离测试盘 start/status/stop，带安全检查）
├── screenshots/             # 真实控制台/运行截图
├── .gitignore               # 拦截私钥与 .env 等敏感文件入库
└── README.md
```

> `scripts/`、`backup/` 等目录将在对应阶段产生实际脚本后再加入，避免空目录占位。

### 自己动手玩磁盘告警（loop 隔离测试盘）

Grafana 看板底部第 8 面板「各磁盘分区使用率」按 `mountpoint` 自动列出所有 `ext4/xfs` 分区，超过 70% 变黄、超过 80% 变红（与告警阈值对齐）。在服务器上执行：

```bash
# 1. 创建并挂载 1GB 独立 loop 测试盘（只需输一次 ops 密码）
sudo bash /home/ops/linux-ops-platform/fault-injection/disk-alert-lab.sh start

# 2. 用普通用户往里写一个 850MB 大文件（无需 sudo）
fallocate -l 850M /mnt/alert-disk-test/my-big-file.bin

# 3. 查看当前用量与告警状态（也可直接看 Grafana 第 8 面板和 Prometheus /alerts）
bash /home/ops/linux-ops-platform/fault-injection/disk-alert-lab.sh status

# 4. 删掉大文件观察自动恢复，最后卸载并清理测试盘
rm /mnt/alert-disk-test/my-big-file.bin
sudo bash /home/ops/linux-ops-platform/fault-injection/disk-alert-lab.sh stop
```

## 服务启停与复现（阶段 2 / 3）

监控栈通过 SSH 隧道在本机浏览器安全访问（无需在公网开放 3000/9090 端口）：

```bash
# 本机终端执行（保持该窗口开启）
ssh -L 3000:localhost:3000 -L 9090:localhost:9090 myecs
# 浏览器访问 http://localhost:3000/d/linux-ops-core 与 http://localhost:9090/alerts
```

修改告警规则后的安全热加载（在服务器执行）：

```bash
docker exec prometheus promtool check rules /etc/prometheus/rules/host_alerts.yml
curl -X POST http://127.0.0.1:9090/-/reload
```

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

监控看板（Grafana Provisioning 自动加载）：

![Grafana 核心监控看板](screenshots/05-grafana-dashboard.png)

磁盘告警规则正常未触发状态（INACTIVE）：

![告警正常状态](screenshots/06-alerts-inactive-before.png)

磁盘测试盘写入触发 `HostDiskUsageHigh`（FIRING，挂载点标签 `/mnt/alert-disk-test`）：

![磁盘告警触发](screenshots/07-alerts-firing-disk.png)

同一时刻 Grafana 根分区仍保持正常水位（loop 测试隔离验证）：

![测试期间根分区正常](screenshots/08-grafana-during-disk-test.png)

## 快速导航

- 阶段 1 实施与踩坑：[docs/phase1-linux-init.md](docs/phase1-linux-init.md) ｜ [阶段 1 核验日志](docs/phase1-baseline-verification.log)
- 阶段 2 设计与实测：[docs/phase2-docker-compose.md](docs/phase2-docker-compose.md) ｜ [阶段 2 核验日志](docs/phase2-verification.log)
- 2026-12 组件版本原地升级与离线搬运复盘：[docs/upgrade-2026-12-stack.md](docs/upgrade-2026-12-stack.md) ｜ [升级核验日志](docs/upgrade-2026-12-verification.log)
- 阶段 3 监控告警设计与故障模拟报告：[docs/phase3-monitoring-alerts.md](docs/phase3-monitoring-alerts.md)
- CPU 告警触发与恢复时间线：[docs/phase3-cpu-alert-test.log](docs/phase3-cpu-alert-test.log) ｜ 磁盘告警测试日志：[docs/phase3-disk-alert-test.log](docs/phase3-disk-alert-test.log)

## 安全说明

- 仓库中所有文档与日志均对真实公网 IP、个人来源 IP 做占位脱敏处理。
- 私钥仅保存在本地 `~/.ssh/`，通过 `.gitignore` 排除，绝不提交到本仓库。
