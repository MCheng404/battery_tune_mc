#!/system/bin/sh

XBT=/data/adb/modules/battery_tune_mc
. $XBT/scripts/common.sh

show_status() {
  _u=$(cfg_get unlock 1)
  if [ "$_u" = "1" ]; then _us="开启"; else _us="关闭"; fi
  echo "解容开关 : $_us  (settings unlock=$_u)"
  echo "BAA挂载  : $(baa_state_cn)"
  echo "smart_fv : $(cat $FV_NODE 2>/dev/null)  [$(sh $XBT/scripts/fv_guard.sh status 2>/dev/null | head -n 1)]"
  echo "PSS服务  : $(pss_state)"
  echo "DTBO:"
  sh $XBT/scripts/dtbo.sh status 2>/dev/null | grep '^ *dtbo_' | sed 's/^/  /'
}

start_charge_stack() {
  mkdir -p "$XBT/state" 2>/dev/null
  rm -f "$XBT/state/inf_node_capped" "$XBT/state/inf_settle_fail" \
        "$XBT/state/inf_override_cnt" "$XBT/state/rewrite_streak" 2>/dev/null
  [ -p "$XBT/state/uevent.fifo" ] || {
    rm -f "$XBT/state/uevent.fifo" 2>/dev/null
    mkfifo "$XBT/state/uevent.fifo" 2>/dev/null
  }
  sh $XBT/scripts/charge_guard.sh stop >/dev/null 2>&1
  xbt_kill 'battery_tune_mc/scripts/guard_watchdog\.sh' 'battery_tune_mc/scripts/guard_watchdog.sh'
  ( setsid sh $XBT/scripts/charge_guard.sh >/dev/null 2>&1 < /dev/null & )
  sleep 2
  ( setsid sh $XBT/scripts/guard_watchdog.sh >/dev/null 2>&1 < /dev/null & )
  log "unlock: charge_guard + guard_watchdog started"
}

do_on() {
  cfg_set unlock 1
  log "unlock: ON"
  echo "-> 1/4 挂载 BAA 配置..."
  baa_refresh_src >/dev/null 2>>"$LOG"
  sh $XBT/scripts/baa_ops.sh mount
  _rc=$?
  _st=$(sh $XBT/scripts/baa_ops.sh check 2>/dev/null)
  if [ "$_st" = "active" ]; then echo "   OK: BAA已挂载(sha256+label校验通过) [$(baa_use_fmt)载荷]"
  elif [ "$_st" = "skipped" ]; then echo "   -: 系统BAA为空(魔改包特征)，已跳过挂载、保持系统原样"
  else echo "   ! mount返回码=$_rc,状态=$_st (也可重启后由service自动处理)"; fi
  echo "-> 2/4 启动 smart_fv 守护..."
  if [ "$(cfg_get fv_guard 1)" = "1" ]; then
    sh $XBT/scripts/fv_guard.sh start
  else
    sh $XBT/scripts/fv_guard.sh stop >/dev/null 2>&1
    echo "   跳过(fv_guard=0)"
  fi
  [ -n "$(cfg_get cycle_fake '')" ] && sh $XBT/scripts/cycle_guard.sh start
  echo "-> 3/4 启动 charge_guard + watchdog..."
  start_charge_stack
  echo "   OK: 充电守护已启动"
  echo "-> 4/4 低电量锁容服务(PSS)..."
  if [ "$(cfg_get pss_disable 1)" = "1" ]; then
    _pss_low=$(cfg_get pss_low_soc 0)
    case "$_pss_low" in ''|*[!0-9]*) _pss_low=0 ;; esac
    if [ "$_pss_low" -gt 0 ] 2>/dev/null; then
      pss_guard_tick
      echo "   OK: PSS 动态模式 (≤${_pss_low}% 时禁用，当前 $(pss_state))"
    elif [ "$(pss_state)" != "disabled" ]; then
      pm disable "$PSS" 2>/dev/null && { echo 1 > "$XBT/state/pss_disabled_by_module" 2>/dev/null; echo "   OK: 已禁用"; } || echo "   ! 禁用失败"
    else echo "   OK: 已是禁用状态"; fi
  else
    echo "   跳过(pss_disable=0，保留电池健康度显示)"
  fi
  setprop ctl.restart batteryantiaging 2>/dev/null && log "unlock: batteryantiaging restarted" || true
  echo
  echo "完成。建议重启手机以完全生效。"
}

