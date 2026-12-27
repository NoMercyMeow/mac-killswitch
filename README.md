# 断网保护（macOS）

代理一掉线，电脑就没网，不会偷偷改走真实网络；切到本地模式前，先确认受保护的应用都已退出。

- 适用于 macOS 13 及以上，配合 Shadowrocket 等代理软件的隧道模式使用。
- 由后台程序（用系统自带的 pf 防火墙拦截）和菜单栏小圆点两部分组成。
- Windows 版本还没有做。

> ⚠️ 这个软件会修改系统防火墙规则。万一上不了网，请看下面“上不了网怎么办”。

## 下载

点这里下载：[mac-killswitch.zip](https://github.com/NoMercyMeow/mac-killswitch/archive/refs/heads/main.zip)（或到 [Releases](https://github.com/NoMercyMeow/mac-killswitch/releases) 页面下载正式版本），解压到任意位置（比如“下载”文件夹）。

也可以在本页点绿色的 **Code → Download ZIP**，效果一样。

### 关于“未签名”

本软件没有苹果开发者签名。安装程序会在你自己的电脑上从源码编译，并做本机签名，所以通常不会被系统拦截。
如果双击某个文件时提示“无法打开”或“已损坏”，在终端运行下面这行（把 `<文件夹>` 换成解压出来的文件夹，可直接拖进终端窗口）去掉下载标记即可：

```
xattr -cr <文件夹>
```

## 安装

需要先装“命令行开发者工具”（用来编译）。没装的话，安装程序会自动弹出安装窗口，装完再运行一次即可。

1. 先打开 Shadowrocket 并连上代理（这样安装程序能自动检查保护开启后还能不能上网）。
2. 打开“终端”（启动台里搜“终端”），输入下面这行，把 `<文件夹>` 换成本文件夹的位置（可以把文件夹直接拖进终端窗口）：

   ```
   bash <文件夹>/scripts/install.sh
   ```

3. 按提示输入开机密码、代理服务器 IP（就是 Shadowrocket 里的服务器地址）和端口。
4. 装好后，菜单栏右上角出现盾牌图标。紧急恢复功能已经集成在 KillSwitch 程序里，不会再多出单独的文件。

如果保护开启后上不了网，安装程序会自动撤销，并提示你检查 IP。

## 小圆点颜色

| 颜色 | 意思 |
| --- | --- |
| 🟢 | 保护中，代理正常 |
| 🟡 | 保护中，代理断了，已断网拦截 |
| ⚪️ | 本地模式或保护已关闭，没有保护 |
| 🔴 | 出问题了：配置有误、规则加载失败，或后台程序没在运行 |

## 上不了网怎么办

1. 点小圆点 →“紧急恢复”。
2. 菜单栏图标不见了或点不动：按 Command + 空格打开聚焦搜索，输入 KillSwitch 打开它，在弹出的面板里点“紧急恢复”。后台程序卡住时，它会直接运行程序里自带的恢复脚本（要输入开机密码）。
3. 打开“终端”，粘贴：

   ```
   sudo launchctl disable system/com.local.killswitch; sudo launchctl bootout system/com.local.killswitch; sudo pfctl -a com.apple/000.killswitch -F all
   ```

## 修改配置

配置文件在 `/Library/Application Support/LocalKillSwitch/config.json`。
改代理 IP 最简单的办法是重新运行安装程序，输入 `n` 重新填写。
改受保护应用列表，需要用管理员权限编辑这个文件，保存后 2 秒内自动生效。

`local_mode_guard` 决定本地模式下误开受保护应用时怎么办：`warn`（默认，弹窗提醒）、`block_and_kill`（自动关掉）、`off`（不管）。
`allow_cn_direct` 决定保护模式下能不能直连国内 IP：`false`（默认，只放行代理）、`true`（代理连着时放行，断开后约 2 秒内收回）。
放行后，在 Shadowrocket 里设为 `DIRECT` 的国内网站可以不绕代理。哪些网站直连由 Shadowrocket 的规则决定，代价是这些网站会看到你的真实 IP。国外 IP 和普通 DNS 仍然被拦。
名单在 `resources/cn_ipv4.txt`，来自 [china-operator-ip](https://github.com/gaoyifan/china-operator-ip)（MIT 许可）。

重新运行安装程序会保留代理服务器和国内直连的选择，其余设置恢复为新版默认值。

## 卸载

点小圆点 →“卸载断网保护…”，确认两次并输入开机密码即可。小圆点打不开时，也可以在终端运行：

```
bash "/Library/Application Support/LocalKillSwitch/uninstall.sh"
```

## 文件说明

| 文件 | 作用 |
| --- | --- |
| `src/Daemon/main.swift` | 后台看门人：加载 pf 规则、检测隧道、门禁复检 |
| `src/Menu/MenuApp.swift` | 菜单栏小圆点 |
| `src/Shared/Common.swift` | 两者共用的配置、状态和通信 |
| `resources/config.template.json` | 配置模板 |
| `scripts/install.sh` / `uninstall.sh` | 安装 / 卸载 |
| `scripts/恢复上网.command` | 离线紧急恢复 |

## 实测清单（装好后逐项试一遍）

- [ ] **正常上网**：小圆点绿色，打开 https://ipinfo.io 显示的是代理的 IP。
- [ ] **代理断开**：在 Shadowrocket 里关掉连接。几秒内小圆点变黄并弹通知；网页打不开；ipinfo.io 打不开（而不是显示你家的 IP）。
- [ ] **国内直连**（只在打开 `allow_cn_direct` 时测）：代理连着时，抖音和 B 站能看，https://ipinfo.io 仍显示代理的 IP；断开代理等 5 秒，`curl -m 5 https://223.5.5.5` 连不上。
- [ ] **代理恢复**：重新连上，小圆点变绿，网页恢复。
- [ ] **强退 Shadowrocket**：Command + Q 退出 Shadowrocket 界面。观察小圆点：隧道可能还在（仍是绿色），这是正常的。
- [ ] **IPv6 和 DNS**：保护模式下打开 https://ipleak.net，不应出现你家的 IP 或运营商的 DNS。
- [ ] **切换 Wi-Fi**：换一个 Wi-Fi 或手机热点，期间网页打不开或仍走代理，不出现真实 IP。
- [ ] **合盖唤醒**：合盖 1 分钟再打开，ipinfo.io 仍显示代理 IP（或暂时打不开）。
- [ ] **门禁**：开着 ChatGPT，点“切换到本地模式”，应弹窗列出 ChatGPT；选“帮我退出并切换”后它被退出，小圆点变白。
- [ ] **切回保护**：点“切换到保护模式”，小圆点变黄或绿；之前在本地模式打开的网页连接被切断。
- [ ] **Wi-Fi 登录放行**：点“Wi-Fi 登录放行 3 分钟”，3 分钟后小圆点自动变回黄或绿。
- [ ] **紧急恢复**：用聚焦搜索打开 KillSwitch，在面板里点“紧急恢复”，网络恢复；点菜单栏图标 →“切换到保护模式”能恢复保护。
- [ ] **本地模式防误开**：在本地模式下打开 ChatGPT，2 秒内应弹出“正在用你的真实 IP”的提醒。
- [ ] **重启**：重启电脑，登录前保护已生效；登录后小圆点出现，打开 Shadowrocket 后变绿。

## 许可

MIT 许可，见 [LICENSE](LICENSE)。本软件按“现状”提供，使用风险自负。
