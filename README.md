# luci-app-global-limit

面向 **ImmortalWrt 21.02 / OpenWrt 21.02（Lua LuCI + fw3 + Linux 5.4）** 的轻量限速插件，针对 **Xiaomi Mi Router AX3000T（mediatek/mt7981）** 做了硬件 NAT（HWNAT）检测与运行时临时暂停支持。

## v1.3.0 功能特性

- **每 IP 独立限速（默认）**：基于 `br-lan` + `HTB` + `u32` 256 桶哈希表，为局域网 `/24` 网段内每个 IPv4 地址建立独立上限（所有 IP 各自均不得超过设定值）；自动放行路由器本身 IP（管理后台/SSH/DNS/DHCP）和内网设备互访。
- **双层限速（总上限 + 单 IP 上限叠加）**：可选填写 `total_download` / `total_upload`，所有受限 IP 之和不超过总上限，同时每个 IP 各自不超过自身上限，白名单与管理后台不受影响。
- **单 IP / MAC 白名单 & 独立限速规则**：支持按 IPv4 或 MAC 地址配置不限速白名单或独立上下行上限（MAC 自动结合 DHCP 租约、静态租约与 ARP 表解析）。
- **定时计划限速**：支持 `HH:MM` 跨天时段（如 `23:00–07:00`），仅在起止时间点写入两条 `cron` 任务，自动切换限速与放行（放行时段自动恢复 HWNAT）。
- **IPv6 检测与可选共享限速**：自动检测公网 IPv6（`2000::/3`），可选叠加共享限速（放行内网 `fe80::` / `fd::` 地址）。
- **单 IP 低延迟子队列**：可选在每个 IP 队列下挂载 `fq_codel` 或 `sfq`（若内核不支持会自动回退到默认队列，保证限速可用）。
- **整机共享总限速模式（可选）**：基于 `tc` + `IFB` 作用于实际默认出口（修复无线中继 `wwan/apclix0` 自动识别），支持 `cake` → `htb + fq_codel` → `tbf` 自动回退。
- **实时状态与速度监控**：
  - 每 2 秒刷新，支持**暂停/继续刷新**；
  - 顶部状态栏支持**一键暂停/启用限速**与**重置统计**；
  - 活跃 IP 排行表包含**合计总速率行**、**占用比例条**、**主机名与 MAC**、**规则徽章**及每行快捷按钮（**放行 / 限速 / 恢复默认**）。
- **单位自由切换**：支持 **`Mbps`** 与 **`MB/s`**（`1 MB/s = 8 Mbps`）。
- **MT7981 HWNAT 兼容**：兼容 `/sys/kernel/debug/hnat/hook_toggle` 的 `1/0` 与 `enabled/disabled` 两种格式，限速时临时暂停，停止或进入定时放行时段时自动恢复。
- **可重现构建 & CI 自动发布**：`build_ipk.py` 使用 Git 提交时间戳生成固定 SHA256 的 `.ipk`；推送 `v*` tag 会通过 GitHub Actions 自动构建并挂载 Release 附件。

## 方式一：安装 `.ipk`（推荐）

从 [Releases](https://github.com/gg101201/luci-app-global-limit/releases) 下载 `luci-app-global-limit_1.3.0-1_all.ipk`：

- **网页安装**：路由器后台 → **系统 → 软件包 → 上传软件包**
- **命令行安装**：
  ```sh
  opkg install /tmp/luci-app-global-limit_1.3.0-1_all.ipk
  ```
- **卸载**：
  ```sh
  opkg remove luci-app-global-limit
  ```

安装后刷新后台，前往：**网络 → 全局限速**。

## 方式二：脚本直接部署（免编译）

```sh
scp -r luci-app-global-limit root@192.168.5.1:/tmp/
ssh root@192.168.5.1 "sh /tmp/luci-app-global-limit/install.sh"
```

卸载：

```sh
sh /tmp/luci-app-global-limit/uninstall.sh
# 连同配置一起删除：
sh /tmp/luci-app-global-limit/uninstall.sh --purge
```

## 方式三：自行构建 `.ipk`

```sh
python3 build_ipk.py
```

输出位于 `dist/luci-app-global-limit_1.3.0-1_all.ipk`。也附带标准 OpenWrt SDK `Makefile`，可放入 SDK 的 `package/luci-app-global-limit` 编译。

## 命令行调试

```sh
/usr/libexec/global-limit/core.sh status   # 查看状态、统计、IPv6、计划任务与 HWNAT 状态
/usr/libexec/global-limit/core.sh check    # 仅检查依赖与硬件加速状态
/etc/init.d/global_limit restart           # 手动重启/应用规则
/etc/init.d/global_limit stop              # 停止限速、清理定时任务并恢复 HWNAT
```
