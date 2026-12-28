#!/bin/sh
# Bandwidth limiter core script for OpenWrt / ImmortalWrt 21.02 (fw3 + tc + ifb)
# v1.3.0:
#   - per_ip : independent HTB + 256-bucket u32 hash cap per LAN IPv4 host
#              with optional 2-tier total cap, per-IP/MAC whitelist & custom limits,
#              optional fq_codel/sfq leaf qdisc, optional IPv6 shared cap
#   - global : shared WAN total cap (cake / htb+fq_codel / tbf)
#   - schedule : HH:MM time-window automatic limit/unlimit via cron
#   - MTK HWNAT runtime pause/restore (supports 1/0 and enabled/disabled formats)

STATE_DIR="/var/run/global_limit"
LOCK_DIR="/var/lock/global_limit.lock"
HNAT_TOGGLE="/sys/kernel/debug/hnat/hook_toggle"
DEFAULT_IFB="ifb4glimit"
LOGGER_TAG="global_limit"
CRON_FILE="/etc/crontabs/root"
CRON_TAG="#global-limit-sched"

log_info() {
	logger -t "$LOGGER_TAG" -p daemon.info "$*" 2>/dev/null || true
}

log_err() {
	logger -t "$LOGGER_TAG" -p daemon.err "$*" 2>/dev/null || true
	mkdir -p "$STATE_DIR"
	printf '%s\n' "$*" > "$STATE_DIR/last_error"
}

log_hnat_warn() {
	logger -t "$LOGGER_TAG" -p daemon.warning "$*" 2>/dev/null || true
	mkdir -p "$STATE_DIR"
	printf '%s\n' "$*" > "$STATE_DIR/hnat_warn"
}

acquire_lock() {
	mkdir -p "${LOCK_DIR%/*}" 2>/dev/null || true
	local i=0
	while ! mkdir "$LOCK_DIR" 2>/dev/null; do
		if [ -f "$LOCK_DIR/pid" ]; then
			local old_pid
			old_pid="$(cat "$LOCK_DIR/pid" 2>/dev/null)"
			if [ -n "$old_pid" ] && ! kill -0 "$old_pid" 2>/dev/null; then
				rm -rf "$LOCK_DIR" 2>/dev/null || true
				continue
			fi
		fi
		i=$((i + 1))
		[ "$i" -ge 30 ] && return 1
		sleep 1
	done
	printf '%s\n' "$$" > "$LOCK_DIR/pid"
	trap 'rm -rf "$LOCK_DIR" 2>/dev/null || true' EXIT INT TERM
	return 0
}

uci_get() {
	uci -q get "global_limit.main.$1" 2>/dev/null
}

valid_iface_name() {
	case "$1" in
		""|*[!A-Za-z0-9_.:-]*) return 1 ;;
		*) return 0 ;;
	esac
}

valid_ipv4() {
	awk -v ip="$1" 'BEGIN {
		n = split(ip, a, ".")
		if (n != 4) exit 1
		for (i = 1; i <= 4; i++) {
			if (a[i] !~ /^[0-9]+$/ || a[i] < 0 || a[i] > 255) exit 1
		}
		exit 0
	}'
}

valid_cidr24() {
	awk -v c="$1" 'BEGIN {
		if (c !~ /^[0-9]+\.[0-9]+\.[0-9]+\.0\/24$/) exit 1
		sub(/\.0\/24$/, "", c)
		n = split(c, a, ".")
		if (n != 3) exit 1
		for (i = 1; i <= 3; i++) {
			if (a[i] !~ /^[0-9]+$/ || a[i] < 0 || a[i] > 255) exit 1
		}
		exit 0
	}'
}

valid_hhmm() {
	awk -v t="$1" 'BEGIN {
		if (t !~ /^[0-9][0-9]:[0-9][0-9]$/) exit 1
		h = substr(t, 1, 2) + 0
		m = substr(t, 4, 2) + 0
		if (h < 0 || h > 23 || m < 0 || m > 59) exit 1
		exit 0
	}'
}

normalize_mac() {
	printf '%s' "$1" | tr 'A-F-' 'a-f:' | awk '{
		if ($0 ~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/) print $0
	}'
}

rate_to_kbit() {
	local val="$1"
	local unit="$2"
	[ -z "$val" ] && { echo 0; return; }
	awk -v v="$val" -v u="$unit" 'BEGIN {
		if (v !~ /^[0-9]+(\.[0-9]+)?$/) { print -1; exit }
		mult = (u == "mbs") ? 8000 : 1000
		k = int(v * mult + 0.5)
		if (k < 0 || k > 10000000) { print -1; exit }
		print k
	}'
}

calc_burst_bytes() {
	local kbit="$1"
	awk -v k="$kbit" 'BEGIN {
		b = int(k * 1.5)
		if (b < 3200) b = 3200
		if (b > 1572864) b = 1572864
		print b
	}'
}

calc_quantum_bytes() {
	local kbit="$1"
	awk -v k="$kbit" 'BEGIN {
		q = int((k * 125) / 100)
		if (q < 1514) q = 1514
		if (q > 15000) q = 15000
		print q
	}'
}

apply_reserve_pct() {
	local kbit="$1"
	local pct="$2"
	[ -z "$kbit" ] || [ "$kbit" -le 0 ] 2>/dev/null && { echo 0; return; }
	awk -v k="$kbit" -v p="${pct:-92}" 'BEGIN {
		if (p !~ /^[0-9]+$/) p = 92
		if (p < 50) p = 50
		if (p > 100) p = 100
		r = int((k * p) / 100 + 0.5)
		if (r < 1) r = 1
		print r
	}'
}

detect_wan_iface() {
	local dev=""
	# 1. Prefer live default route device (handles Wi-Fi repeater wwan/apclix0, PPPoE, etc.)
	dev="$(ip route show default 2>/dev/null | awk '/^default/ {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
	if valid_iface_name "$dev" && [ -d "/sys/class/net/$dev" ]; then
		printf '%s\n' "$dev"
		return 0
	fi
	# 2. Fallback: ubus wan status ONLY if interface is actually up
	if command -v ubus >/dev/null 2>&1 && command -v jsonfilter >/dev/null 2>&1; then
		local wan_up
		wan_up="$(ubus call network.interface.wan status 2>/dev/null | jsonfilter -e '@.up' 2>/dev/null)"
		if [ "$wan_up" = "true" ]; then
			dev="$(ubus call network.interface.wan status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)"
			if ! valid_iface_name "$dev" || [ ! -d "/sys/class/net/$dev" ]; then
				dev="$(ubus call network.interface.wan status 2>/dev/null | jsonfilter -e '@.device' 2>/dev/null)"
			fi
		fi
	fi
	if valid_iface_name "$dev" && [ -d "/sys/class/net/$dev" ]; then
		printf '%s\n' "$dev"
		return 0
	fi
	return 1
}

detect_lan_iface() {
	local dev=""
	if command -v ubus >/dev/null 2>&1 && command -v jsonfilter >/dev/null 2>&1; then
		dev="$(ubus call network.interface.lan status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)"
		if ! valid_iface_name "$dev" || [ ! -d "/sys/class/net/$dev" ]; then
			dev="$(ubus call network.interface.lan status 2>/dev/null | jsonfilter -e '@.device' 2>/dev/null)"
		fi
	fi
	if ! valid_iface_name "$dev" || [ ! -d "/sys/class/net/$dev" ]; then
		[ -d "/sys/class/net/br-lan" ] && dev="br-lan"
	fi
	if valid_iface_name "$dev" && [ -d "/sys/class/net/$dev" ]; then
		printf '%s\n' "$dev"
		return 0
	fi
	return 1
}

detect_lan_ipv4() {
	local dev="$1"
	local ip=""
	if command -v ubus >/dev/null 2>&1 && command -v jsonfilter >/dev/null 2>&1; then
		ip="$(ubus call network.interface.lan status 2>/dev/null | jsonfilter -e '@["ipv4-address"][0].address' 2>/dev/null)"
	fi
	if ! valid_ipv4 "$ip" && [ -n "$dev" ]; then
		ip="$(ip -4 addr show dev "$dev" 2>/dev/null | awk '/inet / {sub(/\/.*/, "", $2); print $2; exit}')"
	fi
	if valid_ipv4 "$ip"; then
		printf '%s\n' "$ip"
		return 0
	fi
	return 1
}

detect_lan_ipv6_global() {
	local dev="$1"
	[ -z "$dev" ] && return 1
	# Only public unicast IPv6 (2000::/3), ignore ULA fd../fc.. and fe80::
	ip -6 addr show dev "$dev" scope global 2>/dev/null | awk '/inet6 [23]/ {print $2; exit}'
}

resolve_iface() {
	local cfg_iface="$1"
	local mode="$2"
	if [ -z "$cfg_iface" ] || [ "$cfg_iface" = "auto" ]; then
		if [ "$mode" = "per_ip" ] || [ "$mode" = "elastic" ]; then
			detect_lan_iface
		else
			detect_wan_iface
		fi
		return $?
	fi
	if ! valid_iface_name "$cfg_iface"; then
		return 1
	fi
	if [ -d "/sys/class/net/$cfg_iface" ]; then
		printf '%s\n' "$cfg_iface"
		return 0
	fi
	if command -v ubus >/dev/null 2>&1 && command -v jsonfilter >/dev/null 2>&1; then
		local l3dev
		l3dev="$(ubus call "network.interface.$cfg_iface" status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)"
		if valid_iface_name "$l3dev" && [ -d "/sys/class/net/$l3dev" ]; then
			printf '%s\n' "$l3dev"
			return 0
		fi
	fi
	return 1
}

