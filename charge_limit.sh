#!/system/bin/sh
# ============================================================
# 充电上限控制 · 充电功率/温度控制守护进程  v2.5  (MT6895 / REDMI K50)
#
# 执行器（均已在本机实测验证）：
#   A. 充电开关(旁路式): /proc/mtk_battery_cmd/current_cmd   "0 1"=停充(保留旁路) "0 0"=恢复
#   B. 电流上限: /sys/class/power_supply/battery/constant_charge_current (µA)
#   C. 硬切输入: /sys/class/power_supply/battery/input_suspend   1=真正切断充电输入
#
# v2.5 修复（针对"到上限仍在充电/停止状态被清掉"）：
#   1) 停充方式 STOP_METHOD=auto|cmd|suspend|both。auto 先走旁路式 cmd，若检测到
#      电池仍在充电(大电流)或电量反涨 2% 以上，自动升级为 input_suspend=1 硬切并写日志。
#      （原 v2.4 只有 cmd，在低电量快充/充电泵工作段会被系统绕过，实测 60%→100%）
#   2) 拔线判定加双条件 + 去抖：usb/ac/wireless online 全 0 时再看 VBUS 电压，
#      并要求连续 3 拍都判定为离开才记一条日志；不再无条件写 "0 0" 清停止状态。
#      （原 v2.4 一抖动就 unplugged -> clear stop state，形成 停-清-充-停 抖动）
#   3) input_suspend=1 会让 usb/online 变 0，is_plugged 用 VBUS 电压兜底，
#      避免"自己挂起输入后被误判成拔线"。
#
# 功能：
#   1) 充电上限 0-100%（+迟滞，到上限停充，回落恢复）
#   2) 四模式：conservative 保守 / official 官方 / turbo 极速 / custom 自定义
#   3) 充电功率上限（W → 电流）与 温度闭环降速（开始降速温度/恢复温度/降速温区/降到最低）
#   4) 夜间模式：定时段自动切到指定模式
#   5) 满充校准：每 N 天自动充满一次 100% 后恢复上限
#   6) 充电历史：每次插电自动记一次（每 10 秒采样温度/功率/电量，最多 60 次）
#   7) 调试模式：DEBUG=1 时每拍写入 debug.log（2MB 上限，超出丢最旧一半）
#   8) 主循环轮询间隔 POLL_SEC 可调（1-60 秒，默认 3，WebUI 可改，每轮重读即生效）
# ============================================================

MODDIR=${0%/*}
case "$MODDIR" in
  ""|/|*/charge_limit.sh) MODDIR=/data/adb/modules/charge_limit ;;
esac

DATADIR=/data/adb/charge_limit
CONF="$DATADIR/config.conf"
LOG="$DATADIR/charge_limit.log"
PIDFILE="$DATADIR/daemon.pid"
RECHECK="$DATADIR/recheck"
STATE="$DATADIR/state"
EFFFILE="$DATADIR/effmode"
CMD=/proc/mtk_battery_cmd/current_cmd
BAT=/sys/class/power_supply/battery
USB=/sys/class/power_supply/usb
CCC="$BAT/constant_charge_current"
SUSP="$BAT/input_suspend"
MAX_CUR=22000000
MIN_CUR=700000
SESSDIR="$DATADIR/sessions"
SESSTAB="$DATADIR/sessions.tsv"
CURTAB="$SESSDIR/cur.tsv"
DEBUGLOG="$DATADIR/debug.log"
SAMPLE_S=10
MAX_SESS=60
DEBUG_MAX=2097152

mkdir -p "$DATADIR" "$SESSDIR" 2>/dev/null

# 单实例保护
if [ -f "$PIDFILE" ]; then
  old=$(cat "$PIDFILE" 2>/dev/null)
  if [ -n "$old" ] && [ "$old" != "$$" ] && [ -d "/proc/$old" ]; then
    if tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null | grep -q "charge_limit.sh"; then
      exit 0
    fi
  fi
fi
echo $$ > "$PIDFILE"

log() {
  echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG" 2>/dev/null
  sz=$(wc -c < "$LOG" 2>/dev/null)
  case "$sz" in
    ''|*[!0-9]*) ;;
    *) if [ "$sz" -gt 262144 ]; then
         tail -c 131072 "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG" 2>/dev/null
       fi ;;
  esac
}

