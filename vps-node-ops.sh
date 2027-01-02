#!/usr/bin/env bash
# VPS Node Ops v7 local review build · 7.0-rc8
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [[ ! -x /usr/bin/python3 ]]; then
    echo '需要 /usr/bin/python3 (3.9+)' >&2
    exit 4
fi
exec /usr/bin/python3 -I -S -B -X utf8 -c '
import sys
with open(sys.argv[1], "rb") as fp:
    src=fp.read(1048577)
marker=b"<<"+bytes([39])+b"OPS_PY"+bytes([39,10])
if len(src)>1048576 or src.count(marker)!=1 or src.splitlines().count(b"OPS_PY")!=1 or not src.endswith(b"\nOPS_PY\n"):
    sys.exit("請使用完整的本機候選檔案")
exec(compile(src.split(marker,1)[1].rsplit(b"\nOPS_PY\n",1)[0],"ops","exec"))
' "$0" "$@"
exit 1
: <<'OPS_PY'
"""VPS Node Ops 7.0-rc8. Standard library only. No downloads of executable code."""
import contextlib, io, signal, errno, unicodedata
import collections
import concurrent.futures
import datetime, gzip, zlib
import fcntl
import getpass
import hashlib
import ipaddress
import json
import math
import os
from pathlib import Path
import pwd
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time

VERSION = '7.0-rc8'
SOURCE = Path(sys.argv[1]).absolute() if len(sys.argv) > 1 else None
PATH = '/usr/sbin:/usr/bin:/sbin:/bin'
try:
    HOME=Path(pwd.getpwuid(os.geteuid()).pw_dir).resolve(strict=True)
except (OSError,KeyError,RuntimeError):
    HOME=None
STATE=HOME/'.local/state/vps-node-ops' if HOME else None
BIN=HOME/'.local/bin/ops' if HOME else None
NA = '未能確認'
ZONE=datetime.timezone(datetime.timedelta(hours=8))
PALETTE={
 'bg':('fffbee',230,47),'text':('242420',232,30),'soft':('625f56',239,30),
 'key':('bd413b',160,31),'data':('006c95',24,34),'ok':('117352',22,32),
 'warn':('865600',94,33),'bad':('b82d24',124,31),'rule':('398681',30,36),
 'sky':('3e8dea',33,34),'leaf':('55b883',71,32),'sun':('f4a022',208,33),
 'rose':('ea6458',203,31),'sea':('26aeb6',37,36)}
LIGHT=PALETTE
DARK=dict(LIGHT,**{
 'bg':('17191b',234,40),'text':('f6f2e9',255,97),'soft':('b7bcbf',250,37),
 'key':('ffb347',215,93),'data':('86ccf9',117,96),'ok':('8adeae',115,92),
 'warn':('ffd071',222,93),'bad':('ff9082',210,91),'rule':('839398',245,37),
 'sky':('65aaff',75,94),'leaf':('79cd95',114,92),'sun':('ffb347',215,93),
 'rose':('ff8070',210,91),'sea':('52cacf',80,96)})
THEMES=('auto','light','dark')
THEME=os.getenv('OPS_THEME','auto').lower()
if THEME not in THEMES:
    THEME='auto'

def light_hours(spec):
    if re.fullmatch(r'(?:[01]\d|2[0-3]):[0-5]\d-(?:[01]\d|2[0-3]):[0-5]\d',spec):
        a,b=[int(x[:2])*60+int(x[3:]) for x in spec.split('-')]
        if a!=b:
            return a,b
    return 420,1140

def palette_at(now,theme,hours):
    a,b=hours
    t=now.astimezone(ZONE)
    minute=t.hour*60+t.minute
    day=(minute-a)%1440 < (b-a)%1440
    return LIGHT if theme=='light' or (theme=='auto' and day) else DARK

def refresh_theme():
    global PALETTE
    PALETTE=palette_at(datetime.datetime.now(ZONE),THEME,light_hours(os.getenv('OPS_LIGHT','')))

refresh_theme()

def mode(stream):
    if not stream.isatty() or 'NO_COLOR' in os.environ or os.getenv('TERM')=='dumb':
        return 'none'
    override=os.getenv('OPS_COLOR')
    if override in ('true','256','16','none'):
        return override
    if os.getenv('COLORTERM') in ('truecolor','24bit'):
        return 'true'
    return '256' if '256' in os.getenv('TERM','') else '16'

def style(text,role='text',m=None):
    m=m or mode(sys.stdout)
    if m=='none':
        return text
    def code(r,bg):
        h,n,ansi=PALETTE[r]
        if m=='16':
            return str(ansi if not bg else PALETTE["bg"][2])
        stem='48;' if bg else '38;'
        return stem+('5;'+str(n) if m=='256' else '2;'+';'.join(map(str,bytes.fromhex(h))))
    attr=code('bg',True)+';'+code(role,False)
    if role=='key':
        attr+=';7'
    if role not in ('soft','rule'):
        attr+=';1'
    return '\033['+attr+'m'+text+'\033[0m'

def width(s):
    return sum(0 if unicodedata.combining(c) else 2 if unicodedata.east_asian_width(c) in 'WF' else 1 for c in s)

def wrap(s,n):
    curr=''
    used=0
    for c in s:
        size=width(c)
        if used+size>n:
            yield curr
            curr=''
            used=0
        curr+=c
        used+=size
    yield curr

def dimensions():
    w,h=shutil.get_terminal_size()
    return max(10,min(w-1,100)),max(7,h)

def row(parts,w,stream=None):
    stream=stream or sys.stdout
    m=mode(stream)
    cells=sum(width(v) for v,r in parts)
    if cells>w:
        for x in wrap(''.join(v for v,r in parts),w):
            row([(x,parts[-1][1])],w,stream)
        return
    content=''.join(style(v,r,m) for v,r in parts)
    if m!='none':
        content+=style(' '*(w-cells),'text',m)
    print(content,file=stream,flush=True)

def classify(s):
    if any(k in s for k in ('失敗','拒絕','中止','損壞','權限不足','格式錯誤','過期','有錯誤','failed','中斷')):
        return 'bad'
    if any(k in s for k in ('未知','未能','未確認','未取得','不足','缺少','部分','略過','未找到','未解析','限速規則','舊版黑盒','確認後','未運行','無法','未見','未啟用','第三方','取消','未有','已停用')):
        return 'warn'
    if s.endswith('  active') or s.startswith(('已儲存','檔案比對完成','交易記錄與')):
        return 'ok'
    return 'text'

def blocks(s,w,role=None):
    s=s.strip()
    if not s or s.startswith('─'):
        return []
    if s.startswith('nft ') and ' @rg_' in s and width(s)>w-4:
        prefix,groups=s.split(' @',1)
        rows=blocks(prefix,w,role)
        for group in ('@'+groups).split(','):
            rows.extend(blocks(group,w,'data'))
        return rows
    role=role or classify(s)
    icon={'warn':'!','ok':'✓','bad':'×','data':'◆','text':'│','soft':'·'}[role]
    result=[]
    for j,line in enumerate(wrap(s,w-4)):
        parts=[(' '+(icon if not j else '│')+' ',role if role!='text' and not j else 'rule')]
        if role=='text' and '  ' in line:
            a,b=line.split('  ',1)
            parts.extend([(a+'  ','soft'),(b,'data')])
        else:
            parts.append((line,role))
        result.append(parts)
    return result

def emit(*args,file=None,**kwargs):
    stream=file or sys.stdout
    if mode(stream)=='none':
        print(*args,file=stream,**kwargs)
        return
    w,_=dimensions()
    for line in ' '.join(map(str,args)).splitlines():
        for parts in blocks(line,w):
            row(parts,w,stream)

def header(s):
    if mode(sys.stdout)=='none':
        print('\n'+s+'\n'+'─'*min(38,dimensions()[0]))
    else:
        for parts in blocks(s,dimensions()[0],'data'):
            row(parts,dimensions()[0])

def prompt(s):
    return input(style(' › ','data')+style(s+'  ','text'))

def safe(s):
    return re.sub(r'[^a-zA-Z0-9_.:+%/-]', '?', str(s))[:48]

def fetch(path,maximum=4194304,private=False):
    flags=os.O_RDONLY|os.O_NONBLOCK|os.O_CLOEXEC
    if private:
        flags|=os.O_NOFOLLOW
    fd=os.open(path,flags)
    try:
        m=os.fstat(fd)
        if not stat.S_ISREG(m.st_mode) or (private and (m.st_uid!=os.geteuid() or m.st_mode&0o022 or m.st_nlink!=1)):
            raise ValueError('檔案類型或權限不符')
        data=bytearray()
        while len(data)<=maximum:
            part=os.read(fd,min(65536,maximum+1-len(data)))
            if not part:
                return bytes(data)
            data.extend(part)
        raise ValueError('檔案超出上限')
    finally:
        os.close(fd)

