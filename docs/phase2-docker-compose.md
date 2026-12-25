# 阶段 2：服务部署与容器管理（Docker Compose 部署 Nginx + MySQL）

本文记录 Docker Engine 与 Compose 插件安装、镜像加速实测配置、`docker-compose.yml` 编排设计，以及持久化和容器网络互访的真实验证过程。公网 IP 统一用 `<ECS_PUBLIC_IP>` 表示（实例为按量付费非 EIP，停机重开后公网 IP 可能变化）。

## 1. Docker 与 Compose 安装

### 方案选择

- 使用 Docker 官方 `docker-ce` 系列包而非 Ubuntu 自带的 `docker.io`（版本更新、与官方文档一致）。
- 国内 ECS 直连 Docker 海外软件源不稳定，软件源配置使用阿里云镜像站 `https://mirrors.aliyun.com/docker-ce/linux/ubuntu` 提速，但导入 **Docker 官方 GPG 公钥**做包签名校验（加速下载不降低验签标准）。
- 不使用已被官方弃用的独立 Python 版 `docker-compose`（带横杠），而使用 Compose V2 插件 `docker-compose-plugin`（命令 `docker compose`）。

核心安装步骤（在 Ubuntu 24.04 `noble` 执行）：

```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl gnupg
sudo install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://mirrors.aliyun.com/docker-ce/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
sudo chmod a+r /etc/apt/keyrings/docker.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://mirrors.aliyun.com/docker-ce/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
```

将普通用户 `ops` 加入 `docker` 组并重新登录（退出重连 `ssh myecs`）后，可免 `sudo` 执行 `docker ps`。

> 安全认知：Linux 下 `docker` 组成员可通过特权容器挂载宿主机根目录，**权限等价于 root**。个人学习实验服务器为方便操作加入该组；企业生产环境需严格限制该组成员或用受控 sudo 规则替代。

## 2. 镜像加速配置实测（`registry-mirrors`）

直连 Docker Hub 测试现象：
- `curl -I -m 10 https://registry-1.docker.io/v2/` 返回 `curl: (28) Connection timed out after 10001 milliseconds`。
- `docker pull hello-world` 卡在 `Using default tag: latest`（按 `Ctrl+C` 中断前台拉取）。
- 新版阿里云 ACR 个人版控制台菜单已改版，页面左侧无旧教程中的「镜像工具 → 镜像加速器」入口，故改用实测可用公共加速站。

从目标 ECS 实测候选加速站结果（2026-12-25 实测，后续可用性可能变化）：

| 地址 | 实测结果 | 处置 |
|---|---|---|
| `https://docker.m.daocloud.io` | HTTP 401（Registry 标准认证挑战，服务正常） | 设为主加速站 |
| `https://docker.1ms.run` | HTTP 401（正常） | 设为备用加速站 |
| `https://dockerproxy.net` | HTTP 200（正常） | 未写入（备用参考） |
| `https://hub-mirror.c.163.com` | 超时不可用 | 弃用（证明不能照搬过时博客） |

写入 `/etc/docker/daemon.json`（原本不存在，属新建）：

```json
{
  "registry-mirrors": [
    "https://docker.m.daocloud.io",
    "https://docker.1ms.run"
  ]
}
```

执行 `sudo systemctl restart docker`（当时无业务容器，重启安全），用 `docker pull hello-world` 验证成功。提示：换环境复现时先用 `curl -I -m 8 <地址>/v2/` 测试返回 401/200 再使用。

## 3. 编排架构设计

配置文件：[deploy/docker-compose.yml](../deploy/docker-compose.yml)

### 核心设计决策与原因

1. **固定镜像版本，拒绝 `latest`**
   - `nginx:1.27-alpine`：锁定 1.27 系列精简镜像（实测运行版本 `nginx/1.27.5`），体积小。
   - `mysql:8.0`：锁定 8.0 大/小版本系列（实测 `8.0.46`），保留 8.0 内安全补丁更新但避免跨大版本破坏配置兼容性。
2. **密码与仓库隔离（`.env` 模式）**
   - 真实密码文件 `.env` 权限设为 `600`（仅属主可读），由服务器本地 `openssl rand -hex 16` 随机生成，**不经聊天传输、不在本地电脑留存、不提交 Git**（`.gitignore` 已忽略 `.env`）。
   - 仓库仅提交 `.env.example` 模板供他人复制修改。Compose 自动从同目录 `.env` 读取并替换 `${MYSQL_ROOT_PASSWORD}`。
3. **端口暴露最小化**
   - Nginx：`"80:80"`（宿主机端口在前、容器端口在后，即“左外右内”）。
   - MySQL：`"127.0.0.1:3306:3306"` 三段绑定——只监听宿主机回环地址，公网和其他机器无法从宿主机网络直接连接 3306；同 Docker 网络内容器通过内部网络互访 3306，不走宿主机映射。
4. **数据持久化与挂载只读保护**
   - MySQL 数据目录 `/var/lib/mysql` 挂命名卷 `ops-mysql-data`（固定卷名，避免 Compose 项目名前缀变动）。
   - Nginx 静态页使用绑定挂载 `./html:/usr/share/nginx/html:ro`，`ro`（read-only）防止容器内进程修改宿主机源文件。
5. **自定义桥接网络 `ops-bridge-net`（`driver: bridge`）**
   - 通过 Compose `networks` 定义固定网络名 `ops-bridge-net`，实现容器间 DNS 服务名解析（`mysql` 解析到其内网 IP），隔离于其他默认网络。
