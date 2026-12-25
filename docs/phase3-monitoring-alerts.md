# 阶段 3：服务器监控与告警实施报告

> 组件版本（2026-12 升级后实测）：Prometheus `3.13.7`（LTS）、Node Exporter `1.13.1`、Grafana OSS `13.4.1`。

## 1. 架构与端口安全

监控三件套与业务容器编排在同一个 `deploy/docker-compose.yml` 内，共用桥接网络 `ops-bridge-net`：

- **Node Exporter**（`127.0.0.1:9100`）：暴露宿主机 CPU / 内存 / 磁盘 / 网络指标，自身不存储历史数据。
- **Prometheus**（`127.0.0.1:9090`）：每 15s 通过服务名 `http://node-exporter:9100` **主动拉取（Pull）**指标存入时序数据库（保留期 7 天），按 `evaluation_interval: 15s` 评估告警规则。
- **Grafana**（`127.0.0.1:3000`）：通过数据源 `http://prometheus:9090`（`access: proxy`，`uid: prometheus-ds`）查询并展示图表。

安全设计：`3000`、`9090`、`9100` 全部只绑定在服务器回环地址 `127.0.0.1`（已用 `ss -tln` 验证），安全组与 UFW 均**不对公网开放这些端口**。本地浏览器通过 SSH 本地端口转发访问：

```bash
ssh -L 3000:localhost:3000 -L 9090:localhost:9090 myecs
# 浏览器访问 http://localhost:3000 和 http://localhost:9090
```

## 2. Node Exporter 抓取宿主机真实指标（而非容器自身视角）

容器默认拥有独立的命名空间视角，直接把 Node Exporter 普通跑起来读到的是容器内部的假路径。正确配置：

- `pid: host`：共享宿主机进程命名空间；
- 只读挂载 `/proc:/host/proc:ro`、`/sys:/host/sys:ro`、`/:/host/root:ro,rslave`（`rslave` 让宿主机后续新挂载点能传播进容器，而容器内挂载变化不回传宿主）；
- 启动参数：`--path.procfs=/host/proc --path.sysfs=/host/sys --path.rootfs=/host/root`。

**实测验证**：Prometheus 查询得 CPU 2 核、内存总量 7.35 GiB、根分区总容量约 41.88 GB、挂载点标签 `mountpoint="/"` 与 `fstype="ext4"`，确认监控的是宿主机真实硬件/文件系统。

## 3. Grafana 仪表盘 Provisioning（配置即代码）

选择**自研精简 7 面板 + Provisioning 自动加载**，未采用网页手动导入社区大模板（避免 ECS 访问 `grafana.com` 超时、配置游离在 Git 之外）：

- 数据源自动配置：`monitoring/grafana/provisioning/datasources/prometheus.yml`（固定 `uid: prometheus-ds`）。
- 看板自动加载配置：`monitoring/grafana/provisioning/dashboards/dashboards.yml`（分组 `Ops Basics`，每 30s 扫描目录变更）。
- 看板 JSON：`monitoring/grafana/dashboards/linux-core-dashboard.json`（uid `linux-ops-core`），8 个面板（前 7 个 + 第 8 个按挂载点动态显示所有 `ext4/xfs` 分区使用率的 `bargauge` 面板，≥80% 变红与告警线对齐）。核心 7 个分别为：
  1. CPU 使用率（Gauge）：`100 * (1 - avg(rate(node_cpu_seconds_total{mode="idle"}[5m])))`
  2. 内存使用率（Gauge，基于 MemAvailable）：`100 * (1 - MemAvailable / MemTotal)`
  3. 根分区磁盘使用率（Gauge）：`100 * (1 - avail_bytes{mountpoint="/"} / size_bytes{mountpoint="/"})`
  4. Node Exporter 在线状态（Stat）：`up{job="node-exporter"}`（1 映射为绿色 `UP 正常`，0 映射红色 `DOWN 离线`）
  5. CPU 使用率趋势（Time series）
  6. 根分区可用空间趋势（Time series，`unit: bytes`）
  7. 网卡 `eth0` 收发速率（Time series）：区分 `receive_bytes`（入站）与 `transmit_bytes`（出站计费方向）

实测 7 个面板查询全部返回 `status=success` 且数值合理。修改 JSON 后 `docker compose up -d` 会自动对齐（实测只重建了 `grafana` 容器，Nginx/MySQL/Prometheus 未受影响）。

## 4. 告警规则配置与状态语义

规则文件：`monitoring/prometheus/rules/host_alerts.yml`，通过 `rule_files` 引入并挂载只读目录。修改流程：**`promtool` 离线校验 → 热重载 → 接口核验**：

```bash
docker exec prometheus promtool check rules /etc/prometheus/rules/host_alerts.yml
curl -X POST http://127.0.0.1:9090/-/reload
```

（前提：`docker-compose.yml` 给 Prometheus 开启 `--web.enable-lifecycle`，且 9090 仅绑定 `127.0.0.1` 不对外暴露。）

三条规则：

| 规则名 | 条件 | `for` | severity | 用途 |
| --- | --- | --- | --- | --- |
| `HostDiskUsageHigh` | 所有 `ext4/xfs` 分区使用率 > 80% | 1m | warning | 防磁盘写满；labels 带 `mountpoint`/`device` 指明具体分区 |
| `HostHighCPUUsage` | 2 分钟平均非空闲 CPU 使用率 > 80% | 1m | warning | 过滤短时毛刺，防告警疲劳 |
| `ScrapeTargetDown` | `up == 0` | 30s | critical | 监控目标失联立即告警 |

