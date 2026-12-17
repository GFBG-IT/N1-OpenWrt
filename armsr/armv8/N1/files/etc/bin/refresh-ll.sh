#!/bin/sh
# /etc/bin/refresh-ll.sh —— 基于 ND 邻居表自动同步设备 IPv6 链路本地地址 (fe80::) 到 dhcp.@domain
# 适配 OxiDNS + dnsmasq(:1745) 架构（无 AdGuardHome 依赖，不写 /etc/hosts，仅确有变化才 commit + reload）
# 定时：每 6 小时执行一次 (15 */6 * * *)

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

# 单实例锁保护
if command -v flock >/dev/null 2>&1; then
	exec 9>/var/lock/refresh-ll.lock
	flock -n 9 || exit 0
fi

LOG=/tmp/refresh-ll.log
MAP=/tmp/llmap.$$.txt
NEIGH=/tmp/llneigh.$$.txt
CHANGED=0

cleanup() {
	rm -f "$MAP" "$NEIGH"
}
trap cleanup EXIT

DEV=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
DEV=${DEV:-eth0}
SELF_MAC=$(tr 'A-F' 'a-f' < "/sys/class/net/$DEV/address" 2>/dev/null || true)

# 采集当前 ND 表中的有效 fe80:: 记录：mac|fe80_ip|state（排除 FAILED）
ip -6 neigh show dev "$DEV" 2>/dev/null \
	| awk '$1 ~ /^fe80:/ && $NF != "FAILED" {
		ip = tolower($1); st = $NF; mac = "";
		for (i = 2; i <= NF; i++) {
			if ($i == "lladdr" && i < NF) { mac = tolower($(i+1)); break }
		}
		if (mac != "") print mac "|" ip "|" st
	}' | sort -u > "$NEIGH"

# 采集当前 UCI dhcp.@domain 映射：lower_name|ip
: > "$MAP"
for d in $(uci show dhcp 2>/dev/null | grep '=domain$' | cut -d. -f2 | cut -d= -f1); do
	_n=$(uci -q get "dhcp.$d.name" | tr 'A-F' 'a-f')
	_i=$(uci -q get "dhcp.$d.ip" | tr 'A-F' 'a-f')
	[ -n "$_n" ] && [ -n "$_i" ] && echo "$_n|$_i" >> "$MAP"
done