default_conf() {
  cat > "$CONF" <<'EOF'
# 充电上限控制 —— 配置文件（也可用 KernelSU WebUI 修改）
# 总开关
ENABLED=1
# 充电上限 0-100 (100=不限制)
LIMIT=80
# 迟滞：电量降到 LIMIT-HYSTERESIS 时恢复充电
HYSTERESIS=3
# 模式: conservative=保守  official=官方  turbo=极速  custom=自定义
MODE=custom
# 自定义模式参数
CUSTOM_POWER=100
CUSTOM_TIGHTEN=43
CUSTOM_RELAX=41
CUSTOM_SPAN10=20
CUSTOM_MIN_POWER=3
# 夜间模式
NIGHT_ENABLED=0
NIGHT_START=23:00
NIGHT_END=07:00
NIGHT_MODE=conservative
# 满充校准
FULL_ENABLED=1
FULL_INTERVAL_DAYS=30
FULL_LAST=0
FULL_ACTIVE=0
# 调试模式 (1=每拍决策写入 debug.log)
DEBUG=0
# 守护进程轮询间隔（秒，1-60，默认 3）
POLL_SEC=3
# 停充方式: auto=先旁路式停充，无效自动硬切输入(推荐) / cmd=仅旁路式 / suspend=仅硬切输入 / both=两者都用
STOP_METHOD=auto
EOF
}

is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

read_conf() {
  ENABLED=1; LIMIT=80; HYSTERESIS=3; MODE=custom
  CUSTOM_POWER=100; CUSTOM_TIGHTEN=43; CUSTOM_RELAX=41; CUSTOM_SPAN10=20; CUSTOM_MIN_POWER=3
  NIGHT_ENABLED=0; NIGHT_START=23:00; NIGHT_END=07:00; NIGHT_MODE=conservative
  FULL_ENABLED=1; FULL_INTERVAL_DAYS=30; FULL_LAST=0; FULL_ACTIVE=0; DEBUG=0; POLL_SEC=3; STOP_METHOD=auto
  if [ -f "$CONF" ]; then
    while IFS='=' read -r k v; do
      v=${v%%#*}
      v=$(echo "$v" | tr -d ' \t\r')
      case "$k" in
        ENABLED) ENABLED="$v" ;;
        LIMIT) LIMIT="$v" ;;
        HYSTERESIS) HYSTERESIS="$v" ;;
        MODE) MODE="$v" ;;
        CUSTOM_POWER) CUSTOM_POWER="$v" ;;
        CUSTOM_TIGHTEN) CUSTOM_TIGHTEN="$v" ;;
        CUSTOM_RELAX) CUSTOM_RELAX="$v" ;;
        CUSTOM_SPAN10) CUSTOM_SPAN10="$v" ;;
        CUSTOM_MIN_POWER) CUSTOM_MIN_POWER="$v" ;;
        NIGHT_ENABLED) NIGHT_ENABLED="$v" ;;
        NIGHT_START) NIGHT_START="$v" ;;
        NIGHT_END) NIGHT_END="$v" ;;
        NIGHT_MODE) NIGHT_MODE="$v" ;;
        FULL_ENABLED) FULL_ENABLED="$v" ;;
        FULL_INTERVAL_DAYS) FULL_INTERVAL_DAYS="$v" ;;
        FULL_LAST) FULL_LAST="$v" ;;
        FULL_ACTIVE) FULL_ACTIVE="$v" ;;
        DEBUG) DEBUG="$v" ;;
        POLL_SEC) POLL_SEC="$v" ;;
        STOP_METHOD) STOP_METHOD="$v" ;;
      esac
    done < "$CONF"
  fi
  case "$ENABLED" in 0|1) ;; *) ENABLED=1 ;; esac
  is_uint "$LIMIT" || LIMIT=80; [ "$LIMIT" -gt 100 ] && LIMIT=100
  is_uint "$HYSTERESIS" || HYSTERESIS=3; [ "$HYSTERESIS" -gt 30 ] && HYSTERESIS=30
  case "$MODE" in conservative|official|turbo|custom) ;; *) MODE=custom ;; esac
  is_uint "$CUSTOM_POWER" || CUSTOM_POWER=100
  [ "$CUSTOM_POWER" -lt 3 ] && CUSTOM_POWER=3; [ "$CUSTOM_POWER" -gt 100 ] && CUSTOM_POWER=100
  is_uint "$CUSTOM_TIGHTEN" || CUSTOM_TIGHTEN=43
  [ "$CUSTOM_TIGHTEN" -lt 35 ] && CUSTOM_TIGHTEN=35; [ "$CUSTOM_TIGHTEN" -gt 48 ] && CUSTOM_TIGHTEN=48
  is_uint "$CUSTOM_RELAX" || CUSTOM_RELAX=41
  [ "$CUSTOM_RELAX" -ge "$CUSTOM_TIGHTEN" ] && CUSTOM_RELAX=$((CUSTOM_TIGHTEN - 1))
  [ "$CUSTOM_RELAX" -lt 25 ] && CUSTOM_RELAX=25
  is_uint "$CUSTOM_SPAN10" || CUSTOM_SPAN10=20
  [ "$CUSTOM_SPAN10" -lt 5 ] && CUSTOM_SPAN10=5; [ "$CUSTOM_SPAN10" -gt 50 ] && CUSTOM_SPAN10=50
  is_uint "$CUSTOM_MIN_POWER" || CUSTOM_MIN_POWER=3
  [ "$CUSTOM_MIN_POWER" -lt 1 ] && CUSTOM_MIN_POWER=1; [ "$CUSTOM_MIN_POWER" -gt 50 ] && CUSTOM_MIN_POWER=50
  [ "$CUSTOM_MIN_POWER" -gt "$CUSTOM_POWER" ] && CUSTOM_MIN_POWER="$CUSTOM_POWER"
  case "$NIGHT_ENABLED" in 0|1) ;; *) NIGHT_ENABLED=0 ;; esac
  case "$NIGHT_MODE" in conservative|official|turbo|custom) ;; *) NIGHT_MODE=conservative ;; esac
  case "$FULL_ENABLED" in 0|1) ;; *) FULL_ENABLED=1 ;; esac
  is_uint "$FULL_INTERVAL_DAYS" || FULL_INTERVAL_DAYS=30
  [ "$FULL_INTERVAL_DAYS" -lt 1 ] && FULL_INTERVAL_DAYS=1; [ "$FULL_INTERVAL_DAYS" -gt 365 ] && FULL_INTERVAL_DAYS=365
  is_uint "$FULL_LAST" || FULL_LAST=0
  case "$FULL_ACTIVE" in 0|1) ;; *) FULL_ACTIVE=0 ;; esac
  case "$DEBUG" in 0|1) ;; *) DEBUG=0 ;; esac
  is_uint "$POLL_SEC" || POLL_SEC=3
  [ "$POLL_SEC" -lt 1 ] && POLL_SEC=1; [ "$POLL_SEC" -gt 60 ] && POLL_SEC=60
  case "$STOP_METHOD" in auto|cmd|suspend|both) ;; *) STOP_METHOD=auto ;; esac
  # 老配置迁移：首次运行时把 STOP_METHOD 写进 config，方便 WebUI 显示与修改
  if [ -f "$CONF" ] && ! grep -q "^STOP_METHOD=" "$CONF" 2>/dev/null; then
    echo "STOP_METHOD=$STOP_METHOD" >> "$CONF" 2>/dev/null
  fi
}

