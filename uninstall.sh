#!/bin/sh
set -e

echo "[1/3] 停止限速规则并恢复 HWNAT 状态（如曾暂停）..."
if [ -x /usr/libexec/global-limit/core.sh ]; then
	/usr/libexec/global-limit/core.sh stop || true
fi
if [ -x /etc/init.d/global_limit ]; then
	/etc/init.d/global_limit disable 2>/dev/null || true
fi

echo "[2/3] 移除插件文件..."
rm -f /etc/init.d/global_limit \
	/etc/hotplug.d/iface/95-global_limit \
	/etc/uci-defaults/99-global_limit \
	/usr/libexec/global-limit/core.sh \
	/usr/lib/lua/luci/controller/global_limit.lua \
	/usr/lib/lua/luci/model/cbi/global_limit.lua \
	/usr/lib/lua/luci/view/global_limit/status.htm
rmdir /usr/libexec/global-limit /usr/lib/lua/luci/view/global_limit 2>/dev/null || true

if [ "${1:-}" = "--purge" ]; then
	echo "      同时删除配置文件 /etc/config/global_limit"
	rm -f /etc/config/global_limit
fi

echo "[3/3] 清理 ucitrack、定时任务与 LuCI 缓存..."
uci -q batch <<-EOF >/dev/null 2>&1
	delete ucitrack.@global_limit[-1]
	commit ucitrack
EOF
if [ -f /etc/crontabs/root ] && grep -q '#global-limit-sched' /etc/crontabs/root 2>/dev/null; then
	grep -v '#global-limit-sched' /etc/crontabs/root > /tmp/gl_cron.tmp 2>/dev/null || true
	mv /tmp/gl_cron.tmp /etc/crontabs/root
	/etc/init.d/cron restart >/dev/null 2>&1 || true
fi
rm -rf /tmp/luci-indexcache /tmp/luci-modulecache/ 2>/dev/null || true

echo "卸载完成！"
