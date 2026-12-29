#!/usr/bin/python3
import sys,os,subprocess as sp,json,time,re,uuid,shutil,tempfile,fcntl,socket,copy
from pathlib import Path
from datetime import datetime
D=Path('/root/.zenvpn')
C=Path('/usr/local/etc/xray/config.json')
X='/usr/local/bin/xray'
B=Path('/usr/local/sbin/zenvpn')
S=D/'state.json'
U=Path('/etc/systemd/system/zenvpn.service')
T=U.with_suffix('.timer')
A='127.0.0.1:19843'
def run(*a):
    return sp.check_output(a,text=True,timeout=40).strip()
def write(p,b,ref=None,mode=0o600):
    with tempfile.NamedTemporaryFile(dir=p.parent,delete=False) as f:
        f.write(b if isinstance(b,bytes) else b.encode())
        if ref:
            st=ref.stat()
            os.fchown(f.fileno(),st.st_uid,st.st_gid)
            mode=st.st_mode&0o777
        os.fchmod(f.fileno(),mode)
        f.flush()
        os.fsync(f.fileno())
    os.replace(f.name,p)
def save(d):
    write(S,json.dumps(d))
def active(u):
    return u['on'] and (not u['until'] or time.time()<u['until']) and (not u['limit'] or u['used']<u['limit'])
def render(d):
    c=copy.deepcopy(d['base'])
    i=c['inbounds'][0]
    i['settings']['clients']=[dict(d['template'],id=u['id'],email=n+'@zen.local') for n,u in d['users'].items() if active(u)]
    c['stats']={}
    c['api']={'tag':'zen-api','listen':A,'services':['StatsService']}
    c['policy']={'levels':{'0':dict(statsUserUplink=True,statsUserDownlink=True,statsUserOnline=True)}}
    if d['blocks']:
        i['sniffing']=dict(enabled=True,destOverride=['http','tls','quic'],routeOnly=True)
        for n,domains in d['blocks'].items():
            rule=dict(type='field',domain=['domain:'+h for h in domains],outboundTag='block')
            if n!='*':rule['user']=[n+'@zen.local']
            c['routing']['rules'].insert(0,rule)
    return json.dumps(c,indent=2).encode()
def counters():
    obj=json.loads(run(X,'api','statsquery','--server='+A))
    if not isinstance(obj,dict) or (obj and 'stat' not in obj):raise ValueError('Bad statistics response')
    return {r['name']:int(r.get('value',0)) for r in obj.get('stat',[]) or []}
def sample(d):
    boot=run('systemctl','show','xray','-p','InvocationID','--value')
    if not boot:raise ValueError('Xray offline')
    values=counters()
    for n,u in d['users'].items():
        key='user>>>'+n+'@zen.local>>>'
        total=sum(values.get(key+'traffic>>>'+k,0) for k in ('uplink','downlink'))
        last=u.get('last',0) if d.get('boot')==boot else 0
        u['used']+=max(0,total-last)
        u['last']=total
        u['online']=values.get(key+'online',0)
    d['boot']=boot
    save(d)
def reload():
    run('systemctl','restart','xray')
    for _ in range(10):
        time.sleep(.5)
        try:
            if 'xray' in run('ss','-H','-ltnp','sport = :8443'):
                counters()
                return
        except (ValueError,sp.SubprocessError):pass
    raise RuntimeError('Xray or local stats unavailable')
def apply(d):
    old=C.read_bytes()
    if old!=d['current'].encode():raise RuntimeError('External config change. Stopped.')
    new=render(d)
    if new!=old:
        tmp=D/'test.json'
        write(tmp,new)
        run(X,'run','-test','-config',str(tmp))
        try:
            write(C,new,C)
            reload()
            d['current']=new.decode()
            save(d)
        except BaseException:
            write(C,old,C)
            run('systemctl','restart','xray')
            raise
    else:save(d)
def user(uid,gb=0,days=0):
    return dict(id=uid,on=True,used=0,limit=int(gb*1e9),until=int(time.time()+days*86400) if days else 0)
