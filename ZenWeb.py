#!/usr/bin/python3
import sys,os,subprocess as sp,json,secrets,socket,re,time,hashlib,base64
from pathlib import Path
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
base=Path('/root/.zenvpn')
key=base/'web-key'
cli='/usr/local/sbin/zenvpn'
app=Path('/usr/local/sbin/zenweb')
unit=Path('/etc/systemd/system/zenweb.service')
addr=('127.0.0.1',18765)
origin='http://127.0.0.1:18765'
page="""<!doctype html><html lang="fa" dir="rtl"><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1"><title>مدیریت ZenVPN</title>
<style>
*{box-sizing:border-box}body{background:#09151f;color:#eef6ff;font:16px/1.8 Tahoma,Arial;margin:auto;padding:20px;max-width:740px}header,.row{display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap}strong{font:bold 23px Arial;letter-spacing:1px;color:#65efd1}h1{font-size:23px;margin:26px 0 8px}article,form,details{padding:16px;margin:14px 0;border-radius:17px;background:#102535;border:1px solid #244357}button,input,select{border:0;border-radius:10px;font:inherit;padding:9px 13px;max-width:100%;margin:4px 0}button{background:#65efd1;color:#092332;cursor:pointer;font-weight:bold}input,select,.alt{background:#213d50;color:white}input{width:100%;direction:ltr}small,p{color:#aac4d4}b{font: bold 19px Arial}progress{width:100%;accent-color:#65efd1}summary{cursor:pointer}#msg{color:#ffcb86;position:sticky;top:0;background:#09151f;z-index:2}#msg:empty{display:none}dialog{background:#102535;color:white;max-width:95%;border:1px solid #65efd1;border-radius:14px}textarea{width:100%;direction:ltr;height:145px}img{width:100%;max-width:320px;display:block;margin:auto}body.busy button{pointer-events:none;opacity:.5}
</style>
<header><strong>ZEN / VPN</strong><small>مدیریت خصوصی</small></header><div id=msg role=status></div>
<form id=login><h1>ورود به پنل</h1><label>رمز مدیریت<input id=p type=password autocomplete=current-password required></label><button>ورود</button></form>
<main hidden id=panel><h1>حساب‌های VPN</h1><div class=row><span id=tot></span><button id=refresh>تازه‌سازی</button><button class=alt id=logout>خروج</button></div>
<p>تغییر حساب یا دامنه ممکن است اتصال همه را چند ثانیه قطع کند.</p>
<details><summary>＋ ساخت حساب یا تمدید</summary><form id=add><select id=mode><option value=add>حساب جدید</option><option value=renew>تمدید و صفر کردن مصرف</option></select><input id=user required placeholder="نام انگلیسی مثل ali" pattern="[a-z][a-z0-9_\\-]{0,23}"><label>حجم به گیگابایت<input id=gb type=number min=1 max=100000 value=30 required></label><label>اعتبار به روز<input id=days type=number min=1 max=3650 value=30 required></label><button>ثبت</button></form></details>
<details><summary>محدودیت دامنه</summary><form id=rule><select id=target></select><input id=domain placeholder="example.org" required><button value=block>مسدود کن</button> <button class=alt value=unblock>رفع محدودیت</button><p id=blocks></p></form></details>
<section id=cards></section></main>
<dialog id=share><img id=qr alt="QR"><textarea readonly id=url></textarea><button id=copy>کپی لینک</button> <button class=alt id=close>بستن</button></dialog>
<script nonce="NONCE">
const $=id=>document.getElementById(id);let token='',busy=false;
function el(tag,txt){let e=document.createElement(tag);e.textContent=txt;return e}
async function call(...args){
 if(busy)return;busy=true;document.body.className='busy';$('msg').textContent='در حال بررسی…';
 try{
 let r=await fetch('/api',{method:'POST',headers:{'Content-Type':'application/json','Authorization':'Bearer '+token},body:JSON.stringify(args)});
 if(!r.ok)throw Error(r.status===403?'رمز یا آدرس ورود درست نیست.':'عملیات انجام نشد. نام، دامنه و وضعیت سرویس را بررسی کن.');
 let d=await r.json();$('msg').textContent='';
 if(d.url){$('url').value=d.url;$('qr').hidden=!d.qr;$('qr').src=d.qr;$('share').showModal();return}
 $('login').hidden=true;$('panel').hidden=false;$('cards').replaceChildren();$('target').replaceChildren(new Option('همه','*'));
 $('blocks').textContent=Object.entries(d.blocks).map(([k,v])=>k+' → '+v.join(', ')).join(' | ');
 $('tot').textContent=d.users.length+' حساب';
 for(let u of d.users){
 let a=el('article',''),h=el('div','');h.className='row';h.append(el('b',u.name),el('span',u.active?'فعال':'غیرفعال'));a.append(h);
 $('target').add(new Option(u.name,u.name));
 a.append(el('p',(u.used/1e9).toFixed(3)+' از '+(u.limit?u.limit/1e9:'نامحدود')+' گیگابایت'));
 if(u.limit){let v=el('progress','');v.max=u.limit;v.value=u.used;a.append(v)}
 a.append(el('small',u.until?'انقضا '+new Date(1000*u.until).toLocaleDateString('fa-IR'):'بدون انقضا'));
 let buttons=el('div','');buttons.className='row';
 for(let [op,label] of [['link','لینک و QR'],[u.on?'off':'on',u.on?'قطع':'فعال‌سازی'],['rotate','تعویض لینک']]){
 let b=el('button',label);if(op!='link')b.className='alt';b.onclick=()=>{if(op=='link'||confirm(label+' برای '+u.name+'؟'+(op=='rotate'?' لینک قبلی باطل می‌شود.':'')))call(op,u.name)};buttons.append(b)}
 a.append(buttons);$('cards').append(a)}
 }catch(e){$('msg').textContent=e.message}finally{busy=false;document.body.className=''}}
$('login').onsubmit=e=>{e.preventDefault();token=$('p').value.trim();$('p').value='';call('status')};
$('add').onsubmit=e=>{e.preventDefault();if($('mode').value=='add'||confirm('مصرف صفر و حساب فعال شود؟'))call($('mode').value,$('user').value,$('gb').value,$('days').value)};
$('rule').onsubmit=e=>{e.preventDefault();call(e.submitter.value,$('target').value,$('domain').value.trim())};
$('refresh').onclick=()=>call('status');$('logout').onclick=()=>location.reload();
$('close').onclick=()=>$('share').close();$('share').onclose=()=>{$('url').value='';$('qr').removeAttribute('src')};
$('copy').onclick=async()=>{try{await navigator.clipboard.writeText($('url').value);$('share').close();$('msg').textContent='لینک کپی شد'}catch{$('url').select()}};
</script></html>"""
def execute(a):
    if not isinstance(a,list) or not all(type(v)==str and 0<len(v)<=253 for v in a):raise ValueError
    op=a[0]
    if len(a)!={'status':1,'add':4,'renew':4,'on':2,'off':2,'rotate':2,'link':2,'block':3,'unblock':3}.get(op):raise ValueError
    if len(a)>1 and not (re.fullmatch('[a-z][a-z0-9_-]{0,23}',a[1]) or (op in ('block','unblock') and a[1]=='*')):raise ValueError
    out=sp.check_output([cli]+a,stderr=sp.DEVNULL,text=True,timeout=140).strip()
    if op=='link':
        if not out.startswith('vless://'):raise ValueError
        qr=''
        try:qr='data:image/png;base64,'+base64.b64encode(sp.check_output(['qrencode','-t','PNG','-o','-'],input=out.encode(),timeout=5)).decode()
        except (OSError,sp.SubprocessError):pass
        return dict(url=out,qr=qr)
    d=json.loads((base/'state.json').read_text())
    users=[]
    for n,u in d['users'].items():
        active=u['on'] and (not u['until'] or u['until']>time.time()) and (not u['limit'] or u['used']<u['limit'])
        users.append(dict(name=n,active=active,**{k:u[k] for k in ('limit','used','until','on')}))
    return dict(users=users,blocks=d['blocks'])
