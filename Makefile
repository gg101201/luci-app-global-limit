include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI support for Per-IP & Global Rate Limit (tc + IFB)
LUCI_DESCRIPTION:=Per-IP and global bandwidth limiter for OpenWrt/ImmortalWrt 21.02 (fw3 + tc + IFB), with 2-tier total cap, IP/MAC whitelist & custom limits, schedule, IPv6 cap, live per-IP speed monitor, and MTK HWNAT runtime pause support.
LUCI_DEPENDS:=+tc-tiny +kmod-sched-core +kmod-ifb +ip-tiny
LUCI_PKGARCH:=all

PKG_NAME:=luci-app-global-limit
PKG_VERSION:=1.3.0
PKG_RELEASE:=1
PKG_LICENSE:=MIT

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
