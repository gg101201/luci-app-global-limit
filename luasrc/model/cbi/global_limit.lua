local sys = require "luci.sys"

local m = Map("global_limit", "全局限速",
	"支持两种模式：“每 IP 独立限速”（所有局域网 IPv4 设备各自不得超过设定值，路由器本身与内网互访不限速）" ..
	"与“整机共享总限速”（所有设备共享 WAN 总上限）。适用于 ImmortalWrt 21.02 / MT7981。")

-- Live status panel
local st = m:section(SimpleSection)
st.template = "global_limit/status"

-- Main settings
local s = m:section(NamedSection, "main", "global_limit", "基本设置")
s.anonymous = true
s.addremove = false

local o

o = s:option(Flag, "enabled", "启用限速")
o.rmempty = false
o.default = "0"

o = s:option(ListValue, "mode", "限速模式",
	"“每 IP 独立限速”会为局域网内每个 IPv4 地址建立独立上限（基于 br-lan + HTB + u32 哈希表）；" ..
	"“整机共享总限速”则限制所有设备加起来的 WAN 总带宽。")
o.default = "per_ip"
o:value("per_ip", "每 IP 独立限速（每个 IP 均不得超过设定值）")
o:value("global", "整机共享总限速（所有设备共享总带宽）")

o = s:option(ListValue, "unit", "速度单位",
	"1 MB/s = 8 Mbps。例如想限制实际下载速度最高 3 MB/s，选择 MB/s 填 3（或选择 Mbps 填 24）。")
o.default = "mbps"
o:value("mbps", "Mbps（兆比特/秒，运营商带宽单位）")
o:value("mbs", "MB/s（兆字节/秒，下载软件显示单位）")

o = s:option(Value, "download_mbps", "下载限速数值",
	"支持小数（例如 3 或 12.5）；填 0 表示不限制下载速度。")
o.datatype = "ufloat"
o.default = "0"
o.placeholder = "0"
o.rmempty = false

o = s:option(Value, "upload_mbps", "上传限速数值",
	"支持小数（例如 1 或 2.5）；填 0 表示不限制上传速度。")
o.datatype = "ufloat"
o.default = "0"
o.placeholder = "0"
o.rmempty = false

o = s:option(Value, "interface", "生效接口",
	"保持“自动检测”即可：每 IP 模式自动使用 LAN 口（如 br-lan），整机共享模式自动使用 WAN 口。")
o.default = "auto"
o.rmempty = false
o:value("auto", "自动检测（推荐）")
o:value("lan", "lan (逻辑接口)")
o:value("wan", "wan (逻辑接口)")

local ifaces = sys.exec("/usr/libexec/global-limit/core.sh list-ifaces 2>/dev/null") or ""
for dev in ifaces:gmatch("[^\r\n]+") do
	if dev ~= "" then
		o:value(dev, dev)
	end
end

o = s:option(Value, "lan_cidr", "局域网网段（/24）",
	"“每 IP 独立限速”模式专用。保持 auto 自动识别路由器所在 /24 网段（如 192.168.1.0/24）。")
o.default = "auto"
o.rmempty = false
o:value("auto", "auto（自动检测）")
o:depends("mode", "per_ip")

o = s:option(ListValue, "qdisc", "流控算法（仅整机共享模式）",
	"“自动”模式会按 cake → htb+fq_codel → tbf 顺序选择系统当前可用的最优算法。")
o.default = "auto"
o:value("auto", "自动选择（推荐）")
o:value("cake", "CAKE（低延迟，需安装 kmod-sched-cake）")
o:value("htb", "HTB + fq_codel（兼容性好）")
o:value("tbf", "TBF（极简轻量）")
o:depends("mode", "global")

o = s:option(ListValue, "overhead", "链路开销补偿（CAKE）",
	"仅在使用 CAKE 算法时生效。PPPoE 拨号建议选择 PPPoE 以提高限速精度。")
o.default = "none"
o:value("none", "不补偿（默认）")
o:value("pppoe", "PPPoE 拨号")
o:value("ethernet", "以太网 (Ethernet)")
o:depends("mode", "global")

o = s:option(Flag, "pause_hnat", "运行时自动暂停 MTK HWNAT",
	"AX3000T (MT7981) 默认开启硬件 NAT 转发，硬件加速流量会绕过 Linux tc 限速。" ..
	"勾选后，插件仅在运行期间临时关闭 /sys/kernel/debug/hnat/hook_toggle，不修改防火墙配置；停止限速后自动恢复。")
o.default = "1"
o.rmempty = false

function m.on_after_commit(self)
	sys.call("/etc/init.d/global_limit restart >/dev/null 2>&1")
end

return m
