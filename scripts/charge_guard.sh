#!/system/bin/sh

XBT=/data/adb/modules/battery_tune_mc
. $XBT/scripts/common.sh

BAT=/sys/class/power_supply/battery
ONCE="$1"
LAST_ST=""
LAST_KEY=""
LAST_MISSING=""
LAST_VOLT=""
TICKS=0
SNAPSHOT_DONE=0

# ============================================================================

# ============================================================================

#

#

# ============================================================================
CG_GAP_DEFAULT=60

CG_LAST_TS="$XBT/state/cg_last_write_ts"

cg_gap_ok() {

  if [ -f "$XBT/state/apl_urgent" ]; then
    rm -f "$XBT/state/apl_urgent" 2>/dev/null
    log "charge_guard: APL 紧急通道放行（绕过 cg_min_write_gap）"
    return 0
  fi
  _gap=$(cfg_get cg_min_write_gap "$CG_GAP_DEFAULT")
  case "$_gap" in ''|*[!0-9]*) _gap=$CG_GAP_DEFAULT ;; esac
  [ "$_gap" -gt 0 ] 2>/dev/null || _gap=$CG_GAP_DEFAULT
  _lw=$(cat "$CG_LAST_TS" 2>/dev/null)
  case "$_lw" in ''|*[!0-9]*) _lw=0 ;; esac
  [ "$_lw" = "0" ] && return 0

  _now=$(date +%s)
  if [ "$_lw" -gt "$_now" ] 2>/dev/null; then
    rm -f "$CG_LAST_TS" 2>/dev/null
    return 0
  fi

  _diff=$((_now - _lw))
  case "$_diff" in ''|*[!0-9]*) return 0 ;; esac
  [ "$_diff" -ge "$_gap" ] && return 0
  return 1
}

cg_note_write() {
  date +%s > "$CG_LAST_TS" 2>/dev/null
}

cg_gap_left() {
  _gap=$(cfg_get cg_min_write_gap "$CG_GAP_DEFAULT")
  case "$_gap" in ''|*[!0-9]*) _gap=$CG_GAP_DEFAULT ;; esac
  _lw=$(cat "$CG_LAST_TS" 2>/dev/null)
  case "$_lw" in ''|*[!0-9]*) _lw=0 ;; esac
  [ "$_lw" = "0" ] && { echo 0; return; }
  _now=$(date +%s)

  [ "$_lw" -gt "$_now" ] 2>/dev/null && { echo 0; return; }
  _diff=$((_now - _lw))
  case "$_diff" in ''|*[!0-9]*) echo 0; return ;; esac
  _d=$((_gap - _diff))
  [ "$_d" -lt 0 ] && _d=0
  echo "$_d"
}

chg_state_cn() {
  case "$(cat "$BAT/status" 2>/dev/null)" in
    Full) echo "已充满" ;;
    *Charging*) echo "充电中" ;;
    Discharging) echo "放电中" ;;
    *) echo "未充电" ;;
  esac
}

