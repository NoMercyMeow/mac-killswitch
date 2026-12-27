import socket,struct,fcntl,time,subprocess,sys
s=socket.socket(32,socket.SOCK_DGRAM,2)
info=bytearray(struct.pack('I96s',0,b'com.apple.net.utun_control'))
fcntl.ioctl(s,0xc0644e03,info)
cid=struct.unpack('I',info[:4])[0]
s.connect((cid,0))
n=s.getsockopt(2,2,32).rstrip(b'\0').decode()
subprocess.check_call(['ifconfig',n,'inet','10.99.0.1','10.99.0.2','up'])
subprocess.check_call(['route','-n','change','default','-interface',n])
print(n,flush=True)
time.sleep(float(sys.argv[1]))
