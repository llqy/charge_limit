#!/system/bin/sh
# 充电上限控制 —— KernelSU late_start service
# 等待开机完成后拉起守护进程（守护进程内部有单实例保护）
MODDIR=${0%/*}
case "$MODDIR" in
  ""|/|*/service.sh) MODDIR=/data/adb/modules/charge_limit ;;
esac

(
  i=0
  while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 150 ]; do
    sleep 2
    i=$((i + 1))
  done
  sleep 8
  exec sh "$MODDIR/charge_limit.sh"
) >/dev/null 2>&1 &