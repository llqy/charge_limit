#!/system/bin/sh
# ============================================================
# 充电上限控制 v2.4 —— KernelSU WebUI 后端
#   sh webui.sh status          (单行 KV)
#   sh webui.sh set KEY VALUE
#   sh webui.sh log             (最近 120 行运行日志，| 分隔)
#   sh webui.sh sessions        (当前充电记录 || 历史记录…)
#   sh webui.sh session <id>    (某次记录的采样点 t,soc,temp0.1C,p10;)
#   sh webui.sh export          (导出诊断报告，返回保存路径)
#   sh webui.sh clear           (清空日志/充电历史/调试日志，保留设置和当前记录)
# 所有命令只输出一行（ksu.exec 同步接口只回传一行）
# ============================================================

DATADIR=/data/adb/charge_limit
CONF="$DATADIR/config.conf"
PIDFILE="$DATADIR/daemon.pid"
LOGFILE="$DATADIR/charge_limit.log"
EFFFILE="$DATADIR/effmode"
SESSDIR="$DATADIR/sessions"
SESSTAB="$DATADIR/sessions.tsv"
CURTAB="$SESSDIR/cur.tsv"
DEBUGLOG="$DATADIR/debug.log"
SAMPLE_S=10
MAX_SESS=60
DEBUG_MAX=2097152
BAT=/sys/class/power_supply/battery
USB=/sys/class/power_supply/usb
CMD=/proc/mtk_battery_cmd/current_cmd
CCC="$BAT/constant_charge_current"

mkdir -p "$DATADIR" "$SESSDIR" 2>/dev/null

is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

load_conf() {
  ENABLED=1; LIMIT=80; HYSTERESIS=3; MODE=custom
  CUSTOM_POWER=100; CUSTOM_TIGHTEN=43; CUSTOM_RELAX=41; CUSTOM_SPAN10=20; CUSTOM_MIN_POWER=3
  NIGHT_ENABLED=0; NIGHT_START=23:00; NIGHT_END=07:00; NIGHT_MODE=conservative
  FULL_ENABLED=1; FULL_INTERVAL_DAYS=30; FULL_LAST=0; FULL_ACTIVE=0; DEBUG=0; POLL_SEC=3; STOP_METHOD=auto
  if [ -f "$CONF" ]; then
    while IFS='=' read -r k v; do
      v=${v%%#*}
      v=$(echo "$v" | tr -d ' \t\r')
      case "$k" in
        ENABLED|LIMIT|HYSTERESIS|MODE|CUSTOM_POWER|CUSTOM_TIGHTEN|CUSTOM_RELAX|CUSTOM_SPAN10|CUSTOM_MIN_POWER|NIGHT_ENABLED|NIGHT_START|NIGHT_END|NIGHT_MODE|FULL_ENABLED|FULL_INTERVAL_DAYS|FULL_LAST|FULL_ACTIVE|DEBUG|POLL_SEC|STOP_METHOD)
          eval "$k=\$v" ;;
      esac
    done < "$CONF"
  fi
  case "$ENABLED" in 0|1) ;; *) ENABLED=1 ;; esac
  is_uint "$LIMIT" || LIMIT=80; [ "$LIMIT" -gt 100 ] && LIMIT=100
  is_uint "$HYSTERESIS" || HYSTERESIS=3; [ "$HYSTERESIS" -gt 30 ] && HYSTERESIS=30
  case "$MODE" in conservative|official|turbo|custom) ;; *) MODE=custom ;; esac
  is_uint "$CUSTOM_POWER" || CUSTOM_POWER=100
  is_uint "$CUSTOM_TIGHTEN" || CUSTOM_TIGHTEN=43
  is_uint "$CUSTOM_RELAX" || CUSTOM_RELAX=41
  is_uint "$CUSTOM_SPAN10" || CUSTOM_SPAN10=20
  is_uint "$CUSTOM_MIN_POWER" || CUSTOM_MIN_POWER=3
  case "$NIGHT_ENABLED" in 0|1) ;; *) NIGHT_ENABLED=0 ;; esac
  case "$NIGHT_MODE" in conservative|official|turbo|custom) ;; *) NIGHT_MODE=conservative ;; esac
  case "$FULL_ENABLED" in 0|1) ;; *) FULL_ENABLED=1 ;; esac
  is_uint "$FULL_INTERVAL_DAYS" || FULL_INTERVAL_DAYS=30
  is_uint "$FULL_LAST" || FULL_LAST=0
  case "$FULL_ACTIVE" in 0|1) ;; *) FULL_ACTIVE=0 ;; esac
  case "$DEBUG" in 0|1) ;; *) DEBUG=0 ;; esac
  is_uint "$POLL_SEC" || POLL_SEC=3
  [ "$POLL_SEC" -lt 1 ] && POLL_SEC=1; [ "$POLL_SEC" -gt 60 ] && POLL_SEC=60
  case "$STOP_METHOD" in auto|cmd|suspend|both) ;; *) STOP_METHOD=auto ;; esac
  return 0
}

