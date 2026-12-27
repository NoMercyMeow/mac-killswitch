#!/bin/bash
# 断网保护 安装程序（macOS）
# 用法：在“终端”里运行  bash 安装路径/scripts/install.sh
# 可以重复运行：用来更新程序或重新填写代理服务器 IP。

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SUPPORT="/Library/Application Support/LocalKillSwitch"
LOGDIR="/Library/Logs/LocalKillSwitch"
ANCHOR="com.apple/000.killswitch"
DAEMON_PLIST="/Library/LaunchDaemons/com.local.killswitch.plist"
AGENT_PLIST="/Library/LaunchAgents/com.local.killswitch.menu.plist"
UID_NOW="$(id -u)"

say()  { printf "\n\033[1m%s\033[0m\n" "$*"; }
die()  { printf "\n\033[31m%s\033[0m\n" "$*"; exit 1; }

say "=== 断网保护 安装程序 ==="

# ---------- 1. 环境检查 ----------
[ "$(uname)" = "Darwin" ] || die "这个程序只能在 Mac 上安装。"
MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
[ "$MAJOR" -ge 13 ] || die "需要 macOS 13 或更新的系统。"
[ "$(id -u)" -ne 0 ] || die "请不要用 sudo 运行，直接运行即可，需要时会问你密码。"
id -Gn | grep -qw admin || die "当前账户不是管理员，无法安装。"
if ! xcode-select -p >/dev/null 2>&1; then
    xcode-select --install || true
    die "需要先安装“命令行开发者工具”。已弹出安装窗口，装完后重新运行本程序。"
fi

# ---------- 2. 编译 ----------
say "正在编译（第一次可能要一两分钟）..."
BUILD="$(mktemp -d /tmp/killswitch-build.XXXXXX)"
trap 'rm -rf "$BUILD"' EXIT
TARGET="$(uname -m)-apple-macos13"
swiftc -O -target "$TARGET" -o "$BUILD/killswitchd" \
    "$ROOT/src/Shared/Common.swift" "$ROOT/src/Daemon/main.swift"
swiftc -O -target "$TARGET" -parse-as-library -o "$BUILD/KillSwitch" \
    "$ROOT/src/Shared/Common.swift" "$ROOT/src/Menu/MenuApp.swift"
APP="$BUILD/KillSwitch.app"
mkdir -p "$APP/Contents/MacOS"
cp "$BUILD/KillSwitch" "$APP/Contents/MacOS/KillSwitch"
cp "$ROOT/resources/Info.plist" "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
# 用系统自带的 iconutil 把一组 PNG 打包成图标文件（复制到 /tmp 再打包，避开 iCloud）
cp -R "$ROOT/resources/AppIcon.iconset" "$BUILD/AppIcon.iconset"
xattr -cr "$BUILD/AppIcon.iconset" 2>/dev/null || true
cp "$ROOT/scripts/恢复上网.command" "$APP/Contents/Resources/恢复上网.command"   # 保底恢复脚本打包进程序
iconutil -c icns "$BUILD/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns" || echo "  提示：图标生成失败，程序照常可用，只是显示默认图标。"
xattr -cr "$BUILD/killswitchd" "$APP" 2>/dev/null || true
# iCloud 里的文件权限是 600，拷进来后要放宽，否则访达读不到 Info.plist，图标会显示成空白
chmod -R u=rwX,go=rX "$APP"
codesign --force -s - "$BUILD/killswitchd" >/dev/null
codesign --force -s - "$APP" >/dev/null
echo "编译完成。"

# ---------- 3. 配置 ----------
say "需要输入一次开机密码（输入时屏幕不显示，输完按回车）："
sudo -v

NEW_CONFIG=1
if sudo test -f "$SUPPORT/config.json"; then
    OLD_IP="$(sudo plutil -extract relay_servers.0.ip raw "$SUPPORT/config.json" 2>/dev/null || echo '?')"
    read -r -p "已有配置（代理服务器 ${OLD_IP}）。直接回车保留，输入 n 重新填写：" ANS
    [ "${ANS:-}" = "n" ] || NEW_CONFIG=0
fi