do_off() {
  cfg_set unlock 0
  log "unlock: OFF"

  # Stop the watchdog first, otherwise it would resurrect charge_guard.
  xbt_kill 'battery_tune_mc/scripts/guard_watchdog\.sh' 'battery_tune_mc/scripts/guard_watchdog.sh'
  rm -f "$XBT/state/wd.pid" 2>/dev/null

  echo "-> 1/5 卸载 BAA 挂载..."

  _uout=$(sh $XBT/scripts/baa_ops.sh umount 2>&1); _urc=$?
  _ust=$(sh $XBT/scripts/baa_ops.sh check 2>/dev/null)
  if [ "$_urc" = "0" ] && [ "$_ust" != "active" ]; then
    echo "   OK: BAA 已卸载 (状态=$_ust)"
  else
    echo "   ⚠ umount 返回码=$_urc，当前状态=$_ust"
    echo "$_uout" | tail -n 3 | sed 's/^/     /'
    echo "     若状态仍为 active，说明本 ROM 缺 nsenter 或挂载在别的 namespace；"
    echo "     重启后系统会自行读回官方配置。"
  fi

  echo "-> 2/5 关闭循环计数伪装并写回真实值..."

  _cf_before=$(cfg_get cycle_fake '')
  if [ -n "$_cf_before" ]; then
    cfg_set cycle_fake ''
  fi
  _rv=$(cycle_real_authoritative)
  [ -n "$_rv" ] || _rv=$(cycle_real_read)
  _cnow=$(cat "$CYCLE_NODE" 2>/dev/null)
  if [ -n "$_rv" ]; then
    if [ "$_cnow" = "$_rv" ]; then
      echo "   当前节点已是真实循环值 $_rv（cycle_fake 原值=${_cf_before:-空}）"
    elif cycle_node_writable && cycle_write "$_rv"; then
      echo "   已写回真实循环值 $_rv（原节点 $_cnow；cycle_fake 原值=${_cf_before:-空}）"
      log "cycle: restored real $_rv (was $_cnow, fake=${_cf_before:-none})"
    else
      echo "   ⚠ 已清除 cycle_fake，但写回真实值 $_rv 失败（节点 $_cnow）；下次开机会由 service 重试"
      log "cycle: restore real $_rv failed (node=$_cnow)"
    fi
  else
    echo "   -: cycle_fake 已清除（原值=${_cf_before:-空}），未能读到真实循环值"
  fi

  echo "-> 3/5 停止守护进程..."
  sh $XBT/scripts/fv_guard.sh stop
  sh $XBT/scripts/cycle_guard.sh stop 2>/dev/null

  _cg_stop=$(sh $XBT/scripts/charge_guard.sh stop 2>&1); _cs_rc=$?
  if [ "$_cs_rc" = "0" ]; then
    echo "   OK: charge_guard 已停止"
  else
    echo "   ⚠ charge_guard 停止失败: $(echo "$_cg_stop" | tail -n 1)"
  fi

  echo "-> 4/5 恢复节点为系统默认..."

  restore_current_limit 2>/dev/null
  restore_control_limit 2>/dev/null
  rm -f "$XBT/state/direct_applied" "$XBT/state/direct_control_active" \
        "$XBT/state/inf_settled" "$XBT/state/inf_settle_ts" \
        "$XBT/state/inf_selfcheck_ts" "$XBT/state/inf_node_capped" 2>/dev/null
  echo "   OK: 已交回系统默认节点"

  echo "-> 5/5 恢复低电量锁容服务（如曾被本模块禁用）"

  if [ "$(cat "$XBT/state/pss_disabled_by_module" 2>/dev/null)" = "1" ]; then
    pm enable "$PSS" 2>/dev/null
    cfg_set pss_disable 0 2>/dev/null
    rm -f "$XBT/state/pss_disabled_by_module" 2>/dev/null
    echo "   OK: 已重新启用 PowerSaveService（电池健康度恢复显示）"
  else
    echo "   -: PSS 未被本模块禁用，保持原状（当前 $(pss_state)）"
  fi

  echo "-> 恢复完成"
  echo "   dtbo 分区内容未改动；如需彻底恢复请用 DTBO 工具刷回原版。"
  echo
  echo "完成。建议重启手机以完全恢复官方充电策略。"
  echo "（重启后不会再自动开启：unlock=$(cfg_get unlock 0)、cycle_fake=$(cfg_get cycle_fake '(空)')）"
}