policy_apply_once() {
  tw_update_latch
  case "$(cat "$BAT/status" 2>/dev/null)" in
    *Charging*|Full) ;;
    *)
      if [ "$(cat "$XBT/state/policy_suspended" 2>/dev/null)" = "1" ]; then
        echo 1 > "$XBT/state/policy_was_on" 2>/dev/null
      else
        rm -f "$XBT/state/policy_applied_ma" "$XBT/state/policy_wall_applied" 2>/dev/null
        echo 1 > "$XBT/state/policy_force" 2>/dev/null
        echo 1 > "$XBT/state/policy_was_on" 2>/dev/null
      fi
      return 0
      ;;
  esac
  _v=$(read_voltage_uv)
  case "$_v" in ''|*[!0-9]*) _v=4300000 ;; esac
  _want=$(policy_target_ma "$_v")
  case "$_want" in ''|*[!0-9]*) return 1 ;; esac

  _wall=$(cat "$XBT/state/tw_active" 2>/dev/null)
  case "$_wall" in 1) ;; *) _wall=0 ;; esac
  if policy_cut_want; then _cut=1; else _cut=0; fi
  _prev_cut=$(cat "$XBT/state/policy_suspended" 2>/dev/null)
  case "$_prev_cut" in 0|1) ;; *) _prev_cut="" ;; esac
  _force=0
  [ -f "$XBT/state/policy_force" ] && _force=1

  if policy_suspend_set "$_cut"; then
    _susp_ok=1
    if [ "$_cut" != "$_prev_cut" ]; then
      log "policy: suspend=${_cut} target=${_want}mA wall=${_wall} mode=$(dyn_mode) temp=$(cat "$BAT/temp" 2>/dev/null) soc=$(cat "$BAT/capacity" 2>/dev/null)"
    fi
  else
    _susp_ok=0
    log "policy: suspend helper unavailable, fallback target=${_want}mA"
  fi

  _applied_prev=$(cat "$XBT/state/policy_applied_ma" 2>/dev/null)
  _wall_prev=$(cat "$XBT/state/policy_wall_applied" 2>/dev/null)
  _need_curr=0
  if [ "$_force" = "1" ] || [ "$_prev_cut" = "1" ] ||
     [ "$_want" != "$_applied_prev" ] || [ "$_wall" != "$_wall_prev" ]; then
    _need_curr=1
  fi
  if [ "$_cut" = "0" ] || [ "$_susp_ok" != "1" ]; then
    if [ "$_need_curr" = "1" ]; then
      if [ "$_force" = "1" ] || [ "$_prev_cut" = "1" ] || cg_gap_ok; then
        if direct_set_current_ma "$_want" "$(thermal_target)" 0 >/dev/null 2>&1; then
          cg_note_write
          echo "$_want" > "$XBT/state/policy_applied_ma" 2>/dev/null
          [ "$_want" != "$_applied_prev" ] && log "policy: apply target=${_want}mA (was ${_applied_prev:-none})"
        else
          log "policy: apply failed target=${_want}mA"
        fi
      fi
    fi
  fi

  echo "$_wall" > "$XBT/state/policy_wall_applied" 2>/dev/null
  rm -f "$XBT/state/policy_force" "$XBT/state/tw_changed" 2>/dev/null
  echo 1 > "$XBT/state/policy_was_on" 2>/dev/null
  return 0
}

policy_restore() {
  policy_suspend_set 0
  rm -f "$XBT/state/policy_force" "$XBT/state/policy_applied_ma" \
        "$XBT/state/policy_wall_applied" "$XBT/state/tw_active" "$XBT/state/tw_changed" \
        "$XBT/state/dyn_cut" 2>/dev/null
  [ -f "$XBT/state/policy_was_on" ] || return 0
  rm -f "$XBT/state/policy_was_on" 2>/dev/null
  _base=$(tier_target_ma inf)
  case "$_base" in ''|*[!0-9]*) return 0 ;; esac
  direct_set_current_ma "$_base" "$(thermal_target)" 0 >/dev/null 2>&1 && cg_note_write
  rm -f "$XBT/state/inf_settled" "$XBT/state/inf_settle_ts" "$XBT/state/inf_selfcheck_ts" "$XBT/state/inf_override_cnt" 2>/dev/null
  log "policy: disabled, restore target=${_base}mA"
  return 0
}

