import socketserver, threading, subprocess, json, urllib.parse, sys
requests = []
class Handler(socketserver.StreamRequestHandler):
 def handle(self):
  line=self.rfile.readline().decode().strip()
  if not line:return
  method,target,_=line.split(' ',2)
  headers=[]
  while True:
   h=self.rfile.readline().decode().strip()
   if not h:break
   headers.append(h)
  if method=='CONNECT':
   self.wfile.write(b'HTTP/1.1 200 Connection established\r\n\r\n');self.wfile.flush()
   line=self.rfile.readline().decode().strip()
   if not line:return
   method,path,_=line.split(' ',2)
   while self.rfile.readline().strip():pass
  else:path=urllib.parse.urlsplit(target).path
  requests.append(target)
  if path.endswith('.css'):body=b'body {background-image:url(http://images.test/pixel.png)}';typ='text/css'
  elif path.endswith('.js'):body=b"fetch('http://api.test/data').catch(()=>{});setTimeout(()=>{const img=new Image();img.src='http://late.test/late.png';document.body.append(img)},4000)";typ='application/javascript'
  elif path.endswith('.png'):body=b'not-a-real-image';typ='image/png'
  elif path.endswith('/data'):body=b'{}';typ='application/json'
  else:body=b'<html><head><link rel="stylesheet" href="http://cdn.test/app.css"><script src="http://scripts.test/app.js"></script></head><body><img src="http://images.test/pixel.png"><img loading="lazy" style="position:absolute;top:10000px" src="http://lazy.test/offscreen.png"><a href="http://links.test/other">unrelated page</a></body></html>';typ='text/html'
  assert not any(h.lower().startswith('cookie:') for h in headers), 'Unexpected browser cookie'
  self.wfile.write(('HTTP/1.1 200 OK\r\nContent-Type: '+typ+'\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: '+str(len(body))+'\r\nConnection: close\r\n\r\n').encode()+body)
class Server(socketserver.ThreadingTCPServer):allow_reuse_address=True;daemon_threads=True
with Server(('127.0.0.1',0),Handler) as server:
 threading.Thread(target=server.serve_forever,daemon=True).start()
 r=subprocess.run([sys.argv[1] if len(sys.argv)>1 else 'build/scanner-check','http://scanner.test/',str(server.server_address[1])],capture_output=True,text=True,timeout=25)
 print('exit',r.returncode);print(r.stdout);print(r.stderr[-1000:])
 assert r.returncode==0
 value=json.loads(r.stdout);assert {'cdn.test','scripts.test','images.test','api.test','late.test','lazy.test'} <= set(value['hosts']),value
 assert 'links.test' not in value['hosts'], value
 assert not any('lazy.test' in request for request in requests), requests
 print('PASS: CSS/JS/fetch, late and unloaded lazy images; unrelated links excluded; no browser cookies')
 server.shutdown()