class Handler(BaseHTTPRequestHandler):
    def log_message(self,*a):pass
    def send(self,status,data=b'',nonce=''):
        self.send_response(status)
        self.send_header('Content-Type',('text/html' if nonce else 'application/json')+'; charset=utf-8')
        self.send_header('Cache-Control','no-store')
        self.send_header('Content-Security-Policy',f"default-src 'none'; script-src 'nonce-{nonce}'; style-src 'unsafe-inline'; connect-src 'self'; img-src data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
        self.send_header('Content-Length',str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        if self.path!='/' or self.headers.get('Host')!=origin[7:]:return self.send(404)
        n=secrets.token_hex(16)
        self.send(200,page.replace('NONCE',n).encode(),n)
    def do_POST(self):
        if self.path!='/api' or self.headers.get('Host')!=origin[7:] or self.headers.get('Origin')!=origin or self.headers.get('Content-Type')!='application/json' or not secrets.compare_digest(self.headers.get('Authorization','').encode(),b'Bearer '+key.read_bytes().strip()):return self.send(403)
        try:
            size=int(self.headers['Content-Length'])
            if not 0<size<=2048:raise ValueError
            result=execute(json.loads(self.rfile.read(size)))
        except Exception:return self.send(400)
        self.send(200,json.dumps(result).encode())
def install():
    if not (base/'state.json').is_file() or hashlib.sha256(Path(cli).read_bytes()).hexdigest()!='b25ce02b7ec00dc79c51dfc9db83e9da5af2ed60aafc64dd3c69624f73fbdf93':sys.exit('Expected ZenVPN version missing')
    if app.exists() or unit.exists() or key.exists():sys.exit('Existing installation. Check systemctl status zenweb')
    with socket.socket() as s:s.bind(addr)
    key.write_text(secrets.token_urlsafe(24)+'\n')
    app.write_bytes(Path(__file__).read_bytes())
    app.chmod(0o700)
    unit.write_text("""[Unit]
Description=Local ZenVPN dashboard
After=network.target
[Service]
ExecStart=/usr/bin/python3 -I /usr/local/sbin/zenweb serve
Restart=on-failure
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectKernelTunables=true
ProtectKernelModules=true
RestrictAddressFamilies=AF_INET AF_UNIX AF_NETLINK
[Install]
WantedBy=multi-user.target
""")
    unit.chmod(0o644)
    try:
        sp.run(['systemctl','daemon-reload'],check=True)
        sp.run(['systemctl','enable','--now',unit.name],check=True)
        import http.client
        for _ in range(15):
            time.sleep(.3)
            try:
                c=http.client.HTTPConnection(*addr,timeout=2)
                c.request('GET','/')
                if c.getresponse().read()==b'':continue
                print(origin,'\nPassword file:',key)
                return
            except OSError:pass
        raise RuntimeError('No local listener')
    except BaseException:
        sp.run(['systemctl','disable','--now',unit.name])
        for p in (app,key,unit):p.unlink(missing_ok=True)
        sp.run(['systemctl','daemon-reload'])
        raise
if __name__=='__main__':
    os.umask(0o077)
    if os.geteuid():sys.exit('Run as root')
    if sys.argv[1:]==['install']:install()
    elif sys.argv[1:]==['serve']:ThreadingHTTPServer(addr,Handler).serve_forever()