apply_once() {

  POLICY_ACTIVE=0
  _sra="$XBT/state/thermal_restore_active"
  if [ -f "$_sra" ]; then
    rm -f "$_sra" 2>/dev/null
    log "charge_guard: removed stale thermal_restore_active (dead switch)"
  fi

  if policy_on; then
    POLICY_ACTIVE=1
    policy_apply_once
    echo 1 > "$XBT/state/direct_control_active" 2>/dev/null
    return $?
  fi
  if [ -f "$XBT/state/policy_was_on" ] || [ "$(cat "$XBT/state/policy_suspended" 2>/dev/null)" = "1" ]; then
    policy_restore
  fi

  _cur_nodes=$(direct_current_nodes)
  if [ -z "$_cur_nodes" ]; then
    [ "$LAST_MISSING" = "1" ] || log "charge_guard: no writable current node"
    LAST_MISSING=1
    echo 0 > "$XBT/state/direct_control_active" 2>/dev/null
    return 1
  fi
  LAST_MISSING=0
  if [ "$SNAPSHOT_DONE" != "1" ]; then
    snapshot_current_limit
    snapshot_control_limit
    SNAPSHOT_DONE=1
  fi

  _mode=$(power_now)
  TICKS=$((TICKS + 1))

  if [ "$(cat "$XBT/state/power_mode_applied" 2>/dev/null)" = "$_mode" ] &&
    direct_tier_is_applied "$_mode"; then
    rm -f "$XBT/state/rewrite_streak" 2>/dev/null
    echo 1 > "$XBT/state/direct_control_active" 2>/dev/null
    return 0
  fi

  if [ "$(cat "$XBT/state/power_mode_applied" 2>/dev/null)" = "$_mode" ]; then
    _rs=$(cat "$XBT/state/rewrite_streak" 2>/dev/null)
    case "$_rs" in ''|*[!0-9]*) _rs=0 ;; esac
    _rs=$((_rs + 1))
    echo "$_rs" > "$XBT/state/rewrite_streak" 2>/dev/null
    case "$_rs" in
      5|20|60)

        log "charge_guard: WARN 连续重写 ${_rs} 次未稳定，可能有其它进程在改写节点(ctrl/thermal/curr)"
        ;;
    esac
  else
    echo 0 > "$XBT/state/rewrite_streak" 2>/dev/null
  fi

  if [ "$_mode" = "inf" ]; then

    _th1=$([ "$(thermal_target)" = "1" ] && echo 1 || echo 0)

      _need=0
      for _p in $(direct_thermal_remove_nodes); do
        [ -e "$_p" ] || continue
        [ "$(cat "$_p" 2>/dev/null)" = "$_th1" ] || _need=1
      done
      for _p in $(direct_limit_nodes); do
        [ -e "$_p" ] || continue
        [ "$(cat "$_p" 2>/dev/null)" = "0" ] || _need=1
      done
      if [ "$_need" = "1" ]; then
        for _p in $(direct_thermal_remove_nodes); do
          [ -e "$_p" ] || continue
          chmod 664 "$_p" 2>/dev/null
          echo "$_th1" > "$_p" 2>/dev/null
        done
        for _p in $(direct_limit_nodes); do
          [ -e "$_p" ] || continue
          chmod 664 "$_p" 2>/dev/null
          echo 0 > "$_p" 2>/dev/null
        done
      fi

      #

      #

      _settled="$XBT/state/inf_settled"
      _settle_ts="$XBT/state/inf_settle_ts"
      _want_inf=$(tier_target_ma inf 2>/dev/null)
      case "$_want_inf" in ''|*[!0-9]*) _want_inf=20000 ;; esac
      _tol=$((_want_inf / 25)); [ "$_tol" -lt 120 ] && _tol=120

      _cur_ma=$(direct_node_read_ma_all 2>/dev/null)
      case "$_cur_ma" in ''|*[!0-9]*) _cur_ma=0 ;; esac
      _diff=$((_cur_ma - _want_inf)); [ "$_diff" -lt 0 ] && _diff=$((0 - _diff))

      if [ "$_cur_ma" -gt 0 ] && [ "$_diff" -le "$_tol" ]; then
        # Node already matches the wanted target (e.g. APL/profile change, or
        # boot default equal to cap): sync snapshot so the fast path works.
        _snap_t=$(grep -F 'TARGET|' "$XBT/state/direct_applied" 2>/dev/null | head -n 1 | cut -d'|' -f2)
        [ "$_snap_t" = "$_want_inf" ] || direct_record_applied "$_want_inf"
        if [ ! -f "$_settled" ]; then
          date +%s > "$_settled" 2>/dev/null
          rm -f "$XBT/state/inf_settle_fail" "$XBT/state/inf_node_capped" "$XBT/state/inf_override_cnt" 2>/dev/null
          log "charge_guard: inf 稳态 (节点 ${_cur_ma}mA ≈ 目标 ${_want_inf}mA，不再重复写)"
        fi
        echo 0 > "$XBT/state/rewrite_streak" 2>/dev/null
      else
        case "$(cat "$BAT/status" 2>/dev/null)" in
          *Charging*|Full)
            if [ ! -f "$XBT/state/inf_node_capped" ]; then
              _now=$(date +%s)
              _last=$(cat "$_settle_ts" 2>/dev/null)
              case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
              if cg_gap_ok && [ $((_now - _last)) -ge 60 ]; then
                direct_set_current_ma "$_want_inf" "$_th1" 0 >/dev/null 2>&1
                cg_note_write
                echo "$_now" > "$_settle_ts" 2>/dev/null
                _after=$(direct_node_read_ma_all 2>/dev/null)
                case "$_after" in ''|*[!0-9]*) _after=0 ;; esac
                _adiff=$((_after - _want_inf)); [ "$_adiff" -lt 0 ] && _adiff=$((0 - _adiff))
                _fc="$XBT/state/inf_settle_fail"
                _fn=$(cat "$_fc" 2>/dev/null)
                case "$_fn" in ''|*[!0-9]*) _fn=0 ;; esac
                if [ "$_adiff" -le "$_tol" ]; then
                  rm -f "$_fc" "$XBT/state/inf_node_capped" "$XBT/state/inf_override_cnt" 2>/dev/null
                  echo "$_now" > "$_settled" 2>/dev/null
                  echo 0 > "$XBT/state/rewrite_streak" 2>/dev/null
                  log "charge_guard: inf 设定成功 (节点 ${_cur_ma} -> ${_after} mA，目标 ${_want_inf}mA)"
                else
                  _fn=$((_fn + 1))
                  echo "$_fn" > "$_fc" 2>/dev/null
                  if [ "$_fn" -ge 3 ]; then
                    echo "$_after" > "$XBT/state/inf_node_capped" 2>/dev/null
                    echo "$_now" > "$_settled" 2>/dev/null
                    log "charge_guard: inf 节点无法到达目标 (节点 ${_after}mA / 目标 ${_want_inf}mA，重试 ${_fn} 次) —— 判定节点受限，本次开机停写，重启后重试"
                  else
                    log "charge_guard: inf 写入未达目标 (节点 ${_cur_ma} -> ${_after} mA，目标 ${_want_inf}mA)，稍后重试(${_fn}/3)"
                  fi
                fi
              fi
            fi
            ;;
        esac
      fi

      if [ -f "$XBT/state/inf_settled" ]; then
        _sc_ts="$XBT/state/inf_selfcheck_ts"
        _sc_last=$(cat "$_sc_ts" 2>/dev/null)
        case "$_sc_last" in ''|*[!0-9]*) _sc_last=0 ;; esac
        _sc_now=$(date +%s)
        if [ $((_sc_now - _sc_last)) -ge 300 ]; then
          echo "$_sc_now" > "$_sc_ts" 2>/dev/null

          if [ ! -f "$XBT/state/inf_node_capped" ]; then
            case "$(cat "$BAT/status" 2>/dev/null)" in
              *Charging*)
                if [ "$(cat "$XBT/state/direct_control_active" 2>/dev/null)" = "1" ]; then
                  _sc_ma=$(direct_node_read_ma_all 2>/dev/null)
                  case "$_sc_ma" in ''|*[!0-9]*) _sc_ma=0 ;; esac
                  _sc_diff=$((_sc_ma - _want_inf)); [ "$_sc_diff" -lt 0 ] && _sc_diff=$((0 - _sc_diff))
                  if [ "$_sc_ma" -gt 0 ] && [ "$_sc_diff" -gt "$_tol" ]; then
                    _oc="$XBT/state/inf_override_cnt"
                    _ocn=$(cat "$_oc" 2>/dev/null)
                    case "$_ocn" in ''|*[!0-9]*) _ocn=0 ;; esac
                    _ocn=$((_ocn + 1))
                    echo "$_ocn" > "$_oc" 2>/dev/null
                    if [ "$_ocn" -ge 2 ]; then
                      echo "$_sc_ma" > "$XBT/state/inf_node_capped" 2>/dev/null
                      log "charge_guard: inf 节点被系统反复接管(${_ocn}次，当前${_sc_ma}mA / 目标${_want_inf}mA) —— 判定本机型该节点不可控，本次开机停止后续写入"
                    else
                      rm -f "$XBT/state/inf_settled" 2>/dev/null
                      log "charge_guard: inf 自纠正 —— 已落旗但节点仅/为 ${_sc_ma}mA（目标 ${_want_inf}mA），清旗重试补写($_ocn/2)"
                    fi
                  fi
                fi
                ;;
            esac
          fi
        fi
      fi

      if [ ! -f "$XBT/state/inf_settled" ]; then
        if ! cg_gap_ok; then
          _gl_ts="$XBT/state/cg_gap_log_ts"
          _gl_last=$(cat "$_gl_ts" 2>/dev/null)
          case "$_gl_last" in ''|*[!0-9]*) _gl_last=0 ;; esac
          _gl_now=$(date +%s)
          if [ $((_gl_now - _gl_last)) -ge 300 ]; then
            echo "$_gl_now" > "$_gl_ts" 2>/dev/null
            _gl_gap=$(cfg_get cg_min_write_gap "$CG_GAP_DEFAULT")
            case "$_gl_gap" in ''|*[!0-9]*) _gl_gap=$CG_GAP_DEFAULT ;; esac
            _gl_left=$(cg_gap_left)
            log "charge_guard: inf 补写被全局限流挡住（间隔 ${_gl_gap}s，还需 ${_gl_left}s）—— 静默等待，不做 PD 重协商"
          fi
        fi
      fi

      echo 1 > "$XBT/state/direct_control_active" 2>/dev/null
      echo "inf" > "$XBT/state/power_mode_applied" 2>/dev/null

      LAST_KEY="inf"
      return 0
    fi

  echo 0 > "$XBT/state/direct_control_active" 2>/dev/null
  log "charge_guard: tier write failed mode=$_mode"
  return 1
}

