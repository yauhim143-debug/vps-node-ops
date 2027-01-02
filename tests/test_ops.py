"""Offline regression suite. Never invokes real node management commands."""
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import types
import unittest
from unittest.mock import patch

script=Path(__file__).resolve().parents[1]/'vps-node-ops.sh'
blob=script.read_bytes()
code=blob.split(b"<<'OPS_PY'\n",1)[1].rsplit(b'\nOPS_PY\n',1)[0]
ops=types.ModuleType('candidate')
exec(compile(code,'candidate','exec'),ops.__dict__)

class TestOps(unittest.TestCase):
    def test_current_network_namespace(self):
        with patch('socket.if_nameindex',return_value=[(1,'lo'),(2,'g9test')]),patch.object(ops.Path,'iterdir',return_value=[Path('enp0s1')]),patch.object(ops,'command',return_value=(0,'','')) as cmd,patch.object(ops,'TABLES',[]):
            self.assertFalse(ops.tc_report())
            self.assertEqual(ops.counters(),({},[]))
            self.assertEqual(cmd.call_count,4)
            for c in cmd.call_args_list:
                self.assertIn('g9test',c.args)
                self.assertNotIn('enp0s1',c.args)

    def test_netns_proc_fallback(self):
        with patch('socket.if_nameindex',side_effect=OSError),patch.object(ops,'read',return_value=' lo: 0\n g9test: 200\n') as get:
            self.assertEqual(ops.interfaces(),['g9test'])
            get.assert_called_once_with('/proc/net/dev')

    def test_netns_empty(self):
        with patch('socket.if_nameindex',return_value=[(1,'lo')]),patch.object(ops,'command') as cmd:
            self.assertTrue(ops.tc_report())
            cmd.assert_not_called()

    def test_narrow_group(self):
        lines=ops.blocks('nft inet mv_rategate #9 @rg_23,@rg_26',31)
        text=[''.join(x for x,_ in row) for row in lines]
        self.assertTrue(all(ops.width(line)<=31 for line in text))
        self.assertIn('@rg_23',text[1])
        self.assertIn('@rg_26',text[2])

    def test_partial_watch_flow(self):
        def table(n):
            return json.dumps({'nftables':[{'rule':{'expr':[{'drop':None}]}},
                {'rule':{'chain':'c','handle':43,'expr':[{'counter':{'packets':n,'bytes':10*n}},{'drop':None}]}}]})
        tc='class mq :1 root\nclass htb 1:10 root\n Sent %d bytes 4 pkt (dropped 0, overlimits 2 requeues 0)'
        with patch.object(ops,'TABLES',[('inet','mv_rategate')]),patch.object(ops,'interfaces',return_value=['eth0']),patch.object(ops,'command',side_effect=[(0,tc%n,'') for n in (4,84)]),patch.object(ops,'nft_query',side_effect=[(0,table(n),'') for n in (10,13)]),patch.object(ops.time,'sleep'):
            self.assertEqual(ops.main(['watch']),5)
        for token in ('#43','+30 bytes','+80 bytes','略過 1 條','略過 1 個'):
            self.assertIn(token,self.log.getvalue())

    def test_mixed_nft(self):
        def sample(n):
            return json.dumps({'nftables':[{'rule':{'handle':2,'chain':'x','expr':[{'drop':None}]}},
                {'rule':{'handle':77,'chain':'x','expr':[{'match':{'right':'@rg_23_v6'}},{'counter':{'packets':n,'bytes':n*15}},{'drop':None}]}},
                {'rule':{'handle':80,'chain':'x','expr':[{'counter':'named'},{'drop':None}]}}]})
        err=[]
        first,last=[ops.nft_counts('inet','mv_rategate',sample(i),err) for i in (1,8)]
        self.assertEqual(len(first),1)
        self.assertIn('略過 2 條',err[0])
        self.assertEqual(ops.difference(first,last,err),5)
        for part in ('#77 @rg_23_v6','+105 bytes','+7'):
            self.assertIn(part,self.log.getvalue())
        with patch.object(ops,'nft_query',return_value=(0,sample(1),'')),patch.object(ops,'legacy_report',return_value=False),patch.object(ops,'read',return_value=None),patch.object(ops,'tc_report'):
            ops.limits()
        self.assertIn('規則 #77 · 引用 @rg_23_v6',self.log.getvalue())

    def test_class_partial(self):
        errs=[]
        text='class mq :1 root\n' + ''.join('class htb '+i+' root\n Sent 32 bytes 1 pkt (dropped 2, overlimits 0 requeues 0)\n' for i in (':2','1:','1:10'))
        found=ops.class_counts('eth0',text,errs)
        self.assertEqual(len(found),3)
        self.assertIn('略過 1 個',errs[0])
        self.assertEqual(ops.difference(found,found,errs),5)

    def test_real_time_reference_rate(self):
        t='class htb 1:10 root\n Sent %d bytes 1 pkt (dropped 0, overlimits 0 requeues 0)'
        with patch.object(ops.time,'monotonic',side_effect=[20,36.5]):
            a,b=[ops.class_counts('eth0',t%n) for n in (7,47437507)]
        self.assertEqual(ops.difference(a,b,[]),0)
        self.assertIn('16.500 秒',self.log.getvalue())
        self.assertIn('23.000 Mbps',self.log.getvalue())

    def test_incomplete_bytes(self):
        self.assertEqual(ops.difference({'n':('s',(4,None),1)},{'n':('s',(6,30),17)},[]),5)
        self.assertIn('丟棄封包  +2',self.log.getvalue())
        self.assertNotIn('+30 bytes',self.log.getvalue())

    def test_config_gzip(self):
        with patch.object(ops,'loaded',return_value=False),patch.object(ops,'read',return_value=None),patch.object(ops,'command',return_value=(0,'','')) as cmd:
            for data in (b'bad',ops.gzip.compress(b'CONFIG_NF_TABLES=m'),ops.gzip.compress(b'CONFIG_NF_TABLES=y\n')[:-3],ops.gzip.compress(b'CONFIG_NF_TABLES=y\n'+b'x'*4194304)):
                with patch.object(ops,'fetch',return_value=data):
                    self.assertEqual(ops.nft_query('inet','mv_rategate')[0],4)
            cmd.assert_not_called()
            with patch.object(ops,'fetch',return_value=ops.gzip.compress(b'CONFIG_NF_TABLES=y\n')):
                self.assertEqual(ops.nft_query('inet','mv_rategate')[0],0)
            cmd.assert_called_once_with('nft','-j','-a','-n','list','table','inet','mv_rategate')

    def test_node_case(self):
        js=json.dumps({'Nodes':[{'NodeID':5,'NodeType':'VLESS','SpeedLimit':23},{'NodeID':6,'NodeType':'Hysteria2','SpeedLimit':26}]})
        with patch.object(ops,'read',side_effect=[js,'bandwidth: {up: "26 mbit", down: "23 mb/s"}']):
            ops.v2()
        self.assertIn('NodeID=5 vless',self.log.getvalue())
        self.assertIn('NodeID=6 hysteria2',self.log.getvalue())

    def test_watch_heading(self):
        with patch.object(ops,'prompt',return_value='q'),patch.object(ops,'blocks',wraps=ops.blocks) as parser:
            ops.pages('計數差值','計數差值 · 按來源計時',False)
        self.assertEqual(parser.call_args.args[2],'data')

    def test_watch_nft(self):
        def snap(n):
            return ops.nft_counts('inet','mv_rategate',json.dumps({'nftables':[{'rule':{'handle':9,'chain':'private','expr':[{'match':{'right':'192.0.2.3'}},{'counter':{'packets':n,'bytes':n*2}},{'drop':None}]}}]}))
        self.assertEqual(ops.difference(snap(3),snap(11),[]),0)
        self.assertIn('+8',self.log.getvalue())
        self.assertNotIn('192.0.2.3',self.log.getvalue())
        self.assertNotIn('private',self.log.getvalue())
        self.assertEqual(ops.difference(snap(8),snap(3),[]),5)

    def test_watch_class(self):
        def snap(n):
            return ops.class_counts('ifb0','class htb 1:10 root rate 23Mbit\n Sent %d bytes 1 pkt (dropped 2, overlimits %d requeues 0)'%(n,n))
        self.assertEqual(ops.difference(snap(10),snap(20),[]),0)
        self.assertIn('overlimits  +10',self.log.getvalue())
        self.assertIn('丟包  +0',self.log.getvalue())
        self.assertEqual(ops.difference({},snap(20),[]),5)
        self.assertEqual(ops.difference(snap(10),snap(20),['權限不足']),5)

    def test_watch_change(self):
        self.assertEqual(ops.difference({'a':('old',(4,))},{'a':('new',(9,))},[]),5)
        self.assertNotIn('+5',self.log.getvalue())

    def test_watch_wait(self):
        v={'k':('test',(4,))}
        with patch.object(ops,'counters',side_effect=[(v,[]),(v,[])]),patch.object(ops.time,'sleep') as nap:
            self.assertEqual(ops.main(['watch']),0)
            nap.assert_called_once_with(15)

    def test_watch_no_wait(self):
        with patch.object(ops,'counters',return_value=({},['權限不足'])),patch.object(ops.time,'sleep') as nap:
            self.assertEqual(ops.watch(),5)
            nap.assert_not_called()
            self.assertIn('未知',self.log.getvalue())

    def test_watch_menu(self):
        with patch.object(ops,'overview',return_value=[]),patch.object(ops,'prompt',side_effect=['2','w','q','q','0']),patch.object(ops,'limits',return_value=0),patch.object(ops,'watch',return_value=5) as w:
            self.assertEqual(ops.menu(),0)
            w.assert_called_once()

    def test_resize_pages(self):
        with patch.object(ops,'dimensions',side_effect=[(31,8),(39,22)]),patch.object(ops,'prompt',side_effect=['','q']):
            ops.pages('報告','\n'.join(str(i) for i in range(10)),False)
        self.assertIn('1 / 1',self.log.getvalue())

    def setUp(self):
        temp=tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        home=Path(temp.name)
        ops.HOME=home
        ops.STATE=home/'.local/state/vps-node-ops'
        ops.BIN=home/'.local/bin/ops'
        ops.SOURCE=home/'candidate.sh'
        ops.SOURCE.write_bytes(blob)
        self.log=io.StringIO()
        stack=contextlib.ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(contextlib.redirect_stdout(self.log))
        stack.enter_context(contextlib.redirect_stderr(self.log))
        stack.enter_context(patch.object(ops.sys.stdin,'isatty',return_value=True))
        stack.enter_context(patch.object(ops,'confirm',return_value=True))

    def test_syntax(self):
        ops.validate_script(blob)
        self.assertTrue(blob.endswith(b'\n'))

    def test_launch(self):
        p=subprocess.run(['/bin/bash',script,'help'],capture_output=True,timeout=5)
        self.assertEqual(p.returncode,0)
        self.assertIn(b'7.0-rc8',p.stdout)

    def test_deprecated_commands_blocked(self):
        for name in ['fix','guard-off','on','off','ip','reset','bad']:
            self.assertEqual(ops.main([name]),2)
        self.assertFalse(ops.STATE.exists())

    def test_snmp_reordered(self):
        d=ops.netstat('Tcp: RetransSegs InSegs OutSegs\nTcp: 5 100 1000\nUdp: SndbufErrors RcvbufErrors\nUdp: 7 9','Udp6RcvbufErrors 11')
        row=ops.diff(dict.fromkeys(d,0),d)
        self.assertEqual((row['pct'],row['UdpSndbufErrors'],row['Udp6RcvbufErrors']),(0.5,7,11))

    def test_counter_reset(self):
        self.assertIsNone(ops.diff({'TcpOutSegs':55},{'TcpOutSegs':2})['sent'])
        self.assertIsNone(ops.diff({}, {})['pct'])

    def test_cpu(self):
        a=dict.fromkeys('user nice system idle iowait irq softirq steal'.split(),0)
        b=dict(a,idle=50,user=24,steal=6,iowait=20)
        r=ops.diff(a,b)
        self.assertEqual([r[k] for k in ['busy','wait','steal']],[24,20,6])

    def test_live_proc_read(self):
        key=Path('/proc/sys/net/ipv4/ip_forward')
        if not os.access(key,os.R_OK):
            self.skipTest('no proc')
        self.assertEqual(ops.proc('net.ipv4.ip_forward'),key.read_text().strip())

    def test_oversize(self):
        self.assertIsNone(ops.read(script,100))

    def test_cached_rate_and_privacy(self):
        ip='192.0.2.10'
        raw=json.dumps({'nftables':[{'set':{'name':'rg_23','elem':[{'elem':{'val':ip}}]}},
              {'rule':{'expr':[{'match':{'right':'@rg_23'}},{'counter':{'packets':3}},{'drop':None}]}}]})
        self.assertEqual(ops.nft_summary(raw,ip),(1,{'23':1},{'23'},{'23'},[3]))
        with patch.object(ops,'nft_query',return_value=(0,raw,'')),patch.object(ops,'read',return_value=None),patch.object(ops,'tc_report'):
            ops.limits(ip)
        self.assertNotIn(ip,self.log.getvalue())
        self.assertIn('rg_23',self.log.getvalue())
        self.assertNotIn('23 Mbps',self.log.getvalue())

    def test_empty_table(self):
        self.assertEqual(ops.nft_summary('{"nftables":[]}')[4],[])

    def test_no_raw_output(self):
        with patch.object(ops,'nft_query',return_value=(1,'SECRET','權限不足')),patch.object(ops,'read',return_value='{"password":"SECRET","SpeedLimit":26}'),patch.object(ops,'tc_report'):
            ops.limits()
        self.assertNotIn('SECRET',self.log.getvalue())
        self.assertIn('權限不足',self.log.getvalue())
        self.assertIn('speedlimit=26',self.log.getvalue())

    def test_v2_nested(self):
        self.assertEqual(ops.rates_from_json({'Nodes':[{'SpeedLimit':23,'ApiKey':'abc'}]}),[('speedlimit','23')])

    def test_timeout(self):
        n,t,truncated=ops.parse_transfer(28,'200 39000000 12.0')
        self.assertTrue(truncated)
        self.assertEqual(n*8/t/1e6,26)

    def test_bad_transfer(self):
        for rc,s in [(28,'000 10 1'),(0,'500 100 1'),(6,'200 20 2'),(0,'200 0 1'),(0,'200 5 nan'),(0,'200 5 0')]:
            with self.assertRaises(ValueError):
                ops.parse_transfer(rc,s)

    def test_no_network_without_consent(self):
        with patch.object(ops,'confirm',return_value=False),patch.object(ops,'transfer') as task:
            self.assertEqual(ops.speed(),2)
            task.assert_not_called()

    def test_readonly_check(self):
        with patch.object(ops,'read',return_value=None),patch.object(ops.time,'sleep'),patch.object(ops,'command',return_value=(127,'','缺少工具')) as cmd,patch.object(ops,'atomic') as save:
            ops.check()
            save.assert_not_called()
            for item in cmd.call_args_list:
                self.assertIn(item.args[0],('tc','nft','iptables-legacy-save','systemctl'))
                self.assertIn(item.args[1],('-s','-j','-t','is-active'))
            self.assertFalse(ops.STATE.exists())

    def test_partial_status(self):
        with patch.object(ops,'command',return_value=(127,'','缺少工具')),patch.object(ops,'read',return_value=None),patch.object(ops,'tc_report',return_value=True):
            self.assertEqual(ops.main(['limits']),5)

    def test_no_unverified_drop_counts(self):
        raw=json.dumps({'nftables':[{'rule':{'expr':[{'counter':{'packets':100}},{'match':{}},{'drop':None}]}}]})
        self.assertEqual(ops.nft_summary(raw)[4],[])

    def test_legacy_timer_alert(self):
        with patch.object(ops,'command',return_value=(0,'active','')):
            ops.system()
        self.assertIn('舊版黑盒仍可修改',self.log.getvalue())

    def test_history_window(self):
        self.assertEqual(len(ops.window([{'ts':n} for n in range(300)],300)),288)
        self.assertEqual(ops.window([{'ts':0},{'ts':86401}],86400),[{'ts':86401}])

    def test_history_no_settings(self):
        with patch.object(ops.time,'sleep'),patch.object(ops,'sample',return_value={'MemAvailable':100}):
            ops.record()
            self.assertEqual(len(ops.records()),1)
            self.assertEqual(len(list(ops.STATE.iterdir())),1)

    def test_invalid_state_preserved(self):
        ops.directory(ops.STATE)
        target=ops.STATE/'history.json'
        target.write_bytes(b'invalid')
        with self.assertRaises(ValueError):
            ops.record()
        self.assertEqual(target.read_bytes(),b'invalid')

    def test_lock_busy(self):
        fd=ops.locked()
        try:
            with self.assertRaises(ValueError):
                ops.locked()
        finally:
            os.close(fd)

    def test_install_idempotent_and_restore(self):
        for _ in range(2):
            ops.manage('install',ops.sha(blob))
        self.assertEqual(ops.BIN.read_bytes(),blob)
        ops.manage('rollback')
        self.assertFalse(ops.BIN.exists())

    def test_update_restore(self):
        ops.manage('install',ops.sha(blob))
        other=blob.replace(b'7.0-rc8',b'7.0-future')
        ops.SOURCE.write_bytes(other)
        ops.manage('update',ops.sha(other))
        self.assertEqual(ops.BIN.read_bytes(),other)
        ops.manage('rollback')
        self.assertEqual(ops.BIN.read_bytes(),blob)

    def test_unknown_local(self):
        ops.directory(ops.BIN.parent)
        ops.BIN.write_bytes(b'custom')
        with self.assertRaises(ValueError):
            ops.manage('install',ops.sha(blob))
        self.assertEqual(ops.BIN.read_bytes(),b'custom')

    def test_symlink(self):
        ops.directory(ops.BIN.parent)
        ops.BIN.symlink_to(ops.SOURCE)
        with self.assertRaises(ValueError):
            ops.manage('install',ops.sha(blob))
        self.assertTrue(ops.BIN.is_symlink())

    def test_sha(self):
        with self.assertRaises(ValueError):
            ops.manage('install','f'*64)
        self.assertFalse(ops.BIN.exists())

    def test_corrupt_backup(self):
        ops.manage('install',ops.sha(blob))
        other=blob.replace(b'7.0-rc8',b'7.0-future')
        ops.SOURCE.write_bytes(other)
        ops.manage('update',ops.sha(other))
        (ops.STATE/(ops.sha(blob)+'.bak')).write_bytes(b'bad')
        with self.assertRaises(ValueError):
            ops.manage('rollback')
        self.assertEqual(ops.BIN.read_bytes(),other)

    def test_change_after_install(self):
        ops.manage('install',ops.sha(blob))
        ops.BIN.write_bytes(b'foreign')
        with self.assertRaises(ValueError):
            ops.manage('rollback')
        self.assertEqual(ops.BIN.read_bytes(),b'foreign')

    def test_disk_error(self):
        ops.manage('install',ops.sha(blob))
        other=blob.replace(b'7.0-rc8',b'7.0-future')
        ops.SOURCE.write_bytes(other)
        original=ops.atomic
        def io_fail(p,*args):
            if p==ops.BIN:
                raise OSError('full disk')
            original(p,*args)
        with patch.object(ops,'atomic',side_effect=io_fail),self.assertRaises(OSError):
            ops.manage('update',ops.sha(other))
        self.assertEqual(ops.BIN.read_bytes(),blob)
        ops.manage('rollback')
        self.assertFalse(ops.BIN.exists())

    def install(self):
        self.assertEqual(ops.manage('install',ops.sha(blob)),0)

    def update(self,i=1):
        other=blob.replace(b'7.0-rc8',('7.0-test%d'%i).encode())
        ops.SOURCE.write_bytes(other)
        self.assertEqual(ops.manage('update',ops.sha(other)),0)
        return other

    def check_journal(self):
        rec=ops.metadata(ops.local_bytes(ops.STATE/'versions.json'))
        self.assertEqual(rec.get('after'),ops.fingerprint(ops.local_bytes(ops.BIN)))
        self.assertFalse((ops.STATE/'pending.json').exists())
        for h in rec.get('keep',[]):
            self.assertEqual(ops.sha(ops.backup(h)),h)
        return rec

    def test_kill_boundaries(self):
        import signal
        self.install()
        before=self.update()
        for i,(target,when) in enumerate([('pending.json','after'),('ops','before'),
                ('ops','after'),('versions.json','before'),('versions.json','after')],2):
            with self.subTest(target=target,when=when):
                child=os.fork()
                if child==0:
                    original=ops.atomic
                    def fault(p,*a):
                        if p.name==target and when=='before':
                            os.kill(os.getpid(),signal.SIGKILL)
                        original(p,*a)
                        if p.name==target and when=='after':
                            os.kill(os.getpid(),signal.SIGKILL)
                    try:
                        ops.atomic=fault
                        self.update(i)
                    finally:
                        os._exit(70)
                self.assertEqual(os.waitpid(child,0)[1],signal.SIGKILL)
                self.assertTrue((ops.STATE/'pending.json').exists())
                expected=before if target=='pending.json' or (target=='ops' and when=='before') else ops.SOURCE.read_bytes()
                self.assertEqual(ops.BIN.read_bytes(),expected)
                ops.manage('recover')
                self.check_journal()
                before=expected
        ops.manage('rollback')
        self.check_journal()
        self.assertNotEqual(ops.BIN.read_bytes(),before)

    def test_sigint_before_replace_preserves_prior_rollback(self):
        import signal
        self.install()
        self.update()
        original=ops.atomic
        def stop(p,*args):
            if p==ops.BIN:
                os.kill(os.getpid(),signal.SIGINT)
            original(p,*args)
        with patch.object(ops,'atomic',side_effect=stop),self.assertRaises(KeyboardInterrupt):
            self.update(2)
        ops.manage('rollback')
        self.assertEqual(ops.BIN.read_bytes(),blob)
        self.check_journal()

    def test_interrupted_initial_install(self):
        original=ops.snapshot
        with patch.object(ops,'snapshot',side_effect=KeyboardInterrupt),self.assertRaises(KeyboardInterrupt):
            self.install()
        self.assertFalse(ops.BIN.exists())
        ops.manage('recover')
        self.check_journal()
        self.install()
        self.check_journal()

    def test_interrupted_uninstall(self):
        self.install()
        orig=ops.remove
        def interrupt(p):
            orig(p)
            if p==ops.BIN:
                raise KeyboardInterrupt
        with patch.object(ops,'remove',side_effect=interrupt),self.assertRaises(KeyboardInterrupt):
            ops.manage('rollback')
        ops.manage('recover')
        self.assertFalse(ops.BIN.exists())
        self.check_journal()

    def test_inconsistent_pending_preserved(self):
        self.install()
        with patch.object(ops,'snapshot',side_effect=KeyboardInterrupt),self.assertRaises(KeyboardInterrupt):
            self.update()
        ops.BIN.write_bytes(b'unrelated')
        with self.assertRaises(ValueError):
            ops.manage('recover')
        self.assertTrue((ops.STATE/'pending.json').exists())
        self.assertEqual(ops.BIN.read_bytes(),b'unrelated')

    def test_rotation(self):
        self.install()
        original=ops.STATE/(ops.sha(blob)+'.bak')
        foreign=ops.STATE/('f'*64+'.bak')
        foreign.write_bytes(b'foreign')
        for i in range(12):
            self.update(i)
        rec=self.check_journal()
        self.assertEqual(len(rec['keep']),10)
        self.assertEqual(len(list(ops.STATE.glob('*.bak'))),11)
        self.assertEqual(foreign.read_bytes(),b'foreign')
        self.assertEqual(original.read_bytes(),blob)
        ops.manage('rollback')
        self.assertIn(b'7.0-test10',ops.BIN.read_bytes())

    def test_rotation_interrupted(self):
        self.install()
        for i in range(9):
            self.update(i)
        with patch.object(ops,'prune',side_effect=KeyboardInterrupt),self.assertRaises(KeyboardInterrupt):
            self.update(10)
        ops.manage('recover')
        self.assertEqual(len(list(ops.STATE.glob('*.bak'))),10)
        self.check_journal()

    def test_legacy_journal_and_mismatch(self):
        self.install()
        p=ops.STATE/'versions.json'
        p.write_text(json.dumps({'before':None,'after':ops.sha(blob)}))
        newer=self.update()
        self.check_journal()
        p.write_text(json.dumps({'before':ops.sha(newer),'after':ops.sha(blob)}))
        with self.assertRaises(ValueError):
            ops.manage('recover')
        self.assertEqual(ops.BIN.read_bytes(),newer)

    def test_low_disk_and_inodes(self):
        self.install()
        old=(ops.STATE/'versions.json').read_bytes()
        for free,n in [(100,200),(1000000,99)]:
            result=types.SimpleNamespace(f_bavail=free,f_frsize=4096,f_files=3000000,f_favail=n)
            with patch.object(ops.os,'statvfs',return_value=result),self.assertRaises(ValueError):
                self.update()
            self.assertEqual((ops.STATE/'versions.json').read_bytes(),old)
            self.assertEqual(ops.BIN.read_bytes(),blob)
            self.check_journal()

    def test_enospc_mid_commit(self):
        import errno
        self.install()
        original=os.replace
        def fail(name,p):
            if p.name=='versions.json':
                raise OSError(errno.ENOSPC,'full')
            original(name,p)
        with patch.object(os,'replace',side_effect=fail),self.assertRaises(OSError):
            self.update()
        self.assertFalse(list(ops.STATE.glob('.ops-*')))
        self.assertEqual(ops.BIN.read_bytes(),ops.SOURCE.read_bytes())
        ops.manage('recover')
        self.check_journal()
        ops.manage('rollback')
        self.assertEqual(ops.BIN.read_bytes(),blob)

    def test_second_process_lock(self):
        fd=ops.locked()
        try:
            args=['/usr/bin/python3','-IB','-c',
                  'import os,fcntl,sys; fd=os.open(sys.argv[1],os.O_DIRECTORY)\ntry: fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)\nexcept BlockingIOError: sys.exit(23)',str(ops.STATE)]
            self.assertEqual(subprocess.run(args,timeout=3).returncode,23)
        finally:
            os.close(fd)

    def test_umask_and_noop(self):
        old=os.umask(0o077)
        try:
            self.install()
            def snapshot():
                return [(p.name,p.stat().st_mtime_ns,p.stat().st_mode&0o777)
                        for p in [ops.BIN,*sorted(ops.STATE.iterdir())]]
            files=snapshot()
            self.assertEqual(files[0][-1],0o755)
            self.assertTrue(all(f[-1]==0o600 for f in files[1:]))
            for _ in range(5):
                self.install()
            self.assertEqual(files,snapshot())
        finally:
            os.umask(old)

    def test_named_group_is_not_rate(self):
        ip='192.0.2.11'
        expr=[{'match':{'right':'@rg_23'}},{'meter':{'stmt':{'limit':{
            'rate':3250000,'rate_unit':'bytes','per':'second'}}}},{'counter':{'packets':9}},{'drop':None}]
        data=json.dumps({'nftables':[{'set':{'name':'rg_23','elem':[ip,ip]}},
              {'rule':{'expr':expr,'comment':'@rg_26'}}]})
        details=[]
        self.assertEqual(ops.nft_summary(data,ip,details),(1,{'23':1},{'23'},{'23'},[9]))
        self.assertEqual(details,[(None,['23'],'3250000 bytes/second (26.000 Mbps)',9)])

    def test_packet_limit_not_mbps(self):
        details=[]
        ops.nft_summary(json.dumps({'nftables':[{'rule':{'expr':[{'limit':{
            'rate':26,'rate_unit':'packets','per':'second'}}]}}]}),details=details)
        self.assertEqual(details,[(None,[],'26 packets/second',None)])

    def test_legacy_gate(self):
        with patch.object(ops,'loaded',return_value=False),patch.object(ops,'read',return_value=''),patch.object(ops,'fetch',side_effect=FileNotFoundError),patch.object(ops,'command') as cmd:
            self.assertNotEqual(ops.nft_query('ip','relay_ul')[0],0)
            self.assertTrue(ops.legacy_report())
            cmd.assert_not_called()
        with patch.object(ops,'loaded',return_value=True),patch.object(ops,'read',return_value='filter\n'),patch.object(ops,'command',return_value=(0,':MV_RG_23 - [0:0]\n-A INPUT -j MV_RG_23\n','')) as cmd:
            self.assertFalse(ops.legacy_report())
            cmd.assert_called_once_with('iptables-legacy-save','-t','filter')
            self.assertIn('23 有跳轉',self.log.getvalue())

    def test_hy_and_json(self):
        hy='ignoreClientBandwidth: false\nbandwidth:\n  up: "23 mbps"\n  down: 26 Mbps\nother:\n  up: secret\n'
        self.assertEqual(ops.hy_fields(hy),[('ignoreClientBandwidth','false'),('bandwidth.up','23 mbps'),('bandwidth.down','26 Mbps')])
        self.assertEqual(ops.rates_from_json({'LimitConfig':{'SpeedLimit':'23','IgnoreClientBandwidth':True},
             'bandwidth':{'down':'26 Mbps'},'up':'private'}),[('speedlimit','23'),('ignoreclientbandwidth','true'),('bandwidth.down','26 Mbps')])
        for bad in [True,-1,'123\n','23 secret',float('inf'),10**500]:
            self.assertEqual(ops.rate_value(bad),ops.NA)

    def test_expired_agent(self):
        ip='192.0.2.11'
        st=json.dumps({'cfg':{'exp':1,'mode':'on','ips':{ip:26}},'applied':'false','err':'SECRET'})
        with patch.object(ops,'read',return_value=st),patch.object(ops,'nft_query',return_value=(1,'','未找到')),patch.object(ops,'legacy_report',return_value=False),patch.object(ops,'v2',return_value=False),patch.object(ops,'tc_report',return_value=False):
            self.assertEqual(ops.limits(ip),5)
        out=self.log.getvalue()
        self.assertIn('已過期',out)
        self.assertIn('自報套用 未確認',out)
        self.assertNotIn(ip,out)
        self.assertNotIn('SECRET',out)

    def test_class_rate_and_ceil(self):
        rows,missing=ops.tc_lines('class','class htb 1:10 root rate 23Mbit ceil 26Mbit\n Sent 100 bytes (dropped 4, overlimits 0)\nclass htb 1:25 root rate 9Mbit ceil 10Mbit\n')
        self.assertFalse(missing)
        self.assertEqual(rows,['htb 1:10 rate 23Mbit ceil 26Mbit 累計丟包 4','htb 1:25 rate 9Mbit ceil 10Mbit'])
        self.assertNotIn('1:20',str(rows))
        self.assertIn('police',str(ops.tc_lines('filter','filter parent ffff: police rate 16Mbit')))

    def test_tc_ifb_and_ingress(self):
        with patch.object(ops,'interfaces',return_value=['eth0','ifb0']),patch.object(ops,'command',return_value=(0,'qdisc clsact ffff: parent ffff:fff1','')) as cmd:
            self.assertFalse(ops.tc_report())
            self.assertEqual(cmd.call_count,10)
            self.assertIn(('tc','-s','filter','show','dev','ifb0','ingress'),[c.args for c in cmd.call_args_list])

    def test_short_and_large_transfers(self):
        for rc,raw in [(0,'200 4 3'),(0,'204 50000000 1'),(28,'200 50000001 3')]:
            with self.assertRaises(ValueError):
                ops.parse_transfer(rc,raw)
        self.assertEqual(ops.parse_transfer(0,'200 2097152 5',True),(2097152,5,False))

    def test_concurrent_wall_time(self):
        def transfer(upload):
            return (2097152,2,False) if upload else (39000000,12,True)
        with patch.object(ops.os,'access',return_value=True),patch.object(ops.os,'geteuid',return_value=1000),patch.object(ops,'transfer',side_effect=transfer),patch.object(ops.time,'monotonic',side_effect=[0,12,15,27,30,32]):
            self.assertEqual(ops.speed(),5)
        self.assertIn('下載單線  26.00 Mbps',self.log.getvalue())
        self.assertIn('下載四線合計  104.00 Mbps',self.log.getvalue())

    def test_no_root_speed(self):
        with patch.object(ops.os,'geteuid',return_value=0),patch.object(ops,'transfer') as task:
            self.assertEqual(ops.speed(),3)
            task.assert_not_called()

    def test_cli_no_tty(self):
        for cmd,expected in [([],2),(['unknown'],2),(['guard-off'],2),(['fix'],2),(['speed'],2),(['install',ops.sha(blob)],2),(['recover'],2)]:
            proc=subprocess.run(['/bin/bash',script,*cmd],input=b'\n',capture_output=True,timeout=2)
            self.assertEqual(proc.returncode,expected)

    def test_tc_statistics_not_caps(self):
        rows,_=ops.tc_lines('qdisc','qdisc fq 0: root refcnt 2\n Sent 1 bytes\n rate 26Mbit 894pps\n')
        self.assertEqual(rows,['fq 0:'])
        rows,_=ops.tc_lines('filter','filter protocol ip\n action order 1: police 0x1 rate 23Mbit burst 10Kb\n rate 26Mbit 1pps')
        self.assertIn('23Mbit',rows[0])
        self.assertNotIn('26Mbit',rows[0])

    def test_permissions_on_state(self):
        ops.directory(ops.STATE)
        ops.STATE.chmod(0o755)
        with self.assertRaises(ValueError):
            ops.manage('install',ops.sha(blob))
        self.assertFalse(ops.BIN.exists())

    def test_missing_curl(self):
        with patch.object(ops.os,'access',return_value=False),patch.object(ops.os,'geteuid',return_value=1000),patch.object(ops,'transfer') as task:
            self.assertEqual(ops.speed(),4)
            task.assert_not_called()

    def test_corrupt_pending_preserved(self):
        self.install()
        path=ops.STATE/'pending.json'
        path.write_bytes(b'{}')
        with self.assertRaises(ValueError):
            ops.manage('recover')
        self.assertEqual(path.read_bytes(),b'{}')
        self.assertEqual(ops.BIN.read_bytes(),blob)


    def test_recovery_with_low_capacity(self):
        self.install()
        original=ops.atomic
        def stop(p,*args):
            if p.name=='versions.json':
                raise KeyboardInterrupt()
            original(p,*args)
        with patch.object(ops,'atomic',side_effect=stop),self.assertRaises(KeyboardInterrupt):
            self.update()
        with patch.object(ops,'capacity',side_effect=ValueError('low')):
            self.assertEqual(ops.manage('recover'),0)
            self.assertEqual(ops.manage('rollback'),0)
            self.assertEqual(ops.BIN.read_bytes(),blob)
            self.assertEqual(ops.manage("rollback"),0)
            self.assertEqual(ops.BIN.read_bytes(),ops.SOURCE.read_bytes())

    def test_low_capacity_initial_rollback(self):
        self.install()
        with patch.object(ops,"capacity",side_effect=ValueError("low")):
            self.assertEqual(ops.manage('rollback'),0)
            self.assertFalse(ops.BIN.exists())

    def test_bad_tail(self):
        for tail in (b'\n',b'# leftover\n',b'OPS_PY\n'):
            with self.assertRaises(ValueError):
                ops.validate_script(blob+tail)

    def test_legacy_builtin(self):
        with patch.object(ops,'loaded',return_value=False),patch.object(ops,'read',return_value='filter\nCONFIG_NF_TABLES=y\n'),patch.object(ops,'command',return_value=(0,'','')):
            self.assertFalse(ops.legacy_report())
            self.assertEqual(ops.nft_query('ip6','relay_ul')[0],0)

    def test_complex_set(self):
        obj={'nftables':[{'set':{'name':'rg_23_v6','elem':[{'prefix':{'addr':'2001:db8::','len':64}},{'range':['192.0.2.1','192.0.2.2']},{}]}},{'rule':{'expr':[{'limit':{'rate':3250,'rate_unit':'kbytes','per':'second','inv':True,'burst':512}}]}}]}
        details=[];issues=[]
        r=ops.nft_summary(json.dumps(obj),'2001:db8::1',details,issues)
        self.assertEqual((r[1],r[2],len(issues)),({'23_v6':2},{'23_v6'},1))
        self.assertIn('26.624 Mbps',details[0][2])
        self.assertIn('over burst 512',details[0][2])

    def test_no_clsact(self):
        with patch.object(ops,'interfaces',return_value=['eth0']),patch.object(ops,'command',return_value=(0,'','')) as cmd:
            self.assertFalse(ops.tc_report())
            self.assertEqual(cmd.call_count,3)
        rows,_=ops.tc_lines('filter','filter flowid 1:10 mirred (Egress Redirect to device ifb0)')
        self.assertIn('1:10',rows[0])
        self.assertIn('ifb0',rows[0])

    def test_nodes(self):
        js=json.dumps({'Nodes':[{'NodeID':7,'DynamicSpeedLimitConfig':{'Limit':23}},{'NodeID':8,'SpeedLimit':26}]})
        with patch.object(ops,'read',side_effect=[js,'bandwidth: {up: "26 mbit", down: "23 mb/s"}']):
            self.assertFalse(ops.v2())
        for s in ('NodeID=7 dynamic.limit=23','NodeID=8 speedlimit=26','26 mbit','23 mb/s'):
            self.assertIn(s,self.log.getvalue())

    def test_unknown_uid(self):
        with patch.object(ops,'HOME',None):
            self.assertEqual(ops.main(['help']),0)
            self.assertEqual(ops.main(['record']),3)

    def test_fifo_and_missing(self):
        reason=[]
        p=ops.HOME/'fifo'
        self.assertIsNone(ops.read(p,10,reason))
        self.assertIn('未找到檔案',reason)
        os.mkfifo(p)
        self.assertIsNone(ops.read(p))
        with self.assertRaises(ValueError):
            ops.local_bytes(p)

    def test_term_cleanup(self):
        import signal
        prior=signal.signal(signal.SIGTERM,ops.interrupted)
        try:
            with patch.object(os,'fsync',side_effect=lambda fd:os.kill(os.getpid(),signal.SIGTERM)),self.assertRaises(KeyboardInterrupt):
                ops.atomic(ops.HOME/'tmp',b'123')
            self.assertFalse(list(ops.HOME.glob('.ops-*')))
        finally:
            signal.signal(signal.SIGTERM,prior)

    def test_service_missing(self):
        with patch.object(ops,'command',return_value=(4,'inactive','')),patch.object(ops,'read',return_value='1 2 3'),patch.object(ops,'sample',return_value={}):
            self.assertEqual(ops.system(),0)

    def test_compact_screen(self):
        ops.home(36,24,True)
        self.assertIn('限速來源',self.log.getvalue())
        self.assertLessEqual(len(self.log.getvalue().splitlines()),22)

    def test_home_widths(self):
        with patch.object(ops,'command',return_value=(0,'active','')):
            for w in (32,36,40,48,60,80,120):
                for large in (True,False):
                    buf=io.StringIO()
                    with contextlib.redirect_stdout(buf):
                        ops.home(w,24,large)
                    self.assertLessEqual(max(map(ops.width,buf.getvalue().splitlines())),w-1)
                    self.assertIn('按 2 核對規則',buf.getvalue())
                    self.assertNotIn('發現 1 條',buf.getvalue())

    def test_hk_boundary(self):
        for utc,pal in [('22:59',ops.DARK),('23:00',ops.LIGHT),('10:59',ops.LIGHT),('11:00',ops.DARK)]:
            t=ops.datetime.datetime.fromisoformat('2026-12-31T'+utc+':00+00:00')
            self.assertIs(ops.palette_at(t,'auto',(420,1140)),pal)
            self.assertIs(ops.palette_at(t,'dark',(420,1140)),ops.DARK)
            self.assertIs(ops.palette_at(t,'light',(420,1140)),ops.LIGHT)

    def test_custom_hours(self):
        hours=ops.light_hours('21:30-06:20')
        for hour,minute,pal in [(21,29,ops.DARK),(21,30,ops.LIGHT),(0,0,ops.LIGHT),(6,20,ops.DARK)]:
            self.assertIs(ops.palette_at(ops.datetime.datetime(2026,1,1,hour,minute,tzinfo=ops.ZONE),'auto',hours),pal)
        for bad in ('','25:00-07:00','08:00-08:00','12:60-14:30'):
            self.assertEqual(ops.light_hours(bad),(420,1140))

    def test_theme_refresh(self):
        with patch.object(ops,'PALETTE'),patch.object(ops,'THEME','dark'):
            ops.refresh_theme()
            self.assertIn('48;2;23;25;27',ops.style('x','text','true'))
            self.assertIn('40;97',ops.style('x','text','16'))
            ops.THEME='light'
            ops.refresh_theme()
            self.assertIn('48;2;255;251;238',ops.style('x','text','true'))
            self.assertIn('47;30',ops.style('x','text','16'))

    def test_modes(self):
        for m in ('16','256','true','none'):
            for key in ops.PALETTE:
                out=ops.style('測試',key,m)
                self.assertEqual('\033' in out,m!='none')
                self.assertEqual(ops.re.sub(r'\x1b\[[0-9;]*m','',out),'測試')
        with patch.dict(os.environ,{'NO_COLOR':'1'}):
            self.assertEqual(ops.mode(ops.sys.stdin),'none')

    def test_status_colours(self):
        for label,expected in [('未能確認','warn'),('限速來源','text'),('已儲存一筆','ok'),('權限不足','bad'),('UDP 緩衝錯誤  收 0','text')]:
            self.assertEqual(ops.classify(label),expected)

    def test_pages_navigation(self):
        with patch.object(ops,'dimensions',return_value=(31,8)),patch.object(ops,'prompt',side_effect=['','p','q']):
            ops.pages('限速來源','\n'.join(str(i) for i in range(10)),True)
        self.assertIn('2 / 3',self.log.getvalue())
        self.assertEqual(self.log.getvalue().count('1 / 3'),2)

    def test_guide_readonly(self):
        with patch.object(ops,'overview',return_value=[]),patch.object(ops,'prompt',side_effect=['8','q','0']),patch.object(ops,'manage') as change:
            self.assertEqual(ops.menu(),0)
            change.assert_not_called()
            self.assertFalse(ops.STATE.exists())

    def test_wrapping(self):
        for w in (31,35,39,47,59,79,99):
            for line in ['規則  '+'A'*64,'V2bX  未能確認','  中文'*40]:
                for parts in ops.blocks(line,w):
                    self.assertLessEqual(sum(ops.width(x) for x,r in parts),w)

    def test_low_sample_suppresses_pct(self):
        ops.stats({'sent':10,'retry':2,'pct':20.0})
        out=self.log.getvalue()
        self.assertIn('樣本不足',out)
        self.assertNotIn('20.0%',out)

    def test_udp_mem_errors(self):
        a={'UdpRcvbufErrors':0,'UdpSndbufErrors':0,'UdpMemErrors':1,'Udp6RcvbufErrors':0,'Udp6SndbufErrors':0,'Udp6MemErrors':2}
        b={'UdpRcvbufErrors':3,'UdpSndbufErrors':4,'UdpMemErrors':6,'Udp6RcvbufErrors':1,'Udp6SndbufErrors':0,'Udp6MemErrors':5}
        d=ops.diff(a,b)
        self.assertEqual((d['UdpMemErrors'],d['Udp6MemErrors']),(5,3))
        ops.stats(d)
        self.assertIn('記憶體 5',self.log.getvalue())
        self.assertIn('記憶體 3',self.log.getvalue())

    def test_transfer_handshake_subtracted(self):
        n,sec,trunc=ops.parse_transfer(0,'200 50000000 10.5 0.5')
        self.assertEqual((n,round(sec,3),trunc),(50000000,10.0,False))
        n2,sec2,trunc2=ops.parse_transfer(28,'200 26000000 12.0 2.0')
        self.assertEqual((n2,round(sec2,3),trunc2),(26000000,10.0,True))
        with self.assertRaises(ValueError):
            ops.parse_transfer(0,'200 50000000 10.0 -1.0')

    def test_history_iso8601_timestamp(self):
        ts=int(ops.datetime.datetime(2027,1,2,16,30,tzinfo=ops.ZONE).timestamp())
        with patch.object(ops,'records',return_value=[{'ts':ts,'pct':0.1,'busy':12.0,'steal':0.0,'free':512,'oom':0}]),patch.object(ops.time,'time',return_value=ts+60):
            self.assertEqual(ops.history(),0)
        self.assertIn('2027-01-02T16:30+08:00',self.log.getvalue())

    def test_cgroup_ram_and_container_env(self):
        with patch.object(ops,'read',side_effect=lambda p,m=4194304,r=None: '536870912\n' if 'memory.max' in str(p) else '1 2 3'):
            self.assertEqual(ops.cgroup_mem_limit(),512)
        with patch.object(ops,'sample',return_value={'MemTotal':8192}),patch.object(ops,'cgroup_mem_limit',return_value=512),patch.object(ops,'container_env',return_value=True),patch.object(ops,'command',return_value=(4,'inactive','')),patch.object(ops,'read',return_value='1 2 3'):
            ops.system()
        out=self.log.getvalue()
        self.assertIn('cgroup 上限 512 MiB',out)
        self.assertIn('容器',out)

    def test_bbr_three_states(self):
        self.assertEqual(ops.bbr_status('cubic bbr'),'已載入（可選）')
        self.assertEqual(ops.bbr_status(None),ops.NA)
        with patch.object(ops,'read',return_value='kernel/net/ipv4/tcp_bbr.ko.zst:\n'),patch.object(ops.Path,'is_dir',return_value=True):
            self.assertEqual(ops.bbr_status('cubic reno'),'模組可用（未載入）')
        with patch.object(ops,'read',return_value=''),patch.object(ops.Path,'is_dir',return_value=True):
            self.assertEqual(ops.bbr_status('cubic reno'),'核心未提供')

    def test_legacy_hashlimit_detected(self):
        raw=':INPUT ACCEPT [0:0]\n-A INPUT -m hashlimit --hashlimit-above 10/sec -j DROP\n-A INPUT -m limit --limit 5/s -j ACCEPT\n'
        with patch.object(ops,'read',return_value='filter\n'),patch.object(ops,'command',return_value=(0,raw,'')):
            self.assertFalse(ops.legacy_report())
        self.assertIn('偵測到 2 條 (limit/hashlimit)',self.log.getvalue())

    def test_ux_home_watch_and_numeric_cli(self):
        with patch.object(ops,'overview',return_value=[]),patch.object(ops,'prompt',side_effect=['w','q','0']),patch.object(ops,'watch',return_value=0) as w:
            self.assertEqual(ops.menu(),0)
            w.assert_called_once()
        with patch.object(ops,'limits',return_value=0) as lim,patch.object(ops,'system',return_value=0) as sys_fn:
            self.assertEqual(ops.main(['2']),0)
            self.assertEqual(ops.main(['7']),0)
            lim.assert_called_once()
            sys_fn.assert_called_once()
        buf=io.StringIO()
        with contextlib.redirect_stdout(buf):
            ops.home(80,24,False)
        self.assertIn('3 秒體檢與限速證據',buf.getvalue())
        self.assertIn('W ',buf.getvalue())

if __name__=='__main__':
    unittest.main(verbosity=2)