set_conf() { # key value
  if grep -q "^$1=" "$CONF" 2>/dev/null; then
    sed -i "s|^$1=.*|$1=$2|" "$CONF" 2>/dev/null
  else
    echo "$1=$2" >> "$CONF" 2>/dev/null
  fi
}

read_cap() {
  c=$(cat "$BAT/capacity" 2>/dev/null | tr -d ' \t\r\n')
  case "$c" in ''|*[!0-9]*) echo -1 ;; *) echo "$c" ;; esac
}
read_temp() {  # 0.1°C, -1 if unknown
  t=$(cat "$BAT/temp" 2>/dev/null | tr -d ' \t\r\n-')
  case "$t" in ''|*[!0-9]*) echo -1 ;; *) echo "$t" ;; esac
}
read_volt() {
  v=$(cat "$BAT/voltage_now" 2>/dev/null | tr -d ' \t\r\n')
  case "$v" in ''|*[!0-9]*) echo -1 ;; *) echo "$v" ;; esac
}
read_vbus() {  # USB VBUS 电压（本机单位 10mV：4600=4.6V），-1 未知
  v=$(cat "$USB/voltage_now" 2>/dev/null | tr -d ' \t\r\n-')
  case "$v" in ''|*[!0-9]*) echo -1 ;; *) echo "$v" ;; esac
}
is_plugged() {
  # 1) 先看 online（usb/ac/wireless）
  for _p in usb ac wireless; do
    [ "$(cat "/sys/class/power_supply/$_p/online" 2>/dev/null | tr -d ' \t\r\n')" = "1" ] && return 0
  done
  # 2) 兜底：input_suspend=1 会把 usb/online 打成 0，但充电器仍接着 → VBUS 有电压(>=3.5V)
  #    真正拔线时 VBUS 归零，所以用电压区分"自己挂起"和"真的拔了"
  v=$(read_vbus)
  [ "$v" -ge 3500 ] && return 0
  return 1
}
is_stopped() { [ "$(cat "$CMD" 2>/dev/null)" = "0 1" ]; }
is_suspended() { [ "$(cat "$SUSP" 2>/dev/null | tr -d ' \t\r\n')" = "1" ]; }
charge_current() {  # 带符号电池电流：负=正在充电，正=放电/静止
  c=$(cat "$BAT/current_now" 2>/dev/null | tr -d ' \t\r\n')
  case "$c" in ''|*[!0-9-]*) echo 0 ;; *) echo "$c" ;; esac
}
write_stop() {  # 按 STOP_METHOD 停充；auto 先旁路，无效由 escalate 升级
  _m=${STOP_METHOD:-auto}
  _ok=0
  case "$_m" in
    suspend) ;;
    *) echo "0 1" > "$CMD" 2>/dev/null; sleep 1; is_stopped && _ok=1 ;;
  esac
  case "$_m" in
    suspend|both)
      echo 1 > "$SUSP" 2>/dev/null; sleep 1
      if is_suspended; then SUSPENDED=1; _ok=1; fi ;;
  esac
  [ "$_ok" = "1" ]
}
write_start() {
  echo "0 0" > "$CMD" 2>/dev/null
  [ -e "$SUSP" ] && echo 0 > "$SUSP" 2>/dev/null
  sleep 1
  SUSPENDED=0; VERIFY_MISS=0
  [ "$(cat "$CMD" 2>/dev/null)" = "0 0" ] && ! is_suspended
}
write_cur() { echo "$1" > "$CCC" 2>/dev/null; }