if [ "$NEW_CONFIG" -eq 1 ]; then
    valid_ip() {
        [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
        for o in "${BASH_REMATCH[@]:1}"; do [ "$o" -le 255 ] || return 1; done
    }
    while true; do
        read -r -p "请输入代理服务器 IP（就是 Shadowrocket 里填的服务器地址，多个用空格隔开）：" IPS
        OK=1; for ip in $IPS; do valid_ip "$ip" || { echo "  “${ip}” 不是正确的 IP，请重新输入。"; OK=0; }; done
        [ -n "${IPS// /}" ] && [ "$OK" -eq 1 ] && break
    done
    read -r -p "代理服务器端口（直接回车 = 443）：" PORT
    PORT="${PORT:-443}"
    [[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "端口不对：${PORT}"

    RELAYS=""
    for ip in $IPS; do
        [ -n "$RELAYS" ] && RELAYS="$RELAYS, "
        RELAYS="$RELAYS{ \"ip\": \"$ip\", \"port\": $PORT, \"protocol\": \"tcp\" }"
    done
    RELAYS_JSON="[ $RELAYS ]"
else
    # 保留原来的代理服务器，其余设置更新为新版的默认值（例如新加的受保护路径）
    RELAYS_JSON="$(sudo plutil -extract relay_servers json -o - "$SUPPORT/config.json" | tr -d '\n')"
    [ -n "$RELAYS_JSON" ] || die "读不出原来的代理服务器设置，请重新运行并输入 n 重新填写。"
fi

# 国内直连：默认不允许；更新时直接回车沿用原来的选择
CN_DIRECT=false
if sudo test -f "$SUPPORT/config.json"; then
    if [ "$(sudo plutil -extract allow_cn_direct raw "$SUPPORT/config.json" 2>/dev/null || true)" = "true" ]; then CN_DIRECT=true; fi
fi
echo
echo "要不要允许国内直连？允许后，Shadowrocket 里设为 DIRECT 的国内网站和应用可以不绕代理；"
echo "哪些直连由 Shadowrocket 的规则决定。代理断开时会自动收回，国外 IP 始终只能走代理。"
if [ "$CN_DIRECT" = true ]; then
    read -r -p "现在是“允许”。直接回车保持，输入 n 改为不允许：" ANS
    if [ "${ANS:-}" = "n" ]; then CN_DIRECT=false; fi
else
    read -r -p "现在是“不允许”。直接回车保持，输入 y 改为允许：" ANS
    if [ "${ANS:-}" = "y" ]; then CN_DIRECT=true; fi
fi

TMP="$(mktemp)"
# 把模板里的示例服务器换成你的
awk -v r="$RELAYS_JSON" -v cn="$CN_DIRECT" '
    /"allow_cn_direct"/ { print "  \"allow_cn_direct\": " cn ","; next }
    /"relay_servers"/ { print "  \"relay_servers\": " r ","; skip=1; next }
    skip && /\]/ { skip=0; next }
    !skip { print }
' "$ROOT/resources/config.template.json" > "$TMP"
plutil -convert xml1 -o /dev/null "$TMP" >/dev/null 2>&1 || die "生成的配置文件格式有误，安装中止。"

for app in "/Applications/Antigravity.app" "/Applications/ChatGPT.app" "/Applications/Claude.app" "/Applications/Google Chrome.app"; do
    [ -d "$app" ] || echo "  提示：没找到 ${app}。如果它装在别的位置，安装后要改配置文件里的路径。"
done

# ---------- 4. 停掉旧版本 ----------
say "正在安装..."
launchctl bootout "gui/$UID_NOW/com.local.killswitch.menu" 2>/dev/null || true
pkill -x KillSwitch 2>/dev/null || true
sudo launchctl bootout system/com.local.killswitch 2>/dev/null || true
sudo pfctl -a "$ANCHOR" -F all 2>/dev/null || true
if sudo test -f "$SUPPORT/pf_token"; then
    sudo pfctl -X "$(sudo cat "$SUPPORT/pf_token")" 2>/dev/null || true
fi
sudo rm -f "$SUPPORT/pf_token" "$SUPPORT/state.json"   # 重新安装后一律从保护模式开始

# ---------- 5. 拷贝文件 ----------
sudo mkdir -p "$SUPPORT/bin" "$LOGDIR"
sudo cp "$BUILD/killswitchd" "$SUPPORT/bin/killswitchd"
sudo cp "$ROOT/scripts/恢复上网.command" "$SUPPORT/恢复上网.command"
sudo cp "$ROOT/scripts/uninstall.sh" "$SUPPORT/uninstall.sh"
sudo cp "$TMP" "$SUPPORT/config.json"
sudo cp "$ROOT/resources/cn_ipv4.txt" "$SUPPORT/cn_ipv4.txt"
sudo chown -R root:wheel "$SUPPORT" "$LOGDIR"
sudo chmod 755 "$SUPPORT" "$SUPPORT/bin" "$SUPPORT/bin/killswitchd" "$SUPPORT/恢复上网.command" "$SUPPORT/uninstall.sh" "$LOGDIR"
sudo chmod 644 "$SUPPORT/config.json" "$SUPPORT/cn_ipv4.txt"

sudo rm -rf /Applications/KillSwitch.app
sudo cp -R "$APP" /Applications/KillSwitch.app
# 让访达、程序坞、启动台刷新图标缓存
sudo chown -R root:wheel /Applications/KillSwitch.app
sudo chmod -R u=rwX,go=rX /Applications/KillSwitch.app
sudo codesign --force -s - /Applications/KillSwitch.app >/dev/null 2>&1 || true   # 在最终位置重新签名
sudo touch /Applications/KillSwitch.app
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/KillSwitch.app 2>/dev/null || true
sudo cp "$ROOT/resources/com.local.killswitch.plist" "$DAEMON_PLIST"
sudo cp "$ROOT/resources/com.local.killswitch.menu.plist" "$AGENT_PLIST"
sudo chown root:wheel "$DAEMON_PLIST" "$AGENT_PLIST"
sudo chmod 644 "$DAEMON_PLIST" "$AGENT_PLIST"

# 恢复功能已经集成进 KillSwitch.app，清掉旧版本单独放的恢复文件
sudo rm -f "/Applications/恢复上网.command"
rm -f "$HOME/Desktop/恢复上网.command"
# 去掉“从网上下载”标记，否则系统会拦截 plist 加载或双击运行
sudo xattr -cr "$DAEMON_PLIST" "$AGENT_PLIST" "$SUPPORT" /Applications/KillSwitch.app 2>/dev/null || true

# ---------- 6. 启动并自检 ----------
tunnel_up() { route -n get default 2>/dev/null | grep -q "interface: utun"; }
net_ok() { curl -s -o /dev/null --max-time 5 https://www.apple.com/library/test/success.html; }

TUNNEL_BEFORE=0; tunnel_up && TUNNEL_BEFORE=1

sudo launchctl bootout system/com.local.killswitch 2>/dev/null || true
sudo launchctl enable system/com.local.killswitch
sudo launchctl bootstrap system "$DAEMON_PLIST" || die "后台程序启动失败（上面是系统给的原因）。网络没有受影响，请把这段报错截图保存下来排查。"
launchctl bootstrap "gui/$UID_NOW" "$AGENT_PLIST" 2>/dev/null || open /Applications/KillSwitch.app

if [ "$TUNNEL_BEFORE" -eq 1 ]; then
    say "代理正在运行，检查保护开启后还能不能正常上网（最多 30 秒）..."
    OK=0
    for _ in 1 2 3 4 5 6; do sleep 5; if net_ok; then OK=1; break; fi; done
    if [ "$OK" -eq 0 ]; then
        say "保护开启后连不上网，可能是代理服务器 IP 或端口填错了。为安全起见，已自动撤销："
        bash "$ROOT/scripts/恢复上网.command" --no-wait
        die "请检查 Shadowrocket 里的服务器地址，然后重新运行安装程序（输入 n 重新填写）。"
    fi
    say "安装完成！菜单栏右上角的小圆点应该是绿色的。"
else
    say "安装完成！现在 Shadowrocket 没有连接，所以电脑会暂时没网，小圆点是黄色的。"
    echo "打开 Shadowrocket 连上代理后，小圆点会变绿。"
fi
echo "任何时候上不了网：点菜单栏图标 →“紧急恢复”；菜单栏图标不见了，就用聚焦搜索（Command + 空格）打开 KillSwitch，在弹出的面板里点“紧急恢复”。"
