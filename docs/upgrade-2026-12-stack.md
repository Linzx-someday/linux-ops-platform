# 组件版本原地升级记录（升级至 2026 年 12 月最新版本）

> 实施日期：2026-12-25。宿主机保持 Ubuntu 24.04.5 LTS（LTS 官方支持至 2029 年），不重装系统；仅将容器内组件原地升级至 2026-12 最新在维护版本。

## 1. 版本选型与核实依据

| 组件 | 升级前 | 升级后（固定版本） | 选型说明（2026-12 官方核实） |
| --- | --- | --- | --- |
| Docker Engine | 29.10.2 | 不变 | 当前已是 29 代最新版本，Compose v2 插件正常 |
| Nginx | `nginx:1.27-alpine` | `nginx:1.30.9-alpine` | 官方当前 stable 稳定分支最新补丁（2026-12-09 发布，含安全修复）；1.27 为早期旧分支 |
| MySQL | `mysql:8.0`（8.0.46） | `mysql:9.7.4` | 8.0 已于 2026-04 EOL；当前最新 LTS 为 **9.7 LTS**（支持至 2031-04）。避开 26.x Innovation 短周期版本 |
| Prometheus | `prom/prometheus:v2.55.0` | `prom/prometheus:v3.13.7` | 当前最新 **LTS 线**补丁版（2026-12-09 发布），兼容读取原 v2 TSDB 历史卷 |
| Node Exporter | `prom/node-exporter:v1.8.2` | `prom/node-exporter:v1.13.1` | 2026-11-19 最新版本 |
| Grafana OSS | `grafana/grafana:11.2.0` | `grafana/grafana:13.4.1` | 2026-12-22 最新 OSS 稳定版（跨大版本启动自动迁移 SQLite 配置库，配置与面板完整保留） |

> 版本策略：追求时效性时优先选**最新 LTS / stable 分支的具体补丁号**，不使用 `:latest`，也不盲目追 Innovation 短期版（如 MySQL 26.x 非 LTS 系列）。

## 2. 升级安全方案

1. **先备份后切换**（备份存放于服务器 `/home/ops/backups/`，目录权限 `700`、文件 `600`，不进入 Git）：
   - 备份 `docker-compose.yml`、`.env`、Prometheus 主配置与告警规则。
   - 导出 MySQL **业务库** `ops_verify`（显式排除 `information_schema`、`mysql`、`performance_schema`、`sys` 系统库），避免 8.0 系统权限表结构污染 9.7。
   - 短暂停止 Grafana 复制 SQLite 文件 `grafana.db` 后恢复运行（10 秒级窗口），保证 11 → 13 跨版本迁移可回滚。
2. **新旧数据卷隔离**：MySQL 9.7 使用全新命名卷 `ops-mysql97-data` 初始化，旧卷 `ops-mysql-data` 与旧镜像 `mysql:8.0` 保留在宿主机，如需回滚可直接切回旧 Compose 配置 + 旧卷。
3. **预拉镜像缩短停机窗口**：除 Grafana 外 4 个新镜像先下载完成，`docker compose up -d --pull never` 一次性切换，停机窗口仅几十秒。

## 3. 升级过程中遇到的三个真实问题与排查复盘