resolve_mac_to_ip() {
	local mac="$1"
	local prefix="$2"
	local ip=""

	# 1. DHCP leases
	if [ -r /tmp/dhcp.leases ]; then
		ip="$(awk -v m="$mac" -v p="${prefix}." 'tolower($2)==m && index($3,p)==1 {print $3; exit}' /tmp/dhcp.leases 2>/dev/null)"
		valid_ipv4 "$ip" && { printf '%s\n' "$ip"; return 0; }
	fi

	# 2. ARP table
	if [ -r /proc/net/arp ]; then
		ip="$(awk -v m="$mac" -v p="${prefix}." 'NR>1 && tolower($4)==m && index($1,p)==1 {print $1; exit}' /proc/net/arp 2>/dev/null)"
		valid_ipv4 "$ip" && { printf '%s\n' "$ip"; return 0; }
	fi

	# 3. Static DHCP host entries in /etc/config/dhcp
	local sec s_mac s_ip
	for sec in $(uci show dhcp 2>/dev/null | awk -F. '/=host$/ {sub(/=host$/, "", $2); print $2}'); do
		s_mac="$(uci -q get "dhcp.${sec}.mac" 2>/dev/null | tr 'A-F-' 'a-f:')"
		s_ip="$(uci -q get "dhcp.${sec}.ip" 2>/dev/null)"
		case " $s_mac " in
			*" $mac "*)
				if valid_ipv4 "$s_ip"; then
					case "$s_ip" in
						"${prefix}."*) printf '%s\n' "$s_ip"; return 0 ;;
					esac
				fi
				;;
		esac
	done

	return 1
}

# Build resolved per-IP override table in $STATE_DIR/rules_resolved.tsv
# Columns: octet  action  dl_kbit  ul_kbit
build_resolved_rules() {
	local prefix="$1"
	local unit="$2"
	local out_file="$STATE_DIR/rules_resolved.tsv"
	: > "$out_file"

	local sec r_en r_target r_action r_dl r_ul r_ip r_mac dl_k ul_k octet
	for sec in $(uci show global_limit 2>/dev/null | awk -F'[.=]' '/=rule$/ {print $2}'); do
		r_en="$(uci -q get "global_limit.${sec}.enabled" 2>/dev/null)"
		[ "$r_en" = "0" ] && continue

		r_target="$(uci -q get "global_limit.${sec}.target" 2>/dev/null | tr -d ' \t')"
		r_action="$(uci -q get "global_limit.${sec}.action" 2>/dev/null)"
		[ -z "$r_target" ] && continue
		[ -z "$r_action" ] && r_action="whitelist"

		r_ip=""
		if valid_ipv4 "$r_target"; then
			r_ip="$r_target"
		else
			r_mac="$(normalize_mac "$r_target")"
			if [ -n "$r_mac" ]; then
				r_ip="$(resolve_mac_to_ip "$r_mac" "$prefix" 2>/dev/null || true)"
			fi
		fi

		[ -z "$r_ip" ] && continue
		case "$r_ip" in
			"${prefix}."*) octet="${r_ip##*.}" ;;
			*) continue ;;
		esac
		[ "$octet" -ge 1 ] 2>/dev/null && [ "$octet" -le 254 ] 2>/dev/null || continue

		if [ "$r_action" = "whitelist" ]; then
			printf '%s\twhitelist\t0\t0\n' "$octet" >> "$out_file"
		elif [ "$r_action" = "game" ]; then
			printf '%s\tgame\t0\t0\n' "$octet" >> "$out_file"
		elif [ "$r_action" = "limit" ]; then
			r_dl="$(uci -q get "global_limit.${sec}.download" 2>/dev/null)"
			r_ul="$(uci -q get "global_limit.${sec}.upload" 2>/dev/null)"
			dl_k="$(rate_to_kbit "${r_dl:-0}" "$unit")"
			ul_k="$(rate_to_kbit "${r_ul:-0}" "$unit")"
			[ "$dl_k" -lt 0 ] && dl_k=0
			[ "$ul_k" -lt 0 ] && ul_k=0
			printf '%s\tlimit\t%s\t%s\n' "$octet" "$dl_k" "$ul_k" >> "$out_file"
		fi
	done
}

# Echoes: "default" | "whitelist" | "game" | "limit:<kbit>"
lookup_octet_rule() {
	local octet="$1"
	local dir="$2" # "dl" or "ul"
	local f="$STATE_DIR/rules_resolved.tsv"
	[ ! -f "$f" ] && { echo "default"; return; }
	awk -v o="$octet" -v d="$dir" '
		$1 == o {
			act = $2
			k = (d == "dl") ? $3 : $4
			found = 1
		}
		END {
			if (!found) { print "default"; exit }
			if (act == "whitelist") { print "whitelist"; exit }
			if (act == "game") { print "game"; exit }
			if (k == 0) { print "whitelist"; exit }
			print "limit:" k
		}
	' "$f"
}

sync_cron() {
	local enabled sched_en sched_start sched_end
	enabled="$(uci_get enabled)"
	sched_en="$(uci_get sched_enabled)"
	sched_start="$(uci_get sched_start)"
	sched_end="$(uci_get sched_end)"

	mkdir -p /etc/crontabs
	[ -f "$CRON_FILE" ] || : > "$CRON_FILE"

	local tmp_cron="$STATE_DIR/cron.tmp"
	grep -v "$CRON_TAG" "$CRON_FILE" > "$tmp_cron" 2>/dev/null || true

	if [ "$enabled" = "1" ] && [ "$sched_en" = "1" ] && \
		valid_hhmm "$sched_start" && valid_hhmm "$sched_end" && \
		[ "$sched_start" != "$sched_end" ]; then
		local sh sm eh em
		sh="${sched_start%:*}"; sh="${sh#0}"; [ -z "$sh" ] && sh=0
		sm="${sched_start#*:}"; sm="${sm#0}"; [ -z "$sm" ] && sm=0
		eh="${sched_end%:*}"; eh="${eh#0}"; [ -z "$eh" ] && eh=0
		em="${sched_end#*:}"; em="${em#0}"; [ -z "$em" ] && em=0
		printf '%s %s * * * /usr/libexec/global-limit/core.sh cron %s\n' "$sm" "$sh" "$CRON_TAG" >> "$tmp_cron"
		printf '%s %s * * * /usr/libexec/global-limit/core.sh cron %s\n' "$em" "$eh" "$CRON_TAG" >> "$tmp_cron"
	fi

	if ! cmp -s "$CRON_FILE" "$tmp_cron" 2>/dev/null; then
		mv "$tmp_cron" "$CRON_FILE"
		/etc/init.d/cron restart >/dev/null 2>&1 || true
	else
		rm -f "$tmp_cron"
	fi
}

# Returns 0 if shaping should be ACTIVE now, 1 if schedule says UNLIMITED now
schedule_should_limit() {
	local sched_en sched_start sched_end sched_action
	sched_en="$(uci_get sched_enabled)"
	[ "$sched_en" != "1" ] && return 0

	sched_start="$(uci_get sched_start)"
	sched_end="$(uci_get sched_end)"
	sched_action="$(uci_get sched_action)"
	[ -z "$sched_action" ] && sched_action="limit"

	valid_hhmm "$sched_start" || return 0
	valid_hhmm "$sched_end" || return 0
	[ "$sched_start" = "$sched_end" ] && return 0

	local in_win
	in_win="$(awk -v s="$sched_start" -v e="$sched_end" -v n="$(date +%H:%M)" 'BEGIN {
		sm = substr(s,1,2)*60 + substr(s,4,2)
		em = substr(e,1,2)*60 + substr(e,4,2)
		nm = substr(n,1,2)*60 + substr(n,4,2)
		if (sm < em) {
			print (nm >= sm && nm < em) ? 1 : 0
		} else {
			print (nm >= sm || nm < em) ? 1 : 0
		}
	}')"

	if [ "$sched_action" = "unlimit" ]; then
		[ "$in_win" = "1" ] && return 1 || return 0
	else
		[ "$in_win" = "1" ] && return 0 || return 1
	fi
}

load_kmods() {
	local mod
	for mod in sch_ingress sch_htb sch_tbf sch_fq_codel sch_sfq sch_cake cls_u32 act_mirred ifb; do
		if command -v modprobe >/dev/null 2>&1; then
			modprobe "$mod" 2>/dev/null || true
		fi
	done
}