show_status() {
  _mode=$(power_now)
  _v=$(read_voltage_uv)
  _i=$(cat "$BAT/current_now" 2>/dev/null)
  _st=$(cat "$BAT/status" 2>/dev/null)
  _tmp=$(cat "$BAT/temp" 2>/dev/null)
  _soc=$(cat "$BAT/capacity" 2>/dev/null)

  if [ -n "$_v" ] && [ -n "$_i" ]; then
    awk -v v="$_v" -v i="$_i" -v st="$(chg_state_cn)" 'BEGIN{ if(i<0)i=-i; printf "实测功率 : %.1f W (%s)\n", v*i/1e12, st}'
  fi
  if [ -n "$(direct_limit_nodes)" ]; then
    echo "内核旋钮 : thermal_remove=$(cat "$DIRECT_WIRED_THERMAL_REMOVE" 2>/dev/null) · ctrl_limit=$(cat "$DIRECT_WIRED_CTRL" 2>/dev/null)"
  else
    echo "内核旋钮 : 未发现可写节点（需本机型内核支持）"
  fi
  printf "电池状态 : %s" "${_st:-未知}"
  [ -n "$_soc" ] && printf " · %s%%" "$_soc"
  if [ -n "$_tmp" ]; then
    awk -v t="$_tmp" 'BEGIN{printf " · %.1f°C", t/10}'
  fi
  echo
}