def read(p,maximum=4194304,reason=None):
    try:
        return fetch(p,maximum).decode('utf-8','replace')
    except (ValueError,OSError) as e:
        if reason is not None:
            reason.append('未找到檔案' if isinstance(e,FileNotFoundError) else '權限不足' if isinstance(e,PermissionError) else str(e) if isinstance(e,ValueError) else '讀取失敗')
        return None

def command(*args, seconds=5):
    exe = shutil.which(args[0], path=PATH)
    if not exe:
        return 127, '', '缺少工具'
    try:
        p = subprocess.run([exe, *args[1:]], stdin=subprocess.DEVNULL, capture_output=True,
                           timeout=seconds, env={'PATH': PATH, 'LC_ALL':'C'}, text=True, errors='replace')
    except subprocess.TimeoutExpired:
        return 124, '', '逾時'
    except OSError:
        return 126, '', '無法執行'
    e = p.stderr.lower()
    why = '權限不足' if 'permission denied' in e or 'not permitted' in e else (
        '未找到' if 'no such file' in e else '失敗 (%d)' % p.returncode)
    return p.returncode, p.stdout, why if p.returncode else ''

def netstat(snmp, snmp6):
    out, keys = {}, {}
    for line in (snmp or '').splitlines():
        row = line.split()
        if len(row)<2 or row[0] not in ('Tcp:', 'Udp:'):
            continue
        proto = row[0][:-1]
        if row[1][0].isalpha():
            keys[proto] = row[1:]
        elif len(keys.get(proto, [])) == len(row)-1:
            for k,v in zip(keys[proto],row[1:]):
                if v.isdigit():
                    out[proto+k] = int(v)
    for line in (snmp6 or '').splitlines():
        a = line.split()
        if len(a)==2 and a[0].startswith('Udp6') and a[1].isdigit():
            out[a[0]] = int(a[1])
    return out

def sample():
    d = netstat(read('/proc/net/snmp'), read('/proc/net/snmp6'))
    cpu = (read('/proc/stat') or '').split('\n')[0].split()
    if len(cpu)>=9 and cpu[0]=='cpu' and all(v.isdigit() for v in cpu[1:9]):
        d.update(zip(('user','nice','system','idle','iowait','irq','softirq','steal'),map(int,cpu[1:9])))
    vm = dict(re.findall(r'^(\w+) (\d+)$',read('/proc/vmstat') or '',re.M))
    if 'oom_kill' in vm:
        d['oom'] = int(vm['oom_kill'])
    mem = dict(re.findall(r'^(\w+):\s+(\d+)',read('/proc/meminfo') or '',re.M))
    for k in ['MemAvailable','MemTotal']:
        if k in mem:
            d[k] = int(mem[k])//1024
    return d

def diff(a,b):
    def delta(k):
        if k in a and k in b and b[k]>=a[k]:
            return b[k]-a[k]
    out, retry = delta('TcpOutSegs'),delta('TcpRetransSegs')
    r = {'sent':out,'retry':retry,'pct':round(100*retry/out,2) if out and retry is not None else None,
         'oom':delta('oom'),'free':b.get('MemAvailable')}
    for p in ('Udp','Udp6'):
        for key in ('RcvbufErrors','SndbufErrors','MemErrors'):
            r[p+key]=delta(p+key)
    ticks = [delta(k) for k in ('user','nice','system','idle','iowait','irq','softirq','steal')]
    if None not in ticks and sum(ticks)>0:
        total = sum(ticks)
        for key,val in [('busy',sum(ticks[:3]+ticks[5:7])),('wait',ticks[4]),('steal',ticks[7])]:
            r[key] = round(val*100/total,1)
    return r

def fmt(d,k,suffix=''):
    return str(d[k])+suffix if d.get(k) is not None else '—'

def stats(d):
    sent=d.get('sent')
    pct_str=fmt(d,'pct','%') if (sent or 0)>=200 else '樣本不足'
    emit('TCP 重傳 / 發送  %s / %s   %s' % (fmt(d,'retry'),fmt(d,'sent'),pct_str))
    if (sent or 0)<200:
        emit('  樣本不足，暫不判斷線路質素。')
    for p,name in [('Udp','IPv4'),('Udp6','IPv6')]:
        mem_err=d.get(p+'MemErrors')
        extra=('  記憶體 '+str(mem_err)) if mem_err is not None else ''
        emit('UDP %s 緩衝錯誤  收 %s  發 %s%s' % (name,fmt(d,p+'RcvbufErrors'),fmt(d,p+'SndbufErrors'),extra))
    emit('CPU 運算 %s   I/O 等待 %s   被佔用 %s' % tuple(fmt(d,k,'%') for k in ('busy','wait','steal')))
    emit('可用記憶體 %s   OOM 終止 %s' % (fmt(d,'free',' MiB'),fmt(d,'oom')))

def proc(key):
    return safe((read('/proc/sys/'+key.replace('.','/')) or '').strip()) or NA

def cgroup_mem_limit():
    for path in ('/sys/fs/cgroup/memory.max','/sys/fs/cgroup/memory/memory.limit_in_bytes'):
        raw=(read(path,64) or '').strip()
        if raw.isdigit():
            val=int(raw)
            if 0<val<(1<<50):
                return val//(1024*1024)
    return None

def container_env():
    if Path('/.dockerenv').exists() or Path('/run/.containerenv').exists():
        return True
    env=read('/proc/1/environ',65536) or ''
    if 'container=' in env.replace('\x00','\n'):
        return True
    cg=read('/proc/1/cgroup',65536) or ''
    return bool(re.search(r'(?:docker|kubepods|lxc|containerd|libpod)',cg))

def bbr_status(cc):
    if cc is None:
        return NA
    if 'bbr' in cc.split():
        return '已載入（可選）'
    base=Path('/lib/modules',os.uname().release)
    for name in ('modules.dep','modules.builtin'):
        txt=read(base/name,4194304)
        if txt is not None and re.search(r'(?:^|/)tcp_bbr\.ko(?:\.\w+)?(?::|\s|$)',txt,re.M):
            return '模組可用（未載入）'
    return '未列出（模組目錄不可讀）' if not base.is_dir() else '核心未提供'

def system():
    header('系統 · 唯讀')
    mem_total=sample().get('MemTotal')
    cg_limit=cgroup_mem_limit()
    if mem_total is not None and cg_limit is not None and cg_limit<mem_total:
        mem_str='%d MiB（cgroup 上限 %d MiB）' % (mem_total,cg_limit)
    else:
        mem_str=(str(mem_total)+' MiB') if mem_total is not None else '—'
    emit('核心 %s   CPU %s   記憶體 %s' % (safe(os.uname().release),os.cpu_count() or '—',mem_str))
    if container_env():
        emit('環境  容器（/proc/stat 與記憶體可能反映宿主機）')
    emit('TCP 預設 %s   預設隊列 %s' % (proc('net.ipv4.tcp_congestion_control'),proc('net.core.default_qdisc')))
    cc = read('/proc/sys/net/ipv4/tcp_available_congestion_control')
    emit('BBR 狀態  '+bbr_status(cc))
    missing=proc('net.ipv4.ip_forward')==NA
    emit('IPv4 轉發  '+proc('net.ipv4.ip_forward'))
    for key in ['rmem_max','wmem_max']:
        missing=missing or proc('net.core.'+key)==NA
        emit('核心緩衝上限 %s  %s bytes' % (key,proc('net.core.'+key)))
    for key in ['tcp_rmem','tcp_wmem']:
        values = (read('/proc/sys/net/ipv4/'+key) or '').split()
        missing=missing or len(values)!=3 or not all(x.isdigit() for x in values)
        emit('%s 上限  %s bytes' % (key,values[-1] if len(values)==3 and values[-1].isdigit() else NA))
    partial = missing or cc is None or proc('net.ipv4.tcp_congestion_control')==NA or proc('net.core.default_qdisc')==NA
    for name in ['V2bX.service','vps-ops-guard.timer','vps-ops-guard.service','relay-stack.service','realm.service','gost.service']:
        rc,s,_ = command('systemctl','is-active',name,seconds=2)
        state = s.strip()
        if rc not in (0,3,4) or state not in ('active','inactive','failed','activating','deactivating','reloading'):
            partial=True
        emit(name+'  '+(state if state in ('active','inactive','failed','activating','deactivating','reloading') else NA))
        if name=='vps-ops-guard.timer' and state=='active':
            emit('  舊版黑盒仍可修改系統參數。v7 不會接管。')
    for name in ['/etc/resolv.conf','/etc/sysctl.d/99-sysctl.conf','/etc/sysctl.d/99-vps-node-ops.conf']:
        p=Path(name)
        try:
            p.stat()
            state='符號連結' if p.is_symlink() else '存在'
        except OSError:
            state='連結目標不可讀' if p.is_symlink() else '未找到或無法讀取'
        emit(name+'  '+state)
    try:
        count=sum(1 for _ in Path('/etc/sysctl.d/vps-node-ops-backup').iterdir())
        emit('舊版歸檔 %d 項，未改動。' % count)
    except OSError:
        pass
    return 5 if partial else 0

