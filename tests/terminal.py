import pexpect,os
for mode in ('16','256','true','none'):
 p=pexpect.spawn('/bin/bash',['vps-node-ops.sh'],dimensions=(32,32),env=dict(os.environ,TERM='xterm-256color',OPS_COLOR=mode),encoding='utf8',timeout=10)
 p.expect_exact('選擇')
 assert ('█' in p.before)==(mode!='none')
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
 print('PASS',mode,'32x32 PTY menu 1,2,7,4,8,0')
