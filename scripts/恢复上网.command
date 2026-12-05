#!/bin/bash
# 断网保护 —— 离线紧急恢复
# 双击运行即可。不需要联网，不依赖菜单栏小圆点程序。
# 它会：停止后台程序并禁止它开机自启、清除全部保护规则、释放系统防火墙。

SUPPORT="/Library/Application Support/LocalKillSwitch"
ANCHOR="com.apple/000.killswitch"

echo "=== 恢复上网 ==="
echo "这会清除断网保护的所有规则，并停止后台程序（重启电脑后也不会自己打开）。"
echo "需要输入一次开机密码（输入时屏幕上不显示，输完按回车）："
sudo -v || { echo "密码没通过，什么都没改。"; exit 1; }

sudo launchctl disable system/com.local.killswitch
sudo launchctl bootout system/com.local.killswitch 2>/dev/null
sudo pfctl -a "$ANCHOR" -F all 2>/dev/null
if sudo test -f "$SUPPORT/pf_token"; then
    sudo pfctl -X "$(sudo cat "$SUPPORT/pf_token")" 2>/dev/null
    sudo rm -f "$SUPPORT/pf_token"
fi

echo ""
echo "完成，现在应该可以正常上网了。"
echo "想重新开启保护：点菜单栏右上角的红色圆点 →“重新开启保护”。"

if [ "${1:-}" != "--no-wait" ]; then
    read -n 1 -s -r -p "按任意键关闭这个窗口"
    echo ""
fi
