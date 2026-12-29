#!/usr/bin/python3
"""HTTPS proxy for the loopback ZenWeb service. No changes to existing vhosts."""
import os,sys,subprocess as sp,re,secrets,socket,time,shutil,tempfile,json,http.client
from pathlib import Path
conf=Path('/etc/nginx/conf.d/zenweb-2087.conf')
key=Path('/root/.zenvpn/web-key')
tag='# ZenWeb HTTPS v1'
def run(*a):
    return sp.check_output(a,text=True,timeout=35)
def check(test,msg):
    if not test:raise SystemExit(msg)
def render(host,cert,priv):
    return tag+"""
limit_req_zone $binary_remote_addr zone=zenweb_login:1m rate=2r/s;
server {
    listen 2087 ssl;
    server_name HOSTNAME;
    ssl_certificate CERTFILE;
    ssl_certificate_key KEYFILE;
    ssl_protocols TLSv1.2 TLSv1.3;
    server_tokens off;
    client_max_body_size 2k;
    client_body_timeout 10s;
    access_log off;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy no-referrer always;
    add_header X-Frame-Options DENY always;
    if ($http_host != "HOSTNAME:2087") { return 403; }
    proxy_set_header Host 127.0.0.1:18765;
    proxy_set_header Origin http://127.0.0.1:18765;
    proxy_set_header Cookie "";
    proxy_set_header Authorization $http_authorization;
    proxy_read_timeout 150s;
    proxy_cache off;
    location = / {
        if ($request_method != GET) { return 405; }
        limit_req zone=zenweb_login burst=10 nodelay;
        proxy_pass http://127.0.0.1:18765;
    }
    location = /api {
        if ($request_method != POST) { return 405; }
        if ($http_origin != "https://HOSTNAME:2087") { return 403; }
        limit_req zone=zenweb_login burst=10 nodelay;
        proxy_pass http://127.0.0.1:18765;
    }
    location / { return 404; }
}
""".replace('HOSTNAME',host).replace('CERTFILE',cert).replace('KEYFILE',priv)
def findcert(host,dump):
    for line in dump.splitlines():
        m=re.fullmatch(r'\s*ssl_certificate\s+(/[-a-zA-Z0-9._/]+);\s*(?:#.*)?',line)
        if not m:continue
        cert=m[1]
        priv=str(Path(cert).with_name('privkey.pem'))
        if not Path(priv).is_file() or not re.search(r'(?m)^\s*ssl_certificate_key\s+'+re.escape(priv)+r';',dump):continue
        try:
            run('openssl','verify','-purpose','sslserver','-verify_hostname',host,'-untrusted',cert,cert)
            if run('openssl','x509','-in',cert,'-pubkey','-noout')==run('openssl','pkey','-in',priv,'-passin','pass:','-pubout'):return cert,priv
        except sp.CalledProcessError:continue
    sys.exit('No verified matching certificate with privkey.pem. No proxy installed.')
def newkey():
    with tempfile.NamedTemporaryFile(dir=key.parent,delete=False) as f:
        f.write((secrets.token_urlsafe(32)+'\n').encode())
    os.replace(f.name,key)
def main():
    os.umask(0o077)
    check(os.geteuid()==0,'Run as root')
    if sys.argv[1:]==['remove']:
        check(conf.read_text().startswith(tag+'\n'),'Unknown file')
        conf.unlink()
        run('nginx','-t');run('systemctl','reload','nginx')
        print('Proxy removed. Review firewall rules for 2087.')
        return
    check(len(sys.argv)==2 and re.fullmatch('[a-z0-9-]+(?:[.][a-z0-9-]+)+',sys.argv[1]),'Supply domain')
    host=sys.argv[1]
    url='https://'+host+':2087'
    check(not conf.exists() and not conf.is_symlink(),'Existing configuration. Stopped.')
    check(not run('ss','-H','-ltn','sport = :2087').strip(),'Port 2087 already used')
    check(key.is_file() and not key.is_symlink(),'ZenWeb missing')
    run('systemctl','is-active','zenweb','nginx')
    check('ZEN / VPN' in run('curl','--noproxy','*','-fsS','http://127.0.0.1:18765/'),'Local panel failed')
    dump=run('nginx','-T')
    check(any(host in row.split()[1:] for row in re.findall(r'(?m)^\s*server_name\s+[^;]+',dump)),'Domain not in nginx')
    cert,priv=findcert(host,dump)
    newkey()
    print('Panel password replaced. Read /root/.zenvpn/web-key privately.')
    with conf.open('x') as f:f.write(render(host,cert,priv))
    try:
        run('nginx','-t')
        run('systemctl','reload','nginx')
        curl=['curl','--noproxy','*','--max-time','8','-fsS','--resolve',host+':2087:127.0.0.1']
        time.sleep(1)
        check('ZEN / VPN' in run(*curl,url+'/'),'HTTPS home check failed')
        args=curl+['-H','Origin: '+url,'-H','Content-Type: application/json','-H','@-','--data','["status"]',url+'/api']
        result=sp.check_output(args,input='Authorization: Bearer '+key.read_text().strip()+'\n',text=True,timeout=12)
        check('users' in json.loads(result),'Status check failed')
        for origin,token in [(url,'wrong'),('https://invalid.example',key.read_text().strip())]:
            code=sp.check_output(['curl','--noproxy','*','-sS','--resolve',host+':2087:127.0.0.1','-H','Origin: '+origin,'-H','Content-Type: application/json','-H','@-','--data','["status"]','-o','/dev/null','-w','%{http_code}',url+'/api'],input='Authorization: Bearer '+token+'\n',text=True,timeout=10)
            check(code=='403','Access check failed')
    except BaseException:
        conf.unlink(missing_ok=True)
        run('nginx','-t');run('systemctl','reload','nginx')
        raise
    print('Local HTTPS and login checks passed:',url)
    if shutil.which('ufw') and 'Status: active' in run('ufw','status'):
        print('UFW is active. Check inbound TCP 2087.')
if __name__=='__main__':main()