prepare_ifb() {
	local ifb_dev="$DEFAULT_IFB"
	local created=0

	if [ -d "/sys/class/net/$ifb_dev" ]; then
		ip link set dev "$ifb_dev" up 2>/dev/null || return 1
		printf '%s %s\n' "$ifb_dev" "$created"
		return 0
	fi

	if ip link add name "$ifb_dev" type ifb 2>/dev/null; then
		created=1
		ip link set dev "$ifb_dev" up 2>/dev/null || {
			ip link del dev "$ifb_dev" 2>/dev/null || true
			return 1
		}
		printf '%s %s\n' "$ifb_dev" "$created"
		return 0
	fi

	if command -v insmod >/dev/null 2>&1 && [ ! -d "/sys/class/net/ifb0" ]; then
		insmod ifb numifbs=1 2>/dev/null || true
	fi
	if [ -d "/sys/class/net/ifb0" ]; then
		ifb_dev="ifb0"
		ip link set dev "$ifb_dev" up 2>/dev/null || return 1
		printf '%s %s\n' "$ifb_dev" "0"
		return 0
	fi

	return 1
}

cake_overhead_args() {
	case "$1" in
		pppoe) echo "pppoe-ptm ether-vlan" ;;
		ethernet) echo "ethernet" ;;
		*) echo "" ;;
	esac
}

apply_qdisc_cake() {
	local dev="$1"
	local kbit="$2"
	local is_ingress="$3"
	local overhead="$4"
	local extra=""
	[ "$is_ingress" = "1" ] && extra="ingress"
	local oh_args
	oh_args="$(cake_overhead_args "$overhead")"
	tc qdisc replace dev "$dev" root cake bandwidth "${kbit}kbit" besteffort nat $extra $oh_args 2>/dev/null
}

# Elastic CAKE on LAN: dst=download (dual-dsthost + ingress), src=upload (dual-srchost + optional ack-filter)
apply_qdisc_cake_elastic() {
	local dev="$1"
	local kbit="$2"
	local direction="$3"   # "dst" (download) or "src" (upload)
	local overhead="$4"
	local use_ack="${5:-1}"
	local host_opt="dual-dsthost"
	local extra="ingress"
	local ack_opt=""
	local oh_args
	oh_args="$(cake_overhead_args "$overhead")"
	if [ "$direction" = "src" ]; then
		host_opt="dual-srchost"
		extra=""
		[ "$use_ack" = "1" ] && ack_opt="ack-filter"
	fi

	tc qdisc del dev "$dev" root 2>/dev/null || true
	if [ -n "$ack_opt" ] && tc qdisc replace dev "$dev" root cake bandwidth "${kbit}kbit" besteffort nat $host_opt $ack_opt $oh_args 2>/dev/null; then
		echo "cake(${host_opt}+ack)"
		return 0
	fi
	if tc qdisc replace dev "$dev" root cake bandwidth "${kbit}kbit" besteffort nat $host_opt $extra $oh_args 2>/dev/null; then
		echo "cake(${host_opt})"
		return 0
	fi
	if tc qdisc replace dev "$dev" root cake bandwidth "${kbit}kbit" besteffort $host_opt $extra $oh_args 2>/dev/null; then
		echo "cake(${host_opt})"
		return 0
	fi
	return 1
}

apply_qdisc_htb() {
	local dev="$1"
	local kbit="$2"
	local burst quantum
	burst="$(calc_burst_bytes "$kbit")"
	quantum="$(calc_quantum_bytes "$kbit")"

	tc qdisc del dev "$dev" root 2>/dev/null || true
	tc qdisc add dev "$dev" root handle 1: htb default 10 2>/dev/null || return 1
	tc class add dev "$dev" parent 1: classid 1:10 htb rate "${kbit}kbit" ceil "${kbit}kbit" burst "$burst" cburst "$burst" quantum "$quantum" 2>/dev/null || {
		tc qdisc del dev "$dev" root 2>/dev/null || true
		return 1
	}
	if tc qdisc add dev "$dev" parent 1:10 handle 10: fq_codel 2>/dev/null; then
		echo "htb+fq_codel"
	else
		echo "htb"
	fi
	return 0
}

apply_qdisc_tbf() {
	local dev="$1"
	local kbit="$2"
	local burst
	burst="$(calc_burst_bytes "$kbit")"

	tc qdisc del dev "$dev" root 2>/dev/null || true
	tc qdisc add dev "$dev" root tbf rate "${kbit}kbit" burst "$burst" latency 50ms 2>/dev/null
}

apply_qdisc() {
	local dev="$1"
	local kbit="$2"
	local is_ingress="$3"
	local pref="$4"
	local overhead="$5"
	local actual=""

	case "$pref" in
		cake)
			if apply_qdisc_cake "$dev" "$kbit" "$is_ingress" "$overhead"; then
				echo "cake"
				return 0
			fi
			return 1
			;;
		htb)
			actual="$(apply_qdisc_htb "$dev" "$kbit")"
			if [ -n "$actual" ]; then
				echo "$actual"
				return 0
			fi
			return 1
			;;
		tbf)
			if apply_qdisc_tbf "$dev" "$kbit"; then
				echo "tbf"
				return 0
			fi
			return 1
			;;
		auto|*)
			if apply_qdisc_cake "$dev" "$kbit" "$is_ingress" "$overhead"; then
				echo "cake"
				return 0
			fi
			actual="$(apply_qdisc_htb "$dev" "$kbit")"
			if [ -n "$actual" ]; then
				echo "$actual"
				return 0
			fi
			if apply_qdisc_tbf "$dev" "$kbit"; then
				echo "tbf"
				return 0
			fi
			return 1
			;;
	esac
}

run_tc_batch() {
	local dev="$1"
	local batch_file="$2"
	local err_file="$STATE_DIR/tc_last_err"
	local err_msg=""

	rm -f "$err_file"
	tc qdisc del dev "$dev" root 2>/dev/null || true
	if tc -batch "$batch_file" 2>"$err_file"; then
		rm -f "$err_file"
		return 0
	fi

	# Fallback line-by-line (tc-tiny in some 21.02 builds does not support -batch)
	tc qdisc del dev "$dev" root 2>/dev/null || true
	while IFS= read -r line; do
		[ -z "$line" ] && continue
		# shellcheck disable=SC2086
		if ! err_msg="$(tc $line 2>&1)"; then
			printf '命令失败: tc %s -> %s\n' "$line" "${err_msg:-exit error}" > "$err_file"
			tc qdisc del dev "$dev" root 2>/dev/null || true
			return 1
		fi
	done < "$batch_file"

	rm -f "$err_file"
	return 0
}