### 问题 A：公共镜像加速站对新版 Grafana 13 镜像全部拉取卡死
- **现象**：`docker pull grafana/grafana:13.4.1`（甚至 `13.4.0`、`13.1.0`）在默认加速站、`daocloud`、`1ms.run`、`dockerproxy.net`、`1panel`、`rat.dev` 上全部卡住，进度日志长时间不输出字节数；而同期 Nginx 1.30.9、MySQL 9.7.4、Prometheus 3.13.7、Node Exporter 1.13.1 都能秒下。
- **排查过程**：多次 `timeout` 打断重试导致 `dockerd` 下载队列残留挂起任务；`sudo systemctl restart docker` 清空后台下载队列后，`unless-stopped` 重启策略正常拉起全部旧容器（同时验证了重启策略有效），但 Grafana 13 镜像本身仍拉不动——定位为**公共镜像加速站对 Grafana 13 系列大层回源/缓存分发的兼容性问题**。
- **解决方案（离线镜像搬运）**：在本地 Windows（走本地代理）使用免安装官方社区工具 **`crane`**（google/go-containerregistry）直接从 Docker 官方仓库拉取 `linux/amd64` 原版镜像并导出 tar 包，gzip 压缩后通过 SSH `scp` 传到 ECS，执行 `gunzip -c ... | docker load` 导入。
  - 全程不经过第三方镜像站，镜像哈希与官方原版一致；
  - 本机 → ECS 属于入方向流量，不产生 ECS 公网流出流量费。
- **命令备忘**：
  ```bash
  # 本机（crane 走代理环境变量）
  crane pull --platform linux/amd64 grafana/grafana:13.4.1 grafana-13.4.1.tar
  # ECS 上导入并核对
  docker load -i grafana-13.4.1.tar
  ```

### 问题 B：MySQL 8.0 导出脚本因变量提前展开报 `Access denied`
- **现象**：`mysqldump` 失败退出码 2，但因为我们写了 `2>/dev/null` 把真实报错吞掉了。
- **根因**：外层 `sh -c "... -p\"$MYSQL_ROOT_PASSWORD\" ..."` 中的变量被**宿主机 shell** 提前展开（宿主机没有该环境变量，它在容器里），传入空密码。
- **修复**：改用 `docker exec -e MYSQL_PWD="$PW" mysql-db mysqldump -uroot ...`，密码走环境变量传递，去掉 `2>/dev/null` 暴露真实报错。后续所有脚本默认禁止盲目重定向 stderr 到 `/dev/null`。

### 问题 C：MySQL 首次启动 `healthy` 后导入数据报 socket 2002
- **现象**：健康检查刚显示 `healthy`，立即执行 `mysql -uroot < backup.sql` 报 `ERROR 2002 (HY000): Can't connect to local MySQL server through socket`。
- **根因（查容器启动日志确认）**：MySQL 官方镜像首次初始化空卷时，会先启动**临时引导实例**（日志显示 `port: 0`，只开 socket）来设置 root 密码；健康检查在这几秒通过，但入口脚本紧接着**停止临时实例**再启动正式 PID 1 服务（监听 3306）。导入命令恰好撞在这约 2 秒的切换窗口里。几秒后正式实例启动完成，重新执行导入即成功。
- **经验**：容器级 `healthy` 在初始化阶段可能对应的是临时实例；关键初始化后任务应确认正式端口监听或直接对失败重试一次，写自动化脚本时注意这个边界。

## 4. 升级后实测验收（全部远程实测通过）

- Nginx：`nginx -v` 输出 `nginx/1.30.9`，本机与公网 HTTP 均返回 **200**，网页显示新版本号。
- MySQL：`SELECT VERSION()` 返回 **`9.7.4`**，导入备份后查询 `ops_verify.notes` 返回 `1 | persist-ok-2026`，数据完整。
- Prometheus：**`3.13.7`**，保留原历史数据卷正常启动；`node-exporter` 与 `prometheus` 两个抓取目标均为 `up`；三条告警规则 `health=ok`、`state=inactive`。
- Node Exporter：**`1.13.1`**，正确上报宿主机 2 核、7.35 GiB 内存与根分区 `ext4`（挂载点 `/`）数据。
- Grafana：**`13.4.1`**（`/api/health` 返回 `database: ok`），自动配置的数据源 `uid=prometheus-ds` 与 7 面板仪表盘 `linux-ops-core` 完整保留；7 个面板全部 PromQL 通过 Grafana 代理查询返回 `status=success` 且有数值。

原始核验日志见 [upgrade-2026-12-verification.log](upgrade-2026-12-verification.log)。
