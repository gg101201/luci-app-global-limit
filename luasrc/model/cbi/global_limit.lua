local sys = require "luci.sys"

local m = Map("global_limit", "全局限速",
	"支持“每 IP 独立限速”（局域网每个 IPv4 地址各自不得超过设定值）、“双层总上限叠加”、" ..
	"“单 IP/MAC 白名单与独立限速”、“定时计划限速”与“实时各 IP 速度监控”。适用于 ImmortalWrt 21.02 / MT7981。")

-- Live status & real-time per-IP speed panel
local st = m:section(SimpleSection)
st.template = "global_limit/status"

-- Main settings (tabbed)
local s = m:section(NamedSection, "main", "global_limit", "限速设置")
s.anonymous = true
s.addremove = false
s:tab("basic", "基本设置")
s:tab("advanced", "高级设置")
s:tab("schedule", "定时计划")

local o

-- Basic tab
o = s:taboption("basic", Flag, "enabled", "启用限速")
o.rmempty = false
o.default = "0"

o = s:taboption("basic", ListValue, "mode", "限速模式",
	"“弹性全局（游戏优先）”适合下载不卡游戏：单机可跑满总带宽，优先使用 CAKE 双主机隔离，未安装则自动回退为 HTB 弹性借用 + fq_codel + 游戏 IP 高优先；" ..
	"“每 IP 独立限速”为每个 IPv4 地址建立独立上限；“整机共享总限速”则限制所有设备出口总带宽。")
o.default = "per_ip"
o:value("elastic", "弹性全局（游戏优先，推荐）")
o:value("per_ip", "每 IP 独立限速（每个 IP 均不得超过设定值）")
o:value("global", "整机共享总限速（所有设备共享总带宽）")

o = s:taboption("basic", ListValue, "unit", "速度单位",
	"1 MB/s = 8 Mbps。例如想限制实际下载速度最高 4 MB/s，选择 MB/s 填 4（或选择 Mbps 填 32）。")
o.default = "mbps"
o:value("mbps", "Mbps（兆比特/秒，运营商带宽单位）")
o:value("mbs", "MB/s（兆字节/秒，下载软件显示单位）")

o = s:taboption("basic", Value, "download_mbps", "下载速率 / 默认下载限速",
	"支持小数；填 0 或留空表示不限制。弹性全局模式下请填写宽带实际最大下行速率（插件会自动按预留比例留出排队余量）。")
o.datatype = "ufloat"
o.default = "0"
o.placeholder = "0"
o.optional = true
o.rmempty = true

o = s:taboption("basic", Value, "upload_mbps", "上传速率 / 默认上传限速",
	"支持小数；填 0 或留空表示不限制。弹性全局模式下请填写宽带实际最大上行速率。")
o.datatype = "ufloat"
o.default = "0"
o.placeholder = "0"
o.optional = true
o.rmempty = true

o = s:taboption("basic", ListValue, "elastic_engine", "弹性调度引擎",
	"“自动”会在检测到 kmod-sched-cake 时优先启用 CAKE（dual-dsthost/dual-srchost），否则自动回退到 HTB 弹性借用 + fq_codel + 游戏 IP 高优先（同时支持实时各 IP 速度表）。")
o.default = "auto"
o:value("auto", "自动选择（优先 CAKE，无则 HTB 游戏优先）")
o:value("cake", "强制 CAKE（双主机隔离，需 kmod-sched-cake）")
o:value("htb_prio", "强制 HTB 弹性 + 游戏优先（可看各 IP 实时速率）")
o:depends("mode", "elastic")

o = s:taboption("basic", Value, "elastic_reserve_pct", "弹性带宽预留比例（%）",
	"填 50–100，默认 92%。将实际整形带宽设为填写速率的 92%，把排队控制权留在路由器而非光猫侧，显著降低下载时的游戏延迟抖动。")
o.datatype = "range(50,100)"
o.default = "92"
o.placeholder = "92"
o.optional = true
o.rmempty = true
o:depends("mode", "elastic")
function o.cfgvalue(self, section)
	local v = Value.cfgvalue(self, section)
	if not v or v == "" then return "92" end
	return v
end
function o.validate(self, value, section)
	if not value or value == "" then return "92" end
	local n = tonumber(value)
	if n and n >= 50 and n <= 100 and n == math.floor(n) then
		return tostring(n)
	end
	return nil, "请输入 50 到 100 之间的整数"