write_per_ip_batch() {
	local batch_file="$1"
	local dev="$2"
	local default_kbit="$3"
	local total_kbit="$4"
	local direction="$5"     # "dst" (download) or "src" (upload)
	local prefix="$6"
	local router_ip="$7"
	local leaf_qdisc="$8"    # "none" | "fq_codel" | "sfq"
	local ipv6_mode="$9"     # "ignore" | "cap"
	local bypass_router="${10:-1}"
	local elastic_mode="${11:-0}"

	local cidr="${prefix}.0/24"
	local hash_offset="16"
	local router_match_dir="src"
	local dir_key="dl"
	if [ "$direction" = "src" ]; then
		hash_offset="12"
		router_match_dir="dst"
		dir_key="ul"
	fi

	local router_last=""
	case "$router_ip" in
		"${prefix}."*) router_last="${router_ip##*.}" ;;
	esac

	local parent_class="1:"
	local min_share=0
	local game_share=0
	if [ "$total_kbit" -gt 0 ]; then
		parent_class="1:1"
		min_share=$((total_kbit / 64))
		[ "$min_share" -lt 128 ] && min_share=128
		[ "$min_share" -gt "$total_kbit" ] && min_share="$total_kbit"
		game_share=$((total_kbit / 8))
		[ "$game_share" -lt "$min_share" ] && game_share="$min_share"
		[ "$game_share" -gt "$total_kbit" ] && game_share="$total_kbit"
	fi

	{
		echo "qdisc add dev $dev root handle 1: htb default 999 r2q 100"
		echo "class add dev $dev parent 1: classid 1:999 htb rate 10000mbit ceil 10000mbit burst 1m cburst 1m quantum 60000"

		if [ "$total_kbit" -gt 0 ]; then
			local tburst tquantum
			tburst="$(calc_burst_bytes "$total_kbit")"
			tquantum="$(calc_quantum_bytes "$total_kbit")"
			echo "class add dev $dev parent 1: classid 1:1 htb rate ${total_kbit}kbit ceil ${total_kbit}kbit burst $tburst cburst $tburst quantum $tquantum"
		fi

		# Priority 1: optionally bypass router itself (LuCI/SSH/DNS/DHCP) and always bypass LAN-to-LAN traffic
		if [ "$bypass_router" = "1" ] && [ -n "$router_ip" ]; then
			echo "filter add dev $dev parent 1: protocol ip prio 1 u32 match ip $router_match_dir ${router_ip}/32 flowid 1:999"
		fi
		echo "filter add dev $dev parent 1: protocol ip prio 1 u32 match ip src $cidr match ip dst $cidr flowid 1:999"

		# Priority 2: 256-bucket u32 hash table keyed on last octet of client IP
		echo "filter add dev $dev parent 1: protocol ip prio 2 handle 2: u32 divisor 256"
		echo "filter add dev $dev parent 1: protocol ip prio 2 u32 match ip $direction $cidr hashkey mask 0x000000ff at $hash_offset link 2:"

		local i=1
		while [ "$i" -le 254 ]; do
			if [ "$i" != "$router_last" ]; then
				local bucket_hex class_hex rule_res ip_kbit ip_prio ip_rate ip_burst ip_quantum
				bucket_hex="$(printf '%x' "$i")"
				class_hex="$(printf '%x' $((256 + i)))"
				rule_res="$(lookup_octet_rule "$i" "$dir_key")"

				if [ "$rule_res" = "whitelist" ]; then
					echo "filter add dev $dev parent 1: protocol ip prio 2 u32 ht 2:${bucket_hex}: match ip $direction ${prefix}.${i}/32 flowid 1:999"
				elif [ "$rule_res" = "game" ]; then
					if [ "$total_kbit" -gt 0 ]; then
						ip_kbit="$total_kbit"
						ip_rate="$game_share"
						ip_burst="$(calc_burst_bytes "$ip_kbit")"
						ip_quantum="$(calc_quantum_bytes "$ip_rate")"
						echo "class add dev $dev parent $parent_class classid 1:${class_hex} htb rate ${ip_rate}kbit ceil ${ip_kbit}kbit burst $ip_burst cburst $ip_burst quantum $ip_quantum prio 0"
						if [ "$leaf_qdisc" = "fq_codel" ]; then
							echo "qdisc add dev $dev parent 1:${class_hex} handle ${class_hex}: fq_codel limit 256 flows 64 quantum 300"
						elif [ "$leaf_qdisc" = "sfq" ]; then
							echo "qdisc add dev $dev parent 1:${class_hex} handle ${class_hex}: sfq perturb 10"
						fi
						echo "filter add dev $dev parent 1: protocol ip prio 2 u32 ht 2:${bucket_hex}: match ip $direction ${prefix}.${i}/32 flowid 1:${class_hex}"
					else
						echo "filter add dev $dev parent 1: protocol ip prio 2 u32 ht 2:${bucket_hex}: match ip $direction ${prefix}.${i}/32 flowid 1:999"
					fi
				else
					ip_prio=""
					if [ "${rule_res#limit:}" != "$rule_res" ]; then
						ip_kbit="${rule_res#limit:}"
						[ "$elastic_mode" = "1" ] && [ "$total_kbit" -gt 0 ] && [ "$ip_kbit" -gt "$total_kbit" ] && ip_kbit="$total_kbit"
						[ "$elastic_mode" = "1" ] && ip_prio="2"
					else
						ip_kbit="$default_kbit"
						[ "$elastic_mode" = "1" ] && ip_prio="3"
					fi

					if [ "$ip_kbit" -gt 0 ]; then
						ip_burst="$(calc_burst_bytes "$ip_kbit")"
						if [ "$total_kbit" -gt 0 ]; then
							ip_rate="$min_share"
							[ "$ip_rate" -gt "$ip_kbit" ] && ip_rate="$ip_kbit"
						else
							ip_rate="$ip_kbit"
						fi
						ip_quantum="$(calc_quantum_bytes "$ip_rate")"
						if [ -n "$ip_prio" ]; then
							echo "class add dev $dev parent $parent_class classid 1:${class_hex} htb rate ${ip_rate}kbit ceil ${ip_kbit}kbit burst $ip_burst cburst $ip_burst quantum $ip_quantum prio $ip_prio"
						else
							echo "class add dev $dev parent $parent_class classid 1:${class_hex} htb rate ${ip_rate}kbit ceil ${ip_kbit}kbit burst $ip_burst cburst $ip_burst quantum $ip_quantum"
						fi
						if [ "$leaf_qdisc" = "fq_codel" ]; then
							echo "qdisc add dev $dev parent 1:${class_hex} handle ${class_hex}: fq_codel limit 256 flows 64 quantum 300"
						elif [ "$leaf_qdisc" = "sfq" ]; then
							echo "qdisc add dev $dev parent 1:${class_hex} handle ${class_hex}: sfq perturb 10"
						fi
						echo "filter add dev $dev parent 1: protocol ip prio 2 u32 ht 2:${bucket_hex}: match ip $direction ${prefix}.${i}/32 flowid 1:${class_hex}"
					else
						echo "filter add dev $dev parent 1: protocol ip prio 2 u32 ht 2:${bucket_hex}: match ip $direction ${prefix}.${i}/32 flowid 1:999"
					fi
				fi
			fi
			i=$((i + 1))
		done

		# Priority 3 (optional): cap global IPv6 unicast traffic (2000::/3) into class 1:200
		if [ "$ipv6_mode" = "cap" ]; then
			local v6_kbit="$total_kbit"
			[ "$v6_kbit" -le 0 ] && v6_kbit="$default_kbit"
			if [ "$v6_kbit" -gt 0 ]; then
				local v6_burst v6_rate
				v6_burst="$(calc_burst_bytes "$v6_kbit")"
				v6_rate="$v6_kbit"
				if [ "$total_kbit" -gt 0 ]; then
					v6_rate="$min_share"
					[ "$v6_rate" -gt "$v6_kbit" ] && v6_rate="$v6_kbit"
				fi
				echo "class add dev $dev parent $parent_class classid 1:200 htb rate ${v6_rate}kbit ceil ${v6_kbit}kbit burst $v6_burst cburst $v6_burst quantum 15000"
				echo "filter add dev $dev parent 1: protocol ipv6 prio 3 u32 match ip6 $direction fe80::/10 flowid 1:999"
				echo "filter add dev $dev parent 1: protocol ipv6 prio 3 u32 match ip6 $direction fc00::/7 flowid 1:999"
				echo "filter add dev $dev parent 1: protocol ipv6 prio 3 u32 match ip6 $direction 2000::/3 flowid 1:200"
			fi
		fi
	} > "$batch_file"
}

# Echoes resolved algorithm name on success (e.g. "per-ip-htb+sfq" or "elastic-htb+fq_codel+prio")
apply_per_ip_htb() {
	local dev="$1"
	local kbit="$2"
	local total_kbit="$3"
	local direction="$4"
	local prefix="$5"
	local router_ip="$6"
	local leaf_pref="$7"
	local ipv6_mode="$8"
	local bypass_router="${9:-1}"
	local elastic_mode="${10:-0}"

	local base_tag="per-ip-htb"
	[ "$elastic_mode" = "1" ] && base_tag="elastic-htb"

	local batch_file="$STATE_DIR/tc_batch_${direction}.txt"
	local used_leaf="$leaf_pref"
	local used_v6="$ipv6_mode"

	# Attempt 1: requested leaf_qdisc + ipv6_mode
	write_per_ip_batch "$batch_file" "$dev" "$kbit" "$total_kbit" "$direction" "$prefix" "$router_ip" "$used_leaf" "$used_v6" "$bypass_router" "$elastic_mode"
	if run_tc_batch "$dev" "$batch_file"; then
		rm -f "$batch_file"
		local tag="$base_tag"
		[ "$used_leaf" != "none" ] && tag="${tag}+${used_leaf}"
		if [ "$elastic_mode" = "1" ]; then
			tag="${tag}+prio"
		elif [ "$total_kbit" -gt 0 ]; then
			tag="${tag}+total"
		fi
		echo "$tag"
		return 0
	fi

	# Attempt 2: drop leaf_qdisc if module isn't supported by kernel
	if [ "$used_leaf" != "none" ]; then
		used_leaf="none"
		write_per_ip_batch "$batch_file" "$dev" "$kbit" "$total_kbit" "$direction" "$prefix" "$router_ip" "$used_leaf" "$used_v6" "$bypass_router" "$elastic_mode"
		if run_tc_batch "$dev" "$batch_file"; then
			rm -f "$batch_file"
			log_info "Leaf qdisc ${leaf_pref} unavailable on ${dev}, fell back to plain HTB"
			local tag="$base_tag"
			if [ "$elastic_mode" = "1" ]; then
				tag="${tag}+prio"
			elif [ "$total_kbit" -gt 0 ]; then
				tag="${tag}+total"
			fi
			echo "$tag"
			return 0
		fi
	fi

	# Attempt 3: drop IPv6 filter if kernel u32 ipv6 match fails
	if [ "$used_v6" = "cap" ]; then
		used_v6="ignore"
		write_per_ip_batch "$batch_file" "$dev" "$kbit" "$total_kbit" "$direction" "$prefix" "$router_ip" "none" "$used_v6" "$bypass_router" "$elastic_mode"
		if run_tc_batch "$dev" "$batch_file"; then
			rm -f "$batch_file"
			log_info "IPv6 u32 cap unavailable on ${dev}, fell back to IPv4-only"
			local tag="$base_tag"
			if [ "$elastic_mode" = "1" ]; then
				tag="${tag}+prio"
			elif [ "$total_kbit" -gt 0 ]; then
				tag="${tag}+total"
			fi
			echo "$tag"
			return 0
		fi
	fi

	rm -f "$batch_file"
	return 1
}

