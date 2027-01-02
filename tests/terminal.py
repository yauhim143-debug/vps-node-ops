import pexpect,os,subprocess
for mode in ('16','256','true','none'):
 p=pexpect.spawn('/bin/bash',['vps-node-ops.sh'],dimensions=(32,32),env=dict(os.environ,TERM='xterm-256color',OPS_COLOR=mode),encoding='utf8',timeout=10)
 p.expect_exact('選擇')
 assert '█' not in p.before
 p.sendline('a')
 p.expect_exact('選擇')
 assert ('█' in p.before)==(mode!='none')
 p.sendline('a')
 p.expect_exact('選擇')
 for label in ['淺色','深色','自動']:
  p.sendline('t')
  p.expect_exact(label)
  p.expect_exact('選擇')
 for key in ['1','2','7','4','8']:
  p.sendline(key)
  p.expect_exact('Q 返回')
  p.sendline('q')
  p.expect_exact('選擇')
 p.sendline('0')
 p.expect(pexpect.EOF)
 assert p.before.endswith(chr(27)+'[0m')==(mode!='none')
 p.close()
 assert p.exitstatus==0
 print('PASS',mode,'32x32 PTY compact/wide/theme/menu 1,2,7,4,8,0')

for rows,cols,expect_desc in [(24,36,False),(24,80,True)]:
 p=pexpect.spawn('/bin/bash',['vps-node-ops.sh'],dimensions=(rows,cols),env=dict(os.environ,TERM='xterm-256color',OPS_COLOR='true'),encoding='utf8',timeout=10)
 p.expect_exact('選擇')
 assert ('3 秒體檢與限速證據' in p.before)==expect_desc
 assert 'W ' in p.before
 p.sendline('w')
 p.expect_exact('Q 返回')
 p.sendline('q')
 p.expect_exact('選擇')
 p.sendline('0')
 p.expect(pexpect.EOF)
 p.close()
 assert p.exitstatus==0
 print('PASS',f'{cols}x{rows}','PTY flat-desc='+str(expect_desc),'W-shortcut')

for arg,valid_rc in [('help',(0,)),('1',(0,5)),('2',(0,5)),('4',(0,)),('7',(0,5)),('w',(0,5))]:
 r=subprocess.run(['/bin/bash','vps-node-ops.sh',arg],capture_output=True,timeout=20)
 assert r.returncode in valid_rc, (arg,r.returncode)
print('PASS CLI one-click shortcuts help,1,2,4,7,w')
