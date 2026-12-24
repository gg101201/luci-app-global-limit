#!/bin/sh
# Bandwidth limiter core script for OpenWrt / ImmortalWrt 21.02 (fw3 + tc + ifb)
# Supports:
#   - per_ip : independent rate cap for every LAN IPv4 host (br-lan + HTB + u32 hash table)
#   - global : shared WAN total cap (cake / htb+fq_codel / tbf)
# Designed for mediatek/mt7981 (Xiaomi Mi Router AX3000T with AN8855)

STATE_DIR="/var/run/global_limit"
LOCK_DIR="/var/lock/global_limit.lock"
HNAT_TOGGLE="/sys/kernel/debug/hnat/hook_toggle"
DEFAULT_IFB="ifb4glimit"
LOGGER_TAG="global_limit"

log_info() {
	logger -t "$LOGGER_TAG" -p daemon.info "$*" 2>/dev/null || true
}

log_err() {
	logger -t "$LOGGER_TAG" -p daemon.err "$*" 2>/dev/null || true
	mkdir -p "$STATE_DIR"
	printf '%s\n' "$*" > "$STATE_DIR/last_error"
}

acquire_lock() {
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
		if (c !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/24$/) exit 1
		sub(/\/24$/, "", c)
		n = split(c, a, ".")
		if (n != 4) exit 1
		for (i = 1; i <= 4; i++) {
			if (a[i] !~ /^[0-9]+$/ || a[i] < 0 || a[i] > 255) exit 1
		}
		exit 0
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
	# ~12ms worth of bytes at target rate, clamped to [16 KiB, 1.5 MiB]
	awk -v k="$kbit" 'BEGIN {
		b = int(k * 1.5)
		if (b < 16384) b = 16384
		if (b > 1572864) b = 1572864
		print b
	}'
}