def install():
    if socket.gethostname().split('.')[0]!=os.getenv('ZEN_HOST',''):raise ValueError('Set ZEN_HOST to the intended short hostname')
    if not shutil.which('ss'):raise ValueError('Missing iproute2')
    if any(p.exists() for p in (B,S,T,U,D/'original.json')) or C.is_symlink():raise ValueError('Existing installation or symlink. Stopped.')
    if run('systemctl','is-active','xray')!='active':raise ValueError('Xray offline')
    with socket.socket() as sock:sock.bind(('127.0.0.1',19843))
    raw=C.read_text()
    c=json.loads(raw)
    i,=c['inbounds']
    t,=i['settings']['clients']
    if i['port']!=8443 or i['protocol']!='vless' or i['streamSettings']['security']!='reality' or any(k in c for k in ['stats','api','policy']) or 'sniffing' in i or t.get('level',0)!=0 or not any(o.get('tag')=='block' and o['protocol']=='blackhole' for o in c['outbounds']):raise ValueError('Unexpected configuration')
    link=Path('/root/vless-8443.txt').read_text().strip()
    if not link.startswith('vless://'+t['id']+'@'):raise ValueError('Link mismatch')
    d=dict(current=raw,base=c,template=t,users={'owner':user(t['id'])},blocks={},suffix=link.split('@',1)[1].split('#')[0])
    write(D/'original.json',raw)
    try:
        write(B,Path(__file__).read_bytes(),mode=0o700)
        write(U,'[Unit]\nAfter=xray.service\n[Service]\nType=oneshot\nExecStart=/usr/local/sbin/zenvpn tick\n')
        write(T,'[Timer]\nOnBootSec=45s\nOnUnitActiveSec=30s\nAccuracySec=2s\n[Install]\nWantedBy=timers.target\n')
        run('systemctl','daemon-reload')
        apply(d)
        run('systemctl','enable','--now',T.name)
        run('systemctl','is-active',T.name)
    except BaseException:
        sp.run(['systemctl','disable','--now',T.name])
        if C.read_text()!=raw:
            write(C,raw,C)
            run('systemctl','restart','xray')
        for p in (B,U,T,S):p.unlink(missing_ok=True)
        run('systemctl','daemon-reload')
        print('Backup retained in',D)
        raise
    print('Installed. Run zenvpn')
def show(d):
    for n,u in d['users'].items():
        print(n,'enabled' if active(u) else 'OFF',round(u['used']/1e9,4),'/',u['limit']/1e9 or 'unlimited','GB',datetime.fromtimestamp(u['until']).date() if u['until'] else '-', 'recent' if u.get('online') else '')
    print('Blocked:',d['blocks'])
def change(d,args):
    cmd,n,*a=args
    users=d['users']
    if cmd=='add':
        if n in users or not re.fullmatch('[a-z][a-z0-9_-]{0,23}',n):raise ValueError('Use a new lowercase name')
        gb,days=map(int,a or ['30','30'])
        if not(1<=gb<=100000 and 1<=days<=3650):raise ValueError('Invalid quota')
        users[n]=user(str(uuid.uuid4()),gb,days)
    elif cmd in ('block','unblock'):
        if n!='*' and n not in users:raise ValueError('Unknown user')
        h,=a
        h=h.lower().encode('idna').decode()
        if len(h)>253 or '.' not in h or not all(re.fullmatch('[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?',x) for x in h.split('.')):raise ValueError('Enter domain only')
        lst=d['blocks'].setdefault(n,[])
        if cmd=='block' and h not in lst:lst.append(h)
        if cmd=='unblock':lst.remove(h)
        if not lst:del d['blocks'][n]
    elif cmd in ('on','off'):users[n]['on']=cmd=='on'
    elif cmd=='rotate':users[n]['id']=str(uuid.uuid4())
    elif cmd=='renew':
        gb,days=map(int,a)
        if not(1<=gb<=100000 and 1<=days<=3650):raise ValueError('Invalid quota')
        u=users[n]
        u.update(user(u['id'],gb,days))
    elif cmd=='delete' and n!='owner':
        del users[n]
        d['blocks'].pop(n,None)
    else:raise ValueError('Unknown command')