def nodes(value):
    yield value
    if isinstance(value,dict):
        for k,v in value.items():
            if k!='comment':
                yield from nodes(v)
    elif isinstance(value,list):
        for v in value:
            yield from nodes(v)

def rule_handle(rule):
    h=rule.get('handle')
    return h if type(h)==int and h>=0 else None

def rule_groups(expr):
    return {m[1] for part in nodes(expr) if isinstance(part,str)
            for m in [re.fullmatch(r'@rg_([a-zA-Z0-9_-]{1,32})',part)] if m}

def nft_summary(data,address=None,details=None,issues=None):
    rows=json.loads(data)['nftables']
    if not isinstance(rows,list):
        raise ValueError()
    rules=0
    groups=collections.defaultdict(set)
    matches=set()
    target=ipaddress.ip_address(address) if address else None
    refs=set()
    drops=[]
    for entry in rows:
        if 'rule' in entry:
            rules+=1
            expr=entry['rule']['expr']
            if not isinstance(expr,list):
                raise ValueError()
            count=None
            if len(expr)>=2 and 'drop' in expr[-1]:
                counter=expr[-2].get('counter')
                if isinstance(counter,dict) and type(counter.get('packets'))==int and counter['packets']>=0:
                    count=counter['packets']
                    drops.append(count)
            labels=rule_groups(expr)
            handle=rule_handle(entry['rule'])
            prior=len(details) if details is not None else 0
            refs.update(labels)
            for part in nodes(expr):
                if not isinstance(part,dict) or 'limit' not in part or details is None:
                    continue
                obj=part['limit']
                desc=NA
                if isinstance(obj,dict):
                    unit=obj.get('rate_unit')
                    per=obj.get('per')
                    rate=obj.get('rate')
                    if (type(rate)==int and rate>0 and unit in ('bytes','kbytes','mbytes','packets')
                            and per in ('second','minute','hour','day','week')):
                        desc='%d %s/%s'%(rate,unit,per)
                        if unit=='bytes' and per=='second':
                            desc+=' (%.3f Mbps)'%(rate*8/1e6)
                        if unit in ('kbytes','mbytes') and per=='second':
                            power=1 if unit=='kbytes' else 2
                            desc+=' (1024 基數 %.3f Mbps)'%(rate*1024**power*8/1e6)
                        if 'inv' in obj:
                            desc+=' over' if obj['inv'] is True else (' under' if obj['inv'] is False else ' 方向未知')
                        if type(obj.get('burst'))==int:
                            bu=obj.get('burst_unit',unit)
                            desc+=' burst %d %s'%(obj['burst'],bu if bu in ('bytes','kbytes','mbytes','packets') else NA)
                details.append((handle,sorted(labels),desc,count))
            if details is not None and len(details)==prior and expr and 'drop' in expr[-1]:
                details.append((handle,sorted(labels),'—',count))
        for key in ('set','element'):
            row=entry.get(key,{})
            match=re.fullmatch(r'rg_([a-zA-Z0-9_-]{1,32})',str(row.get('name','')))
            if not match:
                continue
            group=groups[match[1]]
            for item in row.get('elem',[]):
                try:
                    if isinstance(item,dict) and 'elem' in item:
                        item=item['elem']
                    if isinstance(item,dict) and 'val' in item:
                        item=item['val']
                    if isinstance(item,dict) and 'range' in item:
                        lo,hi=map(ipaddress.ip_address,item['range'])
                        if lo>hi:
                            raise ValueError()
                    else:
                        if isinstance(item,dict):
                            p=item['prefix']
                            item=str(p['addr'])+'/'+str(p['len'])
                        if not isinstance(item,str):
                            raise ValueError()
                        net=ipaddress.ip_network(item,strict=False)
                        lo,hi=net.network_address,net.broadcast_address
                    group.add((lo,hi))
                    if target and target.version==lo.version and lo<=target<=hi:
                        matches.add(match[1])
                except (ValueError,TypeError,KeyError):
                    if issues is not None:
                        issues.append(1)
    tiers={t:len(g) for t,g in groups.items()}
    return rules,tiers,matches,refs,drops

def loaded(name):
    if Path('/sys/module',name).is_dir():
        return True
    return any(line.startswith(name+' ') for line in (read('/proc/modules') or '').splitlines())

def nft_query(family,name):
    if not loaded('nf_tables') and 'CONFIG_NF_TABLES=y' not in (read('/boot/config-'+os.uname().release) or '').splitlines():
        try:
            compressed=fetch('/proc/config.gz',2**20)
            with gzip.GzipFile(fileobj=io.BytesIO(compressed)) as f:
                config=f.read(4194305)
            if len(config)>4194304:
                raise ValueError()
        except (OSError,EOFError,ValueError,zlib.error) as e:
            cause='不存在' if isinstance(e,FileNotFoundError) else '權限不足' if isinstance(e,PermissionError) else '讀取失敗、超限或壓縮格式錯誤'
            return 4,'','未確認 nf_tables 已載入，/boot 未證實內建，/proc/config.gz '+cause
        if b'CONFIG_NF_TABLES=y' not in config.splitlines():
            return 4,'','未確認 nf_tables 已載入，核心設定未顯示內建，略過'
    return command('nft','-j','-a','-n','list','table',family,name)

def legacy_report():
    tables=(read('/proc/net/ip_tables_names') or '').split()
    if 'filter' not in tables:
        emit('iptables legacy  未確認現有 filter 表，略過')
        return True
    rc,s,why=command('iptables-legacy-save','-t','filter')
    if rc:
        emit('iptables legacy  '+why)
        return True
    groups=sorted(set(re.findall(r'^:MV_RG_([0-9]{1,4}) ',s,re.M)))
    jumps=set(re.findall(r' -[jg] MV_RG_([0-9]{1,4})(?: |$)',s,re.M))
    emit('iptables legacy 後備組別  '+(', '.join(g+(' 有跳轉' if g in jumps else ' 未見跳轉') for g in groups) or '未見已知組別'))
    mod_limits=len(re.findall(r'(?:^|\s)-m\s+(?:hashlimit|limit)\b',s))
    if mod_limits:
        emit('iptables legacy 限速模組  偵測到 %d 條 (limit/hashlimit)' % mod_limits)
    return False

def rate_value(v,flag=False):
    if flag:
        return str(v).lower() if type(v)==bool else NA
    if type(v) in (int,float) and 0<=v<=1e12:
        return str(v)
    if isinstance(v,str) and re.fullmatch(r'[0-9]{1,12}(?:\.[0-9]{1,6})?(?: ?[kmg]?(?:bps|bit|b/s))?',v,re.I):
        return v
    return NA

def rates_from_json(obj,bandwidth=False):
    result=[]
    if isinstance(obj,dict):
        flags=('enabledynamicspeedlimit','ignoreclientbandwidth')
        for k,v in obj.items():
            key=k.lower()
            if key=='dynamicspeedlimitconfig' and isinstance(v,dict):
                for field,value in v.items():
                    if field.lower() in ('limit','traffic','time','periodic'):
                        result.append(('dynamic.'+field.lower(),rate_value(value,type(value)==bool)))
            if key in ('speedlimit','speed_limit','up_mbps','down_mbps')+flags:
                result.append((key,rate_value(v,key in flags)))
            if bandwidth and key in ('up','down'):
                result.append(('bandwidth.'+key,rate_value(v)))
            if isinstance(v,(dict,list)):
                result.extend(rates_from_json(v,key=='bandwidth'))
    elif isinstance(obj,list):
        for item in obj:
            result.extend(rates_from_json(item,bandwidth))
    return result

def hy_fields(text):
    # Recognise only plain, top-level scalars, never expand arbitrary YAML.
    result=[]
    inside=False
    indent=None
    for raw in (text or '').splitlines():
        line=raw.partition('#')[0].rstrip()
        if not line:
            continue
        flow=re.fullmatch(r'bandwidth:\s*\{([^{}]+)\}',line)
        if flow:
            inside=False
            for entry in flow[1].split(','):
                k,_,v=entry.partition(':')
                if k.strip() in ('up','down'):
                    result.append(('bandwidth.'+k.strip(),rate_value(v.strip().strip(chr(34)+chr(39)))))
            continue
        if not line.startswith((' ','\t')):
            inside=line=='bandwidth:'
            indent=None
            flag=re.fullmatch(r'ignoreClientBandwidth: +(true|false)',line,re.I)
            if flag:
                result.append(('ignoreClientBandwidth',flag[1].lower()))
        elif inside:
            level=len(line)-len(line.lstrip(' '))
            if indent is None:
                indent=level
            m=re.fullmatch(r' +(up|down): +(.+)',line)
            if m and level==indent:
                result.append(('bandwidth.'+m[1],rate_value(m[2].strip('"\''))))
    return result

