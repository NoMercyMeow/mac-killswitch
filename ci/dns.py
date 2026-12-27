import subprocess,ipaddress
from concurrent.futures import ThreadPoolExecutor
nets=[ipaddress.ip_network(l.strip()) for l in open('resources/cn_ipv4.txt') if l.strip() and l[0]!='#']
H='''www.douyin.com live.douyin.com www-hj.douyin.com sso.douyin.com v3-web.douyinvod.com v26-web.douyinvod.com p3-pc.douyinpic.com p9-pc-sign.douyinpic.com lf-douyin-pc-web.douyinstatic.com mon.zijieapi.com mssdk.bytedance.com lf3-cdn-tos.bytegoofy.com p3.byteimg.com v5-dy-o-abtest.zjcdn.com snssdk.com api.amemv.com
www.bilibili.com api.bilibili.com live.bilibili.com passport.bilibili.com s1.hdslb.com i0.hdslb.com upos-sz-mirrorcos.bilivideo.com upos-sz-mirrorali.bilivideo.com upos-sz-mirrorhw.bilivideo.com upos-sz-estgoss.bilivideo.com data.bilibili.com broadcast.chat.bilibili.com
weixin.qq.com wx.qq.com login.weixin.qq.com short.weixin.qq.com long.weixin.qq.com szshort.weixin.qq.com szlong.weixin.qq.com extshort.weixin.qq.com mp.weixin.qq.com res.wx.qq.com wxsnsdy.wxs.qq.com wxapp.tc.qq.com finder.video.qq.com mmbiz.qpic.cn mmsns.qpic.cn wx.qlogo.cn servicewechat.com weixin110.qq.com channels.weixin.qq.com pay.weixin.qq.com www.tenpay.com'''.split()
def q(a):
    h,s=a
    o=subprocess.run(['dig','+short','+time=3','+tries=2','@8.8.8.8','+subnet='+s,h],capture_output=True,text=True).stdout.split()
    ip=[x for x in o if x.replace('.','').isdigit()]
    bad=[x for x in ip if not any(ipaddress.ip_address(x) in n for n in nets)]
    return ('NOIP' if not ip else 'OUT ' if bad else 'ok  ')+f' {h} {s} {bad or len(ip)}'
with ThreadPoolExecutor(16) as e:
    for r in e.map(q,[(h,s) for h in H for s in ('114.240.0.0/24','116.228.0.0/24')]): print(r)