6. **重启策略与健康检查**
   - `restart: unless-stopped`：异常退出或宿主机重启自动拉起，但人为 `docker stop` 不自动拉起（便于阶段 6 做可控停机实验）。
   - MySQL 配 `healthcheck`（`mysqladmin ping -h localhost`，不含明文密码）和 `start_period: 40s` 启动宽限期，防止首启初始化数据字典阶段被误判为故障。

## 4. 服务器目录与部署方式

服务器部署目录：`/home/ops/linux-ops-platform/deploy/`

部署采用 **本地仓库修改 → `scp` 推送到服务器部署目录 → 服务器执行 `docker compose up -d`**：

```bash
# 本地（Git Bash）将 deploy 文件同步到服务器
ssh myecs 'mkdir -p /home/ops/linux-ops-platform/deploy/html'
scp deploy/docker-compose.yml deploy/.env.example myecs:/home/ops/linux-ops-platform/deploy/
scp deploy/html/index.html myecs:/home/ops/linux-ops-platform/deploy/html/

# 服务器上首次生成强随机密码（已存在 .env 则不覆盖）并赋 600 权限
ssh myecs
cd /home/ops/linux-ops-platform/deploy
[ -f .env ] || (umask 077; printf 'MYSQL_ROOT_PASSWORD=%s\n' "$(openssl rand -hex 16)" > .env)
chmod 600 .env

# 校验配置（--quiet 避免打印解析后的明文密码）并后台启动
docker compose config --quiet
docker compose up -d
```

说明：未在 ECS 上直接 `git pull` GitHub 的原因是国内云主机直连 GitHub 的链路稳定性受网络影响；通过 `scp` 走已打通的 SSH 22 通道传输配置同样以本地 Git 仓库为唯一源，避免配置漂移。

## 5. 真实验收记录（全部在服务器实测）

完整只读复核日志见 [phase2-verification.log](phase2-verification.log)。

### 5.1 容器运行与端口绑定

- `docker compose ps`：`nginx-web` 与 `mysql-db` 均为 `Up`，`mysql-db` 状态 `(healthy)`。
- 本机 `curl -I http://127.0.0.1` 返回 `HTTP/1.1 200 OK`、`Server: nginx/1.27.5`，正文 `<title>linux-ops-platform</title>`（自定义挂载页生效）。
- `ss -tln` 确认：`80` 监听 `0.0.0.0` 与 `[::]`，`3306` 仅监听 `127.0.0.1`。

### 5.2 数据持久化验证（销毁重建实验）

步骤：写入测试表数据 → 记录旧容器 ID → `docker compose up -d --force-recreate mysql`（不带 `-v`）→ 等待 `healthy` → 对比新容器 ID 并查数据。

真实结果：

| 检查项 | 结果 |
|---|---|
| 写入测试数据 | 库 `ops_verify`，表 `notes`，数据 `1 | persist-ok-2026` |
| 重建前容器 ID（前 12 位） | `fa79f76789b6` |
| 重建后容器 ID（前 12 位） | `7a97d93a57ad`（确实更换了新容器实例） |
| 重建后健康状态 | `starting` → `healthy`（第二次启动无需重新初始化字典，速度快） |
| 重建后查询结果 | 依然返回 `1 | persist-ok-2026`（数据未丢失） |
| 命名卷宿主机位置 | `ops-mysql-data` → `/var/lib/docker/volumes/ops-mysql-data/_data` |

> 该测试库 `ops_verify` 暂时保留，计划在阶段 5 直接作为“误删数据恢复演练”的目标表使用。

### 5.3 容器间网络互通验证

- 自定义桥接网络 `ops-bridge-net` 实际子网：`172.19.0.0/16`（Docker 自动分配空闲网段，说明不要写死容器内网 IP）。
- 在 `ops-bridge-net` 上启动一次性客户端容器（`docker run --rm --network ops-bridge-net ...`），执行：
  - `getent hosts mysql` → 解析得到 `172.19.0.3 mysql`（Compose 内置 DNS 服务名解析生效）。
  - `mysql -h mysql -u root ...` 连接查询 → 返回 `CROSS_CONTAINER_OK`。
- 证明：容器间通过服务名 `mysql` 与内部 3306 端口通信完全正常，无需暴露 3306 到公网。

### 5.4 分层网络排障案例：本机通、外网超时

- **现象**：服务器本机 `curl http://127.0.0.1` 返回 200，但从本地电脑请求 `http://<ECS_PUBLIC_IP>` 浏览器报无法访问/超时。
- **定位过程**：
  - 容器状态 `Up`、端口映射 `0.0.0.0:80->80` 正常 → 容器内服务层无故障。
  - UFW 规则已允许 `80/tcp` → 系统本机防火墙层放行。
  - 结论锁定在外层阿里云安全组入方向尚未放行 TCP 80。
- **处理与验证**：在阿里云安全组新增入方向 TCP `HTTP(80)`、来源 `0.0.0.0/0`（描述 `HTTP-nginx-public-demo`）。公网静态展示页开放 80 便于面试直接访问演示；MySQL 3306 与后续监控端口不对公网开放。放行后本地实测公网 HTTP 返回 200，浏览器打开正常。
- **补充踩坑记录（协议端口误写）**：安全组放行后，本地浏览器输入 `https://<ECS_PUBLIC_IP>/` 仍打不开。原因是 `https://` 会访问 443（需 SSL 证书且未开放），应使用 `http://<ECS_PUBLIC_IP>` 访问未配置 TLS 的 80 端口 HTTP 服务。
