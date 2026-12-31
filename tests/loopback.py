"""Optional integration test. Loopback only. No external request or system change."""
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import runpy
import subprocess
import threading
import time

ops=runpy.run_path(str(Path(__file__).with_name('test_ops.py')))['ops']

class Sink(BaseHTTPRequestHandler):
    def log_message(self,*args):
        pass
    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(200)
        self.end_headers()
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Length','50000000')
        self.end_headers()
        try:
            chunk=b'\0'*50000
            start=time.monotonic()
            for i in range(1000):
                time.sleep(max(0,start+i/60-time.monotonic()))
                self.wfile.write(chunk)
        except (BrokenPipeError,ConnectionResetError):
            pass

with HTTPServer(('127.0.0.1',0),Sink) as server:
    th=threading.Thread(target=server.serve_forever,daemon=True)
    th.start()
    start=time.monotonic()
    try:
        p=subprocess.run(['/usr/bin/curl','-q','--noproxy','*','-sS','-o','/dev/null',
            '--max-time','12','-w','%{http_code} %{size_download} %{time_total}\n',
            'http://127.0.0.1:%d/'%server.server_port],capture_output=True,text=True,timeout=16)
        duration=time.monotonic()-start
        up=subprocess.run(["/usr/bin/curl","-q","--noproxy","*","-sS","-o","/dev/null","--max-time","12","--limit-rate","500K","-w","%{http_code} %{size_upload} %{time_total}","--data-binary","@-","http://127.0.0.1:%d/"%server.server_port],input=bytes(2097152),capture_output=True,timeout=16)
        print("2 MiB POST 500K",ops.parse_transfer(up.returncode,up.stdout.decode(),True))
        n,seconds,truncated=ops.parse_transfer(p.returncode,p.stdout)
        speed=8*n/duration/1e6
        print('127.0.0.1 only | curl exit=%d | HTTP, bytes, curl seconds = %s | wall=%.3f s | %.3f Mbps | partial=%s'%
              (p.returncode,p.stdout.strip(),duration,speed,truncated))
        if not (p.returncode==28 and truncated and 22<=speed<=26):
            raise AssertionError('Expected a 22–26 Mbps partial sample')
    finally:
        server.shutdown()
        th.join(3)