do_sync() {
  log "unlock: SYNC"
  echo "-> 重同步 BAA挂载..."
  baa_refresh_src >/dev/null 2>>"$LOG"
  sh $XBT/scripts/baa_ops.sh mount
  echo "-> 重启 smart_fv 守护..."
  sh $XBT/scripts/fv_guard.sh stop >/dev/null
  if [ "$(cfg_get fv_guard 1)" = "1" ]; then
    sh $XBT/scripts/fv_guard.sh start
  fi
  [ -n "$(cfg_get cycle_fake '')" ] && sh $XBT/scripts/cycle_guard.sh start >/dev/null 2>&1
  if [ "$(cfg_get unlock 1)" = "1" ]; then
    echo "-> 重启 charge_guard + watchdog..."
    start_charge_stack
  fi
  echo "OK"
}

do_pss() {

  case "$1" in
    on)
      pm enable "$PSS" 2>/dev/null
      cfg_set pss_disable 0 2>/dev/null
      rm -f "$XBT/state/pss_disabled_by_module" 2>/dev/null
      echo "PSS now: $(pss_state)  (pss_disable=0，重启后保持；电池健康度可显示)"
      ;;
    off)
      pm disable "$PSS" 2>/dev/null
      cfg_set pss_disable 1 2>/dev/null
      echo 1 > "$XBT/state/pss_disabled_by_module" 2>/dev/null
      echo "PSS now: $(pss_state)  (pss_disable=1，重启后保持；⚠ 电池健康度将不显示)"
      ;;
    *) echo "用法: unlock.sh pss on|off" ;;
  esac
}

