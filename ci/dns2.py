import subprocess,json,ipaddress
from concurrent.futures import ThreadPoolExecutor
nets=[ipaddress.ip_network(l.strip()) for l in open('resources/cn_ipv4.txt') if l.strip() and l[0]!='#']
H=[f'v{i}-dy-o-abtest.zjcdn.com' for i in (3,5,6,11,26,27,29,83,95)]+[f'v{i}-web.douyinvod.com' for i in (3,5,9,26,27,83,95)]+['www.douyin.com','szshort.weixin.qq.com','upos-sz-estgoss.bilivideo.com','www.bilibili.com']
def q(a):
    h,s=a
    o=subprocess.run(['curl','-sm','8',f'https://223.5.5.5/resolve?name={h}&type=A&edns_client_subnet={s}'],capture_output=True,text=True).stdout
    try: j=json.loads(o)
    except Exception: return f'RES ERR {h} {s} {o[:80]}'
    ip=[x['data'] for x in j.get('Answer',[]) if x['type']==1]; cn=[x['data'] for x in j.get('Answer',[]) if x['type']==5]
    return f'RES {h} {s} '+' '.join(x+('' if any(ipaddress.ip_address(x) in n for n in nets) else '(OUT)') for x in ip[:4])+f' cname={cn[-1:]}'
with ThreadPoolExecutor(8) as e:
    for r in e.map(q,[(h,s) for h in H for s in ('114.240.0.0/24','116.228.0.0/24')]): print(r)
