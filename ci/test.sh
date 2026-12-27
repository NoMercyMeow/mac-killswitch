set -x
S="/Library/Application Support/LocalKillSwitch"; A=com.apple/000.killswitch
GW=$(route -n get default | awk '/gateway:/{print $2}')
mkdir -p "$S"; cp resources/cn_ipv4.txt "$S/"
sed 's/"allow_cn_direct": false/"allow_cn_direct": true/' resources/config.template.json > "$S/config.json"; cat "$S/config.json"
probe(){ for h in 223.5.5.5 1.1.1.1; do nc -z -G 4 $h 443 >/dev/null 2>&1 && echo "$1 $h OPEN" || echo "$1 $h CLOSED"; done; echo "$1 cn_rule=$(pfctl -a $A -s rules 2>/dev/null | grep -c ks_cn) table=$(pfctl -a $A -t ks_cn -T show 2>/dev/null | wc -l)"; }
probe before
/tmp/killswitchd & D=$!
sleep 7; probe tunnel_down
python3 ci/utun.py 16 & sleep 7
# 隧道在线；默认路由指向假隧道，单独给两个地址走真实网卡，模拟 Shadowrocket 的 DIRECT
route -n add -host 223.5.5.5 $GW; route -n add -host 1.1.1.1 $GW
probe tunnel_up; pfctl -a $A -s rules
sleep 14; route -n add default $GW; route -n change default $GW
sleep 5; probe tunnel_gone
echo off | nc -U /var/run/com.local.killswitch.sock; kill $D
sleep 1; probe off; cat /Library/Logs/LocalKillSwitch/killswitch.log