pause_mtk_hnat() {
	if [ -w "$HNAT_TOGGLE" ]; then
		local cur after
		cur="$(cat "$HNAT_TOGGLE" 2>/dev/null)"
		case "$cur" in
			1|enabled*|on*)
				echo 0 > "$HNAT_TOGGLE" 2>/dev/null || true
				after="$(cat "$HNAT_TOGGLE" 2>/dev/null)"
				case "$after" in
					0|disabled*|off*)
						echo "1" > "$STATE_DIR/hnat_was_on"
						log_info "Paused MTK HWNAT (hook_toggle=${after}) while rate limit is active"
						;;
					*)
						echo disabled > "$HNAT_TOGGLE" 2>/dev/null || true
						after="$(cat "$HNAT_TOGGLE" 2>/dev/null)"
						case "$after" in
							0|disabled*|off*)
								echo "1" > "$STATE_DIR/hnat_was_on"
								log_info "Paused MTK HWNAT (hook_toggle=${after}) while rate limit is active"
								;;
							*)
								log_hnat_warn "限速规则已挂载，但无法暂停 MTK HWNAT（hook_toggle 当前仍为: ${after}）"
								return 1
								;;
						esac
						;;
				esac
				;;
		esac
	fi
}

restore_mtk_hnat() {
	if [ -f "$STATE_DIR/hnat_was_on" ]; then
		if [ -w "$HNAT_TOGGLE" ]; then
			echo 1 > "$HNAT_TOGGLE" 2>/dev/null || true
			local after
			after="$(cat "$HNAT_TOGGLE" 2>/dev/null)"
			case "$after" in
				1|enabled*|on*)
					log_info "Restored MTK HWNAT (hook_toggle=${after})"
					;;
				*)
					echo enabled > "$HNAT_TOGGLE" 2>/dev/null || true
					;;
			esac
		fi
		rm -f "$STATE_DIR/hnat_was_on"
	fi
}

clear_rules() {
	local prev_iface=""
	local prev_ifb=""
	local prev_created="0"

	[ -f "$STATE_DIR/iface" ] && prev_iface="$(cat "$STATE_DIR/iface" 2>/dev/null)"
	[ -f "$STATE_DIR/ifb" ] && prev_ifb="$(cat "$STATE_DIR/ifb" 2>/dev/null)"
	[ -f "$STATE_DIR/ifb_created" ] && prev_created="$(cat "$STATE_DIR/ifb_created" 2>/dev/null)"

	if valid_iface_name "$prev_iface" && [ -d "/sys/class/net/$prev_iface" ]; then
		tc qdisc del dev "$prev_iface" root 2>/dev/null || true
		tc qdisc del dev "$prev_iface" ingress 2>/dev/null || true
	fi

	if valid_iface_name "$prev_ifb" && [ -d "/sys/class/net/$prev_ifb" ]; then
		tc qdisc del dev "$prev_ifb" root 2>/dev/null || true
		if [ "$prev_created" = "1" ]; then
			ip link set dev "$prev_ifb" down 2>/dev/null || true
			ip link del dev "$prev_ifb" 2>/dev/null || true
		fi
	fi

	restore_mtk_hnat

	rm -f "$STATE_DIR/iface" "$STATE_DIR/ifb" "$STATE_DIR/ifb_created" \
		"$STATE_DIR/mode" "$STATE_DIR/lan_cidr" "$STATE_DIR/router_ip" \
		"$STATE_DIR/bypass_router_ip" "$STATE_DIR/hnat_warn" \
		"$STATE_DIR/qdisc_up" "$STATE_DIR/qdisc_down" \
		"$STATE_DIR/dl_kbit" "$STATE_DIR/ul_kbit" \
		"$STATE_DIR/total_dl_kbit" "$STATE_DIR/total_ul_kbit" \
		"$STATE_DIR/active" "$STATE_DIR/sched_paused" \
		"$STATE_DIR/rules_resolved.tsv" "$STATE_DIR"/tc_batch_*.txt
}

setup_ingress_redirect() {
	local dev="$1"
	local ifb_info ifb_dev ifb_created
	ifb_info="$(prepare_ifb)" || {
		log_err "无法创建 IFB 虚拟网卡，请安装 kmod-ifb"
		return 1
	}
	ifb_dev="$(printf '%s' "$ifb_info" | awk '{print $1}')"
	ifb_created="$(printf '%s' "$ifb_info" | awk '{print $2}')"

	printf '%s\n' "$ifb_dev" > "$STATE_DIR/ifb"
	printf '%s\n' "$ifb_created" > "$STATE_DIR/ifb_created"

	tc qdisc del dev "$dev" ingress 2>/dev/null || true
	if ! tc qdisc add dev "$dev" handle ffff: ingress 2>/dev/null; then
		log_err "无法在接口 ${dev} 上创建 ingress 队列，请检查 kmod-sched-core"
		return 1
	fi
	if ! tc filter add dev "$dev" parent ffff: protocol all u32 match u32 0 0 action mirred egress redirect dev "$ifb_dev" 2>/dev/null; then
		if ! tc filter add dev "$dev" parent ffff: protocol ip u32 match u32 0 0 action mirred egress redirect dev "$ifb_dev" 2>/dev/null; then
			log_err "无法将 ${dev} 流量重定向到 ${ifb_dev}，请检查 cls_u32 / act_mirred"
			return 1
		fi
	fi
	printf '%s\n' "$ifb_dev"
	return 0
}

cmd_stop() {
	acquire_lock || { log_err "Failed to acquire lock"; return 1; }
	clear_rules
	rm -f "$STATE_DIR/last_error"
	sync_cron
	log_info "Stopped rate limiting"
	return 0
}

has_custom_limit_rules() {
	local f="$STATE_DIR/rules_resolved.tsv"
	[ -f "$f" ] && awk '$2=="limit" && ($3>0 || $4>0) {found=1} END {exit !found}' "$f"
}