**状态字段区分**：`state`（告警触发状态 `inactive` / `pending` / `firing`）与 `health`（规则表达式求值健康度 `ok` / `err`）必须同时看。热重载后几秒内 `health=unknown` 是尚未完成首轮评估的正常过渡。

## 5. 故障模拟验证（实测闭环）

### 5.1 冷启动期间 PromQL `rate` 失真插曲（真实排障案例）

- **现象**：监控栈刚部署不到 1 分钟时查询 CPU 使用率（`[5m]` 窗口），Prometheus 算出 `92.53%`。
- **交叉验证**：系统 `top` 显示 CPU 95% 空闲；直接读取内核 `/proc/stat` 隔 3 秒两次采样算增量，CPU 真实使用率仅 `4.71%`；容器 `RestartCount=0`。
- **根因**：Prometheus 刚启动时 `[5m]` 窗口内只有十几秒的新样本，且包含拉镜像/解压初期的短暂高负载，`rate()` 外推导致数值严重虚高。数据攒够后 `[30s]`、`[1m]` 窗口稳定回落到 7% 左右正常基线。
- **结论**：监控刚上线或目标刚重启时，**查询窗口大于实际累计数据时长时 `rate` 不可信**，需结合实时系统工具交叉验证。

### 5.2 CPU 高负载告警触发与恢复

- **注入方式（带安全护栏）**：用临时容器跑 **2 个并行死循环进程**，并加 `--cpus=1.8` 限制最多使用 1.8 核（2 核机器负载上限 90%），容器加 `--stop-timeout 1`，外层脚本 `trap cleanup EXIT` 保证触发后必清理。
- **踩坑复盘（非并行导致压测无效）**：第一次只跑 1 个 `while true` 单线程死循环，即使 `--cpus=1.8` 负载上限配额也吃不到 2 个核——单线程最多占 1 核，2 核机实际负载一直停在 **54.6%**，永远达不到 80%。查历史区间（`query_range`）证实平台在 54% 后改为双进程并行才冲上 85%+。
- **实测时间线**（完整日志：[phase3-cpu-alert-test.log](phase3-cpu-alert-test.log)）：
  - `t=110s`：2 分钟滑动均值涨到 `85.66%`；
  - `t=125s`：`state=pending`；
  - `t=187s`：持续满 60 秒后变为 `state=firing`（精确对应 `for: 1m`）；
  - 保持 85%~87% 观察约 4 分钟后脚本自动 `docker stop -t 1` 并 `rm` 清理压测容器（确认无残留）；
  - 停止压测 30s 后均值滑出窗口降至 `72.14%`（<80%），状态立即恢复 **`inactive`**。

### 5.3 磁盘使用率告警触发与恢复（Loop 隔离测试盘安全方案）

- **安全隔离原理**：不往 40G 系统盘 `/dev/vda3` 填 20 多 GB 垃圾数据，而是创建 1GB 普通文件 `/tmp/alert-disk.img`，`mkfs.ext4` 格式化后用 `mount -o loop` 挂到 `/mnt/alert-disk-test`（独立文件系统 `/dev/loop0`，挂载点属主改为 `ops`）。
- 因告警规则匹配所有 `ext4/xfs` 分区，测试盘和系统盘根分区 `/` **受同一条通用规则保护**，触发结果通过 `mountpoint` 标签明确区分。
- **实测时间线**（完整日志：[phase3-disk-alert-test.log](phase3-disk-alert-test.log)）：
  - 写入 830MB 填充文件 `filler.bin`，`df -h` 测试盘使用率达 **92%**（根分区 `/` 仍保持约 25%~30% 不受影响）；
  - `t=10s`：`HostDiskUsageHigh` 进入 **`pending`**（无滑动窗口，立即响应）；
  - `t=71s`：满 `for: 1m` 转为 **`firing`**，标签显示 `mountpoint="/mnt/alert-disk-test"`、`device="/dev/loop0"`，数值 `92.17`；
  - 截图后精确 `rm -f /mnt/alert-disk-test/filler.bin` 删除填充文件并 `sync`：测试盘瞬间回落至 1%，**10 秒内告警自动恢复 `inactive`**（`for` 只约束触发前观察，不延迟恢复）。

### 5.4 证据截图

1. 正常状态告警全部 Inactive：[../screenshots/06-alerts-inactive-before.png](../screenshots/06-alerts-inactive-before.png)
2. 磁盘测试盘 Firing（标签与数值清晰）：[../screenshots/07-alerts-firing-disk.png](../screenshots/07-alerts-firing-disk.png)
3. 同一时刻 Grafana 根分区仍正常（证明测试隔离）：[../screenshots/08-grafana-during-disk-test.png](../screenshots/08-grafana-during-disk-test.png)

## 6. 后续可选增强（规划中，未实施）

- 引入 `Alertmanager`（`v0.35.1`）配置邮箱 SMTP 通知，验证触发（Firing）与恢复（Resolved）消息真实送达（当前告警闭环已验证到 Prometheus 触发与恢复状态）。
- 引入 `mysqld_exporter`（`v0.21.0`）配合最小权限只读 MySQL 账号采集数据库内部指标。
