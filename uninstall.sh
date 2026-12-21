#!/system/bin/sh
# 卸载时：停止守护进程、恢复充电、还原电流上限、清理配置目录
pkill -f "charge_limit[.]sh" 2>/dev/null
sleep 1
echo "0 0" > /proc/mtk_battery_cmd/current_cmd 2>/dev/null
CCC=/sys/class/power_supply/battery/constant_charge_current
if [ -w "$CCC" ]; then
  cur=$(cat "$CCC" 2>/dev/null | tr -d ' \t\r\n')
  case "$cur" in
    ''|*[!0-9]*) ;;
    *) if [ "$cur" -lt 11000000 ]; then echo 22000000 > "$CCC" 2>/dev/null; fi ;;
  esac
fi
rm -rf /data/adb/charge_limit
exit 0