do_cycle() {
  _v="$1"
  if [ -z "$_v" ]; then
    echo "系统当前值: $(cat $CYCLE_NODE 2>/dev/null)"
    echo "开机维持值(cycle_fake): $(cfg_get cycle_fake '(空=不干预)')"
    echo "真实循环值(权威)  : $(cycle_real_authoritative)   [来源 qmax/记录文件]"
    echo "真实值记录文件    : $(cat $CYCLE_REAL_FILE 2>/dev/null || echo '(未记录)')"
    echo "其它节点交叉核对:"
    echo "  battery/cycle_count  = $(cat $CYCLE_NODE2 2>/dev/null)"
    echo "  qmax_cyclecount      = $(cat $CYCLE_REAL_NODE 2>/dev/null)"
    echo "循环守护  : $(sh $XBT/scripts/cycle_guard.sh status 2>/dev/null)"
  elif [ "$_v" = "clear" ]; then

    _rv=$(cycle_real_authoritative)
    [ -n "$_rv" ] || _rv=$(cycle_real_read)
    _rec=$(cat $CYCLE_REAL_FILE 2>/dev/null)
    case "$_rec" in ''|*[!0-9]*) _rec="" ;; esac
    cfg_set cycle_fake ""
    sh $XBT/scripts/cycle_guard.sh stop >/dev/null 2>&1
    if [ -n "$_rv" ]; then

      if [ "$_rec" != "$_rv" ]; then
        mkdir -p $XBT/state 2>/dev/null
        echo "$_rv" > $CYCLE_REAL_FILE 2>/dev/null
      fi
      if cycle_write "$_rv"; then
        _now=$(cat $CYCLE_NODE 2>/dev/null)
        if cycle_mirror_wait "$_rv" 12; then
          echo "已清除循环伪装，真实值 $_rv 已恢复（FG=$_now / 镜像=$(cat $CYCLE_NODE2 2>/dev/null)）"
        else
          echo "已清除循环伪装，FG 节点已恢复 $_rv；镜像节点仍在同步（通常 5~10 秒）"
        fi
        log "cycle: cleared, restored real=$_rv"
        return 0
      else
        echo "已清除配置，但写回真实值 $_rv 失败：$CYCLE_NODE（当前=$(cat $CYCLE_NODE 2>/dev/null)）"
        echo "  节点不可写或被拒绝；请重启后由 service 再次尝试写回。"
        log "cycle: cleared config but restore real=$_rv failed"
        return 1
      fi
    else
      echo "已清除配置，但无法读到真实循环值（qmax/记录文件/节点均不可用），节点当前=$(cat $CYCLE_NODE 2>/dev/null) 未能恢复"
      log "cycle: cleared config but no real value available"
      return 1
    fi
  else
    case "$_v" in
      *[!0-9]*) echo "数值无效: $_v"; return 1 ;;
    esac

    if [ "$_v" = "0" ]; then
      echo "数值无效: 0（FG 不接受 0，会立刻写回真实值）"
      echo "  循环伪装请填 1 ~ 9999；要取消伪装请用「清除」（unlock.sh cycle clear）"
      return 1
    fi

    case "$_v" in
      [1-9]) ;;
      [1-9][0-9]) ;;
      [1-9][0-9][0-9]) ;;
      [1-9][0-9][0-9][0-9]) ;;
      *) echo "数值超出范围（1~9999）: $_v"; return 1 ;;
    esac

    _cf_old=$(cfg_get cycle_fake '')
    if [ -n "$_cf_old" ]; then
      _rv=$(cycle_real_authoritative)
    else
      _rv=$(cycle_real_read)
    fi
    _rec=$(cat $CYCLE_REAL_FILE 2>/dev/null)
    case "$_rec" in ''|*[!0-9]*) _rec="" ;; esac
    if [ -n "$_rv" ] && [ "$_rec" != "$_rv" ] && [ "$_rv" != "$_cf_old" ]; then
      mkdir -p $XBT/state 2>/dev/null
      echo "$_rv" > $CYCLE_REAL_FILE 2>/dev/null
      log "cycle: real value captured before disguise: $_rv (prev record=[$_rec])"
    fi
    if ! cycle_node_writable; then
      echo "本机循环节点不可写，已取消设置：$CYCLE_NODE"
      echo "  配置未修改，未伪造任何数值"
      return 1
    fi
    cfg_set cycle_fake "$_v"
    if ! cycle_write "$_v"; then
      cfg_set cycle_fake "$_cf_old"
      echo "写入失败，已回滚配置（cycle_fake=${_cf_old:-(空)}）：$CYCLE_NODE 不接受值 $_v"
      return 1
    fi
    sh $XBT/scripts/cycle_guard.sh start >/dev/null 2>&1
    _now=$(cat $CYCLE_NODE 2>/dev/null)
    echo "已设置循环伪装值: $_v（FG 节点=$_now）"
    if cycle_mirror_wait "$_v" 8; then
      echo "  battery/cycle_count 已同步: $(cat $CYCLE_NODE2 2>/dev/null)"
    else
      echo "  battery/cycle_count 仍在同步（由 FG 延迟回写，通常 5~10 秒）"
    fi
    if [ -n "$_rv" ]; then
      echo "真实循环值已记录: $_rv（选「不干预」可恢复）"
    else
      echo "! 未能读到真实循环值，请选「不干预」并重启一次后再设置，以免丢失原始值"
    fi
  fi
}

case "$1" in
  status) show_status ;;
  on) do_on ;;
  off) do_off ;;
  sync) do_sync ;;
  pss) do_pss "$2" ;;
  cycle) do_cycle "$2" ;;
  *) echo "用法: unlock.sh status|on|off|sync|pss on|off|cycle [N|clear]"; exit 9 ;;
esac