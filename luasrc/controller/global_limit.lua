module("luci.controller.global_limit", package.seeall)

function index()
	if not nixio.fs.access("/etc/config/global_limit") then
		return
	end

	local page = entry({"admin", "network", "global_limit"}, cbi("global_limit"), "全局限速", 65)
	page.dependent = true

	entry({"admin", "network", "global_limit", "status"}, call("action_status")).leaf = true
	entry({"admin", "network", "global_limit", "toggle"}, call("action_toggle")).leaf = true
	entry({"admin", "network", "global_limit", "reset_stats"}, call("action_reset_stats")).leaf = true
	entry({"admin", "network", "global_limit", "quick_rule"}, call("action_quick_rule")).leaf = true
end

local function parse_stats(str)
	local bytes, pkt, dropped, overlimits = (str or ""):match("(%d+)%s+(%d+)%s+(%d+)%s+(%d+)")
	return {
		bytes = tonumber(bytes) or 0,
		packets = tonumber(pkt) or 0,
		dropped = tonumber(dropped) or 0,
		overlimits = tonumber(overlimits) or 0
	}
end

local function norm_mac(mac)
	if not mac then return "" end
	local m = mac:lower():gsub("%-", ":")
	if m:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then
		return m
	end
	return ""
end

local function valid_ipv4(ip)
	if not ip or not ip:match("^%d+%.%d+%.%d+%.%d+$") then
		return false
	end
	for oct in ip:gmatch("%d+") do
		local n = tonumber(oct)
		if not n or n < 0 or n > 255 then
			return false
		end
	end
	return true
end

local function read_neighbors()
	local hosts = {}
	local macs = {}
	local uci = require("luci.model.uci").cursor()

	-- 1. Static DHCP host entries
	uci:foreach("dhcp", "host", function(s)
		local ip = s.ip
		local name = s.name
		local mac = s.mac
		if type(mac) == "table" then
			mac = mac[1]
		end
		if type(mac) == "string" then
			mac = norm_mac(mac:match("%S+"))
		else
			mac = ""
		end
		if ip and valid_ipv4(ip) then
			if name and name ~= "" then
				hosts[ip] = name
			end
			if mac ~= "" then
				macs[ip] = mac
			end
		end
	end)

	-- 2. Dynamic DHCP leases
	local f = io.open("/tmp/dhcp.leases", "r")
	if f then
		for line in f:lines() do
			local _, mac, ip, name = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
			if ip and valid_ipv4(ip) then
				if name and name ~= "*" and (not hosts[ip] or hosts[ip] == "") then
					hosts[ip] = name
				end
				local nm = norm_mac(mac)
				if nm ~= "" then
					macs[ip] = nm
				end
			end
		end
		f:close()
	end

	-- 3. ARP table fallback for MAC addresses
	local af = io.open("/proc/net/arp", "r")
	if af then
		local first = true
		for line in af:lines() do
			if first then
				first = false
			else
				local ip, _, _, mac = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
				if ip and valid_ipv4(ip) and not macs[ip] then
					local nm = norm_mac(mac)
					if nm ~= "" and nm ~= "00:00:00:00:00:00" then
						macs[ip] = nm
					end
				end
			end
		end
		af:close()
	end

	return hosts, macs
end

