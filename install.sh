#!/bin/sh
set -e

BASE_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

echo "[1/5] 安装核心脚本与配置..."
mkdir -p /etc/config /etc/init.d /etc/hotplug.d/iface /etc/uci-defaults /usr/libexec/global-limit
mkdir -p /usr/lib/lua/luci/controller /usr/lib/lua/luci/model/cbi /usr/lib/lua/luci/view/global_limit

# 不覆盖已有配置，避免升级时丢失用户的限速数值
if [ ! -f /etc/config/global_limit ]; then
	cp "$BASE_DIR/root/etc/config/global_limit" /etc/config/global_limit
else
	echo "      检测到已有 /etc/config/global_limit，保留原配置。"
fi

cp "$BASE_DIR/root/etc/init.d/global_limit" /etc/init.d/global_limit
cp "$BASE_DIR/root/etc/hotplug.d/iface/95-global_limit" /etc/hotplug.d/iface/95-global_limit
cp "$BASE_DIR/root/etc/uci-defaults/99-global_limit" /etc/uci-defaults/99-global_limit
cp "$BASE_DIR/root/usr/libexec/global-limit/core.sh" /usr/libexec/global-limit/core.sh

echo "[2/5] 安装 LuCI 21.02 界面文件..."
cp "$BASE_DIR/luasrc/controller/global_limit.lua" /usr/lib/lua/luci/controller/global_limit.lua
cp "$BASE_DIR/luasrc/model/cbi/global_limit.lua" /usr/lib/lua/luci/model/cbi/global_limit.lua
cp "$BASE_DIR/luasrc/view/global_limit/status.htm" /usr/lib/lua/luci/view/global_limit/status.htm

echo "[3/5] 设置可执行权限..."
chmod 0644 /etc/config/global_limit
chmod 0644 /usr/lib/lua/luci/controller/global_limit.lua \
	/usr/lib/lua/luci/model/cbi/global_limit.lua \
	/usr/lib/lua/luci/view/global_limit/status.htm
chmod 0755 /etc/init.d/global_limit \
	/etc/hotplug.d/iface/95-global_limit \
	/etc/uci-defaults/99-global_limit \
	/usr/libexec/global-limit/core.sh

echo "[4/5] 注册 ucitrack 与开机自启，并清理 LuCI 缓存..."
sh /etc/uci-defaults/99-global_limit
/etc/init.d/global_limit enable 2>/dev/null || true

echo "[5/5] 检查运行依赖与硬件加速状态..."
/usr/libexec/global-limit/core.sh check || true

echo ""
echo "安装完成！请刷新路由器管理页面，前往：网络 -> 全局限速"
echo "若提示缺少依赖，可执行："
echo "  opkg update && opkg install tc-tiny kmod-sched-core kmod-ifb"
echo "如需更好的低延迟 CAKE 算法，可选安装："
echo "  opkg install kmod-sched-cake"