detect_wan_iface() {
	local dev=""
	if command -v ubus >/dev/null 2>&1 && command -v jsonfilter >/dev/null 2>&1; then
		dev="$(ubus call network.interface.wan status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)"
		if ! valid_iface_name "$dev" || [ ! -d "/sys/class/net/$dev" ]; then
			dev="$(ubus call network.interface.wan status 2>/dev/null | jsonfilter -e '@.device' 2>/dev/null)"
		fi
	fi
	if ! valid_iface_name "$dev" || [ ! -d "/sys/class/net/$dev" ]; then
		dev="$(ip route show default 2>/dev/null | awk '/^default/ {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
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

resolve_iface() {
	local cfg_iface="$1"
	local mode="$2"
	if [ -z "$cfg_iface" ] || [ "$cfg_iface" = "auto" ]; then
		if [ "$mode" = "per_ip" ]; then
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

load_kmods() {
	local mod
	for mod in sch_ingress sch_htb sch_tbf sch_fq_codel sch_cake cls_u32 act_mirred ifb; do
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

apply_qdisc_htb() {
	local dev="$1"
	local kbit="$2"
	local burst
	burst="$(calc_burst_bytes "$kbit")"

	tc qdisc del dev "$dev" root 2>/dev/null || true
	tc qdisc add dev "$dev" root handle 1: htb default 10 2>/dev/null || return 1
	tc class add dev "$dev" parent 1: classid 1:10 htb rate "${kbit}kbit" ceil "${kbit}kbit" burst "$burst" cburst "$burst" quantum 15000 2>/dev/null || {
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

# Per-IP shaping using HTB + 256-bucket u32 hash table (O(1) per packet)
# direction: "dst" (download on br-lan egress) or "src" (upload on ifb4glimit)
apply_per_ip_htb() {
	local dev="$1"
	local kbit="$2"
	local direction="$3"
	local prefix="$4"
	local router_ip="$5"
	local cidr="${prefix}.0/24"
	local burst
	burst="$(calc_burst_bytes "$kbit")"

	local hash_offset="16"
	local router_match_dir="src"
	if [ "$direction" = "src" ]; then
		hash_offset="12"
		router_match_dir="dst"
	fi

	local router_last=""
	case "$router_ip" in
		"${prefix}."*) router_last="${router_ip##*.}" ;;
	esac

	local batch_file="$STATE_DIR/tc_batch_${direction}.txt"
	tc qdisc del dev "$dev" root 2>/dev/null || true

	{
		echo "qdisc add dev $dev root handle 1: htb default 999 r2q 100"
		echo "class add dev $dev parent 1: classid 1:999 htb rate 1000mbit ceil 1000mbit burst 1m cburst 1m quantum 60000"

		# Priority 1: bypass router itself (LuCI/SSH/DNS/DHCP) and LAN-to-LAN traffic
		if [ -n "$router_ip" ]; then
			echo "filter add dev $dev parent 1: protocol ip prio 1 u32 match ip $router_match_dir ${router_ip}/32 flowid 1:999"
		fi
		echo "filter add dev $dev parent 1: protocol ip prio 1 u32 match ip src $cidr match ip dst $cidr flowid 1:999"

		# Priority 2: 256-bucket u32 hash table keyed on last octet of client IP
		echo "filter add dev $dev parent 1: protocol ip prio 2 handle 2: u32 divisor 256"
		echo "filter add dev $dev parent 1: protocol ip prio 2 u32 match ip $direction $cidr hashkey mask 0x000000ff at $hash_offset link 2:"

		local i=1
		while [ "$i" -le 254 ]; do
			if [ "$i" != "$router_last" ]; then
				local bucket_hex class_hex
				bucket_hex="$(printf '%x' "$i")"
				class_hex="$(printf '%x' $((256 + i)))"
				echo "class add dev $dev parent 1: classid 1:${class_hex} htb rate ${kbit}kbit ceil ${kbit}kbit burst $burst cburst $burst quantum 15000"
				echo "filter add dev $dev parent 1: protocol ip prio 2 u32 ht 2:${bucket_hex}: match ip $direction ${prefix}.${i}/32 flowid 1:${class_hex}"
			fi
			i=$((i + 1))
		done
	} > "$batch_file"

	if tc -batch "$batch_file" 2>/dev/null; then
		rm -f "$batch_file"
		echo "per-ip-htb"
		return 0
	fi

	# Fallback if tc -batch is unavailable
	tc qdisc del dev "$dev" root 2>/dev/null || true
	while IFS= read -r line; do
		[ -z "$line" ] && continue
		# shellcheck disable=SC2086
		tc $line 2>/dev/null || {
			rm -f "$batch_file"
			tc qdisc del dev "$dev" root 2>/dev/null || true
			return 1
		}
	done < "$batch_file"

	rm -f "$batch_file"
	echo "per-ip-htb"
	return 0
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
								log_err "无法暂停 MTK HWNAT（hook_toggle 当前仍为: ${after}）"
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
		"$STATE_DIR/qdisc_up" "$STATE_DIR/qdisc_down" \
		"$STATE_DIR/dl_kbit" "$STATE_DIR/ul_kbit" \
		"$STATE_DIR/active" "$STATE_DIR"/tc_batch_*.txt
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
	log_info "Stopped rate limiting"
	return 0
}

cmd_start() {
	acquire_lock || { log_err "Failed to acquire lock"; return 1; }
	mkdir -p "$STATE_DIR"
	clear_rules
	rm -f "$STATE_DIR/last_error"

	local enabled
	enabled="$(uci_get enabled)"
	[ "$enabled" != "1" ] && {
		log_info "Service is disabled in UCI"
		return 0
	}

	if ! command -v tc >/dev/null 2>&1; then
		log_err "缺少 tc 命令，请先安装 tc-tiny 或 tc-full"
		return 1
	fi

	local mode unit cfg_iface cfg_cidr dl_val ul_val qdisc_pref overhead pause_hnat
	mode="$(uci_get mode)"
	unit="$(uci_get unit)"
	cfg_iface="$(uci_get interface)"
	cfg_cidr="$(uci_get lan_cidr)"
	dl_val="$(uci_get download_mbps)"
	ul_val="$(uci_get upload_mbps)"
	qdisc_pref="$(uci_get qdisc)"
	overhead="$(uci_get overhead)"
	pause_hnat="$(uci_get pause_hnat)"

	[ -z "$mode" ] && mode="per_ip"
	[ -z "$unit" ] && unit="mbps"
	[ -z "$cfg_iface" ] && cfg_iface="auto"
	[ -z "$cfg_cidr" ] && cfg_cidr="auto"
	[ -z "$qdisc_pref" ] && qdisc_pref="auto"
	[ -z "$overhead" ] && overhead="none"
	[ -z "$pause_hnat" ] && pause_hnat="1"

	local dl_kbit ul_kbit
	dl_kbit="$(rate_to_kbit "$dl_val" "$unit")"
	ul_kbit="$(rate_to_kbit "$ul_val" "$unit")"

	if [ "$dl_kbit" -lt 0 ] || [ "$ul_kbit" -lt 0 ]; then
		log_err "限速数值无效（下载: ${dl_val}，上传: ${ul_val}）"
		return 1
	fi

	if [ "$dl_kbit" -eq 0 ] && [ "$ul_kbit" -eq 0 ]; then
		log_info "Both download and upload limits are 0 (unlimited), nothing to apply"
		return 0
	fi

	local dev
	dev="$(resolve_iface "$cfg_iface" "$mode")" || {
		log_err "无法找到生效网络接口: ${cfg_iface}"
		return 1
	}

	load_kmods
	printf '%s\n' "$dev" > "$STATE_DIR/iface"
	printf '%s\n' "$mode" > "$STATE_DIR/mode"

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
				log_err "局域网网段格式无效: ${cfg_cidr}（仅支持 /24，例如 192.168.1.0/24）"
				return 1
			fi
			lan_cidr="$cfg_cidr"
			lan_prefix="${cfg_cidr%.0/24}"
		fi

		printf '%s\n' "$lan_cidr" > "$STATE_DIR/lan_cidr"
		[ -n "$router_ip" ] && printf '%s\n' "$router_ip" > "$STATE_DIR/router_ip"

		# On br-lan: egress = download to LAN clients (match ip dst)
		if [ "$dl_kbit" -gt 0 ]; then
			qdisc_down="$(apply_per_ip_htb "$dev" "$dl_kbit" "dst" "$lan_prefix" "$router_ip")" || {
				clear_rules
				log_err "无法在 ${dev} 上创建按 IP 下载限速规则，请检查 kmod-sched-core / cls_u32"
				return 1
			}
			printf '%s\n' "$qdisc_down" > "$STATE_DIR/qdisc_down"
			printf '%s\n' "$dl_kbit" > "$STATE_DIR/dl_kbit"
		fi

		# On br-lan: ingress -> IFB = upload from LAN clients (match ip src)
		if [ "$ul_kbit" -gt 0 ]; then
			local ifb_dev
			ifb_dev="$(setup_ingress_redirect "$dev")" || {
				clear_rules
				return 1
			}
			qdisc_up="$(apply_per_ip_htb "$ifb_dev" "$ul_kbit" "src" "$lan_prefix" "$router_ip")" || {
				clear_rules
				log_err "无法在 ${ifb_dev} 上创建按 IP 上传限速规则，请检查 kmod-sched-core / cls_u32"
				return 1
			}
			printf '%s\n' "$qdisc_up" > "$STATE_DIR/qdisc_up"
			printf '%s\n' "$ul_kbit" > "$STATE_DIR/ul_kbit"
		fi
	else
		# Global shared WAN cap mode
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
		pause_mtk_hnat
	fi

	printf '1\n' > "$STATE_DIR/active"
	log_info "Applied ${mode} limit on ${dev}: DL=${dl_kbit}kbit (${qdisc_down:-off}), UL=${ul_kbit}kbit (${qdisc_up:-off})"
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
	local has_tc=0 has_ifb=0 has_cake=0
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
	echo "has_tc=$has_tc"
	echo "has_ifb=$has_ifb"
	echo "has_cake=$has_cake"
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
	local active=0 mode="" iface="" ifb="" lan_cidr="" router_ip="" qdisc_up="" qdisc_down="" dl_kbit="0" ul_kbit="0" last_error=""
	[ -f "$STATE_DIR/active" ] && active="$(cat "$STATE_DIR/active" 2>/dev/null)"
	[ -f "$STATE_DIR/mode" ] && mode="$(cat "$STATE_DIR/mode" 2>/dev/null)"
	[ -f "$STATE_DIR/iface" ] && iface="$(cat "$STATE_DIR/iface" 2>/dev/null)"
	[ -f "$STATE_DIR/ifb" ] && ifb="$(cat "$STATE_DIR/ifb" 2>/dev/null)"
	[ -f "$STATE_DIR/lan_cidr" ] && lan_cidr="$(cat "$STATE_DIR/lan_cidr" 2>/dev/null)"
	[ -f "$STATE_DIR/router_ip" ] && router_ip="$(cat "$STATE_DIR/router_ip" 2>/dev/null)"
	[ -f "$STATE_DIR/qdisc_up" ] && qdisc_up="$(cat "$STATE_DIR/qdisc_up" 2>/dev/null)"
	[ -f "$STATE_DIR/qdisc_down" ] && qdisc_down="$(cat "$STATE_DIR/qdisc_down" 2>/dev/null)"
	[ -f "$STATE_DIR/dl_kbit" ] && dl_kbit="$(cat "$STATE_DIR/dl_kbit" 2>/dev/null)"
	[ -f "$STATE_DIR/ul_kbit" ] && ul_kbit="$(cat "$STATE_DIR/ul_kbit" 2>/dev/null)"
	[ -f "$STATE_DIR/last_error" ] && last_error="$(head -n 1 "$STATE_DIR/last_error" 2>/dev/null)"

	local cfg_mode cfg_unit
	cfg_mode="$(uci_get mode)"
	[ -z "$cfg_mode" ] && cfg_mode="per_ip"
	cfg_unit="$(uci_get unit)"
	[ -z "$cfg_unit" ] && cfg_unit="mbps"
	[ -z "$mode" ] && mode="$cfg_mode"

	local detected_wan="" detected_lan="" detected_lan_ip=""
	detected_wan="$(detect_wan_iface 2>/dev/null || true)"
	detected_lan="$(detect_lan_iface 2>/dev/null || true)"
	[ -n "$detected_lan" ] && detected_lan_ip="$(detect_lan_ipv4 "$detected_lan" 2>/dev/null || true)"

	local ul_stats="0 0 0 0"
	local dl_stats="0 0 0 0"
	if [ "$active" = "1" ]; then
		if [ "$mode" = "per_ip" ]; then
			[ "$dl_kbit" != "0" ] && [ -n "$iface" ] && dl_stats="$(parse_tc_stats "$iface")"
			[ "$ul_kbit" != "0" ] && [ -n "$ifb" ] && ul_stats="$(parse_tc_stats "$ifb")"
		else
			[ "$ul_kbit" != "0" ] && [ -n "$iface" ] && ul_stats="$(parse_tc_stats "$iface")"
			[ "$dl_kbit" != "0" ] && [ -n "$ifb" ] && dl_stats="$(parse_tc_stats "$ifb")"
		fi
	fi

	echo "active=$active"
	echo "enabled=$(uci_get enabled)"
	echo "mode=$mode"
	echo "cfg_mode=$cfg_mode"
	echo "cfg_unit=$cfg_unit"
	echo "cfg_dl_mbps=$(uci_get download_mbps)"
	echo "cfg_ul_mbps=$(uci_get upload_mbps)"
	echo "cfg_qdisc=$(uci_get qdisc)"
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
	echo "ul_stats=$ul_stats"
	echo "dl_stats=$dl_stats"
	echo "last_error=$last_error"
	check_deps
	check_offload
}

cmd_hotplug() {
	local action="$1"
	local hp_dev="$2"
	local enabled cfg_mode cfg_iface target_dev

	[ "$action" != "ifup" ] && [ "$action" != "ifupdate" ] && return 0
	enabled="$(uci_get enabled)"
	[ "$enabled" != "1" ] && return 0

	cfg_mode="$(uci_get mode)"
	[ -z "$cfg_mode" ] && cfg_mode="per_ip"
	cfg_iface="$(uci_get interface)"
	[ -z "$cfg_iface" ] && cfg_iface="auto"
	target_dev="$(resolve_iface "$cfg_iface" "$cfg_mode" 2>/dev/null || true)"
	[ -z "$target_dev" ] && return 0

	if [ -z "$hp_dev" ] || [ "$hp_dev" = "$target_dev" ]; then
		log_info "Interface ${target_dev} updated (${action}), reapplying ${cfg_mode} limit"
		cmd_start
	fi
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
	start|restart|reload) cmd_start ;;
	stop) cmd_stop ;;
	status) cmd_status ;;
	hotplug) cmd_hotplug "$2" "$3" ;;
	list-ifaces) cmd_list_ifaces ;;
	check) check_deps; check_offload ;;
	*)
		echo "Usage: $0 {start|stop|restart|reload|status|check|list-ifaces|hotplug <action> <dev>}" >&2
		exit 1
		;;
esac