def v2():
    partial=False
    for title,path in [('V2bX','/etc/V2bX/config.json'),('HY2','/etc/V2bX/hy2config.yaml')]:
        why=[]
        raw=read(path,4194304,why)
        if raw is None:
            emit(title+'  '+(why[0] if why else NA))
            partial=True
            continue
        try:
            if title=='V2bX':
                data=json.loads(raw or '')
                if not isinstance(data,dict):
                    raise ValueError()
                fields=rates_from_json({k:v for k,v in data.items() if k!='Nodes'})
                if isinstance(data.get('Nodes'),list):
                    for i,node in enumerate(data['Nodes'],1):
                        ident='節點 '+str(i)
                        for part in nodes(node):
                            if isinstance(part,dict):
                                if type(part.get('NodeID'))==int:
                                    ident+=' NodeID='+str(part['NodeID'])
                                kind=part.get('NodeType')
                                if isinstance(kind,str) and kind.lower() in ('vless','vmess','hysteria2','trojan','shadowsocks','tuic'):
                                    ident+=' '+kind.lower()
                        fields.extend((ident+' '+k,v) for k,v in rates_from_json(node))
                elif 'Nodes' in data:
                    fields.extend(rates_from_json(data['Nodes']))
            else:
                fields=hy_fields(raw)
        except (ValueError,TypeError,RecursionError,OverflowError):
            emit(title+'  設定格式錯誤')
            partial=True
            continue
        pairs=sorted(set(fields))
        if not pairs or any(x[1]==NA for x in pairs) or len(pairs)>32:
            partial=True
        emit(title+' 靜態欄位  '+('、'.join(k+'='+v for k,v in pairs[:32]) or NA))
        if len(pairs)>32:
            emit('  只列首 32 個欄位值')
    emit('只檢查預設路徑。按 Nodes 分列，面板下發及實際載入值未核實。')
    return partial

def tc_lines(what,s):
    if not s.strip():
        return ['未見條目'],False
    rows=[]
    for block in re.split(r'(?=^(?:class|qdisc|filter) )',s,flags=re.M):
        if not block.strip():
            continue
        m=re.match(r'(?:class|qdisc) ([a-zA-Z0-9_-]+) ([a-fA-F0-9]*:[a-fA-F0-9]*)(?:\s|$)',block)
        info=[m[1],m[2]] if m else []
        # Statistics on later lines report observed rates, not configured limits.
        config=block.splitlines()[0] if m else ''
        if what=='filter':
            for key,val in re.findall(r'\b(flowid|classid)\s+([a-fA-F0-9]+:[a-fA-F0-9]+)\b',block):
                info.extend([key,val])
            for dev in re.findall(r'mirred[^\n]*?\bdevice\s+([a-zA-Z0-9_.-]{1,15})',block,re.I):
                info.append('mirred → '+dev)
            config=' '.join(line for line in block.splitlines() if re.search(r'\bpolice\b',line))
        for key,val in re.findall(r'\b(rate|ceil|bandwidth)\s+([0-9.]+[kmgt]?(?:bit|bps))\b',config,re.I):
            info.append(key+' '+val)
        if re.search(r'\bpolice\b',block):
            info.append('police')
        drops=re.search(r'\bdropped ([0-9]+)',block)
        if drops:
            info.append('累計丟包 '+drops[1])
        rows.append(' '.join(info) or ('有條目' if what=='filter' else '有條目，未解析'))
    partial=len(rows)>24 or any('未解析' in x for x in rows)
    return rows[:24]+(['只列首 24 項'] if len(rows)>24 else []),partial

def interfaces():
    import socket
    try:
        return sorted(name for _,name in socket.if_nameindex() if name != "lo")
    except OSError:
        return sorted(set(re.findall(r'^\s*([a-zA-Z0-9_.-]+):',read('/proc/net/dev') or '',re.M))-{'lo'})

def tc_report():
    names=interfaces()
    partial=not names
    if not names:
        emit('網卡  '+NA)
    end=time.monotonic()+10
    for nic in names[:16]:
        if not re.fullmatch(r'[a-zA-Z0-9_.:-]{1,15}',nic):
            emit('網卡名稱未支援，略過')
            partial=True
            continue
        emit('網卡  '+nic)
        hooks=set()
        for what,tail in [('qdisc',()),('class',()),('filter',('root',)),('filter',('ingress',)),('filter',('egress',))]:
            if tail and tail[0] in ('ingress','egress') and tail[0] not in hooks:
                continue
            remaining=end-time.monotonic()
            if remaining<=0:
                emit('tc 查詢超時，未完成全部介面')
                return True
            rc,s,why=command('tc','-s',what,'show','dev',nic,*tail,seconds=min(remaining,2))
            label=' '.join([what,*tail])
            if rc:
                partial=True
                emit('  '+label+'  '+why)
                if rc==127:
                    return True
                continue
            if what=='qdisc':
                kinds=set(re.findall(r'^qdisc (\w+)',s,re.M))
                if 'clsact' in kinds:
                    hooks.update(['ingress','egress'])
                elif 'ingress' in kinds:
                    hooks.add('ingress')
            rows,missing=tc_lines(what,s)
            partial=partial or missing
            for line in rows:
                emit('  '+label+'  '+line)
    if len(names)>16:
        emit('只列首 16 個介面，另有 %d 個未檢查。' % (len(names)-16))
    return partial or len(names)>16

TABLES=[('inet','mv_rategate'),('ip','relay_ul'),('inet','relay_ul'),('ip6','relay_ul')]

def nft_counts(family,name,data,errors=None):
    rows=json.loads(data)['nftables']
    if not isinstance(rows,list):
        raise ValueError()
    result={}
    skipped=0
    seen=set()
    stamp=time.monotonic()
    for entry in rows:
        try:
            if 'rule' not in entry:
                continue
            rule=entry['rule']
            expr=rule['expr']
            if not isinstance(expr,list):
                raise ValueError()
            if not expr or 'drop' not in expr[-1]:
                continue
            handle=rule_handle(rule)
            if handle is None or len(expr)<2:
                raise ValueError()
            counter=expr[-2]['counter']
            count=counter['packets']
            if type(count)!=int or count<0:
                raise ValueError()
            size=counter.get('bytes')
            if type(size)!=int or size<0:
                size=None
            key='nft %s %s #%d'%(family,name,handle)
            groups=rule_groups(expr)
            if groups:
                key+=' '+','.join('@rg_'+g for g in sorted(groups))
            if key in seen:
                result.pop(key,None)
                raise ValueError()
            seen.add(key)
            signature=json.dumps([rule['chain'],expr[:-2]],sort_keys=True)
            result[key]=(signature,(count,size),stamp)
        except (KeyError,TypeError,AttributeError,ValueError,RecursionError):
            skipped+=1
    if skipped and errors is not None:
        errors.append('%s %s 略過 %d 條無法核對的丟棄規則（缺相鄰匿名計數或識別資料）'%(family,name,skipped))
    return result

def class_counts(nic,data,errors=None):
    result={}
    seen=set()
    skipped=0
    stamp=time.monotonic()
    for block in re.split(r'(?=^class )',data,flags=re.M):
        if not block.strip():
            continue
        head=block.splitlines()[0]
        m=re.match(r'class ([a-zA-Z0-9_-]+) ([a-fA-F0-9]*:[a-fA-F0-9]*)(?:\s|$)',head)
        v=re.search(r'Sent\s+(\d+)\s+bytes\s+\d+\s+pkt\s+\(dropped\s+(\d+),\s+overlimits\s+(\d+)\b',block)
        if not m or not v:
            skipped+=1
            continue
        key='tc %s %s %s'%(nic,m[1],m[2])
        if key in seen:
            result.pop(key,None)
            skipped+=1
            continue
        seen.add(key)
        result[key]=(head,tuple(map(int,v.groups())),stamp)
    if skipped and errors is not None:
        errors.append('tc %s 略過 %d 個缺少統計或識別不明的類別'%(nic,skipped))
    return result