cmd_start() {
	acquire_lock || { log_err "Failed to acquire lock"; return 1; }
	mkdir -p "$STATE_DIR"
	clear_rules
	rm -f "$STATE_DIR/last_error"
	sync_cron

	local enabled
	enabled="$(uci_get enabled)"
	[ "$enabled" != "1" ] && {
		log_info "Service is disabled in UCI"
		return 0
	}

	if ! schedule_should_limit; then
		printf '1\n' > "$STATE_DIR/sched_paused"
		log_info "Outside active schedule window, rate limiting paused"
		return 0
	fi

	if ! command -v tc >/dev/null 2>&1; then
		log_err "缺少 tc 命令，请先安装 tc-tiny 或 tc-full"
		return 1
	fi

	local mode unit cfg_iface cfg_cidr bypass_router dl_val ul_val tot_dl_val tot_ul_val qdisc_pref overhead leaf_qdisc ipv6_mode pause_hnat
	local elastic_engine elastic_reserve_pct elastic_ack
	mode="$(uci_get mode)"
	unit="$(uci_get unit)"
	cfg_iface="$(uci_get interface)"
	cfg_cidr="$(uci_get lan_cidr)"
	bypass_router="$(uci_get bypass_router_ip)"
	dl_val="$(uci_get download_mbps)"
	ul_val="$(uci_get upload_mbps)"
	tot_dl_val="$(uci_get total_download)"
	tot_ul_val="$(uci_get total_upload)"
	elastic_engine="$(uci_get elastic_engine)"
	elastic_reserve_pct="$(uci_get elastic_reserve_pct)"
	elastic_ack="$(uci_get elastic_cake_ack_filter)"
	qdisc_pref="$(uci_get qdisc)"
	overhead="$(uci_get overhead)"
	leaf_qdisc="$(uci_get leaf_qdisc)"
	ipv6_mode="$(uci_get ipv6_mode)"
	pause_hnat="$(uci_get pause_hnat)"

	[ -z "$mode" ] && mode="per_ip"
	[ -z "$unit" ] && unit="mbps"
	[ -z "$cfg_iface" ] && cfg_iface="auto"
	[ -z "$cfg_cidr" ] && cfg_cidr="auto"
	[ -z "$bypass_router" ] && bypass_router="1"
	[ -z "$elastic_engine" ] && elastic_engine="auto"
	[ -z "$elastic_reserve_pct" ] && elastic_reserve_pct="92"
	[ -z "$elastic_ack" ] && elastic_ack="1"
	[ -z "$qdisc_pref" ] && qdisc_pref="auto"
	[ -z "$overhead" ] && overhead="none"
	[ -z "$leaf_qdisc" ] && leaf_qdisc="none"
	[ -z "$ipv6_mode" ] && ipv6_mode="ignore"
	[ -z "$pause_hnat" ] && pause_hnat="1"

	local dl_kbit ul_kbit tot_dl_kbit tot_ul_kbit
	dl_kbit="$(rate_to_kbit "$dl_val" "$unit")"
	ul_kbit="$(rate_to_kbit "$ul_val" "$unit")"
	tot_dl_kbit="$(rate_to_kbit "${tot_dl_val:-0}" "$unit")"
	tot_ul_kbit="$(rate_to_kbit "${tot_ul_val:-0}" "$unit")"

	if [ "$dl_kbit" -lt 0 ] || [ "$ul_kbit" -lt 0 ] || [ "$tot_dl_kbit" -lt 0 ] || [ "$tot_ul_kbit" -lt 0 ]; then
		log_err "限速数值无效（下载: ${dl_val}，上传: ${ul_val}，总下载: ${tot_dl_val}，总上传: ${tot_ul_val}）"
		return 1
	fi

	local dev
	dev="$(resolve_iface "$cfg_iface" "$mode")" || {
		log_err "无法找到生效网络接口: ${cfg_iface}"
		return 1
	}

	load_kmods
	printf '%s\n' "$dev" > "$STATE_DIR/iface"
	printf '%s\n' "$mode" > "$STATE_DIR/mode"
	printf '%s\n' "$bypass_router" > "$STATE_DIR/bypass_router_ip"

	local qdisc_up="" qdisc_down=""

	if [ "$mode" = "per_ip" ]; then
		local router_ip="" lan_prefix="" lan_cidr=""
		router_ip="$(detect_lan_ipv4 "$dev" 2>/dev/null || true)"

		if [ "$cfg_cidr" = "auto" ]; then
			if [ -n "$router_ip" ]; then
				lan_prefix="${router_ip%.*}"
				lan_cidr="${lan_prefix}.0/24"
			else
				clear_rules
				log_err "无法自动检测局域网 IPv4 网段，请手动填写 /24 网段（如 192.168.1.0/24）"
				return 1
			fi
		else
			if ! valid_cidr24 "$cfg_cidr"; then
				clear_rules
				log_err "局域网网段格式无效: ${cfg_cidr}（仅支持末段为 .0/24 的网段，例如 192.168.5.0/24）"
				return 1
			fi
			lan_cidr="$cfg_cidr"
			lan_prefix="${cfg_cidr%.0/24}"
		fi

		build_resolved_rules "$lan_prefix" "$unit"

		if [ "$dl_kbit" -eq 0 ] && [ "$ul_kbit" -eq 0 ] && \
			[ "$tot_dl_kbit" -eq 0 ] && [ "$tot_ul_kbit" -eq 0 ] && \
			! has_custom_limit_rules; then
			clear_rules
			log_info "No non-zero limits configured, nothing to apply"
			return 0
		fi

		printf '%s\n' "$lan_cidr" > "$STATE_DIR/lan_cidr"
		[ -n "$router_ip" ] && printf '%s\n' "$router_ip" > "$STATE_DIR/router_ip"
		printf '%s\n' "$tot_dl_kbit" > "$STATE_DIR/total_dl_kbit"
		printf '%s\n' "$tot_ul_kbit" > "$STATE_DIR/total_ul_kbit"

		# Download on br-lan egress (match ip dst)
		if [ "$dl_kbit" -gt 0 ] || [ "$tot_dl_kbit" -gt 0 ] || has_custom_limit_rules; then
			qdisc_down="$(apply_per_ip_htb "$dev" "$dl_kbit" "$tot_dl_kbit" "dst" "$lan_prefix" "$router_ip" "$leaf_qdisc" "$ipv6_mode" "$bypass_router")" || {
				local tc_detail=""
				[ -f "$STATE_DIR/tc_last_err" ] && tc_detail="$(head -n 1 "$STATE_DIR/tc_last_err" 2>/dev/null || true)"
				clear_rules
				if [ -n "$tc_detail" ]; then
					log_err "无法在 ${dev} 上创建按 IP 下载限速规则（${tc_detail}）"
				else
					log_err "无法在 ${dev} 上创建按 IP 下载限速规则，请检查 kmod-sched-core / cls_u32"
				fi
				return 1
			}
			printf '%s\n' "$qdisc_down" > "$STATE_DIR/qdisc_down"
			printf '%s\n' "$dl_kbit" > "$STATE_DIR/dl_kbit"
		fi

		# Upload on br-lan ingress -> IFB (match ip src)
		if [ "$ul_kbit" -gt 0 ] || [ "$tot_ul_kbit" -gt 0 ] || has_custom_limit_rules; then
			local ifb_dev
			ifb_dev="$(setup_ingress_redirect "$dev")" || {
				clear_rules
				return 1
			}
			qdisc_up="$(apply_per_ip_htb "$ifb_dev" "$ul_kbit" "$tot_ul_kbit" "src" "$lan_prefix" "$router_ip" "$leaf_qdisc" "$ipv6_mode" "$bypass_router")" || {
				local tc_detail=""
				[ -f "$STATE_DIR/tc_last_err" ] && tc_detail="$(head -n 1 "$STATE_DIR/tc_last_err" 2>/dev/null || true)"
				clear_rules
				if [ -n "$tc_detail" ]; then
					log_err "无法在 ${ifb_dev} 上创建按 IP 上传限速规则（${tc_detail}）"
				else
					log_err "无法在 ${ifb_dev} 上创建按 IP 上传限速规则，请检查 kmod-sched-core / cls_u32"
				fi
				return 1
			}
			printf '%s\n' "$qdisc_up" > "$STATE_DIR/qdisc_up"
			printf '%s\n' "$ul_kbit" > "$STATE_DIR/ul_kbit"
		fi
	elif [ "$mode" = "elastic" ]; then
		local eff_dl_kbit eff_ul_kbit router_ip="" lan_prefix="" lan_cidr="" use_cake=0
		eff_dl_kbit="$(apply_reserve_pct "$dl_kbit" "$elastic_reserve_pct")"
		eff_ul_kbit="$(apply_reserve_pct "$ul_kbit" "$elastic_reserve_pct")"

		if [ "$eff_dl_kbit" -eq 0 ] && [ "$eff_ul_kbit" -eq 0 ]; then
			clear_rules
			log_info "Both download and upload rates are 0 in elastic mode, nothing to apply"
			return 0
		fi

		router_ip="$(detect_lan_ipv4 "$dev" 2>/dev/null || true)"
		if [ "$cfg_cidr" = "auto" ]; then
			if [ -n "$router_ip" ]; then
				lan_prefix="${router_ip%.*}"
				lan_cidr="${lan_prefix}.0/24"
			fi
		else
			if ! valid_cidr24 "$cfg_cidr"; then
				clear_rules
				log_err "局域网网段格式无效: ${cfg_cidr}（仅支持末段为 .0/24 的网段，例如 192.168.5.0/24）"
				return 1
			fi
			lan_cidr="$cfg_cidr"
			lan_prefix="${cfg_cidr%.0/24}"
		fi

		[ -n "$lan_cidr" ] && printf '%s\n' "$lan_cidr" > "$STATE_DIR/lan_cidr"
		[ -n "$router_ip" ] && printf '%s\n' "$router_ip" > "$STATE_DIR/router_ip"
		printf '%s\n' "$eff_dl_kbit" > "$STATE_DIR/total_dl_kbit"
		printf '%s\n' "$eff_ul_kbit" > "$STATE_DIR/total_ul_kbit"
		[ -n "$lan_prefix" ] && build_resolved_rules "$lan_prefix" "$unit"

		local want_cake=0
		if [ "$elastic_engine" = "cake" ]; then
			want_cake=1
		elif [ "$elastic_engine" = "auto" ]; then
			if ls /lib/modules/"$(uname -r)"/sch_cake.ko >/dev/null 2>&1 || grep -q '^sch_cake ' /proc/modules 2>/dev/null; then
				want_cake=1
			fi
		fi

		if [ "$want_cake" = "1" ]; then
			local cake_ok=1
			if [ "$eff_dl_kbit" -gt 0 ]; then
				qdisc_down="$(apply_qdisc_cake_elastic "$dev" "$eff_dl_kbit" "dst" "$overhead" "$elastic_ack")" || cake_ok=0
			fi
			if [ "$cake_ok" = "1" ] && [ "$eff_ul_kbit" -gt 0 ]; then
				local ifb_dev
				ifb_dev="$(setup_ingress_redirect "$dev")" || cake_ok=0
				if [ "$cake_ok" = "1" ]; then
					qdisc_up="$(apply_qdisc_cake_elastic "$ifb_dev" "$eff_ul_kbit" "src" "$overhead" "$elastic_ack")" || cake_ok=0
				fi
			fi
			if [ "$cake_ok" = "1" ]; then
				use_cake=1
				[ -n "$qdisc_down" ] && { printf '%s\n' "$qdisc_down" > "$STATE_DIR/qdisc_down"; printf '%s\n' "$eff_dl_kbit" > "$STATE_DIR/dl_kbit"; }
				[ -n "$qdisc_up" ] && { printf '%s\n' "$qdisc_up" > "$STATE_DIR/qdisc_up"; printf '%s\n' "$eff_ul_kbit" > "$STATE_DIR/ul_kbit"; }
			elif [ "$elastic_engine" = "cake" ]; then
				clear_rules
				log_err "无法在接口 ${dev} 上挂载 CAKE 弹性限速，请安装 kmod-sched-cake 或将引擎改为“自动选择”"
				return 1
			else
				tc qdisc del dev "$dev" root 2>/dev/null || true
				tc qdisc del dev "$dev" ingress 2>/dev/null || true
				qdisc_down=""
				qdisc_up=""
			fi
		fi

		if [ "$use_cake" = "0" ]; then
			if [ -z "$lan_prefix" ]; then
				clear_rules
				log_err "弹性全局回退到 HTB 游戏优先模式时无法检测局域网 /24 网段，请手动填写 lan_cidr"
				return 1
			fi
			local el_leaf="$leaf_qdisc"
			[ "$el_leaf" = "none" ] && el_leaf="fq_codel"

			if [ "$eff_dl_kbit" -gt 0 ]; then
				qdisc_down="$(apply_per_ip_htb "$dev" "$eff_dl_kbit" "$eff_dl_kbit" "dst" "$lan_prefix" "$router_ip" "$el_leaf" "$ipv6_mode" "$bypass_router" "1")" || {
					local tc_detail=""
					[ -f "$STATE_DIR/tc_last_err" ] && tc_detail="$(head -n 1 "$STATE_DIR/tc_last_err" 2>/dev/null || true)"
					clear_rules
					if [ -n "$tc_detail" ]; then
						log_err "无法在 ${dev} 上创建弹性下载限速规则（${tc_detail}）"
					else
						log_err "无法在 ${dev} 上创建弹性下载限速规则，请检查 kmod-sched-core / cls_u32"
					fi
					return 1
				}
				printf '%s\n' "$qdisc_down" > "$STATE_DIR/qdisc_down"
				printf '%s\n' "$eff_dl_kbit" > "$STATE_DIR/dl_kbit"
			fi

			if [ "$eff_ul_kbit" -gt 0 ]; then
				local ifb_dev
				ifb_dev="$(setup_ingress_redirect "$dev")" || {
					clear_rules
					return 1
				}
				qdisc_up="$(apply_per_ip_htb "$ifb_dev" "$eff_ul_kbit" "$eff_ul_kbit" "src" "$lan_prefix" "$router_ip" "$el_leaf" "$ipv6_mode" "$bypass_router" "1")" || {
					local tc_detail=""
					[ -f "$STATE_DIR/tc_last_err" ] && tc_detail="$(head -n 1 "$STATE_DIR/tc_last_err" 2>/dev/null || true)"
					clear_rules
					if [ -n "$tc_detail" ]; then
						log_err "无法在 ${ifb_dev} 上创建弹性上传限速规则（${tc_detail}）"
					else
						log_err "无法在 ${ifb_dev} 上创建弹性上传限速规则，请检查 kmod-sched-core / cls_u32"
					fi
					return 1
				}
				printf '%s\n' "$qdisc_up" > "$STATE_DIR/qdisc_up"
				printf '%s\n' "$eff_ul_kbit" > "$STATE_DIR/ul_kbit"
			fi
		fi
	else
		if [ "$dl_kbit" -eq 0 ] && [ "$ul_kbit" -eq 0 ]; then
			clear_rules
			log_info "Both download and upload limits are 0 (unlimited), nothing to apply"
			return 0
		fi

		if [ "$ul_kbit" -gt 0 ]; then
			qdisc_up="$(apply_qdisc "$dev" "$ul_kbit" "0" "$qdisc_pref" "$overhead")" || {
				clear_rules
				log_err "无法在接口 ${dev} 上应用上传限速算法 (${qdisc_pref})，请检查 kmod-sched-core / kmod-sched-cake"
				return 1
			}
			printf '%s\n' "$qdisc_up" > "$STATE_DIR/qdisc_up"
			printf '%s\n' "$ul_kbit" > "$STATE_DIR/ul_kbit"
		fi

		if [ "$dl_kbit" -gt 0 ]; then
			local ifb_dev
			ifb_dev="$(setup_ingress_redirect "$dev")" || {
				clear_rules
				return 1
			}
			qdisc_down="$(apply_qdisc "$ifb_dev" "$dl_kbit" "1" "$qdisc_pref" "$overhead")" || {
				clear_rules
				log_err "无法在接口 ${ifb_dev} 上应用下载限速算法 (${qdisc_pref})，请检查 kmod-sched-core / kmod-sched-cake"
				return 1
			}
			printf '%s\n' "$qdisc_down" > "$STATE_DIR/qdisc_down"
			printf '%s\n' "$dl_kbit" > "$STATE_DIR/dl_kbit"
		fi
	fi

	if [ "$pause_hnat" = "1" ]; then
		pause_mtk_hnat || true
	fi

	printf '1\n' > "$STATE_DIR/active"
	log_info "Applied ${mode} limit on ${dev}: DL=${dl_kbit}kbit (total=${tot_dl_kbit}, ${qdisc_down:-off}), UL=${ul_kbit}kbit (total=${tot_ul_kbit}, ${qdisc_up:-off})"
	return 0
}

