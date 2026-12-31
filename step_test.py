import tempfile,hashlib,json,os,shutil,signal,socket,subprocess,threading,time,urllib.request,sys
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
R=os.getcwd().replace(os.sep,'/'); NEW=os.environ['NEW']; WIN=os.name=='nt'; PY='python' if WIN else 'python3'; ASSET='nexcore-5.0.0-'+('windows-x64.exe' if WIN else 'linux-x64')
def sh(c,cwd):
    r=subprocess.run(c,shell=True,cwd=cwd,capture_output=True,text=True)
    if r.returncode: print('!!',c,r.stdout,r.stderr)
    return r
def port():
    s=socket.socket(); s.bind(('127.0.0.1',0)); p=s.getsockname()[1]; s.close(); return p
exe=open(os.environ['EXE'],'rb').read()
for good in (True,False):
    B=tempfile.mkdtemp().replace(os.sep,'/')
    sh('git clone -q %s origin'%R,B); sh('git checkout -q -B main 22332f0',B+'/origin'); sh('git clone -q origin laptop',B)
    sh('git reset -q --hard '+NEW,B+'/origin')
    class H(BaseHTTPRequestHandler):
        def do_GET(s):
            b=exe if s.path=='/dl' else json.dumps([{"assets":[{"name":ASSET,"digest":"sha256:"+(hashlib.sha256(exe).hexdigest() if good else "0"),"browser_download_url":"http://127.0.0.1:%d/dl"%srv.server_address[1]}]}]).encode()
            s.send_response(200); s.send_header('Content-Length',str(len(b))); s.end_headers(); s.wfile.write(b)
        def log_message(s,*a): pass
    srv=ThreadingHTTPServer(('127.0.0.1',0),H); threading.Thread(target=srv.serve_forever,daemon=True).start()
    L=B+'/laptop/bridge'; p,sp=port(),port()
    os.makedirs(L+'/data',exist_ok=True)
    json.dump({"token":"own","port":p,"terminal_enabled":True,"public_url":"https://x:8443"},open(L+'/config.json','w'))
    json.dump({"services":[{"id":"one","name":"One","port":sp,"start":{"command":PY+' -m http.server %d --bind 127.0.0.1'%sp}}]},open(L+'/services.json','w'))
    env=dict(os.environ,NEX_API='http://127.0.0.1:%d'%srv.server_address[1]); env.pop('HTTPS_PROXY',None)
    g=subprocess.Popen([PY,'nex_guard.py','--port',str(p)],cwd=L,env=env)
    tok='own'
    def call(m,path,b=None):
        r=urllib.request.Request('http://127.0.0.1:%d%s'%(p,path),method=m,data=None if b is None else json.dumps(b).encode(),headers={"Authorization":"Bearer "+tok})
        with urllib.request.urlopen(r,timeout=20) as x: return json.loads(x.read())
    def up(ver=None,s=60):
        e=time.time()+s
        while time.time()<e:
            try:
                v=call('GET','/ping')['version']
                if ver in (None,v): return v
            except OSError: pass
            time.sleep(.1)
    print('running',up())
    tok=call('POST','/v1/security/invite',{"name":"iPhone"})['token']      # a paired phone
    call('POST','/v1/services/one/start',{})
    call('POST','/v1/chats/sync',{"put":[{"id":"11111111-2222-3333-4444-55555555555A","updated":5,"chat":{"title":"kept"}}]})
    t=time.time(); call('POST','/v1/updates/run',{"ids":["bridge"]})
    if good: print('new version',up('5.0.0'),'after %.1f s'%(time.time()-t))
    else:
        time.sleep(20); print('still',up())
    for _ in range(80):
        j=call('GET','/v1/updates')['job']
        if not j['running']: break
        time.sleep(.5)
    print('job',j['ok'],j['message'],[(s['id'],s['state']) for s in j['steps']])
    st=call('GET','/v1/status'); print('phone still paired, guarded',st['guarded'],'terminal',st['terminal_enabled'],'url',st['public_url'])
    print('services',[(s['id'],s['running']) for s in call('GET','/v1/services')['services']],'chats',len(call('POST','/v1/chats/sync',{"have":{}})['newer']))
    print('timeline',[e['text'] for e in call('GET','/v1/timeline')['events']][:4]); print('head',sh('git log --oneline -1',B+'/laptop').stdout.strip(),'dirty:',sh('git status --porcelain',B+'/laptop').stdout.strip() or 'no')
    print(open(L+'/data/guard.log',errors='replace').read()); ver=up()
    print('OK' if ver==('5.0.0' if good else '4.8.1') and st['guarded'] else 'WRONG','version',ver); bad=globals().get('bad',0)+(ver!=('5.0.0' if good else '4.8.1'))
    call('POST','/v1/services/one/stop',{}); call('POST','/v1/services/bridge/stop',{}); time.sleep(2); srv.shutdown()

sys.exit(1 if bad else 0)