def counters():
    values={}
    errors=[]
    deadline=time.monotonic()+10
    for family,name in TABLES:
        if time.monotonic()>=deadline:
            return values,errors+['nft 採樣逾時']
        rc,data,why=nft_query(family,name)
        if rc:
            if why!='未找到':
                errors.append(family+' '+name+' '+why)
            continue
        try:
            values.update(nft_counts(family,name,data,errors))
        except (ValueError,KeyError,TypeError,AttributeError,RecursionError):
            errors.append(family+' '+name+' 丟棄規則計數未能完整解析，略過此表')
    names=interfaces()
    if not names or len(names)>16:
        errors.append('tc 介面清單未確認或超出 16 個')
    for nic in names[:16]:
        if not re.fullmatch(r'[a-zA-Z0-9_.:-]{1,15}',nic):
            errors.append('網卡名稱未支援，略過')
            continue
        if time.monotonic()>=deadline:
            errors.append('tc 採樣逾時')
            break
        rc,data,why=command('tc','-s','class','show','dev',nic,seconds=2)
        if rc:
            errors.append('tc '+nic+' '+why)
            if rc==127:
                break
            continue
        try:
            values.update(class_counts(nic,data,errors))
        except ValueError:
            errors.append('tc '+nic+' 未能解析，略過此介面')
    return values,errors

def difference(first,last,errors):
    header('計數差值 · 按來源計時')
    emit('共享流量，無法判定個別帳戶受限。')
    emit('overlimits 是超限次數，未必有丟包。')
    for err in dict.fromkeys(errors):
        emit(err)
    keys=sorted(first.keys()|last.keys())
    partial=bool(errors)
    valid=0
    for key in keys[:128]:
        if key not in first or key not in last or first[key][0]!=last[key][0]:
            emit(key+'  規則變更或缺少樣本')
            partial=True
            continue
        elapsed=last[key][2]-first[key][2] if min(len(first[key]),len(last[key]))>=3 else None
        delta=[b-a if a is not None and b is not None else None for a,b in zip(first[key][1],last[key][1])]
        if any(x is not None and x<0 for x in delta):
            emit(key+'  計數回退，略過')
            partial=True
            continue
        valid+=1
        emit(key)
        if elapsed is not None and elapsed>0:
            emit('相隔  %.3f 秒'%elapsed)
        elif elapsed is not None:
            emit('時間差未能確認')
            partial=True
        if len(delta)<=2:
            emit('丟棄封包  +%d'%delta[0])
            if len(delta)==2 and delta[1] is not None:
                emit('丟棄流量  +%d bytes'%delta[1])
            elif len(delta)==2:
                emit('丟棄流量未能確認')
                partial=True
        else:
            emit('發送  +%d bytes'%delta[0])
            if elapsed is not None and elapsed>0:
                emit('參考速率  %.3f Mbps'%(delta[0]*8/elapsed/1000000))
            emit('丟包  +%d'%delta[1])
            emit('overlimits  +%d'%delta[2])
    if len(keys)>128:
        emit('超出 128 項，部分未顯示')
        partial=True
    if not valid:
        emit('未有可比較計數，限速狀態未知。')
    return 5 if partial or not valid else 0

def watch(progress=None):
    first,errors=counters()
    if not first:
        return difference({}, {}, errors)
    (progress or emit)('請用裝置開始測速，15 秒後再讀取計數。')
    time.sleep(15)
    last,more=counters()
    return difference(first,last,errors+more)

def limits(address=None):
    partial=False
    header('限速證據 · 當前網絡命名空間')
    for family,name in TABLES:
        rc,s,why=nft_query(family,name)
        emit('表族  '+family)
        if rc:
            if why!='未找到':
                partial=True
            emit(name+'  '+why)
            continue
        try:
            details=[]
            issues=[]
            n,tiers,matches,refs,drops=nft_summary(s,address,details,issues)
            if issues:
                partial=True
                emit('未解析集合元素',len(issues))
        except (KeyError,TypeError,ValueError,AttributeError,RecursionError):
            partial=True
            emit(name+'  無法解析')
            continue
        emit('%s  %d 條規則' % (name,n))
        emit('  可讀的丟棄規則累計封包（整表，非個人）  '+(str(sum(drops)) if drops else NA))
        for index,labels,rate,counter in details[:24]:
            emit('  規則 %s · 引用 %s · limit %s · 丟棄計數 %s' % ('#%d'%index if index is not None else 'handle 未知',','.join('@rg_'+g for g in labels) or '—',rate,NA if counter is None else counter))
        if any(x[2]==NA or x[0] is None for x in details) or len(details)>24:
            partial=True
            emit('  有 handle 或速率未解析，或超出 24 項顯示上限')
        if name=='mv_rategate':
            for t,c in sorted(tiers.items()):
                emit('  rg_%s · %s 個地址或範圍 · %s' % (t,c,'有規則引用' if t in refs else '引用未確認'))
            if address:
                emit('  指定地址  '+(', '.join('rg_'+g for g in sorted(matches)) if matches else '未見於可解析的組別'))
    partial=legacy_report() or partial
    reason=[]
    st=read('/var/lib/mv-agent/rategate.json',16777216,reason)
    try:
        d=json.loads(st or '')
        cfg=d['cfg']
        mode=cfg.get('mode')
        if mode not in ('off','preview','test','on'):
            raise ValueError()
        exp=cfg.get('exp')
        if type(exp)!=int or exp<=0:
            exp=None
        if not exp or exp<=time.time() or d.get('err') or type(d.get('applied'))!=bool:
            partial=True
        expiry='有效期內' if exp and exp>time.time() else ('已過期' if exp else NA)
        emit('Agent 快照  %s · %s · %s' % (mode,expiry,'有錯誤' if d.get('err') else '未見錯誤欄位值'))
        matched=(d.get('diag') or {}).get('matched')
        if type(matched)!=int or matched<0:
            matched=None
        emit('  自報套用 %s · 日誌及地址匹配 %s' % ('是' if d.get('applied') is True else ('否' if d.get('applied') is False else '未確認'),matched if matched is not None else NA))
        if address:
            cap=(cfg.get('ips') or {}).get(address)
            if type(cap)!=int or not 0<=cap<=1000000:
                cap=None
            emit('  指定地址的快照值  '+(str(cap)+' Mbps' if cap is not None else '未確認對應'))
    except (AttributeError,ValueError,KeyError,TypeError,OverflowError,RecursionError):
        partial=True
        emit('Agent 快照  '+(reason[0] if reason else '格式錯誤或不支援'))
    partial=v2() or partial
    partial=tc_report() or partial
    emit('組名數字不代表實際速率。規則計數為累計值。以上資料無法證明個別帳戶已受限。')
    return 5 if partial else 0

def ask_address():
    if not sys.stdin.isatty() or not sys.stderr.isatty():
        emit('需要互動終端',file=sys.stderr)
        return None
    import warnings
    with warnings.catch_warnings():
        warnings.simplefilter('error',getpass.GetPassWarning)
        try:
            a=getpass.getpass(style(' › IPv4/IPv6（不回顯）  ','warn',mode(sys.stderr)))
        except getpass.GetPassWarning:
            raise ValueError('無法隱藏輸入，停止比對')
    try:
        address=str(ipaddress.ip_address(a.strip()))
    except ValueError:
        raise ValueError('IPv4/IPv6 格式有誤') from None
    return address

def address_check():
    address=ask_address()
    return 2 if address is None else limits(address)

def check():
    status=system()
    header('3 秒差值 · — 代表缺資料或計數已重設')
    first=sample()
    time.sleep(3)
    observed=diff(first,sample())
    stats(observed)
    result=limits()
    return 5 if status or result or any(observed.get(k) is None for k in ('sent','retry','busy','free','oom','UdpRcvbufErrors','UdpSndbufErrors','Udp6RcvbufErrors','Udp6SndbufErrors')) else 0

def parse_transfer(rc,s,upload=False):
    if rc not in (0,28):
        raise ValueError('傳輸失敗 (%d)' % rc)
    cells=s.split()
    if len(cells) not in (3,4):
        raise ValueError('缺少測速數據')
    code,count,elapsed=cells[:3]
    if not code.isdigit() or int(code) not in (200,201,204,206):
        raise ValueError('HTTP 未確認成功')
    seconds=float(elapsed)
    if not count.isdigit() or int(count)<=0 or not math.isfinite(seconds) or seconds<=0:
        raise ValueError('未取得有效樣本')
    if len(cells)==4:
        setup=float(cells[3])
        if not math.isfinite(setup) or setup<0:
            raise ValueError('未取得有效樣本')
        if 0<setup<seconds:
            seconds=seconds-setup
    expected=2097152 if upload else 50000000
    if int(count)>expected or (rc==0 and int(count)!=expected):
        raise ValueError('傳輸長度與要求不符')
    if not upload and code not in ('200','206'):
        raise ValueError('下載狀態碼不符')
    return int(count),seconds,rc==28 or code=='206'

