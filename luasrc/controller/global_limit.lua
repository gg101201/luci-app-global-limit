module("luci.controller.global_limit", package.seeall)

function index()
	if not nixio.fs.access("/etc/config/global_limit") then
		return
	end

	local page = entry({"admin", "network", "global_limit"}, cbi("global_limit"), "全局限速", 65)
	page.dependent = true

	entry({"admin", "network", "global_limit", "status"}, call("action_status")).leaf = true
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

local function read_dhcp_hostnames()
	local hosts = {}
	local f = io.open("/tmp/dhcp.leases", "r")
	if not f then
		return hosts
	end
	for line in f:lines() do
		local _, _, ip, name = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
		if ip and name and name ~= "*" then
			hosts[ip] = name
		end
	end
	f:close()
	return hosts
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
	if kv.active ~= "1" or kv.mode ~= "per_ip" then
		return list
	end
	local lan_cidr = kv.lan_cidr or ""
	local prefix = lan_cidr:match("^(%d+%.%d+%.%d+)%.0/24$")
	if not prefix then
		return list
	end

	local dl_map = {}
	local ul_map = {}
	if (tonumber(kv.dl_kbit) or 0) > 0 then
		dl_map = parse_per_ip_classes(sys, kv.iface, prefix)
	end
	if (tonumber(kv.ul_kbit) or 0) > 0 then
		ul_map = parse_per_ip_classes(sys, kv.ifb, prefix)
	end

	local hosts = read_dhcp_hostnames()
	local seen = {}
	for ip, _ in pairs(dl_map) do seen[ip] = true end
	for ip, _ in pairs(ul_map) do seen[ip] = true end

	for ip, _ in pairs(seen) do
		local d = dl_map[ip]
		local u = ul_map[ip]
		list[#list + 1] = {
			ip = ip,
			host = hosts[ip] or "",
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
		return a.ip < b.ip
	end)
	return list
end

function action_status()
	local http = require "luci.http"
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
		enabled = (kv.enabled == "1"),
		mode = kv.mode or "per_ip",
		cfg_mode = kv.cfg_mode or "per_ip",
		cfg_unit = kv.cfg_unit or "mbps",
		cfg_dl_mbps = tonumber(kv.cfg_dl_mbps) or 0,
		cfg_ul_mbps = tonumber(kv.cfg_ul_mbps) or 0,
		cfg_qdisc = kv.cfg_qdisc or "auto",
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
		dl_stats = parse_stats(kv.dl_stats),
		ul_stats = parse_stats(kv.ul_stats),
		ip_stats = collect_ip_stats(sys, kv),
		last_error = kv.last_error or "",
		deps = {
			has_tc = (kv.has_tc == "1"),
			has_ifb = (kv.has_ifb == "1"),
			has_cake = (kv.has_cake == "1")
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

	http.prepare_content("application/json")
	http.write_json(resp)
end
