"""Local non-root smoke checks for an isolated host. No system configuration contents printed."""
from pathlib import Path
import ast
import hashlib
import os
import re
import runpy
import subprocess
import sys
import time

if os.geteuid()==0:
    raise SystemExit(3)
test=runpy.run_path(str(Path(__file__).with_name('test_ops.py')))
source=test['blob'].decode()
print('script SHA256',hashlib.sha256(test['blob']).hexdigest())
for pattern in (r'raw\.githubusercontent\.com/.*/main/',r'curl.*\|\s*(ba)?sh\b',r'bash\s*<\(curl',r'ipify|icanhazip|ifconfig\.me|itdog\.cn'):
    if re.search(pattern,source):
        raise AssertionError('source scan failed')
for version in range(9,min(sys.version_info.minor,13)+1):
    ast.parse(test['code'].decode(),feature_version=(3,version))
print('PASS selected static patterns and Python grammar (not runtime compatibility)')
base=Path('/etc')
paths=[base/'resolv.conf',base/'sysctl.conf',base/'sysctl.d/99-sysctl.conf',base/'sysctl.d/99-vps-node-ops.conf',
       base/'V2bX/hy2config.yaml',base/'V2bX/config.json',Path('/proc/sys/net/ipv4/ip_forward'),
       Path('/proc/sys/net/ipv4/tcp_congestion_control'),Path('/proc/sys/net/core/rmem_max'),Path('/proc/sys/net/core/wmem_max'),
       test['ops'].STATE,test['ops'].BIN]
def signature(p):
    try:
        st=p.lstat()
        digest=hashlib.sha256(p.read_bytes()).digest() if p.is_file() and st.st_size<=4194304 else None
        return (st.st_mode,st.st_ino,st.st_mtime_ns,os.readlink(p) if p.is_symlink() else None,digest)
    except OSError as err:
        return err.errno
def module_names():
    try:
        return {x.split()[0] for x in Path('/proc/modules').read_text().splitlines()}
    except OSError:
        return None
before=[signature(x) for x in paths]
loaded=module_names()
for args in ([],['bogus'],['fix'],['guard-off'],['check']):
    start=time.monotonic()
    proc=subprocess.run(['/bin/bash',test['script'],*args],input=b'\n',capture_output=True,timeout=50 if args==['check'] else 2)
    elapsed=time.monotonic()-start
    print('CLI',args,'exit',proc.returncode,'elapsed %.3fs'%elapsed)
    if args==['check']:
        if proc.returncode not in (0,5):
            raise AssertionError('check failed')
    elif proc.returncode!=2 or elapsed>=1:
        raise AssertionError('invalid CLI or timeout')
if before!=[signature(x) for x in paths]:
    raise AssertionError('selected paths changed')
print('PASS selected path comparison | accessible',sum(isinstance(v,tuple) for v in before),'of',len(paths))
current=module_names()
if loaded is None or current is None:
    print('SKIP module comparison unavailable')
elif current-loaded:
    raise AssertionError('new modules observed')
else:
    print('PASS no additional modules observed')