def transfer(upload=False):
    field='upload' if upload else 'download'
    setup_field='time_pretransfer' if upload else 'time_starttransfer'
    args=['curl','-q','--proto','=https','--tlsv1.2','--noproxy','*','-sS','-o','/dev/null','--connect-timeout','5','--max-time','12',
          '-w','%{http_code} %{size_'+field+'} %{time_total} %{'+setup_field+'}\n']
    if upload:
        # No data from local files. Bound the body and require a real HTTP response.
        p=subprocess.run(['/usr/bin/curl',*args[1:],'--data-binary','@-','https://speed.cloudflare.com/__up'],
                         input=bytes(2*1024*1024),capture_output=True,timeout=16,env={'PATH':PATH,'LC_ALL':'C'})
        return parse_transfer(p.returncode,p.stdout.decode('ascii','replace'),True)
    rc,s,_=command(*args,'--max-filesize','50000000','https://speed.cloudflare.com/__down?bytes=50000000',seconds=16)
    return parse_transfer(rc,s)

def speed():
    header('VPS ↔ Cloudflare · 十進制 Mbps (10^6 bit/s)')
    emit('預計下載最多 250 MB、上載 2 MiB。單線已扣握手時間，四線按總牆鐘計算。')
    emit('第三方會收到 VPS 出口 IP。')
    if os.geteuid()==0:
        emit('請改用普通帳戶測速。',file=sys.stderr)
        return 3
    if not os.access('/usr/bin/curl',os.X_OK):
        emit('缺少 /usr/bin/curl',file=sys.stderr)
        return 4
    if not confirm('SPEED'):
        return 2
    failed=False
    partial=False
    for title,count,upload in [('下載單線',1,False),('下載四線合計',4,False),('上載單線',1,True)]:
        start=time.monotonic()
        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=count) as pool:
                rows=list(pool.map(transfer,[upload]*count))
            wall=time.monotonic()-start
            duration=rows[0][1] if count==1 and rows[0][1]>0 else wall
            rate=sum(x[0] for x in rows)*8/1e6/duration
            partial=partial or any(x[2] for x in rows)
            emit('%s  %.2f Mbps · %.2f 秒%s' % (title,rate,duration,' · 部分樣本' if any(x[2] for x in rows) else ''))
        except (ValueError,OSError,subprocess.TimeoutExpired):
            failed=True
            emit(title+'  未取得完整可比較的 HTTP 樣本')
    emit('只反映本機出口。單線與多線差異不能確定是否限速。')
    return 1 if failed else (5 if partial else 0)

def confirm(word):
    return sys.stdin.isatty() and prompt(word+' 確認 / Enter 取消').strip()==word

def syncdir(folder):
    fd=os.open(folder,os.O_DIRECTORY|os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)

def capacity(folder):
    fs=os.statvfs(folder)
    if fs.f_bavail*(fs.f_frsize or fs.f_bsize)<20*1024*1024:
        raise ValueError('可用磁碟空間不足 20 MiB')
    if fs.f_files and fs.f_favail<100:
        raise ValueError('可用 inode 不足 100')

def directory(path,normal=True):
    here=HOME
    for part in ('',*path.relative_to(HOME).parts):
        here=here/part
        try:
            meta=here.lstat()
        except FileNotFoundError:
            if here==HOME:
                raise
            if normal:
                capacity(here.parent)
            here.mkdir(mode=0o700,exist_ok=True)
            syncdir(here.parent)
            meta=here.lstat()
        if not stat.S_ISDIR(meta.st_mode) or meta.st_uid!=os.geteuid() or meta.st_mode & 0o022:
            raise ValueError('目錄並非私有或屬連結，已停止')
    if path==STATE and meta.st_mode & 0o077:
        raise ValueError('狀態目錄權限過寬，已停止')
    if normal:
        capacity(path)

def atomic(target,data,mode=0o600):
    fd,name=tempfile.mkstemp(prefix='.ops-',dir=target.parent)
    try:
        with os.fdopen(fd,'wb') as f:
            if f.write(data)!=len(data):
                raise OSError('short write')
            f.flush()
            os.fchmod(f.fileno(),mode)
            os.fsync(f.fileno())
        os.replace(name,target)
        syncdir(target.parent)
    finally:
        Path(name).unlink(missing_ok=True)

def remove(path):
    path.unlink()
    syncdir(path.parent)

def locked(normal=True):
    directory(STATE,normal)
    fd=os.open(STATE,os.O_DIRECTORY|os.O_NOFOLLOW)
    try:
        fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        raise ValueError('另一項操作正在進行，已跳過')
    return fd

def records():
    p=STATE/'history.json'
    raw=local_bytes(p)
    if raw is None:
        return []
    rows=json.loads(raw)
    if not isinstance(rows,list) or any(not isinstance(r,dict) or type(r.get('ts'))!=int or
            not all(type(x) in (int,float,type(None)) for x in r.values()) for r in rows):
        raise ValueError('巡檢歷史格式有誤')
    return rows

def window(rows,now):
    return [r for r in rows if now-86400<r['ts']<=now+300][-288:]

def record():
    fd=locked()
    try:
        rows=records()
        a=sample()
        time.sleep(3)
        now=int(time.time())
        d=diff(a,sample())
        d['ts']=now
        rows=window(rows+[d],now)
        atomic(STATE/'history.json',json.dumps(rows,allow_nan=False).encode())
    finally:
        os.close(fd)
    emit('已儲存一筆 3 秒樣本，沒有修改網絡設定。')
    return 0

def history():
    now=int(time.time())
    rows=window(records(),now)
    header('近 24 小時 · 最多 288 筆短樣本')
    if not rows:
        emit('未有 v7 紀錄。record 只新增一筆，未自動安裝排程。')
        return 0
    emit('共 %d 筆，最後一筆距今 %d 秒。非連續監測。' % (len(rows),max(0,now-rows[-1]['ts'])))
    for key,title,agg in [('pct','最高重傳率 %',max),('busy','最高 CPU %',max),('steal','最高 steal %',max),('free','最低可用 MiB',min),('oom','樣本 OOM 合計',sum)]:
        vals=[r[key] for r in rows if r.get(key) is not None]
        emit(title,agg(vals) if vals else NA)
    for r in rows[-8:]:
        emit(datetime.datetime.fromtimestamp(r['ts'],ZONE).strftime('%Y-%m-%dT%H:%M+08:00'),
              '重傳',fmt(r,'pct','%'),'CPU',fmt(r,'busy','%'),'可用',fmt(r,'free',' MiB'))
    return 0

def sha(data):
    return hashlib.sha256(data).hexdigest()

def local_bytes(p):
    try:
        return fetch(p,1048576,True)
    except FileNotFoundError:
        return None
    except OSError as e:
        if e.errno==errno.ELOOP:
            raise ValueError('拒絕符號連結') from None
        raise

def validate_script(data):
    if not data or not data.startswith(b'#!/usr/bin/env bash\n# VPS Node Ops v7 ') or len(data)>1048576:
        raise ValueError('並非 v7 本機版本')
    test=subprocess.run(['/bin/bash','--noprofile','--norc','-n'],input=data,capture_output=True,env={'PATH':PATH},timeout=5)
    if test.returncode:
        raise ValueError('Bash 語法驗證失敗')
    if data.count(b"<<'OPS_PY'\n")!=1 or data.splitlines().count(b"OPS_PY")!=1 or not (
            data.endswith(b'\nOPS_PY\n') or (b"7.0-rc1" in data.splitlines()[1] and data.endswith(b'\nOPS_PY\n)" "$0" "$@"\n'))):
        raise ValueError('缺少內嵌程式碼')
    src=data.split(b"<<'OPS_PY'\n",1)[1].rsplit(b'\nOPS_PY\n',1)[0]
    compile(src,'ops','exec')

def snapshot(data):
    if data is None:
        return None
    h=sha(data)
    p=STATE/(h+'.bak')
    old=local_bytes(p)
    if old is None:
        atomic(p,data)
    if local_bytes(p)!=data:
        raise ValueError('備份核實失敗')
    return h

def backup(h):
    if h is None:
        return None
    if not isinstance(h,str) or not re.fullmatch('[0-9a-f]{64}',h):
        raise ValueError('無效的版本記錄')
    data=local_bytes(STATE/(h+'.bak'))
    if not data or sha(data)!=h:
        raise ValueError('備份缺少或已改變')
    validate_script(data)
    return data

# versions.json is the last committed transaction. pending.json stays until
# both files are durable and any superseded snapshots have been removed.
KEEP=10

def fingerprint(data):
    return None if data is None else sha(data)

def checked_hash(h):
    if not isinstance(h,str) or not re.fullmatch('[0-9a-f]{64}',h):
        raise ValueError('備份索引無效')
    return h

