#!/bin/bash
# 断网保护 卸载程序：删除本程序装的所有东西，Mac 回到安装之前的样子。
# 用法：bash uninstall.sh
# 小圆点菜单里的“卸载”会以管理员身份调用：uninstall.sh --from-app <用户uid> <用户主目录>

SUPPORT="/Library/Application Support/LocalKillSwitch"
ANCHOR="com.apple/000.killswitch"

if [ "${1:-}" = "--from-app" ]; then
    FROM_APP=1; USER_UID="${2:-}"; USER_HOME="${3:-}"; SUDO=""
else
    FROM_APP=0; USER_UID="$(id -u)"; USER_HOME="$HOME"; SUDO="sudo"
    echo "=== 卸载断网保护 ==="
    echo "需要输入一次开机密码："
    sudo -v || exit 1
fi

# 菜单栏小圆点：从菜单卸载时由小圆点自己退出，这里不去结束它
if [ "$FROM_APP" -eq 0 ]; then
    launchctl bootout "gui/${USER_UID}/com.local.killswitch.menu" 2>/dev/null
    pkill -x KillSwitch 2>/dev/null
fi

# 后台看门人和保护规则
$SUDO launchctl bootout system/com.local.killswitch 2>/dev/null
$SUDO launchctl enable system/com.local.killswitch 2>/dev/null   # 清掉“禁用”记录
$SUDO pfctl -a "$ANCHOR" -F all 2>/dev/null
if $SUDO test -f "$SUPPORT/pf_token"; then
    $SUDO pfctl -X "$($SUDO cat "$SUPPORT/pf_token")" 2>/dev/null
fi

# 文件
$SUDO rm -f /Library/LaunchDaemons/com.local.killswitch.plist
$SUDO rm -f /Library/LaunchAgents/com.local.killswitch.menu.plist
$SUDO rm -rf /Applications/KillSwitch.app
$SUDO rm -f "/Applications/恢复上网.command"
$SUDO rm -rf /Library/Logs/LocalKillSwitch
$SUDO rm -f /var/run/com.local.killswitch.sock
[ -n "$USER_HOME" ] && $SUDO rm -f "${USER_HOME}/Desktop/恢复上网.command"
$SUDO rm -rf "$SUPPORT"

echo "卸载完成。"
exit 0