local function read_rules_map(prefix, macs)
	local uci = require("luci.model.uci").cursor()
	local ip_rules = {}
	local mac_to_ip = {}
	for ip, m in pairs(macs) do
		mac_to_ip[m] = ip
	end

	uci:foreach("global_limit", "rule", function(s)
		if s.enabled == "0" then return end
		local target = (s.target or ""):gsub("%s+", "")
		if target == "" then return end
		local action = s.action or "whitelist"
		local tip = nil
		if valid_ipv4(target) then
			tip = target
		else
			local nm = norm_mac(target)
			if nm ~= "" then
				tip = mac_to_ip[nm]
			end
		end
		if tip and tip:sub(1, #prefix + 1) == (prefix .. ".") then
			ip_rules[tip] = {
				action = action,
				download = tonumber(s.download) or 0,
				upload = tonumber(s.upload) or 0,
				comment = s.comment or ""
			}
		end
	end)
	return ip_rules
end

local function parse_per_ip_classes(sys, dev, prefix)
	local res = {}
	if not dev or dev == "" or not prefix or prefix == "" then
		return res
	end
	if not dev:match("^[A-Za-z0-9_.:-]+$") then
		return res
	end
	local out = sys.exec("tc -s class show dev " .. dev .. " 2>/dev/null") or ""
	local cur_ip = nil
	for line in out:gmatch("[^\r\n]+") do
		local hex = line:match("^class htb 1:([0-9a-fA-F]+)%s")
		if hex then
			local cid = tonumber(hex, 16)
			if cid and cid >= 0x101 and cid <= 0x1fe then
				cur_ip = prefix .. "." .. tostring(cid - 0x100)
			else
				cur_ip = nil
			end
		elseif cur_ip then
			local bytes, pkt = line:match("Sent%s+(%d+)%s+bytes%s+(%d+)%s+pkt")
			if bytes then
				local b = tonumber(bytes) or 0
				if b > 0 then
					res[cur_ip] = {
						bytes = b,
						packets = tonumber(pkt) or 0,
						dropped = tonumber(line:match("dropped%s+(%d+)")) or 0,
						overlimits = tonumber(line:match("overlimits%s+(%d+)")) or 0
					}
				end
				cur_ip = nil
			end
		end
	end
	return res
end

local function collect_ip_stats(sys, kv)
	local list = {}
	if kv.active ~= "1" or (kv.mode ~= "per_ip" and kv.mode ~= "elastic") then
		return list
	end
	local lan_cidr = kv.lan_cidr or ""
	local prefix = lan_cidr:match("^(%d+%.%d+%.%d+)%.0/24$")
	if not prefix then
		return list
	end

	local dl_map = parse_per_ip_classes(sys, kv.iface, prefix)
	local ul_map = parse_per_ip_classes(sys, kv.ifb, prefix)
	local hosts, macs = read_neighbors()
	local rules = read_rules_map(prefix, macs)

	local seen = {}
	for ip, _ in pairs(dl_map) do seen[ip] = true end
	for ip, _ in pairs(ul_map) do seen[ip] = true end
	for ip, _ in pairs(rules) do seen[ip] = true end

	for ip, _ in pairs(seen) do
		local d = dl_map[ip]
		local u = ul_map[ip]
		local r = rules[ip]
		list[#list + 1] = {
			ip = ip,
			host = hosts[ip] or "",
			mac = macs[ip] or "",
			rule = r and r.action or "default",
			rule_dl = r and r.download or 0,
			rule_ul = r and r.upload or 0,
			rule_comment = r and r.comment or "",
			dl_bytes = d and d.bytes or 0,
			dl_dropped = d and d.dropped or 0,
			dl_overlimits = d and d.overlimits or 0,
			ul_bytes = u and u.bytes or 0,
			ul_dropped = u and u.dropped or 0,
			ul_overlimits = u and u.overlimits or 0
		}
	end

	table.sort(list, function(a, b)
		if a.dl_bytes ~= b.dl_bytes then
			return a.dl_bytes > b.dl_bytes
		end
		local function ip_num(ip)
			local x1, x2, x3, x4 = (ip or ""):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
			if not x1 then return 0 end
			return ((tonumber(x1) * 256 + tonumber(x2)) * 256 + tonumber(x3)) * 256 + tonumber(x4)
		end
		return ip_num(a.ip) < ip_num(b.ip)
	end)
	return list
end

local function write_json(data, code)
	local http = require "luci.http"
	if code then
		http.status(code, code == 200 and "OK" or "Error")
	end
	http.prepare_content("application/json")
	http.write_json(data)
end

function action_status()
	local sys = require "luci.sys"

	local now_ms = nil
	if nixio and nixio.gettimeofday then
		local sec, usec = nixio.gettimeofday()
		if sec and usec then
			now_ms = sec * 1000 + math.floor(usec / 1000)
		end
	end
	if not now_ms then
		now_ms = os.time() * 1000
	end

	local raw = sys.exec("/usr/libexec/global-limit/core.sh status 2>/dev/null") or ""
	local kv = {}
	for line in raw:gmatch("[^\r\n]+") do
		local k, v = line:match("^([a-z0-9_]+)=(.*)$")
		if k then
			kv[k] = v
		end
	end

	local resp = {
		ts_ms = now_ms,
		active = (kv.active == "1"),
		sched_paused = (kv.sched_paused == "1"),
		enabled = (kv.enabled == "1"),
		mode = kv.mode or "per_ip",
		cfg_mode = kv.cfg_mode or "per_ip",
		cfg_unit = kv.cfg_unit or "mbps",
		cfg_dl_mbps = tonumber(kv.cfg_dl_mbps) or 0,
		cfg_ul_mbps = tonumber(kv.cfg_ul_mbps) or 0,
		cfg_qdisc = kv.cfg_qdisc or "auto",
		cfg_ipv6 = kv.cfg_ipv6 or "ignore",
		cfg_leaf = kv.cfg_leaf or "none",
		bypass_router_ip = (kv.bypass_router_ip ~= "0"),
		cfg_elastic_engine = kv.cfg_elastic_engine or "auto",
		cfg_reserve_pct = tonumber(kv.cfg_reserve_pct) or 92,
		cfg_ack_filter = (kv.cfg_ack_filter ~= "0"),
		sched_enabled = (kv.sched_enabled == "1"),
		sched_start = kv.sched_start or "08:00",
		sched_end = kv.sched_end or "23:00",
		sched_action = kv.sched_action or "limit",
		ipv6_global = (kv.ipv6_global == "1"),
		ipv6_addr = kv.ipv6_addr or "",
		iface = kv.iface or "",
		detected_wan = kv.detected_wan or "",
		detected_lan = kv.detected_lan or "",
		detected_lan_ip = kv.detected_lan_ip or "",
		lan_cidr = kv.lan_cidr or "",
		router_ip = kv.router_ip or "",
		ifb = kv.ifb or "",
		qdisc_up = kv.qdisc_up or "",
		qdisc_down = kv.qdisc_down or "",
		dl_kbit = tonumber(kv.dl_kbit) or 0,
		ul_kbit = tonumber(kv.ul_kbit) or 0,
		total_dl_kbit = tonumber(kv.total_dl_kbit) or 0,
		total_ul_kbit = tonumber(kv.total_ul_kbit) or 0,
		dl_stats = parse_stats(kv.dl_stats),
		ul_stats = parse_stats(kv.ul_stats),
		ip_stats = collect_ip_stats(sys, kv),
		last_error = kv.last_error or "",
		hnat_warn = kv.hnat_warn or "",
		deps = {
			has_tc = (kv.has_tc == "1"),
			has_ifb = (kv.has_ifb == "1"),
			has_cake = (kv.has_cake == "1"),
			has_fq_codel = (kv.has_fq_codel == "1"),
			has_sfq = (kv.has_sfq == "1")
		},
		offload = {
			hnat_present = (kv.hnat_present == "1"),
			hnat_active = (kv.hnat_active == "1"),
			hnat_paused = (kv.hnat_paused == "1"),
			fw_flow = (kv.fw_flow == "1"),
			fw_hw_flow = (kv.fw_hw_flow == "1"),
			turbo_hw = (kv.turbo_hw == "1"),
			turbo_sw = (kv.turbo_sw == "1"),
			turbo_sfe = (kv.turbo_sfe == "1")
		}
	}

	write_json(resp)
end

function action_toggle()
	local http = require "luci.http"
	local sys = require "luci.sys"
	local uci = require("luci.model.uci").cursor()

	if http.getenv("REQUEST_METHOD") ~= "POST" then
		write_json({ ok = false, error = "method not allowed" }, 405)
		return
	end

	local cur = uci:get("global_limit", "main", "enabled")
	local nxt = (cur == "1") and "0" or "1"
	uci:set("global_limit", "main", "enabled", nxt)
	uci:commit("global_limit")
	sys.call("/etc/init.d/global_limit restart >/dev/null 2>&1 &")

	write_json({ ok = true, enabled = (nxt == "1") })
end

function action_reset_stats()
	local http = require "luci.http"
	local sys = require "luci.sys"

	if http.getenv("REQUEST_METHOD") ~= "POST" then
		write_json({ ok = false, error = "method not allowed" }, 405)
		return
	end

	sys.call("/etc/init.d/global_limit restart >/dev/null 2>&1 &")
	write_json({ ok = true })
end

function action_quick_rule()
	local http = require "luci.http"
	local sys = require "luci.sys"
	local uci = require("luci.model.uci").cursor()

	if http.getenv("REQUEST_METHOD") ~= "POST" then
		write_json({ ok = false, error = "method not allowed" }, 405)
		return
	end

	local target = (http.formvalue("target") or ""):gsub("%s+", "")
	local action = http.formvalue("action") or ""
	local dl_val = (http.formvalue("download") or "0"):gsub("%s+", "")
	local ul_val = (http.formvalue("upload") or "0"):gsub("%s+", "")
	local comment = http.formvalue("comment") or ""

	if not valid_ipv4(target) and norm_mac(target) == "" then
		write_json({ ok = false, error = "invalid IP or MAC" }, 400)
		return
	end
	if action ~= "whitelist" and action ~= "game" and action ~= "limit" and action ~= "delete" then
		write_json({ ok = false, error = "invalid action" }, 400)
		return
	end
	if action == "limit" then
		local dl_n, ul_n = tonumber(dl_val), tonumber(ul_val)
		if not dl_n or not ul_n or dl_n < 0 or ul_n < 0 then
			write_json({ ok = false, error = "invalid speed value" }, 400)
			return
		end
	end

	local existing = nil
	local target_cmp = valid_ipv4(target) and target or norm_mac(target)
	uci:foreach("global_limit", "rule", function(s)
		local t = (s.target or ""):gsub("%s+", "")
		local tc = valid_ipv4(t) and t or norm_mac(t)
		if tc == target_cmp then
			existing = s[".name"]
		end
	end)

	if action == "delete" then
		if existing then
			uci:delete("global_limit", existing)
		end
	else
		local sec = existing or uci:add("global_limit", "rule")
		uci:set("global_limit", sec, "enabled", "1")
		uci:set("global_limit", sec, "target", target_cmp)
		uci:set("global_limit", sec, "action", action)
		if action == "limit" then
			uci:set("global_limit", sec, "download", dl_val)
			uci:set("global_limit", sec, "upload", ul_val)
		else
			uci:set("global_limit", sec, "download", "0")
			uci:set("global_limit", sec, "upload", "0")
		end
		if comment ~= "" then
			uci:set("global_limit", sec, "comment", comment)
		end
	end

	uci:commit("global_limit")
	sys.call("/etc/init.d/global_limit restart >/dev/null 2>&1 &")
	write_json({ ok = true })
end
