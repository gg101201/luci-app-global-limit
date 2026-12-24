# luci-app-global-limit

面向 **ImmortalWrt 21.02 / OpenWrt 21.02（Lua LuCI + fw3 + Linux 5.4）** 的轻量全局限速插件，针对 **Xiaomi Mi Router AX3000T（mediatek/mt7981）** 做了硬件 NAT（HWNAT）检测与运行时临时暂停支持。

## 功能特性

- **每 IP 独立限速（默认）**：基于 `br-lan` + `HTB` + `u32` 256 桶哈希表，为局域网 `/24` 网段内每个 IPv4 地址建立独立上限（所有 IP 各自均不得超过设定值）；自动放行路由器本身 IP（管理后台/SSH/DNS/DHCP）和内网设备互访。
- **整机共享总限速（可选）**：基于 `tc` + `IFB` 作用于外网接口（支持 `cake` → `htb + fq_codel` → `tbf` 自动回退）。
- **单位自由切换**：支持 **`Mbps`** 与 **`MB/s`**（`1 MB/s = 8 Mbps`），避免限速值差 8 倍。
- **重连自动恢复**：内置 `/etc/hotplug.d/iface/95-global_limit`。
- **MT7981 HWNAT 兼容**：检测到 `/sys/kernel/debug/hnat/hook_toggle`（支持 `1`/`enabled` 两种返回值格式）时，可在启用限速期间临时暂停，停止限速时自动恢复。
- **LuCI 实时状态面板**：每 2 秒刷新运行状态、模式、生效网段、折算后的 Mbps/MB/s、实时各 IP 下载/上传速度排行（自动关联 `/tmp/dhcp.leases` 主机名）、累计流量、丢包与超限计数、依赖与加速冲突提示。

## 方式一：直接部署到路由器（推荐，免编译）

1. 将整个 `luci-app-global-limit` 目录上传到路由器 `/tmp/`：
   ```sh
   scp -r luci-app-global-limit root@192.168.1.1:/tmp/
   ```
2. SSH 登录路由器并执行安装脚本：
   ```sh
   sh /tmp/luci-app-global-limit/install.sh
   ```
3. 如安装脚本提示缺少依赖，安装基础包：
   ```sh
   opkg update
   opkg install tc-tiny kmod-sched-core kmod-ifb
   # 可选：低延迟 CAKE 算法
   opkg install kmod-sched-cake
   ```
4. 刷新路由器网页后台，打开：**网络 → 全局限速**。

### 卸载

```sh
sh /tmp/luci-app-global-limit/uninstall.sh
# 连同配置一起删除：
sh /tmp/luci-app-global-limit/uninstall.sh --purge
```

## 方式二：使用 OpenWrt SDK 编译 `.ipk`

将本目录放到 SDK 的 `package/luci-app-global-limit` 下，然后执行：

```sh
make menuconfig   # LuCI -> Applications -> luci-app-global-limit
make package/luci-app-global-limit/compile V=s
```

## 命令行调试

```sh
/usr/libexec/global-limit/core.sh status   # 查看状态、统计与依赖/HWNAT 检测
/usr/libexec/global-limit/core.sh check    # 仅检查依赖与硬件加速状态
/etc/init.d/global_limit restart           # 手动重启/应用规则
/etc/init.d/global_limit stop              # 停止限速并恢复 HWNAT
```

## MT7981（AX3000T）使用注意

1. **硬件加速绕过限速**：MTK HWNAT、防火墙 `flow_offloading_hw` 或 TurboACC（`hw_flow` / `sfe_flow`）开启时，被加速的转发流量会跳过 Linux `tc`。插件默认勾选“运行时自动暂停 MTK HWNAT”，若仍不生效，请在页面告警提示下关闭 TurboACC/防火墙对应硬件加速。
2. **CPU 占用变化**：暂停 HWNAT 后转发流量改由 CPU 软转发 + `tc` 调度处理，百兆到几百兆通常很轻松，若跑满千兆且开启 `cake`，CPU 占用与温度会比纯硬件转发更高。
3. **默认状态安全**：安装后 `enabled` 默认为 `0`，不会自动改变你现有的网络行为，需手动开启并点“保存并应用”。
