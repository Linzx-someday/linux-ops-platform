#!/usr/bin/env bash
# 磁盘告警安全演练小工具：仅操作固定测试文件 /tmp/alert-disk.img 与挂载点 /mnt/alert-disk-test
# 绝不修改根文件系统分区或任何真实块设备。
# 用法：
#   sudo bash disk-alert-lab.sh start    # 创建并挂载 1GB loop 测试盘（属主设为当前普通用户）
#   bash disk-alert-lab.sh status        # 查看测试盘用量与磁盘告警状态（无需 sudo）
#   sudo bash disk-alert-lab.sh stop     # 卸载测试盘并彻底删除测试 img 文件与空目录

set -euo pipefail

IMG="/tmp/alert-disk.img"
MNT="/mnt/alert-disk-test"
OWNER="${SUDO_USER:-ops}"

require_root() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    echo "错误：此操作需要 root 权限，请在前面加 sudo（例如：sudo bash $0 $1）" >&2
    exit 1
  fi
}

is_mounted_loop_test() {
  mountpoint -q "$MNT" || return 1
  local src
  src=$(findmnt -no SOURCE "$MNT" 2>/dev/null || true)
  case "$src" in
    /dev/loop*) return 0 ;;
    *) echo "安全中止：$MNT 挂载的不是 /dev/loop 回环设备（实际为 $src），拒绝继续操作！" >&2; exit 2 ;;
  esac
}

cmd="${1:-help}"

case "$cmd" in
  start)
    require_root start
    if is_mounted_loop_test; then
      echo "测试盘已经挂载在 $MNT，无需重复创建："
      df -h "$MNT"
      exit 0
    fi
    echo "1/4 创建 1GB 测试镜像文件 $IMG ..."
    dd if=/dev/zero of="$IMG" bs=1M count=1024 status=none
    chmod 600 "$IMG"
    echo "2/4 格式化为 ext4 ..."
    mkfs.ext4 -q -F "$IMG"
    echo "3/4 挂载到 $MNT 并交给用户 $OWNER ..."
    mkdir -p "$MNT"
    mount -o loop "$IMG" "$MNT"
    chown "${OWNER}:${OWNER}" "$MNT"
    echo "4/4 完成！当前测试盘状态："
    df -h "$MNT"
    cat << EOF

现在你可以直接用普通用户写文件测试（无需 sudo）：
  fallocate -l 850M $MNT/my-big-file.bin      # 秒速创建 850MB 文件
  # 或者慢速写入体验 dd：dd if=/dev/zero of=$MNT/my-big-file.bin bs=1M count=850

观察地址（需本地开着 SSH 隧道 ssh -L 3000:localhost:3000 -L 9090:localhost:9090 myecs）：
  Grafana 面板最底部第 8 面板：http://localhost:3000/d/linux-ops-core （超过 80% 变红）
  Prometheus 告警页：http://localhost:9090/alerts （HostDiskUsageHigh 约 1 分钟后变 FIRING）

玩完恢复与清理：
  rm $MNT/my-big-file.bin                        # 删除测试大文件，几秒内看告警恢复
  sudo bash $0 stop                             # 卸载并删除这块 1GB 测试盘
EOF
    ;;

  stop)
    require_root stop
    if mountpoint -q "$MNT"; then
      echo "卸载 $MNT ..."
      is_mounted_loop_test >/dev/null
      umount "$MNT"
    else
      echo "$MNT 当前未挂载。"
    fi
    if [ -f "$IMG" ]; then
      rm -f "$IMG"
      echo "已删除测试文件 $IMG"
    fi
    if [ -d "$MNT" ]; then
      rmdir "$MNT" 2>/dev/null || echo "提示：$MNT 目录非空，已保留（请自行检查里面是否有你额外创建的文件）"
    fi
    echo "清理完成。根分区剩余空间："
    df -h /
    ;;

  status)
    echo "=== 系统盘根分区 / ==="
    df -h /
    if is_mounted_loop_test; then
      echo "=== 测试盘 $MNT ==="
      df -h "$MNT"
    else
      echo "测试盘当前未挂载（运行 sudo bash $0 start 创建）"
    fi
    echo "=== Prometheus 磁盘告警状态 ==="
    python3 - << 'PY' 2>/dev/null || echo "（查询 Prometheus 失败：确认 9090 在本机回环监听）"
import json, urllib.request
d = json.load(urllib.request.urlopen("http://127.0.0.1:9090/api/v1/rules", timeout=5))
for g in d["data"]["groups"]:
    for r in g["rules"]:
        if r["name"] == "HostDiskUsageHigh":
            alerts = r.get("alerts", [])
            if not alerts:
                print("HostDiskUsageHigh: inactive (无触发中告警)")
            for a in alerts:
                print(f"HostDiskUsageHigh: {a['state']} | mountpoint={a['labels'].get('mountpoint')} | value={float(a.get('value', 0)):.2f}%")
PY
    ;;

  *)
    echo "用法: $0 {start|status|stop}"
    exit 1
    ;;
esac