def speed(args):
    # Exclusive use of a new clsact hook, never replace preexisting filters.
    marker=D/'speed'
    q=run('tc','qdisc','show','dev','eth0')
    if args==['uncap']:
        if not marker.exists() or marker.read_text()!=Path('/proc/sys/kernel/random/boot_id').read_text():raise ValueError('No ZenVPN limit')
        for side in ['ingress','egress']:
            if 'flower' in run('tc','filter','show','dev','eth0',side,'pref','18443'):
                run('tc','filter','del','dev','eth0',side,'protocol','ip','pref','18443','handle','0x8443','flower')
        marker.unlink()
        print('Limits removed. Empty clsact hook may remain.')
        return
    _,down,up=args
    down,up=int(down),int(up)
    if not (1<=down<=10000 and 1<=up<=10000):raise ValueError('Use Mbps from 1 to 10000')
    if 'ingress ' in q and 'clsact' not in q:raise ValueError('Existing ingress hook')
    if 'clsact' not in q:run('tc','qdisc','add','dev','eth0','clsact')
    for side in ['ingress','egress']:
        if run('tc','filter','show','dev','eth0',side):raise ValueError('Existing filters. Skipping.')
    write(marker,Path('/proc/sys/kernel/random/boot_id').read_text())
    try:
        for side,port,rate in [('ingress','dst_port',up),('egress','src_port',down)]:
            run('tc','filter','add','dev','eth0',side,'protocol','ip','pref','18443','handle','0x8443','flower','ip_proto','tcp',port,'8443','action','police','rate',str(rate)+'mbit','burst',str(max(128,rate*12))+'kb','mtu','65535','conform-exceed','drop/ok')
    except BaseException:
        speed(['uncap'])
        raise
    print('Shared IPv4 TCP 8443 cap until reboot. Mbps down/up:',down,up)

def action(args):
    with (D/'lock').open('w') as f:
        fcntl.flock(f,fcntl.LOCK_EX)
        if args==['install']:
            if S.exists() and B.exists() and C.read_text()==json.loads(S.read_text())['current']:
                print('Already installed. Run zenvpn')
                return
            return install()
        d=json.loads(S.read_text())
        if args==['restore-original']:
            if (D/'speed').exists() and (D/'speed').read_text()==Path('/proc/sys/kernel/random/boot_id').read_text():speed(['uncap'])
            if C.read_text()!=d['current']:raise ValueError('External changes')
            run('systemctl','disable','--now',T.name)
            write(C,(D/'original.json').read_bytes(),C)
            run('systemctl','restart','xray')
            print('Original link restored. Timer disabled. Management stopped.')
            return
        if args[0] in ('cap','uncap'):return speed(args)
        sample(d)
        if args[0] in ('qr','link'):
            cmd,n=args
            url='vless://'+d['users'][n]['id']+'@'+d['suffix']+'#'+n
            if cmd=='qr':sp.run(['qrencode','-t','ANSIUTF8'],input=url,text=True,check=True)
            else:print(url)
            return
        if args[0] not in ('status','tick'):change(d,args)
        apply(d)
        if args[0]!='tick':show(d)
def main():
    os.environ['PATH']='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
    if os.geteuid():sys.exit('Run as root')
    os.umask(0o077)
    D.mkdir(exist_ok=True,mode=0o700)
    if sys.argv[1:]:return action(sys.argv[1:])
    action(['status'])
    print("""Commands • Changes can briefly reconnect all users
add ali 30 30   (GB, days)    | link ali | qr ali
off ali | on ali | rotate ali | delete ali
renew ali 30 30 (resets usage and enables)
block ali example.org | unblock ali example.org
block * example.org (all users) | status | exit
cap 20 5 (shared Mbps until reboot) | uncap
Support: https://support.anydesk.com/interactive-access
Ask permission for each session. Never enable unattended access.""")
    while True:
        a=input('zenvpn> ').split()
        if not a:continue
        if a==['exit']:break
        try:action(a)
        except Exception as e:print('Error:',e)
if __name__=='__main__':main()