log "charge_guard: started (pid $$, once=$ONCE, $(grep '^version=' $XBT/module.prop 2>/dev/null | cut -d= -f2), dev=$(cfg_get dev_code ''))"

# Only long-lived workers take part in arbitration; status/once/stop are
# short-lived helpers and must never be killed or counted as a peer.
guard_peer_pids() {
  for _p in $(xbt_pids 'battery_tune_mc/scripts/charge_guard\.sh' 'battery_tune_mc/scripts/charge_guard.sh'); do
    [ "$_p" = "$$" ] && continue
    kill -0 "$_p" 2>/dev/null || continue
    # Command-substitution children share our session id and command line;
    # they are helpers, not peer daemons.
    _pst=$(cat "/proc/$_p/stat" 2>/dev/null)
    _prest=${_pst##*) }
    set -- $_prest
    [ "${4:-}" = "$$" ] && continue
    xbt_cmdline "$_p" || continue
    case "$XBT_CMDLINE" in
      *'charge_guard.sh status'*|*'charge_guard.sh once'*|*'charge_guard.sh stop'*) continue ;;
    esac
    echo "$_p"
  done
}
case "$ONCE" in
  status)
    show_status
    exit 0
    ;;
  once)
    apply_once
    exit $?
    ;;
  stop)
    _pids=$(guard_peer_pids)
    _n=0
    for _p in $_pids; do
      kill -TERM "$_p" 2>/dev/null && _n=$((_n + 1))
    done
    [ -n "$_pids" ] && sleep 0.6
    for _p in $_pids; do
      kill -0 "$_p" 2>/dev/null && kill -9 "$_p" 2>/dev/null
    done

    rm -f "$XBT/state/inf_settled" "$XBT/state/inf_settle_ts" "$XBT/state/inf_selfcheck_ts" 2>/dev/null
    rm -f "$XBT/state/cg.pid" 2>/dev/null
    policy_suspend_set 0
    rm -f "$XBT/state/policy_was_on" "$XBT/state/policy_suspended" "$XBT/state/policy_applied_ma" \
          "$XBT/state/policy_wall_applied" "$XBT/state/tw_active" "$XBT/state/tw_changed" "$XBT/state/dyn_cut" 2>/dev/null
    log "charge_guard: stop -> killed $_n instance(s)"
    echo "charge_guard: 已停止 $_n 个长驻实例"
    exit 0
    ;;