end

o = s:taboption("basic", Flag, "elastic_cake_ack_filter", "CAKE 上传方向启用 ack-filter",
	"仅在弹性模式使用 CAKE 时生效。可过滤冗余 TCP ACK，防止满速下载时上行被 ACK 塞满导致游戏丢包。")
o.default = "1"
o.rmempty = false
o:depends("mode", "elastic")

o = s:taboption("basic", Value, "total_download", "总下载上限（可选，双层限速）",
	"仅每 IP 模式生效，单位同上。填 0 或留空表示不设共享总上限；填写后，所有受限 IP 之和不超过该值，且单个 IP 仍不超过各自上限（白名单与管理后台不受影响）。")
o.datatype = "ufloat"
o.default = "0"
o.placeholder = "0"
o.optional = true
o.rmempty = true
o:depends("mode", "per_ip")

o = s:taboption("basic", Value, "total_upload", "总上传上限（可选，双层限速）",
	"仅每 IP 模式生效，单位同上。填 0 或留空表示不设共享总上限。")
o.datatype = "ufloat"
o.default = "0"
o.placeholder = "0"
o.optional = true
o.rmempty = true
o:depends("mode", "per_ip")

-- Advanced tab
o = s:taboption("advanced", Value, "interface", "生效接口",
	"保持“自动检测”即可：每 IP / 弹性模式自动使用 LAN 口（如 br-lan），整机共享模式自动使用实际默认出口（支持无线中继 apclix0 / PPPoE）。")
o.default = "auto"
o.optional = true
o.rmempty = true
o:value("auto", "自动检测（推荐）")
o:value("lan", "lan (逻辑接口)")
o:value("wan", "wan (逻辑接口)")

local ifaces = sys.exec("/usr/libexec/global-limit/core.sh list-ifaces 2>/dev/null") or ""
for dev in ifaces:gmatch("[^\r\n]+") do
	if dev ~= "" then
		o:value(dev, dev)
	end
end

o = s:taboption("advanced", Value, "lan_cidr", "局域网网段（/24）",
	"“每 IP 独立限速”与“弹性全局”HTB 引擎专用。保持 auto 自动识别路由器所在 /24 网段（如 192.168.5.0/24）；手动填写时末段必须为 .0/24。")
o.default = "auto"
o.optional = true
o.rmempty = true
o:value("auto", "auto（自动检测）")
o:depends("mode", "per_ip")
o:depends("mode", "elastic")
function o.validate(self, value, section)
	if not value or value == "" or value == "auto" then
		return "auto"
	end
	local a, b, c = value:match("^(%d+)%.(%d+)%.(%d+)%.0/24$")
	if a then
		a, b, c = tonumber(a), tonumber(b), tonumber(c)
		if a >= 0 and a <= 255 and b >= 0 and b <= 255 and c >= 0 and c <= 255 then
			return value
		end
	end
	return nil, "请输入 auto 或有效的 /24 网段（末段必须为 .0/24，例如 192.168.5.0/24）"
end

o = s:taboption("advanced", Flag, "bypass_router_ip", "放行路由器本身 IP 流量",
	"开启后，源/目的为路由器 LAN IP（如 LuCI/SSH/DNS/DHCP）的流量不限速。" ..
	"注意：若使用 OpenClash 等透明代理，代理回包的源 IP 可能是路由器本身，建议关闭此项以免代理下载绕过限速。")
o.default = "1"
o.rmempty = false
o:depends("mode", "per_ip")
o:depends("mode", "elastic")

o = s:taboption("advanced", ListValue, "leaf_qdisc", "单 IP 低延迟子队列",
	"仅每 IP / 弹性 HTB 模式生效。弹性 HTB 模式下默认会自动启用 fq_codel；若当前内核不支持所选模块会自动回退到默认队列。")
o.default = "none"
o:value("none", "默认无（最省内存；弹性 HTB 自动用 fq_codel）")
o:value("fq_codel", "fq_codel（低延迟，limit 256 flows 64）")
o:value("sfq", "SFQ（轻量公平队列）")
o:depends("mode", "per_ip")
o:depends("mode", "elastic")

o = s:taboption("advanced", ListValue, "ipv6_mode", "IPv6 处理策略",
	"仅每 IP / 弹性 HTB 模式生效。若宽带下发了公网 IPv6（2000::/3），选择“共享限速”可防止设备通过 IPv6 绕过限速（自动放行内网 fe80:: 与 fd:: 地址）。")