read_cur() {  # 电池电流绝对值 µA
  c=$(cat "$BAT/current_now" 2>/dev/null | tr -d ' \t\r\n-')
  case "$c" in ''|*[!0-9]*) echo 0 ;; *) echo "$c" ;; esac
}

debug_log() {
  [ "$DEBUG" = "1" ] || return 0
  echo "$(date '+%m-%d %H:%M:%S') $*" >> "$DEBUGLOG" 2>/dev/null
  sz=$(wc -c < "$DEBUGLOG" 2>/dev/null | tr -d ' ')
  case "$sz" in
    ''|*[!0-9]*) ;;
    *) if [ "$sz" -gt "$DEBUG_MAX" ]; then
         tail -c $((DEBUG_MAX / 2)) "$DEBUGLOG" > "$DEBUGLOG.tmp" 2>/dev/null && mv -f "$DEBUGLOG.tmp" "$DEBUGLOG" 2>/dev/null
       fi ;;
  esac
}

# 结束当前充电记录：写入 sessions.tsv（start|end|soc0|soc1|energy_mWh|avg_p10|peak_temp|points），
# 并把 cur.tsv 移入 sessions/<start>.tsv，超过 MAX_SESS 时删除最旧的
finish_session() {
  end_ts=$1
  [ -f "$CURTAB" ] || return 0
  read -r _mt m_start m_soc0 m_peak m_eng m_psum m_pn m_pts m_last < "$CURTAB" 2>/dev/null
  case "$m_start" in ''|*[!0-9]*) rm -f "$CURTAB"; return 0 ;; esac
  lastline=$(tail -n 1 "$CURTAB" 2>/dev/null)
  l_soc=$(echo "$lastline" | cut -d' ' -f2)
  l_p=$(echo "$lastline" | cut -d' ' -f4)
  case "$l_soc" in ''|*[!0-9]*) l_soc=$m_soc0 ;; esac
  case "$l_p" in ''|*[!0-9]*) l_p=0 ;; esac
  for _v in m_soc0 m_peak m_eng m_psum m_pn m_pts; do
    eval "case \"\$$_v\" in ''|*[!0-9]*) $_v=0 ;; esac"
  done
  case "$m_last" in ''|*[!0-9]*) m_last=$end_ts ;; esac
  [ "$end_ts" -lt "$m_last" ] && end_ts=$m_last
  dt=$(( end_ts - m_last )); [ "$dt" -gt 3600 ] && dt=3600
  m_eng=$(( m_eng + l_p * dt / 36 ))
  if [ "$dt" -ge 3 ]; then m_psum=$(( m_psum + l_p )); m_pn=$(( m_pn + 1 )); fi
  avg=0; [ "$m_pn" -gt 0 ] && avg=$(( m_psum / m_pn ))
  printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$m_start" "$end_ts" "$m_soc0" "$l_soc" "$m_eng" "$avg" "$m_peak" "$m_pts" >> "$SESSTAB"
  mv -f "$CURTAB" "$SESSDIR/$m_start.tsv" 2>/dev/null
  n=$(wc -l < "$SESSTAB" 2>/dev/null | tr -d ' ')
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  while [ "$n" -gt "$MAX_SESS" ]; do
    oid=$(head -n 1 "$SESSTAB" 2>/dev/null | cut -d'|' -f1)
    case "$oid" in ''|*[!0-9]*) oid=0 ;; esac
    [ "$oid" -gt 0 ] && rm -f "$SESSDIR/$oid.tsv"
    tail -n +2 "$SESSTAB" > "$SESSTAB.tmp" 2>/dev/null && mv -f "$SESSTAB.tmp" "$SESSTAB"
    n=$((n - 1))
  done
}

