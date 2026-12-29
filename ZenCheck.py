#!/usr/bin/python3
"""Read-only checks for ZenVPN. Run on the VPN server as root."""
import json,os,subprocess as sp,socket,ssl,tempfile,time,sys,shutil
from pathlib import Path
from urllib.parse import urlsplit,parse_qs
X='/usr/local/bin/xray'
def report(*args):print(*args,flush=True)
def cmd(*args,timeout=9):
    try:
        p=sp.run(args,stdout=sp.PIPE,stderr=sp.DEVNULL,text=True,timeout=timeout)
        return p.stdout.strip() if not p.returncode else ''
    except (OSError,sp.SubprocessError):return ''
def web(url,port=None):
    a=['curl','-q','--silent','--max-time','7','--output','/dev/null','--write-out','%{http_code}']
    if port:a+=['--noproxy','','--proxy','socks5h://127.0.0.1:'+str(port)]
    else:a+=['--noproxy','*','-4']
    return cmd(*a,url) or 'FAIL'
def totals():
    try:
        j=json.loads(cmd(X,'api','statsquery','--server=127.0.0.1:19843',timeout=3))
        return sum(int(x.get('value',0)) for x in j.get('stat',[]) if x['name'].startswith('user>>>') and '>>>traffic>>>' in x['name'])
    except Exception:return None
def local(uid,q):
    with socket.socket() as s:
        s.bind(('127.0.0.1',0))
        port=s.getsockname()[1]
    reality=dict(serverName=q['sni'][0],fingerprint=q['fp'][0],password=q['pbk'][0],shortId=q['sid'][0])
    user=dict(id=uid,flow=q['flow'][0],encryption='none')
    out=dict(protocol='vless',settings={'vnext':[dict(address='127.0.0.1',port=8443,users=[user])]},streamSettings=dict(network='tcp',security='reality',realitySettings=reality))
    cfg=dict(log={'loglevel':'none'},inbounds=[dict(listen='127.0.0.1',port=port,protocol='socks',settings={'auth':'noauth','udp':False})],outbounds=[out])
    with tempfile.TemporaryDirectory() as td:
        path=Path(td)/'test.json'
        path.write_text(json.dumps(cfg))
        with sp.Popen([X,'run','-config',str(path)],stdout=sp.DEVNULL,stderr=sp.DEVNULL) as p:
            try:
                time.sleep(1)
                if p.poll() is not None:
                    report('Test client: START-FAILED')
                    return
                for url in urls:report('VPN',urlsplit(url).hostname,web(url,port))
            finally:
                if p.poll() is None:p.terminate()
                try:p.wait(3)
                except sp.TimeoutExpired:p.kill()
urls=['https://example.com/','https://www.gstatic.com/generate_204']
def main():
    os.umask(0o077)
    d=json.loads(Path('/root/.zenvpn/state.json').read_text())
    c=json.loads(Path('/usr/local/etc/xray/config.json').read_text())
    ids={x['id'] for x in c['inbounds'][0]['settings']['clients']}
    enabled=[u['id'] for u in d['users'].values() if u['id'] in ids]
    u=urlsplit('vless://test@'+d['suffix'])
    q=parse_qs(u.query)
    listen=cmd('ss','-H','-ltnp','sport = :8443')
    report('Xray:',cmd('systemctl','is-active','xray') or 'OFF','8443:', 'LISTEN' if 'xray' in listen else 'CHECK')
    report('Active profiles:',len(enabled),'of',len(d['users']),'block lists:',len(d['blocks']))
    report('Link IP on eth0:',u.hostname+'/' in cmd('ip','-4','-o','addr','show','dev','eth0'))
    ufw=cmd('ufw','status')
    report('UFW:',('8443 allow rule' if any('8443' in s and 'ALLOW' in s for s in ufw.splitlines()) else 'check rules') if 'Status: active' in ufw else 'inactive/unknown')
    for url in urls:report('Direct',urlsplit(url).hostname,web(url))
    try:
        host=q['sni'][0]
        ctx=ssl.create_default_context()
        ctx.set_alpn_protocols(['h2','http/1.1'])
        with socket.create_connection((host,443),timeout=5) as raw,ctx.wrap_socket(raw,server_hostname=host) as sock:
            report('Target:',sock.version(),sock.selected_alpn_protocol())
    except Exception as e:report('Target: FAIL',type(e).__name__)
    if enabled and 'xray' in listen:local(enabled[0],q)
    report('PHONE TEST: reconnect now and open https://example.com within 25 seconds')
    before=totals()
    seen=False
    end=time.monotonic()+25
    while time.monotonic()<end:
        rows=cmd('ss','-H','-nt','state','established','sport = :8443')
        seen=seen or any('127.0.0.1:' not in row and '[::1]:' not in row for row in rows.splitlines())
        time.sleep(.45)
    after=totals()
    report('External TCP seen:',seen,'Any VPN traffic:',after>before if None not in (before,after) else 'unknown')
if __name__=='__main__':
    try:main()
    except Exception as e:report('Check stopped:',type(e).__name__);sys.exit(1)
