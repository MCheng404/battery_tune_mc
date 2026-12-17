#!/system/bin/sh

XBT=/data/adb/modules/battery_tune_mc
DEV=$(grep -a '^dev_code=' $XBT/config/settings.conf 2>/dev/null | head -n1 | cut -d= -f2)
[ -n "$DEV" ] || DEV=$(getprop ro.product.device)
PROF="$XBT/state/apl_profile.$DEV.kv"
case "$1" in
  status)
    echo "档案: $PROF"
    [ -f "$PROF" ] && cat "$PROF" || echo "  (无)"
    echo "当前目标: $(cat $XBT/state/apl_target_ma 2>/dev/null) mA"
    echo "进程: $(cat $XBT/state/apl.pid 2>/dev/null)"
    ;;
  reset)

    echo "_reset_$(date +%s)=manual" > "$PROF" 2>/dev/null
    rm -f "$XBT/state/apl_lock_until" "$XBT/state/apl_urgent" 2>/dev/null
    echo "✅ APL 学习档案已清空，下次插枪从上限重新学"
    ;;
  boost)

    _cap=$( ( . $XBT/scripts/common.sh 2>/dev/null; apl_ceiling_ma 2>/dev/null ) )
    case "$_cap" in ''|*[!0-9]*) _cap=20000 ;; esac
    [ "$_cap" -gt 0 ] 2>/dev/null || _cap=20000
    echo "$_cap" > "$XBT/state/apl_target_ma" 2>/dev/null
    rm -f "$XBT/state/apl_lock_until" 2>/dev/null
    echo 1 > "$XBT/state/apl_urgent" 2>/dev/null
    echo "✅ 已强制回到上限 ${_cap}mA（含 DTBO 上限与 apl_max_ma，给不上会自动退让）"
    ;;
  freeze)
    rm -f "$XBT/state/apl_target_ma" 2>/dev/null
    echo "✅ 已清除 APL 目标（charge_guard 退回 DTBO 上限，APL 下轮重写）"
    ;;
  *) echo "用法: $0 status|reset|boost|freeze"; exit 9 ;;
esac
