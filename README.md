# OpenWrt R28S

使用官方 OpenWrt 主线 SNAPSHOT Image Builder 组装 NanoPi R28S 固件，不重新编译内核、U-Boot 或驱动，不使用 FriendlyWrt 补丁及自定义网络调优。

- Profile: friendlyarm_nanopi-r28s
- Target: rockchip/armv8
- Root partition: 1024 MiB
- Release image: SquashFS sysupgrade
- 官方设备默认包保留，额外软件包由 packages.txt 管理。
- nftflow 从 madwind/openwrt-packages 下载，固定到本次构建的 repo 提交并校验 SHA256；运行时保留原有签名软件源。
- 默认 LAN 地址为 192.168.2.1/24；首次启动仅替换官方默认地址，保留其他已有 LAN 地址。不预设密码或 PPPoE 凭据。

## 构建

Actions → Build OpenWrt R28S → Run workflow。每天 UTC 04:23 检查一次；构建前检查固件版本、nftflow 版本和构建配置提交，已有 Release 时跳过。Snapshot 发布标记为 prerelease。

直接使用官方下载站的 Image Builder 压缩包，不使用 Docker。下载支持断点续传和实时进度，按官方目录识别压缩包，下载并缓存官方签名校验列表，使用 OpenWrt 官方 Docker 仓库公钥验证 GPG 签名，再核对 SHA256。下载支持跨任务断点续传，构建任务上限 120 分钟。最终镜像使用 Image Builder 生成的 SHA256 校验。本地 Linux x86_64 环境安装工作流中的依赖及 gh，登录 GitHub CLI 后运行：

```sh
bash build.sh
```

产物位于 output/，包括 sysupgrade 镜像、manifest、SHA256SUMS 和构建信息。

## 升级

先下载配置备份到电脑（特别是首次从默认分区扩大至 1024 MiB），然后在 LuCI 系统 → 备份与升级上传对应 R28S 的 squashfs-sysupgrade.img.gz。先通过设备兼容性检查，不强制刷写。首次扩大分区可能需要手动恢复备份；不要假定会自动保留全部数据。以后继续使用相同容量的镜像。不要将该镜像用于其他型号，也不要直接覆盖存在重要额外数据分区的 SD 卡。

官方 ASU 不允许本仓库第三方软件源，因此使用本工作流生成升级镜像。官方 Snapshot 的软件包和 Image Builder 可能暂时不同步，失败时检查日志后再重新构建。

旧 FriendlyWrt 构建代码保留在 Git 历史，旧 Release 不受影响。