def metadata(data):
    if data is None:
        return {}
    rec=json.loads(data)
    if not isinstance(rec,dict) or not {'before','after'}<=rec.keys():
        raise ValueError('版本記錄損壞')
    for key in ('before','after'):
        if rec[key] is not None:
            checked_hash(rec[key])
    if rec['before']==rec['after']:
        raise ValueError('版本記錄不一致')
    if set(rec)=={'before','after'}:  # committed legacy RC1
        ids=[h for h in (rec['before'],rec['after']) if h]
        rec.update(baseline=ids[0],keep=ids)
    if set(rec)!={'before','after','baseline','keep'}:
        raise ValueError('版本欄位不符')
    keep=rec['keep']
    if not isinstance(keep,list) or not 1<=len(keep)<=KEEP:
        raise ValueError('備份清單有誤')
    for item in keep:
        checked_hash(item)
    if (len(set(keep))!=len(keep) or keep[0]!=rec['baseline'] or
            any(rec[k] and rec[k] not in keep for k in ('before','after'))):
        raise ValueError('備份清單不一致')
    return rec

def encode(record):
    return json.dumps(record,sort_keys=True,separators=(',',':')).encode()

def next_version(rec,before,after):
    ids=list(rec.get('keep',[]))
    for h in (before,after):
        if not h or (ids and ids[0]==h):
            continue
        if h in ids:
            ids.remove(h)
        ids.append(h)
    keep=ids[:1]+ids[1:][-(KEEP-1):]
    return dict(before=before,after=after,baseline=keep[0],keep=keep)

def prune(outdated):
    # Never glob or remove unrelated files. Only drop verified tracked copies.
    for h in outdated:
        path=STATE/(checked_hash(h)+'.bak')
        data=local_bytes(path)
        if data is not None:
            if sha(data)!=h:
                raise ValueError('舊備份內容有變，拒絕刪除')
            remove(path)

def recover():
    pending=STATE/'pending.json'
    journal=STATE/'versions.json'
    raw=local_bytes(pending)
    if raw is None:
        return
    txn=json.loads(raw)
    if not isinstance(txn,dict) or set(txn)!={'previous','next','created'} or not isinstance(txn['next'],dict):
        raise ValueError('待處理記錄損壞')
    prev=txn['previous']
    prior=metadata(encode(prev)) if prev is not None else {}
    rec=metadata(encode(txn['next']))
    before,after=rec['before'],rec['after']
    if before!=prior.get('after') or rec!=next_version(prior,before,after):
        raise ValueError('待處理交易與舊版本不一致')
    created=txn['created']
    if not isinstance(created,list) or any(checked_hash(h) not in (before,after) for h in created):
        raise ValueError('待處理備份清單有誤')
    committed=metadata(local_bytes(journal))
    actual=fingerprint(local_bytes(BIN))
    if actual==before and committed==prior:
        prune(set(created)-set(prior.get('keep',[])))
    elif actual==after and committed in (prior,rec):
        backup(before)
        backup(after)
        if committed!=rec:
            syncdir(BIN.parent)
            atomic(journal,encode(rec))
        syncdir(STATE)
        prune(set(prior.get('keep',[]))-set(rec['keep']))
    else:
        raise ValueError('檔案與待處理交易不符，保留現況供核對')
    remove(pending)

def swap(old,new):
    if old==new:
        return
    pending=STATE/'pending.json'
    journal=STATE/'versions.json'
    if local_bytes(pending) is not None:
        raise ValueError('尚有未完成交易，請先執行 recover')
    prior=metadata(local_bytes(journal))
    before,after=fingerprint(old),fingerprint(new)
    if local_bytes(BIN)!=old or prior.get('after')!=before:
        raise ValueError('目前版本與記錄不符，取消操作')
    rec=next_version(prior,before,after)
    created=[h for h in (before,after) if h and local_bytes(STATE/(h+'.bak')) is None]
    atomic(pending,encode(dict(previous=prior or None,next=rec,created=created)))
    try:
        snapshot(old)
        snapshot(new)
        if local_bytes(BIN)!=old or metadata(local_bytes(journal))!=prior:
            raise ValueError('本機版本有衝突')
        if new is None:
            remove(BIN)
        else:
            atomic(BIN,new,0o755)
        if local_bytes(BIN)!=new:
            raise ValueError('安裝後比對失敗')
        recover()
    except (Exception,KeyboardInterrupt):
        emit('變更中斷。若有未完成交易，請用 v7 的 recover 核對。',file=sys.stderr)
        raise

def manage(action,digest=''):
    if not sys.stdin.isatty():
        emit('變更需要互動終端',file=sys.stderr)
        return 2
    if action in ('install','update'):
        if not re.fullmatch('[0-9a-f]{64}',digest):
            emit('請提供經獨立核對的完整 SHA-256',file=sys.stderr)
            return 2
        if action=='update' and SOURCE==BIN:
            raise ValueError('請以新版候選檔案執行 update')
        new=fetch(SOURCE,1048576)
        if sha(new)!=digest:
            raise ValueError('來源校驗失敗')
        validate_script(new)
    header('只管理本帳戶 ~/.local/bin/ops')
    emit('不更改 PATH、系統 ops、已安裝的 timer 或網絡設定。')
    emit('確認後會建立本機目錄並核對及整理未完成交易。')
    if not confirm('PLAN'):
        return 2
    normal=action not in ("rollback","recover")
    fd=locked(normal)
    try:
        directory(BIN.parent,normal)
        recover()
        old=local_bytes(BIN)
        j=local_bytes(STATE/'versions.json')
        rec=metadata(j)
        if fingerprint(old)!=rec.get('after'):
            raise ValueError('版本未受管理或與記錄不一致，請核對舊版備份')
        if action=='recover':
            for h in rec.get('keep',[]):
                backup(h)
            emit('交易記錄與本機程式一致。')
            return 0
        if action=='rollback':
            if not j or rec.get('after') is None or old is None:
                raise ValueError('沒有可還原的受管版本')
            if sha(old)!=rec['after']:
                raise ValueError('目前版本未完成上次變更，請先核對')
            new=backup(rec['before'])
        elif action=='install' and old is not None and old!=new:
            raise ValueError('已安裝另一版本，請先核對再使用 update')
        elif action=='update' and old is None:
            raise ValueError('未安裝本機版本')
        if old==new:
            emit('檔案相同，毋須變更。')
            return 0
        if old is not None:
            validate_script(old)
        emit('原版本  '+(sha(old) if old else '未安裝'))
        emit('變更後  '+(sha(new) if new else '移除本機副本'))
        if not confirm(action.upper()):
            return 2
        swap(old,new)
        emit('檔案比對完成。只影響 ~/.local/bin/ops。')
        return 0
    finally:
        os.close(fd)

def usage():
    emit('VPS Node Ops '+VERSION)
    emit('1 / check   3 秒體檢及限速證據（唯讀）')
    emit('2 / limits  規則與來源摘要（唯讀）')
    emit('w / watch   比較 15 秒內 nft 丟包及 tc 類別計數（唯讀）')
    emit('3 / match   在終端輸入 IPv4/IPv6 比對，不儲存或顯示地址')
    emit('4 / guard   查看本帳戶 v7 巡檢歷史（唯讀）')
    emit('5 / record  寫入一筆本機巡檢數據')
    emit('6 / speed   經確認後進行外部測速')
    emit('7 / system  系統、服務及舊版設定（唯讀）')
    emit('install / update  來源檔案須附已核實的 SHA-256')
    emit('recover   按本機檔案核對未完成的 v7 交易')
    emit('rollback  只還原本帳戶上一次安裝或更新')
    emit('停用舊版 fix / on / off / guard-off 等變更指令。')

MENU=['節點體檢','限速來源','地址比對','巡檢歷史','儲存樣本','出口測速','系統資訊','維護指引']
MENU_DESC=[
    '3 秒體檢與限速證據',
    '查 nft / tc / V2bX 規則',
    '隱藏輸入查 IP 組別',
    '查看近 24h 採樣歷史',
    '寫入一筆 3 秒樣本',
    '單線與四線出口測速',
    '核心 · BBR · 服務 · 容器',
    '本機安裝 / 更新 / 回退',
]