esac

#

_peers=""
for _w in 1 2; do
  _peers=$(guard_peer_pids)
  [ -n "$_peers" ] && break
  sleep 0.4
done
if [ -n "$_peers" ]; then
  _min=""
  for _p in $_peers; do
    if [ -z "$_min" ] || [ "$_p" -lt "$_min" ] 2>/dev/null; then _min="$_p"; fi
  done
  if [ -n "$_min" ] && [ "$_min" -lt "$$" ] 2>/dev/null; then
    log "charge_guard: elder instance alive (pid $_min < $$), yield self=$$"
    exit 0
  fi
  log "charge_guard: self=$$ is the lowest pid, taking over (peers: $_peers)"
fi

rm -f "$XBT/state/inf_settled" "$XBT/state/inf_settle_ts" "$XBT/state/inf_selfcheck_ts" "$XBT/state/inf_settle_fail" 2>/dev/null

mkdir -p "$XBT/state" 2>/dev/null
rm -f "$XBT/state/policy_suspended" 2>/dev/null
echo $$ > "$XBT/state/cg.pid" 2>/dev/null
date +%s > "$XBT/state/cg_started_ts" 2>/dev/null

# ---------------------------------------------------------------------------
# Event-driven wakeup.
#
# The guard used to run apply_once() every 2 seconds, which forks a pile of
# cat/grep/date helpers around the clock. power_supply changes are already
# broadcast by the kernel on NETLINK_KOBJECT_UEVENT, so we block on a FIFO
# fed by bin/uevent_listener instead:
#
#   charger plugged/unplugged or charge status changed -> wake immediately
#   nothing happening                                 -> wake every 10s for reconcile
#   policy mode on                                    -> keep 2s (temperature has
#                                                        no reliable uevent)
#
# The FIFO is opened read+write so the open never blocks and the write end
# stays alive; otherwise the first read would see EOF as soon as the listener
# restarts.
# ---------------------------------------------------------------------------
UEV_FIFO="$XBT/state/uevent.fifo"
UEV_BIN="$XBT/bin/uevent_listener"
UEV_OK=0
UEV_TICKS=0