hm_to_min() {
  h=${1%%:*}; m=${1#*:}
  h=$(echo "$h" | sed 's/^0*//'); [ -z "$h" ] && h=0
  m=$(echo "$m" | sed 's/^0*//'); [ -z "$m" ] && m=0
  echo $(( h * 60 + m ))
}

[ -f "$CONF" ] || default_conf
read_conf

# 原始电流上限固定为节点原始值 22000000µA（释放限制时还原用）
RESTORE_CUR=$MAX_CUR
# my_cur=1 表示“本进程对节点动过手、需要负责还原”；0 表示没碰过（不干预系统自己的动态限流）。
# 启动时节点若已低于原值，视为上一次运行残留的限流 → 标 1，进入不限流/官方模式时负责还原一次。
node0=$(cat "$CCC" 2>/dev/null | tr -d ' \t\r\n')
my_cur=0
case "$node0" in ''|*[!0-9]*) ;; *) [ "$node0" -lt "$RESTORE_CUR" ] && my_cur=1 ;; esac

stopped=0
is_stopped && stopped=1
SUSPENDED=0
is_suspended && SUSPENDED=1
UNPLUG_MISS=0
VERIFY_MISS=0
STOP_CAP=-1
PLUG_PREV=1

effmode=""
thermal_w=-1
last_tgt=-1
last_thermal_log=-1

log "daemon start (pid $$) v2.5 limit=$LIMIT hyst=$HYSTERESIS enabled=$ENABLED mode=$MODE restore_cur=$RESTORE_CUR poll=$POLL_SEC stopmethod=$STOP_METHOD stopped=$stopped suspended=$SUSPENDED"