def overview():
    d=sample()
    mem=fmt(d,'MemAvailable',' MiB')
    tcp=proc('net.ipv4.tcp_congestion_control')
    rc,s,_=command('systemctl','is-active','V2bX.service',seconds=1)
    service={'active':'運行中','inactive':'未運行','failed':'啟動失敗'}.get(s.strip(),NA) if rc in (0,3,4) else NA
    last=NA
    if HOME:
        try:
            now=int(time.time())
            recent=window(records(),now)
            last=('%d 分鐘前'%(max(0,now-recent[-1]['ts'])//60)) if recent else '未有紀錄'
        except (ValueError,OSError,RecursionError):
            last='讀取失敗'
    return [('系統','可用 '+mem,'data'),('網絡','TCP  '+tcp,'data'),
            ('限速','按 2 核對規則','warn'),('服務','V2bX  '+service,
            'ok' if service=='運行中' else 'bad' if service=='啟動失敗' else 'soft'),
            ('巡檢',last,'soft')]

def banner(title,side,w):
    row([(' '+title,'data'),(' '*max(1,w-width(title+side)-3),'text'),(side+' ','soft')],w)
    row([(' '+'─'*(w-2),'rule')],w)

def home(w,h,large):
    w=min(100,max(10,w-1))
    if large and h>=28 and w>=29 and mode(sys.stdout)!='none':
        for pixels in [' 11      22 ',' 3311  2244 ',' 5533444455 ',' 66  55  66 ',' 66      66 ']:
            colors=['sun','rose','leaf','rose','sea','sky']
            row([('█',colors[int(c)-1]) if c!=' ' else (' ','text') for c in pixels],w)
        row([],w)
    banner('MIMIVO  Node Ops','7.0 RC8',w)
    for i,(label,value,role) in enumerate(overview()):
        if NA in value:
            role='soft'
        if '失敗' in value:
            role='bad'
        mark={'data':'●','ok':'●','soft':'·','warn':'?','bad':'×'}[role]
        row([(' '+mark+' ',role),(label+'  ','text'),(value,role)],w)
        if i<4 and large and h>=23:
            row([(' │','rule')],w)
    row([(' '+'─'*(w-2),'rule')],w)
    if w>=46:
        for j,name in enumerate(MENU):
            row([(' ','text'),(' '+str(j+1)+' ','key'),(' '+name+'  ','text'),(MENU_DESC[j],'soft')],w)
    else:
        count=2 if w>=29 else 1
        for i in range(0,len(MENU),count):
            parts=[]
            for j in range(i,i+count):
                parts.extend([(' ','text'),(' '+str(j+1)+' ','key'),(' '+MENU[j],'text')])
                if j==i and count==2:
                    parts.append((' '*(w//2-13),'text'))
            row(parts,w)
            if large and h>=23 and count==2 and i+count<len(MENU):
                row([],w)
    label={'auto':'自動','light':'淺色','dark':'深色'}[THEME]
    footer=[(' W ','data'),('測差  ','soft')] if w>=36 else []
    footer.extend([(' A ','data'),('行距  ','soft'),('T ','data'),(label+'  ','soft'),('0 離開','soft')])
    row(footer,w)

def clear_screen():
    refresh_theme()
    if mode(sys.stdout)!='none':
        print(style('\033[2J\033[H'),end='')

def pages(title,report,large):
    i=0
    while True:
        w,h=dimensions()
        lines=[]
        for line in report.splitlines():
            ishead=line.startswith(('計數差值 ·','系統 ·','限速證據 ·','3 秒差值','近 24 小時','表族  ','網卡  '))
            lines.extend(blocks(line,w,'data' if ishead else None))
        size=max(1,(h-4)//(2 if large and h>=18 else 1))
        total=max(1,(len(lines)+size-1)//size)
        i=min(i,total-1)
        clear_screen()
        banner(title,'%d / %d'%(i+1,total),w)
        for parts in lines[i*size:(i+1)*size]:
            row(parts,w)
            if large and h>=18:
                row([],w)
        hint='Enter 下頁' if i+1<total else 'Enter 返回'
        if title==MENU[1]:
            hint='W 差值 Enter'
        cmd=prompt(hint+' P 上頁 Q 返回' if w>=31 else ('W 差值 ' if title==MENU[1] else '')+'Enter P Q').strip().lower()
        if cmd=='w' and title==MENU[1]:
            return 'watch'
        if cmd not in ('','p','q','0'):
            continue
        if cmd=='p':
            i=max(0,i-1)
        elif cmd in ('q','0') or i+1>=total:
            return
        else:
            i+=1

def run_watch_page(large):
    clear_screen()
    banner('計數差值','15 s',dimensions()[0])
    emit('正在讀取第一組計數…')
    terminal=sys.stdout
    out=io.StringIO()
    with contextlib.redirect_stdout(out):
        result_watch=watch(lambda msg: emit(msg,file=terminal,flush=True))
    pages('計數差值',('部分資料未能確認\n' if result_watch else '')+out.getvalue(),large)

def menu():
    global THEME
    if not sys.stdin.isatty():
        usage()
        return 2
    large=False
    while True:
        clear_screen()
        home(*shutil.get_terminal_size(),large)
        choice=prompt('選擇').strip().lower()
        if choice=='0':
            return 0
        if choice=='t':
            THEME=THEMES[(THEMES.index(THEME)+1)%3]
            continue
        if choice=='a':
            large=not large
            continue
        if choice=='w':
            try:
                run_watch_page(large)
            except (ValueError,OSError,subprocess.SubprocessError):
                emit('操作失敗，請核對輸入及權限。')
                prompt('Enter 返回')
            continue
        if choice not in list('12345678'):
            continue
        idx=int(choice)-1
        cmd=['check','limits','match','guard','record','speed','system','guide'][idx]
        clear_screen()
        banner(MENU[idx],'MIMIVO',dimensions()[0])
        try:
            if cmd in ('check','limits','guard','system','match','guide'):
                if cmd=='match':
                    address=ask_address()
                    if address is None:
                        continue
                if cmd!='guide':
                    emit('正在讀取本機資料…',flush=True)
                buf=io.StringIO()
                with contextlib.redirect_stdout(buf):
                    if cmd=='guide':
                        print('維護指引 · 本頁不會寫入')
                        print('先獨立核對候選檔來源。')
                        print('install / update  需新版來源檔及 SHA-256')
                        print('recover  核對未完成交易')
                        print('rollback  撤回上次變更')
                        print('請從命令列執行。首次安裝回退會移除本機副本。')
                        result=0
                    else:
                        result=limits(address) if cmd=='match' else main([cmd])
                while pages(MENU[idx],('部分資料未能確認\n' if result else '')+buf.getvalue(),large)=='watch':
                    run_watch_page(large)
                continue
            if cmd=='record':
                emit('正在採樣 3 秒…')
            result=main([cmd])
            if result:
                emit('部分樣本' if result==5 else '操作已取消' if result==2 else '操作失敗')
        except (ValueError,OSError,subprocess.SubprocessError):
            emit('操作失敗，請核對輸入及權限。')
        prompt('Enter 返回')

def main(args):
    if not sys.platform.startswith('linux') or sys.version_info<(3,9):
        emit('需要 Linux 及 Python 3.9 或更新版本',file=sys.stderr)
        return 4
    if not args:
        return menu()
    cmd=args[0]
    if HOME is None and cmd in ('install','update','recover','rollback','record','guard','bb'):
        emit('未能確認帳戶主目錄。',file=sys.stderr)
        return 3
    if len(args)==2 and cmd in ('install','update'):
        return manage(cmd,args[1])
    if len(args)!=1:
        emit('參數有誤，請查看 help。',file=sys.stderr)
        return 2
    if cmd in ('rollback','recover'):
        return manage(cmd)
    handlers={'1':check,'2':limits,'3':address_check,'4':history,'5':record,'6':speed,'7':system,'w':watch,
              'check':check,'limits':limits,'watch':watch,'match':address_check,'system':system,
              'guard':history,'bb':history,'record':record,'speed':speed,'help':usage,'--help':usage,'-h':usage}
    if cmd not in handlers:
        emit('無效或已停用的指令，請查看 help。',file=sys.stderr)
        return 2
    return handlers[cmd]() or 0

def interrupted(signum,frame):
    raise KeyboardInterrupt

if __name__=='__main__':
    signal.signal(signal.SIGTERM,interrupted)
    try:
        result=main(sys.argv[2:])
        if result==5:
            emit('部分資料缺失或樣本不完整，請查閱上方原因。',file=sys.stderr)
        sys.exit(result)
    except (EOFError,KeyboardInterrupt):
        sys.exit(130)
    except PermissionError:
        emit('操作權限不足。',file=sys.stderr)
        sys.exit(3)
    except (OSError,ValueError,TypeError,KeyError,IndexError,SyntaxError,RecursionError,OverflowError,subprocess.SubprocessError) as err:
        # Do not echo raw command output, private paths, pasted input or JSON.
        if isinstance(err,OSError) and err.errno in (errno.ENOSPC,errno.EDQUOT):
            emit('磁碟空間、inode 或配額不足。請核對未完成交易。',file=sys.stderr)
            sys.exit(1)
        msg=str(err) if type(err) is ValueError and str(err)[:1] and '\u4e00'<=str(err)[0]<='\u9fff' else type(err).__name__
        emit('操作中止，未確認完成。'+msg,file=sys.stderr)
        sys.exit(1)
    finally:
        if mode(sys.stdout)!='none':
            try:
                print('\033[0m',end='',flush=True)
            except OSError:
                pass
OPS_PY