o.default = "ignore"
o:value("ignore", "不限制 IPv6（仅检测提示）")
o:value("cap", "对公网 IPv6 叠加共享限速")
o:depends("mode", "per_ip")
o:depends("mode", "elastic")

o = s:taboption("advanced", ListValue, "qdisc", "流控算法（仅整机共享模式）",
	"“自动”模式会按 cake → htb+fq_codel → tbf 顺序选择系统当前可用的最优算法。")
o.default = "auto"
o:value("auto", "自动选择（推荐）")
o:value("cake", "CAKE（低延迟，需安装 kmod-sched-cake）")
o:value("htb", "HTB + fq_codel（兼容性好）")
o:value("tbf", "TBF（极简轻量）")
o:depends("mode", "global")

o = s:taboption("advanced", ListValue, "overhead", "链路开销补偿（CAKE）",
	"仅在使用 CAKE 算法时生效。PPPoE 拨号建议选择 PPPoE 以提高限速精度。")
o.default = "none"
o:value("none", "不补偿（默认）")
o:value("pppoe", "PPPoE 拨号")
o:value("ethernet", "以太网 (Ethernet)")
o:depends("mode", "global")
o:depends("mode", "elastic")

o = s:taboption("advanced", Flag, "pause_hnat", "运行时自动暂停 MTK HWNAT",
	"AX3000T (MT7981) 默认开启硬件 NAT 转发，硬件加速流量会绕过 Linux tc 限速。" ..
	"勾选后，插件仅在限速运行期间临时暂停 hook_toggle（兼容 1/0 与 enabled/disabled），停止限速或进入不限速时段后自动恢复。")
o.default = "1"
o.rmempty = false

-- Schedule tab
o = s:taboption("schedule", Flag, "sched_enabled", "启用定时计划")
o.default = "0"
o.rmempty = false

o = s:taboption("schedule", ListValue, "sched_action", "时段动作",
	"支持跨天时段（例如 23:00 到 07:00）。")
o.default = "limit"
o:value("limit", "仅在此时段内限速，其余时间放开并恢复 HWNAT")
o:value("unlimit", "仅在此时段内放开不限速，其余时间限速")
o:depends("sched_enabled", "1")

o = s:taboption("schedule", Value, "sched_start", "开始时间（HH:MM）",
	"24 小时制，例如 08:00 或 23:00。")
o.default = "08:00"
o.placeholder = "08:00"
o.optional = true
o.rmempty = true
o:depends("sched_enabled", "1")

o = s:taboption("schedule", Value, "sched_end", "结束时间（HH:MM）",
	"24 小时制，例如 23:00 或 07:00。")
o.default = "23:00"
o.placeholder = "23:00"
o.optional = true
o.rmempty = true
o:depends("sched_enabled", "1")

-- Per-IP / Per-MAC custom rules table
local rs = m:section(TypedSection, "rule", "单 IP / MAC 例外规则",
	"在“每 IP 独立限速”与“弹性全局（HTB 引擎）”模式下生效。支持填写 IPv4（如 192.168.5.100）或 MAC（如 06:41:91:a5:b6:94），速度单位与上方“速度单位”一致。")
rs.template = "cbi/tblsection"
rs.anonymous = true
rs.addremove = true

o = rs:option(Flag, "enabled", "启用")
o.default = "1"
o.rmempty = false

o = rs:option(Value, "target", "目标 IP / MAC")
o.placeholder = "192.168.5.100 或 MAC"
o.rmempty = false

o = rs:option(ListValue, "action", "规则类型")
o.default = "whitelist"
o:value("whitelist", "白名单（不限速）")
o:value("game", "游戏优先（高优队列 + 弹性借用）")
o:value("limit", "独立限速")

o = rs:option(Value, "download", "下载限速（0不限）")
o.datatype = "ufloat"
o.default = "0"
o.optional = true
o.rmempty = true
o:depends("action", "limit")

o = rs:option(Value, "upload", "上传限速（0不限）")
o.datatype = "ufloat"
o.default = "0"
o.optional = true
o.rmempty = true
o:depends("action", "limit")

o = rs:option(Value, "comment", "备注")
o.placeholder = "如 NAS / 客厅电视"
o.rmempty = true

function m.on_after_commit(self)
	sys.call("/etc/init.d/global_limit restart >/dev/null 2>&1 &")
end

return m
