include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI support for Per-IP & Global Rate Limit (tc + IFB)
LUCI_DESCRIPTION:=Per-IP, global, and elastic game-priority bandwidth limiter for OpenWrt/ImmortalWrt 21.02 (fw3 + tc + IFB), with CAKE dual-host isolation, HTB 2-tier elastic borrowing, IP/MAC rules, schedule, IPv6 cap, live per-IP speed monitor, and MTK HWNAT runtime pause support.
LUCI_DEPENDS:=+tc-tiny +kmod-sched-core +kmod-ifb +ip-tiny
LUCI_PKGARCH:=all

PKG_NAME:=luci-app-global-limit
PKG_VERSION:=1.4.1
PKG_RELEASE:=1
PKG_LICENSE:=MIT

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