parse_tc_stats() {
	local dev="$1"
	if [ -z "$dev" ] || [ ! -d "/sys/class/net/$dev" ] || ! command -v tc >/dev/null 2>&1; then
		echo "0 0 0 0"
		return
	fi
	tc -s qdisc show dev "$dev" 2>/dev/null | awk '
		/^qdisc / {
			is_root = ($0 ~ / root /)
		}
		is_root && /Sent / {
			bytes = $2
			pkt = $4
			dropped = 0
			overlimits = 0
			if (match($0, /dropped [0-9]+/)) {
				dropped = substr($0, RSTART + 8, RLENGTH - 8)
			}
			if (match($0, /overlimits [0-9]+/)) {
				overlimits = substr($0, RSTART + 11, RLENGTH - 11)
			}
			print bytes, pkt, dropped, overlimits
			found = 1
			exit
		}
		END {
			if (!found) print "0 0 0 0"
		}
	'
}

check_deps() {
	local has_tc=0 has_ifb=0 has_cake=0 has_fq_codel=0 has_sfq=0
	command -v tc >/dev/null 2>&1 && has_tc=1
	if [ -d "/sys/class/net/ifb0" ] || [ -d "/sys/class/net/$DEFAULT_IFB" ] || \
		ls /lib/modules/"$(uname -r)"/ifb.ko >/dev/null 2>&1 || \
		grep -q '^ifb ' /proc/modules 2>/dev/null; then
		has_ifb=1
	fi
	if ls /lib/modules/"$(uname -r)"/sch_cake.ko >/dev/null 2>&1 || \
		grep -q '^sch_cake ' /proc/modules 2>/dev/null; then
		has_cake=1
	fi
	if ls /lib/modules/"$(uname -r)"/sch_fq_codel.ko >/dev/null 2>&1 || \
		grep -q '^sch_fq_codel ' /proc/modules 2>/dev/null; then
		has_fq_codel=1
	fi
	if ls /lib/modules/"$(uname -r)"/sch_sfq.ko >/dev/null 2>&1 || \
		grep -q '^sch_sfq ' /proc/modules 2>/dev/null; then
		has_sfq=1
	fi
	echo "has_tc=$has_tc"
	echo "has_ifb=$has_ifb"
	echo "has_cake=$has_cake"
	echo "has_fq_codel=$has_fq_codel"
	echo "has_sfq=$has_sfq"
}

check_offload() {
	local hnat_present=0 hnat_active=0 hnat_paused=0
	local fw_flow=0 fw_hw_flow=0 turbo_hw=0 turbo_sw=0 turbo_sfe=0

	if [ -r "$HNAT_TOGGLE" ]; then
		hnat_present=1
		local hval
		hval="$(cat "$HNAT_TOGGLE" 2>/dev/null)"
		case "$hval" in
			1|enabled*|on*) hnat_active=1 ;;
		esac
	fi
	[ -f "$STATE_DIR/hnat_was_on" ] && hnat_paused=1

	[ "$(uci -q get firewall.@defaults[0].flow_offloading 2>/dev/null)" = "1" ] && fw_flow=1
	[ "$(uci -q get firewall.@defaults[0].flow_offloading_hw 2>/dev/null)" = "1" ] && fw_hw_flow=1
	[ "$(uci -q get turboacc.config.hw_flow 2>/dev/null)" = "1" ] && turbo_hw=1
	[ "$(uci -q get turboacc.config.sw_flow 2>/dev/null)" = "1" ] && turbo_sw=1
	[ "$(uci -q get turboacc.config.sfe_flow 2>/dev/null)" = "1" ] && turbo_sfe=1

	echo "hnat_present=$hnat_present"
	echo "hnat_active=$hnat_active"
	echo "hnat_paused=$hnat_paused"
	echo "fw_flow=$fw_flow"
	echo "fw_hw_flow=$fw_hw_flow"
	echo "turbo_hw=$turbo_hw"
	echo "turbo_sw=$turbo_sw"
	echo "turbo_sfe=$turbo_sfe"
}