# 1) 探测并仅保留当前在线可达的 fe80::（多候选时清理内核 STALE 僵尸邻居，休眠无应答跳过）
# 2) 对当前在线设备，补录新 fe80:: 并清理已轮换失效的旧 fe80:: 记录
for s in $(uci show dhcp 2>/dev/null | grep '=host$' | cut -d. -f2 | cut -d= -f1); do
	nm=$(uci -q get "dhcp.$s.name")
	macs=$(uci -q get "dhcp.$s.mac" | tr 'A-F' 'a-f')
	[ -z "$nm" ] || [ -z "$macs" ] && continue
	# 本机静态 fe80:: 不在 ND 邻居表中，跳过本机 MAC 避免误删
	if [ -n "$SELF_MAC" ]; then
		_is_self=0
		for _m in $macs; do
			[ "$_m" = "$SELF_MAC" ] && { _is_self=1; break; }
		done
		[ "$_is_self" = "1" ] && continue
	fi
	nm_l=$(printf '%s' "$nm" | tr 'A-F' 'a-f')

	candlines=$(awk -F'|' -v ms="$macs" '
		BEGIN { n = split(ms, a, /[[:space:]]+/); for (i = 1; i <= n; i++) if (a[i] != "") mset[a[i]] = 1 }
		($1 in mset) { print $2 "|" $3 }
	' "$NEIGH" | sort -u)
	[ -z "$candlines" ] && continue

	candcount=$(printf '%s\n' "$candlines" | wc -l)
	obslist=""
	if [ "$candcount" -gt 1 ]; then
		deadneigh=""
		for cl in $candlines; do
			cip=${cl%|*}
			cst=${cl#*|}
			if ping -6 -c 1 -W 1 "${cip}%${DEV}" >/dev/null 2>&1; then
				obslist="${obslist}${obslist:+
}${cip}"
			else
				case "$cst" in
					REACHABLE|DELAY|PROBE)
						obslist="${obslist}${obslist:+
}${cip}"
						;;
					*)
						deadneigh="${deadneigh} ${cip}"
						;;
				esac
			fi
		done
		# 若设备全无响应（休眠中），跳过不动，避免把 STALE 僵尸地址写入配置
		[ -z "$obslist" ] && continue
		for dip in $deadneigh; do
			ip -6 neigh del "$dip" dev "$DEV" 2>/dev/null || true
		done
	else
		cip=${candlines%|*}
		cst=${candlines#*|}
		case "$cst" in
			REACHABLE|DELAY|PROBE)
				obslist="$cip"
				;;
			*)
				if grep -qxF "$nm_l|$cip" "$MAP" || ping -6 -c 1 -W 1 "${cip}%${DEV}" >/dev/null 2>&1; then
					obslist="$cip"
				fi
				;;
		esac
	fi
	[ -z "$obslist" ] && continue

	# 1) 补录新观测地址
	for obs in $obslist; do
		grep -qxF "$nm_l|$obs" "$MAP" && continue
		uci -q add dhcp domain >/dev/null
		uci set dhcp.@domain[-1].name="$nm"
		uci set dhcp.@domain[-1].ip="$obs"
		echo "$nm_l|$obs" >> "$MAP"
		echo "$(date '+%F %T')  $nm: 新增 $obs" >> "$LOG"
		CHANGED=1
	done

	# 2) 清理该在线设备已不在有效 obslist 中的旧 fe80:: 记录（离线设备跳过不动）
	KILL=""
	while IFS='|' read -r _mn _mi; do
		[ "$_mn" = "$nm_l" ] || continue
		case "$_mi" in fe80:*) ;; *) continue ;; esac
		echo "$obslist" | grep -qxF "$_mi" && continue
		KILL="$KILL $_mi"
	done < "$MAP"

	for dead in $KILL; do
		ANON_IDX=""
		NAMED_SECS=""
		for d in $(uci show dhcp 2>/dev/null | grep '=domain$' | cut -d. -f2 | cut -d= -f1); do
			_dn=$(uci -q get "dhcp.$d.name" | tr 'A-F' 'a-f')
			_di=$(uci -q get "dhcp.$d.ip" | tr 'A-F' 'a-f')
			if [ "$_dn" = "$nm_l" ] && [ "$_di" = "$dead" ]; then
				case "$d" in
					@domain\[[0-9]*\])
						_idx="${d#@domain[}"
						ANON_IDX="$ANON_IDX ${_idx%]}"
						;;
					*)
						NAMED_SECS="$NAMED_SECS $d"
						;;
				esac
			fi
		done
		for sec in $NAMED_SECS; do
			uci -q delete "dhcp.$sec"
		done
		for i in $(echo "$ANON_IDX" | tr ' ' '\n' | sort -rn); do
			[ -n "$i" ] && uci -q delete "dhcp.@domain[$i]"
		done
		grep -vxF "${nm_l}|${dead}" "$MAP" > "${MAP}.tmp" 2>/dev/null || true
		mv "${MAP}.tmp" "$MAP"
		echo "$(date '+%F %T')  $nm: 清理失效 $dead (当前: $(echo "$obslist" | tr '\n' ' '))" >> "$LOG"
		CHANGED=1
	done
done

if [ "$CHANGED" = "1" ]; then
	uci commit dhcp
	/etc/init.d/dnsmasq reload >/dev/null 2>&1
	echo "$(date '+%F %T')  已提交 dhcp 变更并重载 dnsmasq" >> "$LOG"
else
	echo "$(date '+%F %T')  无变化" >> "$LOG"
fi

# 日志控容在 200 行以内（tmpfs 不磨损闪存）
if [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt 200 ]; then
	tail -n 200 "$LOG" > "${LOG}.tmp" && mv "${LOG}.tmp" "$LOG"
fi
exit 0