while true; do
  read_conf
  now=$(date +%s)
  cap=$(read_cap)
  temp_d=$(read_temp)
  volt=$(read_volt)
  plugged=0; is_plugged && plugged=1
  REPLUG=0
  if [ "$plugged" = "1" ] && [ "$PLUG_PREV" = "0" ]; then REPLUG=1; UNPLUG_MISS=0; fi
  aw=-1; tgt=-1

  # ---------- 充电历史记录（每次插电自动记一次，每 SAMPLE_S 秒采一个点） ----------
  if [ "$plugged" = "1" ]; then
    p10=0
    if [ "$volt" -gt 0 ]; then
      cur_for_p=$(read_cur)
      p10=$(( (cur_for_p / 1000) * (volt / 1000) / 100000 ))
    fi
    c_soc=$cap; [ "$c_soc" -lt 0 ] && c_soc=0
    c_temp=$temp_d; [ "$c_temp" -lt 0 ] && c_temp=0
    m_start=""
    if [ -f "$CURTAB" ]; then
      read -r _mt m_start m_soc0 m_peak m_eng m_psum m_pn m_pts m_last < "$CURTAB" 2>/dev/null
      case "$m_start" in ''|*[!0-9]*) rm -f "$CURTAB"; m_start="" ;; esac
      if [ -n "$m_start" ]; then
        for _v in m_soc0 m_peak m_eng m_psum m_pn m_pts m_last; do
          eval "case \"\$$_v\" in ''|*[!0-9]*) $_v=0 ;; esac"
        done
        # 长时间中断（重启、守护停过）→ 旧记录按最后采样时间收尾，重开新的一次
        if [ "$m_last" -gt 0 ] && [ $(( now - m_last )) -gt 1800 ]; then
          finish_session "$m_last"
          m_start=""
        fi
      fi
    fi
    if [ -z "$m_start" ]; then
      mkdir -p "$SESSDIR" 2>/dev/null
      printf 'M %s %s %s %s %s %s %s %s\n' "$now" "$c_soc" "$c_temp" 0 "$p10" 1 1 "$now" > "$CURTAB"
      printf '%s %s %s %s\n' "$now" "$c_soc" "$c_temp" "$p10" >> "$CURTAB"
    else
      gap=$(( now - m_last ))
      if [ "$gap" -ge "$SAMPLE_S" ]; then
        m_eng=$(( m_eng + p10 * gap / 36 ))
        m_psum=$(( m_psum + p10 )); m_pn=$(( m_pn + 1 ))
        [ "$c_temp" -gt "$m_peak" ] && m_peak=$c_temp
        m_pts=$(( m_pts + 1 ))
        { printf 'M %s %s %s %s %s %s %s %s\n' "$m_start" "$m_soc0" "$m_peak" "$m_eng" "$m_psum" "$m_pn" "$m_pts" "$now"
          tail -n +2 "$CURTAB" 2>/dev/null
          printf '%s %s %s %s\n' "$now" "$c_soc" "$c_temp" "$p10"
        } > "$CURTAB.tmp" && mv -f "$CURTAB.tmp" "$CURTAB"
      fi
    fi
  elif [ -f "$CURTAB" ]; then
    finish_session "$now"
  fi

  # 首次运行初始化满充计时
  if [ "$FULL_ENABLED" = "1" ] && [ "$FULL_LAST" = "0" ]; then
    FULL_LAST=$now; set_conf FULL_LAST "$now"
  fi

  # ---------- 夜间模式 → 生效模式 ----------
  nmode="$MODE"
  if [ "$NIGHT_ENABLED" = "1" ] && [ "$MODE" != "official" ]; then
    s=$(hm_to_min "$NIGHT_START"); e=$(hm_to_min "$NIGHT_END")
    nh=$(date +%H); nm=$(date +%M); nh=${nh#0}; nm=${nm#0}
    nmin=$(( ${nh:-0} * 60 + ${nm:-0} ))
    if [ "$s" -le "$e" ]; then
      [ "$nmin" -ge "$s" ] && [ "$nmin" -lt "$e" ] && nmode="$NIGHT_MODE"
    else
      { [ "$nmin" -ge "$s" ] || [ "$nmin" -lt "$e" ]; } && nmode="$NIGHT_MODE"
    fi
  fi
  if [ "$nmode" != "$effmode" ]; then
    log "mode -> $nmode (base=$MODE night=$NIGHT_ENABLED)"
    effmode="$nmode"
    thermal_w=-1; last_tgt=-1; last_thermal_log=-1
    echo "$effmode" > "$EFFFILE" 2>/dev/null
  fi

  # ---------- 满充校准 ----------
  if [ "$FULL_ENABLED" != "1" ] && [ "$FULL_ACTIVE" = "1" ]; then
    FULL_ACTIVE=0; set_conf FULL_ACTIVE 0; log "full calibration cancelled (disabled)"
  fi
  if [ "$FULL_ENABLED" = "1" ] && [ "$FULL_ACTIVE" = "0" ] && [ "$plugged" = "1" ]; then
    if [ $(( now - FULL_LAST )) -ge $(( FULL_INTERVAL_DAYS * 86400 )) ]; then
      FULL_ACTIVE=1; set_conf FULL_ACTIVE 1; log "full calibration start (every ${FULL_INTERVAL_DAYS}d)"
    fi
  fi
  if [ "$FULL_ACTIVE" = "1" ] && [ "$cap" -ge 100 ]; then
    FULL_ACTIVE=0; set_conf FULL_ACTIVE 0; set_conf FULL_LAST "$now"
    log "full calibration done: reached 100% -> limit restored"
  fi

  # ---------- 充电上限（停充/恢复） ----------
  if [ "$ENABLED" != "1" ]; then
    if [ "$stopped" = "1" ] || is_stopped; then
      write_start && log "DISABLED -> resume charging"
      stopped=0
    fi
  elif [ "$plugged" != "1" ]; then
    # v2.5：不再无条件清停止状态。线上信号抖动（含自己挂起输入、快充握手）会让
    # usb/online 短暂为 0，旧逻辑立刻写 "0 0" 放充，形成 停-清-充-停 抖动并漏充。
    if [ "$stopped" = "1" ] || is_stopped || [ "$SUSPENDED" = "1" ]; then
      UNPLUG_MISS=$((UNPLUG_MISS + 1))
      if [ "$UNPLUG_MISS" = "3" ]; then
        log "plug signal lost x3 (cap=${cap}%, stop=$stopped susp=$SUSPENDED) -> keep STOP state, no auto-resume"
      fi
    else
      UNPLUG_MISS=0
    fi
  elif [ "$FULL_ACTIVE" = "1" ]; then
    if [ "$stopped" = "1" ] || is_stopped; then
      write_start && log "full calibration -> charging to 100%"
      stopped=0
    fi
  elif [ "$LIMIT" -ge 100 ]; then
    if [ "$stopped" = "1" ] || is_stopped; then
      write_start && log "LIMIT=100 -> resume charging"
      stopped=0
    fi
  elif [ "$cap" -ge 0 ]; then
    if [ "$stopped" = "0" ]; then
      if [ "$cap" -ge "$LIMIT" ]; then
        if write_stop; then
          stopped=1
          STOP_CAP=$cap
          VERIFY_MISS=0
          log "cap=${cap}% >= limit=${LIMIT}% -> STOP charging (method=$STOP_METHOD susp=$SUSPENDED)"
        fi
      fi
    else
      low=$((LIMIT - HYSTERESIS)); [ "$low" -lt 0 ] && low=0
      if [ -f "$RECHECK" ]; then
        rm -f "$RECHECK" 2>/dev/null
        if [ "$cap" -lt "$LIMIT" ]; then
          if write_start; then
            stopped=0
            log "recheck: cap=${cap}% < new limit=${LIMIT}% -> RESUME charging"
          fi
        fi
      fi
      if [ "$stopped" = "1" ]; then
        if [ "$REPLUG" = "1" ] && [ "$cap" -lt "$LIMIT" ]; then
          if write_start; then
            stopped=0
            log "replugged at cap=${cap}% < limit=${LIMIT}% -> RESUME charging"
          fi
        elif [ "$cap" -le "$low" ]; then
          if write_start; then
            stopped=0
            log "cap=${cap}% <= resume=${low}% -> RESUME charging"
          fi
        fi
      fi
      if [ "$stopped" = "1" ]; then
        # ---- v2.5 停充有效性校验 + 自动升级 ----
        raw=$(charge_current)
        # 方式从硬切切回 cmd：主动释放 input_suspend，回到旁路式
        if [ "$SUSPENDED" = "1" ] && [ "$STOP_METHOD" = "cmd" ]; then
          echo 0 > "$SUSP" 2>/dev/null; sleep 1
          SUSPENDED=0; VERIFY_MISS=0
          write_stop >/dev/null 2>&1
          log "stop method -> cmd: release input_suspend, back to bypass (cap=${cap}%)"
          raw=$(charge_current)
        fi
        # 方式要求硬切但当前只在旁路：补上硬切
        if [ "$SUSPENDED" = "0" ] && { [ "$STOP_METHOD" = "suspend" ] || [ "$STOP_METHOD" = "both" ]; }; then
          echo 1 > "$SUSP" 2>/dev/null; sleep 1
          if is_suspended; then
            SUSPENDED=1
            log "apply input_suspend=1 (method=$STOP_METHOD) cap=${cap}%"
          fi
          raw=$(charge_current)
        fi
        if [ "$SUSPENDED" = "1" ]; then
          # 已硬切输入：若被系统解除则重申
          if ! is_suspended; then
            echo 1 > "$SUSP" 2>/dev/null
            SUSPENDED=1
            log "re-assert input_suspend=1 (was cleared by system) cap=${cap}%"
          fi
        else
          [ "$raw" -lt -200000 ] && VERIFY_MISS=$((VERIFY_MISS + 1)) || VERIFY_MISS=0
          rose=0
          [ "$STOP_CAP" -ge 0 ] && [ $((cap - STOP_CAP)) -ge 2 ] && rose=1
          if [ "$VERIFY_MISS" -ge 2 ] || [ "$rose" = "1" ]; then
            echo 1 > "$SUSP" 2>/dev/null; sleep 1
            if is_suspended; then
              SUSPENDED=1
              log "STOP ineffective (cur=${raw}uA cap=${cap}% stop_at=${STOP_CAP}% rose=$rose) -> escalate to input_suspend=1"
            else
              log "STOP ineffective (cur=${raw}uA cap=${cap}%) but input_suspend write failed"
            fi
            VERIFY_MISS=0; STOP_CAP=$cap
          elif ! is_stopped; then
            if write_stop; then log "re-assert STOP (current_cmd was reset by system) cap=${cap}%"; fi
          fi
        fi
      fi
    fi
  fi

  # ---------- 电流上限 / 温度降速 ----------
  if [ "$ENABLED" != "1" ] || [ "$plugged" != "1" ] || [ "$effmode" = "official" ]; then
    # 释放：仅当本进程对节点动过手(my_cur=1)才还原一次，否则不碰节点（避免干扰系统自身的动态限流）
    if [ "$my_cur" = "1" ]; then
      node=$(cat "$CCC" 2>/dev/null | tr -d ' \t\r\n')
      case "$node" in ''|*[!0-9]*) node=0 ;; esac
      if [ "$node" -lt "$RESTORE_CUR" ]; then
        write_cur "$RESTORE_CUR"
        log "release current limit -> $RESTORE_CUR (enabled=$ENABLED plug=$plugged mode=$effmode, node was $node)"
      fi
      my_cur=0
    fi
    thermal_w=-1; last_tgt=-1; last_thermal_log=-1
  elif [ "$stopped" = "0" ] && [ "$cap" -ge 0 ]; then
    case "$effmode" in
      conservative) PW=12; TG=380; RL=360; SP=20; MP=3 ;;
      turbo)        PW=100; TG=440; RL=420; SP=15; MP=10 ;;
      custom)       PW=$CUSTOM_POWER; TG=$((CUSTOM_TIGHTEN * 10)); RL=$((CUSTOM_RELAX * 10)); SP=$CUSTOM_SPAN10; MP=$CUSTOM_MIN_POWER ;;
      *)            PW=100; TG=9990; RL=9000; SP=10; MP=3 ;;
    esac

    # 温度闭环（带迟滞：温度回落到 RL 以下才恢复到 PW）
    if [ "$temp_d" -ge 0 ]; then
      if [ "$temp_d" -ge "$TG" ]; then
        over=$(( temp_d - TG ))
        if [ "$over" -ge "$SP" ] || [ "$SP" -le 0 ]; then
          thermal_w=$MP
        else
          aw=$(( PW - (PW - MP) * over / SP ))
          [ "$aw" -lt "$MP" ] && aw=$MP
          thermal_w=$aw
        fi
      elif [ "$temp_d" -le "$RL" ]; then
        thermal_w=$PW
      else
        [ "$thermal_w" -lt 0 ] && thermal_w=$PW
      fi
      aw=$thermal_w
      [ "$aw" -gt "$PW" ] && aw=$PW
      if [ "$last_thermal_log" != "$aw" ]; then
        if [ "$aw" -lt "$PW" ]; then
          log "thermal: temp=$((temp_d / 10)).$((temp_d % 10))C >= $((TG / 10))C -> power cap ${aw}W"
        elif [ "$last_thermal_log" != "-1" ] && [ "$last_thermal_log" -lt "$PW" ]; then
          log "thermal: cool (temp=$((temp_d / 10)).$((temp_d % 10))C) -> power cap restored ${PW}W"
        fi
        last_thermal_log=$aw
      fi
    else
      aw=$PW
    fi

    # 功率(W) -> 电流(µA)；aw>=100W 视为不限流：若之前限过流则还原一次，此后不再碰节点
    if [ "$aw" -ge 100 ] || [ "$volt" -le 0 ]; then
      if [ "$my_cur" = "1" ]; then
        node=$(cat "$CCC" 2>/dev/null | tr -d ' \t\r\n')
        case "$node" in ''|*[!0-9]*) node=0 ;; esac
        if [ "$node" -lt "$RESTORE_CUR" ]; then
          write_cur "$RESTORE_CUR"
          log "current limit released (unlimited) -> $RESTORE_CUR (node was $node)"
        fi
        my_cur=0; last_tgt=-1
      fi
    else
      # 注意：Android 的 mksh 算术是 32 位，aw*1e12 会溢出；先算 mA 再乘 1000
      mv=$(( volt / 1000 ))
      [ "$mv" -le 0 ] && mv=4000
      tgt=$(( aw * 1000000 / mv * 1000 ))
      [ "$tgt" -gt "$MAX_CUR" ] && tgt=$MAX_CUR
      [ "$tgt" -lt "$MIN_CUR" ] && tgt=$MIN_CUR

      node=$(cat "$CCC" 2>/dev/null | tr -d ' \t\r\n')
      case "$node" in ''|*[!0-9]*) node=-1 ;; esac
      if [ "$node" -ge 0 ]; then
        diff=$(( node - tgt )); [ "$diff" -lt 0 ] && diff=$(( 0 - diff ))
        thr=$(( tgt / 50 )); [ "$thr" -lt 50000 ] && thr=50000
        if [ "$diff" -gt "$thr" ]; then
          write_cur "$tgt"
          my_cur=1
          if [ "$last_tgt" != "$tgt" ]; then
            log "current cap -> ${aw}W (${tgt}uA, node was ${node}) mode=$effmode"
            last_tgt=$tgt
          fi
        fi
      fi
    fi
  fi

  if [ "$DEBUG" = "1" ]; then
    debug_log "tick cap=$cap temp=$temp_d volt=$volt plug=$plugged stop=$stopped susp=$SUSPENDED vmiss=$VERIFY_MISS stopcap=$STOP_CAP rawcur=$(charge_current) unplugmiss=$UNPLUG_MISS mode=$effmode aw=$aw tgt=$tgt node=$(cat "$CCC" 2>/dev/null | tr -d ' \t\r\n') cur=$(read_cur)"
  fi

  echo "$stopped" > "$STATE" 2>/dev/null
  PLUG_PREV=$plugged
  sleep "$POLL_SEC"
done