cmd_status() {
	local active=0 sched_paused=0 mode="" iface="" ifb="" lan_cidr="" router_ip="" bypass_router_ip=""
	local qdisc_up="" qdisc_down="" dl_kbit="0" ul_kbit="0" total_dl_kbit="0" total_ul_kbit="0" last_error="" hnat_warn=""

	[ -f "$STATE_DIR/active" ] && active="$(cat "$STATE_DIR/active" 2>/dev/null)"
	[ -f "$STATE_DIR/sched_paused" ] && sched_paused="$(cat "$STATE_DIR/sched_paused" 2>/dev/null)"
	[ -f "$STATE_DIR/mode" ] && mode="$(cat "$STATE_DIR/mode" 2>/dev/null)"
	[ -f "$STATE_DIR/iface" ] && iface="$(cat "$STATE_DIR/iface" 2>/dev/null)"
	[ -f "$STATE_DIR/ifb" ] && ifb="$(cat "$STATE_DIR/ifb" 2>/dev/null)"
	[ -f "$STATE_DIR/lan_cidr" ] && lan_cidr="$(cat "$STATE_DIR/lan_cidr" 2>/dev/null)"
	[ -f "$STATE_DIR/router_ip" ] && router_ip="$(cat "$STATE_DIR/router_ip" 2>/dev/null)"
	[ -f "$STATE_DIR/bypass_router_ip" ] && bypass_router_ip="$(cat "$STATE_DIR/bypass_router_ip" 2>/dev/null)"
	[ -f "$STATE_DIR/qdisc_up" ] && qdisc_up="$(cat "$STATE_DIR/qdisc_up" 2>/dev/null)"
	[ -f "$STATE_DIR/qdisc_down" ] && qdisc_down="$(cat "$STATE_DIR/qdisc_down" 2>/dev/null)"
	[ -f "$STATE_DIR/dl_kbit" ] && dl_kbit="$(cat "$STATE_DIR/dl_kbit" 2>/dev/null)"
	[ -f "$STATE_DIR/ul_kbit" ] && ul_kbit="$(cat "$STATE_DIR/ul_kbit" 2>/dev/null)"
	[ -f "$STATE_DIR/total_dl_kbit" ] && total_dl_kbit="$(cat "$STATE_DIR/total_dl_kbit" 2>/dev/null)"
	[ -f "$STATE_DIR/total_ul_kbit" ] && total_ul_kbit="$(cat "$STATE_DIR/total_ul_kbit" 2>/dev/null)"
	[ -f "$STATE_DIR/last_error" ] && last_error="$(head -n 1 "$STATE_DIR/last_error" 2>/dev/null)"
	[ -f "$STATE_DIR/hnat_warn" ] && hnat_warn="$(head -n 1 "$STATE_DIR/hnat_warn" 2>/dev/null)"

	local cfg_mode cfg_unit cfg_ipv6 cfg_leaf cfg_bypass cfg_sched_en cfg_sched_start cfg_sched_end cfg_sched_act
	local cfg_el_engine cfg_el_pct cfg_el_ack
	cfg_mode="$(uci_get mode)"; [ -z "$cfg_mode" ] && cfg_mode="per_ip"
	cfg_unit="$(uci_get unit)"; [ -z "$cfg_unit" ] && cfg_unit="mbps"
	cfg_ipv6="$(uci_get ipv6_mode)"; [ -z "$cfg_ipv6" ] && cfg_ipv6="ignore"
	cfg_leaf="$(uci_get leaf_qdisc)"; [ -z "$cfg_leaf" ] && cfg_leaf="none"
	cfg_bypass="$(uci_get bypass_router_ip)"; [ -z "$cfg_bypass" ] && cfg_bypass="1"
	cfg_el_engine="$(uci_get elastic_engine)"; [ -z "$cfg_el_engine" ] && cfg_el_engine="auto"
	cfg_el_pct="$(uci_get elastic_reserve_pct)"; [ -z "$cfg_el_pct" ] && cfg_el_pct="92"
	cfg_el_ack="$(uci_get elastic_cake_ack_filter)"; [ -z "$cfg_el_ack" ] && cfg_el_ack="1"
	cfg_sched_en="$(uci_get sched_enabled)"; [ -z "$cfg_sched_en" ] && cfg_sched_en="0"
	cfg_sched_start="$(uci_get sched_start)"; [ -z "$cfg_sched_start" ] && cfg_sched_start="08:00"
	cfg_sched_end="$(uci_get sched_end)"; [ -z "$cfg_sched_end" ] && cfg_sched_end="23:00"
	cfg_sched_act="$(uci_get sched_action)"; [ -z "$cfg_sched_act" ] && cfg_sched_act="limit"
	[ -z "$mode" ] && mode="$cfg_mode"
	[ -z "$bypass_router_ip" ] && bypass_router_ip="$cfg_bypass"

	local detected_wan="" detected_lan="" detected_lan_ip="" ipv6_addr="" ipv6_global=0
	detected_wan="$(detect_wan_iface 2>/dev/null || true)"
	detected_lan="$(detect_lan_iface 2>/dev/null || true)"
	if [ -n "$detected_lan" ]; then
		detected_lan_ip="$(detect_lan_ipv4 "$detected_lan" 2>/dev/null || true)"
		ipv6_addr="$(detect_lan_ipv6_global "$detected_lan" 2>/dev/null || true)"
		[ -n "$ipv6_addr" ] && ipv6_global=1
	fi

	local ul_stats="0 0 0 0"
	local dl_stats="0 0 0 0"
	if [ "$active" = "1" ]; then
		if [ "$mode" = "per_ip" ] || [ "$mode" = "elastic" ]; then
			[ -n "$iface" ] && dl_stats="$(parse_tc_stats "$iface")"
			[ -n "$ifb" ] && ul_stats="$(parse_tc_stats "$ifb")"
		else
			[ "$ul_kbit" != "0" ] && [ -n "$iface" ] && ul_stats="$(parse_tc_stats "$iface")"
			[ "$dl_kbit" != "0" ] && [ -n "$ifb" ] && dl_stats="$(parse_tc_stats "$ifb")"
		fi
	fi

	echo "active=$active"
	echo "sched_paused=$sched_paused"
	echo "enabled=$(uci_get enabled)"
	echo "mode=$mode"
	echo "cfg_mode=$cfg_mode"
	echo "cfg_unit=$cfg_unit"
	echo "cfg_dl_mbps=$(uci_get download_mbps)"
	echo "cfg_ul_mbps=$(uci_get upload_mbps)"
	echo "cfg_qdisc=$(uci_get qdisc)"
	echo "cfg_ipv6=$cfg_ipv6"
	echo "cfg_leaf=$cfg_leaf"
	echo "bypass_router_ip=$bypass_router_ip"
	echo "cfg_elastic_engine=$cfg_el_engine"
	echo "cfg_reserve_pct=$cfg_el_pct"
	echo "cfg_ack_filter=$cfg_el_ack"
	echo "sched_enabled=$cfg_sched_en"
	echo "sched_start=$cfg_sched_start"
	echo "sched_end=$cfg_sched_end"
	echo "sched_action=$cfg_sched_act"
	echo "ipv6_global=$ipv6_global"
	echo "ipv6_addr=$ipv6_addr"
	echo "iface=$iface"
	echo "detected_wan=$detected_wan"
	echo "detected_lan=$detected_lan"
	echo "detected_lan_ip=$detected_lan_ip"
	echo "lan_cidr=$lan_cidr"
	echo "router_ip=$router_ip"
	echo "ifb=$ifb"
	echo "qdisc_up=$qdisc_up"
	echo "qdisc_down=$qdisc_down"
	echo "dl_kbit=$dl_kbit"
	echo "ul_kbit=$ul_kbit"
	echo "total_dl_kbit=$total_dl_kbit"
	echo "total_ul_kbit=$total_ul_kbit"
	echo "ul_stats=$ul_stats"
	echo "dl_stats=$dl_stats"
	echo "last_error=$last_error"
	echo "hnat_warn=$hnat_warn"
	check_deps
	check_offload
}

cmd_hotplug() {
	local action="$1"
	local hp_dev="$2"
	local enabled cfg_mode cfg_iface target_dev cur_active cur_iface

	[ "$action" != "ifup" ] && [ "$action" != "ifupdate" ] && return 0
	[ -z "$hp_dev" ] && return 0
	enabled="$(uci_get enabled)"
	[ "$enabled" != "1" ] && return 0

	cfg_mode="$(uci_get mode)"
	[ -z "$cfg_mode" ] && cfg_mode="per_ip"
	cfg_iface="$(uci_get interface)"
	[ -z "$cfg_iface" ] && cfg_iface="auto"
	target_dev="$(resolve_iface "$cfg_iface" "$cfg_mode" 2>/dev/null || true)"
	[ -z "$target_dev" ] && return 0

	[ "$hp_dev" != "$target_dev" ] && return 0

	if [ "$action" = "ifupdate" ] && [ -f "$STATE_DIR/active" ]; then
		cur_active="$(cat "$STATE_DIR/active" 2>/dev/null)"
		cur_iface="$(cat "$STATE_DIR/iface" 2>/dev/null)"
		if [ "$cur_active" = "1" ] && [ "$cur_iface" = "$target_dev" ]; then
			return 0
		fi
	fi

	log_info "Interface ${target_dev} updated (${action}), reapplying ${cfg_mode} limit"
	cmd_start
}

cmd_list_ifaces() {
	local d
	for d in /sys/class/net/*; do
		[ -e "$d" ] || continue
		d="${d##*/}"
		case "$d" in
			lo|ifb*|dummy*|sit*|gre*) continue ;;
			*) echo "$d" ;;
		esac
	done
}

case "${1:-status}" in
	start|restart|reload|cron) cmd_start ;;
	stop) cmd_stop ;;
	status) cmd_status ;;
	hotplug) cmd_hotplug "$2" "$3" ;;
	list-ifaces) cmd_list_ifaces ;;
	check) check_deps; check_offload ;;
	*)
		echo "Usage: $0 {start|stop|restart|reload|cron|status|check|list-ifaces|hotplug <action> <dev>}" >&2
		exit 1
		;;
esac