save_conf() {
  {
    echo "# 充电上限控制 —— 配置文件（也可用 KernelSU WebUI 修改）"
    echo "ENABLED=$ENABLED"
    echo "LIMIT=$LIMIT"
    echo "HYSTERESIS=$HYSTERESIS"
    echo "MODE=$MODE"
    echo "CUSTOM_POWER=$CUSTOM_POWER"
    echo "CUSTOM_TIGHTEN=$CUSTOM_TIGHTEN"
    echo "CUSTOM_RELAX=$CUSTOM_RELAX"
    echo "CUSTOM_SPAN10=$CUSTOM_SPAN10"
    echo "CUSTOM_MIN_POWER=$CUSTOM_MIN_POWER"
    echo "NIGHT_ENABLED=$NIGHT_ENABLED"
    echo "NIGHT_START=$NIGHT_START"
    echo "NIGHT_END=$NIGHT_END"
    echo "NIGHT_MODE=$NIGHT_MODE"
    echo "FULL_ENABLED=$FULL_ENABLED"
    echo "FULL_INTERVAL_DAYS=$FULL_INTERVAL_DAYS"
    echo "FULL_LAST=$FULL_LAST"
    echo "FULL_ACTIVE=$FULL_ACTIVE"
    echo "DEBUG=$DEBUG"
    echo "POLL_SEC=$POLL_SEC"
    echo "STOP_METHOD=$STOP_METHOD"
  } > "$CONF.tmp" && mv -f "$CONF.tmp" "$CONF"
  touch "$DATADIR/recheck" 2>/dev/null
}

valid_hm() {
  case "$1" in
    [0-2][0-9]:[0-5][0-9]) ;;
    *) return 1 ;;
  esac
  h=${1%%:*}
  [ "$h" -le 23 ] || return 1
  return 0
}

load_conf