cg_uev_start() {
  [ -x "$UEV_BIN" ] || return 1
  _alive=$(xbt_pids 'battery_tune_mc/bin/uevent_listener' 'battery_tune_mc/bin/uevent_listener')
  [ -n "$_alive" ] && return 0
  ( setsid "$UEV_BIN" > "$UEV_FIFO" 2>/dev/null < /dev/null & )
  return 0
}

[ -p "$UEV_FIFO" ] || { rm -f "$UEV_FIFO" 2>/dev/null; mkfifo "$UEV_FIFO" 2>/dev/null; }
if [ -p "$UEV_FIFO" ] && exec 3<> "$UEV_FIFO" 2>/dev/null; then
  UEV_OK=1
  cg_uev_start
  log "charge_guard: event mode on (fifo=$UEV_FIFO)"
else
  log "charge_guard: uevent fifo unavailable, fallback to 2s polling"
fi

while true; do
  apply_once

  case $((TICKS % 15)) in 1) pss_guard_tick ;; esac

  case $((TICKS % 300)) in 1) xbt_clean_stuck_tr ;; esac
  _st=$(cat "$BAT/status" 2>/dev/null)

  _now_t=$(date +%s)
  case "$_now_t" in ''|*[!0-9]*) _now_t=0 ;; esac
  if [ "$_st" = "Discharging" ]; then
    [ -z "$DISC_SINCE" ] && DISC_SINCE=$_now_t
    DISC_DUR=0
  elif [ -n "$DISC_SINCE" ]; then
    DISC_DUR=$((_now_t - DISC_SINCE))
  else
    DISC_DUR=-1
  fi
  if [ -n "$_st" ] && [ "$_st" != "Discharging" ] && [ "$_st" != "$LAST_ST" ]; then

    DISC_MIN=$(cfg_get cg_disc_min_sec 5)
    case "$DISC_MIN" in ''|*[!0-9]*) DISC_MIN=5 ;; esac
    _evt_real=1
    case "$LAST_ST" in
      '') _evt_real=1 ;;
      Discharging)

        if [ "$DISC_DUR" -ge "$DISC_MIN" ] 2>/dev/null || [ "$DISC_DUR" -lt 0 ] 2>/dev/null; then
          _evt_real=1
        else
          _evt_real=0
          log "charge_guard: 忽略短促状态抖动 (Discharging 仅 ${DISC_DUR}s < ${DISC_MIN}s) —— 判为 OVP/JEITA 抖动，不清安顿旗"
        fi
        ;;
      *)

        _evt_real=0
        ;;
    esac
    if [ "$_evt_real" = "1" ]; then
      log "charge_guard: charger event ($LAST_ST -> $_st), target=inf"

      rm -f "$XBT/state/inf_settled" "$XBT/state/inf_settle_ts" "$XBT/state/inf_selfcheck_ts" "$XBT/state/inf_settle_fail" 2>/dev/null
    fi
  fi

  [ "$_st" != "Discharging" ] && DISC_SINCE=""
  LAST_ST="$_st"

  if [ "$UEV_OK" = "1" ]; then
    # Policy mode needs temperature sampling, and temperature has no uevent,
    # so keep a short tick there. Otherwise wait for a real charger event and
    # only reconcile every 10s to repair externally rewritten nodes.
    if [ "$POLICY_ACTIVE" = "1" ]; then
      _uev_wait=2
    else
      _uev_wait=10
    fi
    read -r -t "$_uev_wait" _uev_tok <&3 2>/dev/null
    UEV_TICKS=$((UEV_TICKS + 1))
    case $((UEV_TICKS % 15)) in
      1) cg_uev_start >/dev/null 2>&1 ;;
    esac
  else
    sleep 2
  fi
done