case "$1" in
  status)
    CAP=$(cat "$BAT/capacity" 2>/dev/null | tr -d ' \r\n')
    STS=$(cat "$BAT/status" 2>/dev/null | tr -d ' \r\n')
    CUR=$(cat "$BAT/current_now" 2>/dev/null | tr -d ' \r\n-')
    TEMP=$(cat "$BAT/temp" 2>/dev/null | tr -d ' \r\n-')
    VOLT=$(cat "$BAT/voltage_now" 2>/dev/null | tr -d ' \r\n')
    NODECUR=$(cat "$CCC" 2>/dev/null | tr -d ' \r\n')
    CMDV=$(cat "$CMD" 2>/dev/null | tr -d '\r\n')
    PLUG=0
    # 仅看 online（usb/ac/wireless）；input_suspend=1 时 online 会变 0，用 VBUS 电压兜底
    for _p in usb ac wireless; do
      [ "$(cat "/sys/class/power_supply/$_p/online" 2>/dev/null | tr -d ' \r\n')" = "1" ] && PLUG=1
    done
    [ "$PLUG" = "0" ] && [ "$(cat /sys/class/power_supply/usb/voltage_now 2>/dev/null | tr -d ' \r\n-')" -ge 3500 ] 2>/dev/null && PLUG=1
    SUSP=$(cat "$BAT/input_suspend" 2>/dev/null | tr -d ' \r\n')
    case "$SUSP" in 0|1) ;; *) SUSP=0 ;; esac
    STOPPED=0
    [ "$CMDV" = "0 1" ] && STOPPED=1
    [ "$SUSP" = "1" ] && STOPPED=1
    DAEMON=0
    pid=$(cat "$PIDFILE" 2>/dev/null)
    if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
      tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "charge_limit.sh" && DAEMON=1
    fi
    EFFMODE=$(cat "$EFFFILE" 2>/dev/null | tr -d ' \r\n')
    [ -z "$EFFMODE" ] && EFFMODE="$MODE"

    is_uint "$CUR" || CUR=0
    is_uint "$VOLT" || VOLT=0
    # 32 位算术防溢出：用 mA × mV = µW，再 /100000 得到 0.1W 单位
    POWER10=0
    [ "$VOLT" -gt 0 ] && POWER10=$(( (CUR / 1000) * (VOLT / 1000) / 100000 ))

    NOW=$(date +%s)
    FULL_DAYS_LEFT=0
    if [ "$FULL_ACTIVE" = "1" ]; then
      FULL_DAYS_LEFT=0
    elif is_uint "$FULL_LAST" && [ "$FULL_LAST" -gt 0 ]; then
      left=$(( FULL_LAST + FULL_INTERVAL_DAYS * 86400 - NOW ))
      if [ "$left" -gt 0 ]; then FULL_DAYS_LEFT=$(( (left + 86399) / 86400 )); fi
    fi

    # 充电历史统计
    SESS_COUNT=0; SESS_ENERGY=0; SESS_PEAK=0
    if [ -f "$SESSTAB" ]; then
      while IFS='|' read -r s_start s_end s_soc0 s_soc1 s_eng s_avg s_peak s_pts; do
        is_uint "$s_start" || continue
        SESS_COUNT=$((SESS_COUNT + 1))
        if is_uint "$s_eng"; then SESS_ENERGY=$((SESS_ENERGY + s_eng)); fi
        if is_uint "$s_peak" && [ "$s_peak" -gt "$SESS_PEAK" ]; then SESS_PEAK=$s_peak; fi
      done < "$SESSTAB"
    fi
    DEBUG_BYTES=0
    if [ -f "$DEBUGLOG" ]; then DEBUG_BYTES=$(wc -c < "$DEBUGLOG" 2>/dev/null | tr -d ' '); fi
    is_uint "$DEBUG_BYTES" || DEBUG_BYTES=0

    echo "ENABLED=$ENABLED;LIMIT=$LIMIT;HYSTERESIS=$HYSTERESIS;MODE=$MODE;EFFMODE=$EFFMODE;CAP=$CAP;STATUS=$STS;PLUGGED=$PLUG;STOPPED=$STOPPED;DAEMON=$DAEMON;CUR=$CUR;TEMP=$TEMP;VOLT=$VOLT;POWER10=$POWER10;NODECUR=$NODECUR;CUSTOM_POWER=$CUSTOM_POWER;CUSTOM_TIGHTEN=$CUSTOM_TIGHTEN;CUSTOM_RELAX=$CUSTOM_RELAX;CUSTOM_SPAN10=$CUSTOM_SPAN10;CUSTOM_MIN_POWER=$CUSTOM_MIN_POWER;NIGHT_ENABLED=$NIGHT_ENABLED;NIGHT_START=$NIGHT_START;NIGHT_END=$NIGHT_END;NIGHT_MODE=$NIGHT_MODE;FULL_ENABLED=$FULL_ENABLED;FULL_INTERVAL_DAYS=$FULL_INTERVAL_DAYS;FULL_ACTIVE=$FULL_ACTIVE;FULL_DAYS_LEFT=$FULL_DAYS_LEFT;DEBUG=$DEBUG;DEBUG_BYTES=$DEBUG_BYTES;DEBUG_MAX=$DEBUG_MAX;SESS_COUNT=$SESS_COUNT;SESS_ENERGY=$SESS_ENERGY;SESS_PEAK=$SESS_PEAK;SAMPLE_S=$SAMPLE_S;KEEP=$MAX_SESS;POLL_SEC=$POLL_SEC;STOP_METHOD=$STOP_METHOD;SUSPENDED=$SUSP"
    ;;

  set)
    key="$2"; val="$3"
    case "$key" in
      LIMIT)
        is_uint "$val" || { echo "ERR: LIMIT 必须是 0-100 的数字"; exit 1; }
        [ "$val" -gt 100 ] && val=100
        LIMIT="$val" ;;
      HYSTERESIS)
        is_uint "$val" || { echo "ERR: HYSTERESIS 必须是 0-30 的数字"; exit 1; }
        [ "$val" -gt 30 ] && val=30
        HYSTERESIS="$val" ;;
      ENABLED)
        [ "$val" = "0" ] && ENABLED=0 || ENABLED=1; val="$ENABLED" ;;
      MODE)
        case "$val" in conservative|official|turbo|custom) MODE="$val" ;; *) echo "ERR: 未知模式 $val"; exit 1 ;; esac ;;
      CUSTOM_POWER)
        is_uint "$val" || { echo "ERR: 功率必须是 3-100 的数字"; exit 1; }
        [ "$val" -lt 3 ] && val=3; [ "$val" -gt 100 ] && val=100
        CUSTOM_POWER="$val" ;;
      CUSTOM_TIGHTEN)
        is_uint "$val" || { echo "ERR: 温度必须是 35-48 的数字"; exit 1; }
        [ "$val" -lt 35 ] && val=35; [ "$val" -gt 48 ] && val=48
        CUSTOM_TIGHTEN="$val"
        if [ "$CUSTOM_RELAX" -ge "$CUSTOM_TIGHTEN" ]; then CUSTOM_RELAX=$((CUSTOM_TIGHTEN - 1)); fi
        val="$CUSTOM_TIGHTEN" ;;
      CUSTOM_RELAX)
        is_uint "$val" || { echo "ERR: 温度必须是数字"; exit 1; }
        [ "$val" -ge "$CUSTOM_TIGHTEN" ] && val=$((CUSTOM_TIGHTEN - 1))
        [ "$val" -lt 25 ] && val=25
        CUSTOM_RELAX="$val" ;;
      CUSTOM_SPAN10)
        is_uint "$val" || { echo "ERR: 温区必须是数字"; exit 1; }
        [ "$val" -lt 5 ] && val=5; [ "$val" -gt 50 ] && val=50
        CUSTOM_SPAN10="$val" ;;
      CUSTOM_MIN_POWER)
        is_uint "$val" || { echo "ERR: 最低功率必须是数字"; exit 1; }
        [ "$val" -lt 1 ] && val=1; [ "$val" -gt 50 ] && val=50
        CUSTOM_MIN_POWER="$val" ;;
      NIGHT_ENABLED)
        [ "$val" = "0" ] && NIGHT_ENABLED=0 || NIGHT_ENABLED=1; val="$NIGHT_ENABLED" ;;
      NIGHT_START)
        valid_hm "$val" || { echo "ERR: 时间格式应为 HH:MM"; exit 1; }
        NIGHT_START="$val" ;;
      NIGHT_END)
        valid_hm "$val" || { echo "ERR: 时间格式应为 HH:MM"; exit 1; }
        NIGHT_END="$val" ;;
      NIGHT_MODE)
        case "$val" in conservative|official|turbo|custom) NIGHT_MODE="$val" ;; *) echo "ERR: 未知模式 $val"; exit 1 ;; esac ;;
      FULL_ENABLED)
        [ "$val" = "0" ] && FULL_ENABLED=0 || FULL_ENABLED=1; val="$FULL_ENABLED" ;;
      FULL_INTERVAL_DAYS)
        is_uint "$val" || { echo "ERR: 天数必须是 1-365 的数字"; exit 1; }
        [ "$val" -lt 1 ] && val=1; [ "$val" -gt 365 ] && val=365
        FULL_INTERVAL_DAYS="$val" ;;
      FULL_NOW)
        FULL_ENABLED=1; FULL_ACTIVE=1; val=1 ;;
      FULL_CANCEL)
        # 取消本次校准，并把计时重置为现在，避免因“已到期”下一个循环立刻重新触发
        FULL_ACTIVE=0; FULL_LAST=$(date +%s); val=0 ;;
      FULL_RESET_TIMER)
        FULL_LAST=$(date +%s); FULL_ACTIVE=0; val="$FULL_LAST" ;;
      POLL_SEC)
        is_uint "$val" || { echo "ERR: 轮询间隔必须是 1-60 的整数（秒）"; exit 1; }
        [ "$val" -lt 1 ] && val=1; [ "$val" -gt 60 ] && val=60
        POLL_SEC="$val" ;;
      STOP_METHOD)
        case "$val" in auto|cmd|suspend|both) STOP_METHOD="$val" ;; *) echo "ERR: 未知停充方式 $val"; exit 1 ;; esac ;;
      DEBUG)
        [ "$val" = "1" ] && DEBUG=1 || DEBUG=0; val="$DEBUG" ;;
      *)
        echo "ERR: 未知参数 $key"; exit 1 ;;
    esac
    save_conf
    if [ "$key" != "DEBUG" ]; then
      echo "$(date '+%m-%d %H:%M:%S') config: $key=$val" >> "$LOGFILE" 2>/dev/null
      sz=$(wc -c < "$LOGFILE" 2>/dev/null)
      case "$sz" in
        ''|*[!0-9]*) ;;
        *) if [ "$sz" -gt 262144 ]; then
             tail -c 131072 "$LOGFILE" > "$LOGFILE.tmp" 2>/dev/null && mv -f "$LOGFILE.tmp" "$LOGFILE" 2>/dev/null
           fi ;;
      esac
    fi
    echo "OK $key=$val"
    ;;
  log)
    tail -n 120 "$LOGFILE" 2>/dev/null | tr '\n' '|'
    echo
    ;;
  sessions)
    NOW=$(date +%s)
    cur="0|0|0|0|0|0|0|0|0"
    if [ -f "$CURTAB" ]; then
      read -r _mt c_start c_soc0 c_peak c_eng c_psum c_pn c_pts c_last < "$CURTAB" 2>/dev/null
      if is_uint "$c_start"; then
        lastline=$(tail -n 1 "$CURTAB" 2>/dev/null)
        c_soc=$(echo "$lastline" | cut -d' ' -f2)
        is_uint "$c_soc" || c_soc=$c_soc0
        is_uint "$c_soc0" || c_soc0=0
        is_uint "$c_eng" || c_eng=0
        is_uint "$c_peak" || c_peak=0
        is_uint "$c_pts" || c_pts=0
        c_avg=0
        if is_uint "$c_psum" && is_uint "$c_pn" && [ "$c_pn" -gt 0 ]; then c_avg=$(( c_psum / c_pn )); fi
        cur="1|$c_start|$NOW|$c_soc0|$c_soc|$c_eng|$c_avg|$c_peak|$c_pts"
      fi
    fi
    if [ -f "$SESSTAB" ]; then
      awk -F'|' -v cur="$cur" 'BEGIN{printf "%s", cur} {a[NR]=$0} END{for(i=NR;i>=1;i--) printf "||0|%s", a[i]}' "$SESSTAB"
    else
      printf '%s' "$cur"
    fi
    echo
    ;;
  session)
    id="$2"
    is_uint "$id" || { echo "ERR: 无效的记录编号"; exit 1; }
    f="$SESSDIR/$id.tsv"
    if [ ! -f "$f" ] && [ -f "$CURTAB" ]; then
      cid=$(head -n 1 "$CURTAB" 2>/dev/null | cut -d' ' -f2)
      if [ "$cid" = "$id" ]; then f="$CURTAB"; fi
    fi
    [ -f "$f" ] || { echo "ERR: 找不到这条充电记录"; exit 1; }
    awk 'NR>1 && NF>=4 { printf "%s,%s,%s,%s;", $1,$2,$3,$4 }' "$f"
    echo
    ;;
  export)
    SELF="$0"
    stamp=$(date +%Y%m%d-%H%M%S)
    tmp="$DATADIR/.diag.tmp"
    {
      echo "充电控制 charge_limit 诊断报告"
      echo "生成时间: $(date '+%Y-%m-%d %H:%M:%S')"
      echo
      echo "=== 设备 ==="
      echo "型号: $(getprop ro.product.model) ($(getprop ro.product.brand) $(getprop ro.product.device))"
      echo "系统: Android $(getprop ro.build.version.release) / $(getprop ro.build.display.id)"
      echo "内核: $(uname -r)"
      echo "KernelSU: $(/data/adb/ksu/bin/ksud -V 2>/dev/null | head -n 1)"
      echo
      echo "=== 状态 ==="
      sh "$SELF" status 2>/dev/null | tr ';' '\n'
      echo
      echo "=== 配置 ==="
      cat "$CONF" 2>/dev/null
      echo
      echo "=== 节点 ==="
      echo "current_cmd: $(cat "$CMD" 2>/dev/null)"
      echo "constant_charge_current: $(cat "$CCC" 2>/dev/null)"
      echo "capacity: $(cat "$BAT/capacity" 2>/dev/null)"
      echo "temp: $(cat "$BAT/temp" 2>/dev/null)"
      echo "voltage_now: $(cat "$BAT/voltage_now" 2>/dev/null)"
      echo "current_now: $(cat "$BAT/current_now" 2>/dev/null)"
      echo "usb/online: $(cat "$USB/online" 2>/dev/null)"
      echo
      echo "=== 充电历史 ==="
      cat "$SESSTAB" 2>/dev/null
      echo
      echo "=== 最近事件（最近 150 行运行日志） ==="
      tail -n 150 "$LOGFILE" 2>/dev/null
      echo
      echo "=== 调试日志（最近 100 行） ==="
      tail -n 100 "$DEBUGLOG" 2>/dev/null
    } > "$tmp" 2>/dev/null
    dst="/sdcard/Download/charge_limit_diag_$stamp.txt"
    if cp "$tmp" "$dst" 2>/dev/null; then
      rm -f "$tmp" 2>/dev/null
      echo "$dst"
    else
      dst="$DATADIR/diag_$stamp.txt"
      mv -f "$tmp" "$dst" 2>/dev/null
      echo "$dst"
    fi
    ;;
  clear)
    : > "$LOGFILE" 2>/dev/null
    : > "$DEBUGLOG" 2>/dev/null
    : > "$SESSTAB" 2>/dev/null
    rm -f "$DATADIR"/diag_*.txt "$DATADIR"/.diag.tmp 2>/dev/null
    for f in "$SESSDIR"/*.tsv; do
      [ -f "$f" ] || continue
      case "$f" in */cur.tsv) continue ;; esac
      rm -f "$f"
    done
    echo "OK cleared"
    ;;
  *)
    echo "ERR: usage: webui.sh status | set KEY VAL | log | sessions | session ID | export | clear"
    exit 1
    ;;
esac