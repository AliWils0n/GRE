#!/usr/bin/env bash
# Wilson GRE v3 - embedded Python 3.8+, no pip or remote includes
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
python3 -I -c 'import sys; payload=sys.stdin.read(); payload.rstrip().endswith("# END-WILSON-3") or sys.exit("Incomplete download"); exec(compile(payload,"gre.sh","exec"))' "$@" <<'GRE_PY'
import os, sys, json, re, ipaddress, shutil, subprocess, tempfile, signal
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from datetime import datetime, timezone

HEADER = r"""#!/usr/bin/env bash
# Wilson GRE v3 - embedded Python 3.8+, no pip or remote includes
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
python3 -I -c 'import sys; payload=sys.stdin.read(); payload.rstrip().endswith("# END-WILSON-3") or sys.exit("Incomplete download"); exec(compile(payload,"gre.sh","exec"))' "$@" <<'GRE_PY'
"""
LEGACY=Path('/etc/gre-simple')
DIR=Path('/etc/wilson-gre-v3')
CONFIG=DIR/'relay.json'
EXE=Path('/usr/local/sbin/wilson-gre-v3')
SERVICE='wilson-gre-v3.service'
UNIT=Path('/etc/systemd/system')/SERVICE
STATE=Path('/run/wilson-gre-v3.json')
OWNER='wilson-gre-v3'
OLD='gre-simple-v1'
MTU=1420
UNIT_TEXT="""[Unit]
Description=Wilson GRE v3 port relay
Wants=network-online.target
After=network-online.target network.target netfilter-persistent.service nftables.service ufw.service docker.service
StartLimitIntervalSec=0

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/wilson-gre-v3 --boot
ExecReload=/usr/local/sbin/wilson-gre-v3 --apply
ExecStop=/usr/local/sbin/wilson-gre-v3 --down
Restart=on-failure
RestartSec=15s
RestartPreventExitStatus=78
TimeoutStartSec=180
TimeoutStopSec=90

[Install]
WantedBy=multi-user.target
"""

def require(test, reason):
    if not test: raise ValueError(reason)

def run(*args, data=None, check=True, timeout=30):
    p=subprocess.run(list(map(str,args)),input=data,text=True,stdout=subprocess.PIPE,
                     stderr=subprocess.PIPE,timeout=timeout)
    if check and p.returncode:
        raise RuntimeError(' '.join(map(str,args))+': '+(p.stderr.strip() or str(p.returncode)))
    return p.stdout.strip() if check else p

def atomic(path, content, mode=0o600):
    path.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
    fd,tmp=tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd,'w') as f:
            os.fchmod(fd,mode)
            f.write(content)
            f.flush()
            os.fsync(fd)
        os.replace(tmp,path)
    finally:
        Path(tmp).unlink(missing_ok=True)

def ip4(v):
    a=ipaddress.IPv4Address(str(v))
    require(str(a)==v and 0<int(v.partition('.')[0])<224 and not a.is_loopback,
            'Invalid endpoint IPv4: '+str(v))
    return v

def ranges(s):
    out=[]
    for item in str(s).split(','):
        m=re.fullmatch(r'([1-9][0-9]{0,4})(?:[:-]([1-9][0-9]{0,4}))?',item.strip())
        require(m,'Invalid port or range: '+item)
        lo,hi=int(m[1]),int(m[2] or m[1])
        require(lo<=hi<=65535,'Invalid range: '+item)
        out.append((lo,hi))
    return sorted(out)

def groups(segments):
    result=[]; buf=[]; slots=0
    for lo,hi in segments:
        size=1 if lo==hi else 2
        if slots+size>15:
            result.append(','.join(buf)); buf=[]; slots=0
        buf.append(str(lo) if lo==hi else f'{lo}:{hi}')
        slots+=size
    if buf: result.append(','.join(buf))
    return result

def tunnel_name(i):
    return f'wilson{i}'

def validate(c):
    require(isinstance(c,dict) and c.get('role') in ('iran','foreign'),'Invalid role')
    iran=c['role']=='iran'
    local=ip4(c['local'])
    if iran and c['client']!='*': ip4(c['client'])
    admin=ranges(c['admin'])
    require(all(a==b for a,b in admin) and (22,22) in admin,'Include SSH 22 and all admin ports')
    require(isinstance(c['peers'],list) and 1<=len(c['peers'])<=(55 if iran else 1),'Invalid peer count')
    ids=set(); seen={local}; used=[]; result=[]
    for peer in c['peers']:
        i=peer['id']
        require(type(i) is int and 1<=i<=55 and i not in ids,'Use a unique tunnel ID 1..55')
        ids.add(i)
        remote=ip4(peer['ip'])
        require(remote not in seen and remote!=c.get('client'),'Duplicate or local peer IP')
        seen.add(remote)
        seg=ranges(peer['ports'])
        require(type(peer['udp']) is bool,'UDP must be true or false')
        for lo,hi in seg:
            require(not any(lo<=a<=hi for a,_ in admin),f'Tunnel {i}: management port inside {lo}-{hi}')
            for a,b,j in used:
                require(hi<a or lo>b,f'Overlapping ports {lo}-{hi} on IDs {j} and {i}')
            used.append((lo,hi,i))
        base=f'10.200.{199+i}.'
        result.append(dict(id=i,dev=tunnel_name(i),local=local,remote=remote,
                           inner=base+('2' if iran else '1'),other=base+('1' if iran else '2'),
                           subnet=base+'0/30',ports=groups(seg),proto=['tcp','udp'] if peer['udp'] else ['tcp']))
    for t in result:
        require(not any(ipaddress.ip_address(x) in ipaddress.ip_network(t['subnet'])
                for x in seen|({c['client']} if iran and c['client']!='*' else set())),
                'Public and inner networks overlap')
    return result

def prompt(q, default=''):
    with open('/dev/tty','w') as tty:
        tty.write(q+(' ['+str(default)+']' if default!='' else '')+': ')
        tty.flush()
    with open('/dev/tty','r') as tty:
        line=tty.readline()
        require(line,'Input closed')
        return line.strip() or str(default)

def legacy():
    path=LEGACY/'config.env'
    if not path.exists(): return {}
    values={}
    for line in path.read_text().splitlines():
        k,_,v=line.partition('=')
        values[k]=v
    iran=values.get('LOCATION')=='1'
    return dict(role='iran' if iran else 'foreign',
                local=values.get('IP_IRAN' if iran else 'IP_FOREIGN',''),
                client='*' if values.get('BIND_MODE')=='1' else values.get('CLIENT',''),
                admin=values.get('MANAGEMENT','22'),
                peers=[dict(id=1,ip=values.get('IP_FOREIGN' if iran else 'IP_IRAN',''),
                            ports=values.get('TUNNEL_PORTS',''),udp=values.get('UDP_TOO')=='y')])

def setup():
    old=json.loads(CONFIG.read_text()) if CONFIG.exists() else legacy()
    print('\n=== Wilson GRE 3 | IPv4 | MTU 1420 | auto-start ===')
    print('Use the same ID, ports and UDP setting on both ends. ID 1 matches v2.')
    role=prompt('1 = IRAN, 2 = FOREIGN', '2' if old.get('role')=='foreign' else '1')
    require(role in ('1','2'),'Choose 1 or 2')
    iran=role=='1'
    if old and (old['role']=='iran')!=iran: old={}
    local=ip4(prompt('This server IPv4',old.get('local','')))
    c=dict(local=local,role='iran' if iran else 'foreign',peers=[])
    if iran:
        c['client']=prompt('Client-facing IPv4 (* = all local IPs on WAN)',old.get('client') or local)
    admin=old.get('admin','22')
    ssh=os.environ.get('SSH_CONNECTION','').split()
    if len(ssh)==4 and ssh[-1].isdigit() and ssh[-1] not in admin.split(','): admin+=','+ssh[-1]
    c['admin']=prompt('Protected ports incl. SSH and admin panel',admin)
    prev=old.get('peers',[])
    n=int(prompt('Number of FOREIGN servers',len(prev) or 1)) if iran else 1
    require(1<=n<=55,'Use 1..55 servers')
    if n<len(prev): print('Removing peers after row',n,'from this host.')
    for idx in range(n):
        base=prev[idx] if idx<len(prev) else {}
        print(f'\n--- Tunnel {idx+1} of {n} ---')
        i=int(prompt('Tunnel ID (same on both sides)',base.get('id',idx+1)))
        remote=ip4(prompt(('FOREIGN' if iran else 'IRAN')+' outer IPv4',base.get('ip','')))
        ports=prompt('TCP ports, e.g. 7070,9090,20000-20999',base.get('ports',''))
        udp=prompt('UDP too? y/n','y' if base.get('udp') else 'n').lower()
        require(udp in ('y','n'),'Choose y or n')
        c['peers'].append(dict(id=i,ip=remote,ports=ports,udp=udp=='y'))
    show(c)
    require(prompt('Save, enable at boot and apply? y/n','n').lower()=='y','Cancelled')
    return c

def show(c):
    print(c['role'].upper(),c['local'],'client:',c.get('client','-'),'protected:',c['admin'])
    for t in validate(c):
        print(f"ID {t['id']}  {t['dev']}  {t['inner']} -> {t['other']}  peer {t['remote']}  "
              +'/'.join(t['proto'])+' '+','.join(t['ports']))

def ipjson(*args):
    return json.loads(run('ip','-j','-4',*args) or '[]')

def links():
    return {v['ifname']:v for v in json.loads(run('ip','-j','-d','link','show'))}

def prepare(c,ts):
    devices=links()
    addresses={a['local']:v['ifname'] for v in ipjson('addr','show') for a in v.get('addr_info',[])}
    for addr in [c['local'],c.get('client','*')]:
        if addr!='*' and addr not in addresses: raise RuntimeError(f'Waiting for local IP {addr}')
    client=addresses.get(c.get('client','*'),addresses[c['local']])
    require(re.fullmatch(r'[A-Za-z0-9_.-]{1,15}',client),'Unsafe WAN name')
    routes=ipjson('route','show','table','main')
    for t in ts:
        dev=t['dev']
        require(t['remote'] not in addresses,'Peer is a local IP')
        route=ipjson('route','get',t['remote'],'from',t['local'])
        if not route or route[0].get('dev')!=addresses[t['local']]:
            raise RuntimeError('No matching WAN route to '+t['remote'])
        t['wan']=addresses[t['local']]
        t['clientdev']=client
        require(re.fullmatch(r'[A-Za-z0-9_.-]{1,15}',t['wan']),'Unsafe interface name')
        require(dev not in devices or owned(dev,devices[dev]),f'{dev} belongs to another service')
        for r in routes:
            dst=r.get('dst','default')
            if dst=='default' or r.get('dev')==dev: continue
            if r.get('dev')=='vatan-m2' and owned('vatan-m2',devices.get('vatan-m2',{})): continue
            if ipaddress.ip_network(dst,strict=False).overlaps(ipaddress.ip_network(t['subnet'])):
                raise ValueError(f"{t['subnet']} overlaps route {dst} on {r.get('dev')}")
        mtu=devices[t['wan']]['mtu']
        require(mtu>=MTU+24,'WAN MTU too small for 1420-byte GRE payload')
    if c['role']=='iran':
        for line in run('ss','-Hlnpt').splitlines():
            if 'sshd' in line:
                port=line.split()[3].rsplit(':',1)[-1]
                if port.isdigit():
                    require(not any(a<=int(port)<=b for p in c['peers'] for a,b in ranges(p['ports'])),
                            'SSH listener in forwarded ports: '+port)

def owned(dev,link):
    alias=link.get('ifalias')
    return (link.get('linkinfo',{}).get('info_kind')=='gre' and
            ((alias==OLD and dev=='vatan-m2') or
             (alias==OWNER and dev in [tunnel_name(i) for i in range(1,56)])))

def endpoint_matches(t,link):
    d=link.get('linkinfo',{}).get('info_data',{})
    return all(d.get(k)==t[k] for k in ('local','remote'))


CHAINS={'filter':{'WGR3_IN':'INPUT','WGR3_FW':'FORWARD'},
        'mangle':{'WGR3_PRE':'PREROUTING','WGR3_POST':'POSTROUTING'},
        'nat':{'WGR3_DST':'PREROUTING','WGR3_SRC':'POSTROUTING'}}
V2={'filter':{'VGS_INPUT':'INPUT','VGS_FWD':'FORWARD'},
    'mangle':{'VGS_MSS_IN':'PREROUTING','VGS_MSS_OUT':'POSTROUTING','VGS_DROP':'PREROUTING'},
    'nat':{'VGS_DNAT':'PREROUTING','VGS_SNAT':'POSTROUTING'}}

def rules(c,ts):
    r={chain:[] for d in CHAINS.values() for chain in d}
    ins,fw,pre,post,dst,src=r.values()
    iran=c['role']=='iran'
    for t in ts:
        ins.append(f"-i {t['wan']} -p 47 -s {t['remote']} -d {t['local']} -j ACCEPT")
        if iran: dst.append(f"-s {t['remote']} -j RETURN")
    for t in ts:
        pre.append(f"-i {t['wan']} -p 47 -s {t['remote']} -d {t['local']} -j RETURN")
    pre.append(f"-p 47 -d {c['local']} -j DROP")
    if iran:
        for proto in ('tcp','udp'):
            for block in groups(ranges(c['admin'])):
                dst.append(f'-p {proto} -m multiport --dports {block} -j RETURN')
    for t in ts:
        dev,wan,me,peer=t['dev'],t['clientdev'],t['inner'],t['other']
        match='-m addrtype --dst-type LOCAL' if c.get('client','*')=='*' else '-d '+c['client']
        orig='' if c.get('client','*')=='*' else ' --ctorigdst '+c['client']
        pre.append(f'-i {dev} ! -s {peer} -j DROP')
        if not iran: pre.append(f'-i {dev} ! -d {me} -j DROP')
        pre.append(f'-i {dev} -m conntrack --ctstate INVALID -j DROP')
        mss=MTU-40
        clamp=f'-p tcp --tcp-flags SYN,RST SYN -m tcpmss --mss {mss+1}:65535 -j TCPMSS --set-mss {mss}'
        pre.append(f'-i {dev} '+clamp)
        post.append(f'-o {dev} '+clamp)
        inner=f'-i {dev} -s {peer} -d {me}'
        ins.extend([inner+' -p icmp -j ACCEPT',inner+' -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT'])
        for proto in t['proto']:
            for block in t['ports']:
                service=f'-p {proto} -m multiport --dports {block}'
                if iran:
                    dst.append(f'-i {wan} {match} {service} -j DNAT --to-destination {peer}')
                    natmatch=f'-o {dev} -d {peer} {service} -m conntrack --ctstate DNAT --ctdir ORIGINAL{orig}'
                    fw.append(f'-i {wan} {natmatch} -j ACCEPT')
                    src.append(f'{natmatch} -j SNAT --to-source {me}')
                else:
                    ins.append(f'{inner} {service} -j ACCEPT')
        ins.append(f'-i {dev} -j DROP')
        if iran:
            fw.append(f'-i {dev} -o {wan} -s {peer} -m conntrack --ctstate ESTABLISHED,RELATED --ctdir REPLY{orig} -j ACCEPT')
        fw.extend([f'-i {dev} -j DROP',f'-o {dev} -j DROP'])
    return r

def snapshot(table,filter_lines):
    lines=run('iptables','-w','10','-t',table,'-S').splitlines()
    chains={line.split()[1] for line in lines if line.startswith('-N ')}
    jumps=[]; saved={}
    for mapping,tag in [(CHAINS[table],OWNER),(V2[table],OLD)]:
        for ch,hook in mapping.items():
            if ch not in chains: continue
            body=[s for s in lines if s.startswith('-A '+ch+' ')]
            refs=[s for s in lines if re.search(r' -(j|g) '+ch+r'($| )',s)]
            expected=f'-A {hook} -m comment --comment {tag} -j {ch}'
            require(all(s.replace('"','')==expected for s in refs),'Foreign reference to '+ch)
            if not refs and tag==OWNER:
                proof=read_state().get('fw',{}).get(table,[{}])[0].get(ch)
                require(proof is not None and (not body or proof==body),'Unmarked chain: '+ch)
            elif not refs:
                # v2 created three empty, unhooked chains on FOREIGN.
                require(tag==OLD and not body and ch in ('VGS_DNAT','VGS_SNAT','VGS_FWD')
                        and any(s.replace('"','').endswith('--comment '+OLD+' -j VGS_INPUT')
                                for s in filter_lines),'Unmarked chain: '+ch)
            jumps.extend([expected]*len(refs))
            saved[ch]=body
    return saved,jumps

def snapshots():
    filter_lines=run('iptables','-w','10','-t','filter','-S').splitlines()
    return {table:snapshot(table,filter_lines) for table in CHAINS}

def desired(table,r):
    bodies={}; jumps=[]
    for ch,hook in CHAINS[table].items():
        if not r.get(ch): continue
        bodies[ch]=[f'-A {ch} '+s for s in r[ch]]
        jumps.append(f'-A {hook} -m comment --comment {OWNER} -j {ch}')
    return bodies,jumps

def transaction(table,before,after):
    old,hooks=before
    new,targets=after
    if not old and not new: return ''
    lines=['*'+table]
    lines+=['-D '+h[3:] for h in hooks]
    lines+=['-F '+ch for ch in old]
    lines+=['-X '+ch for ch in old if ch not in new]
    lines+=['-N '+ch for ch in new if ch not in old]
    for body in new.values(): lines.extend(body)
    for h in targets:
        # Keep the existing filter policy and bans ahead of service grants.
        lines.append(('-I '+h[3:]) if table=='nat' else h)
    return '\n'.join(lines+['COMMIT',''])

def restore(data,test=False):
    if data:
        run('iptables-restore','-w','10','--noflush',*(['--test'] if test else []),data=data)


def delete_owned(dev):
    link=links().get(dev)
    if link and owned(dev,link): run('ip','link','del','dev',dev)

def create_link(t):
    dev=t['dev']
    run('ip','link','add','name',dev,'type','gre','local',t['local'],'remote',t['remote'],'ttl',255)
    try:
        run('ip','link','set','dev',dev,'alias',OWNER)
        run('ip','-4','addr','add',t['inner']+'/30','dev',dev)
        run('ip','link','set','dev',dev,'mtu',MTU,'txqueuelen',1000,'up')
        if shutil.which('tc'):
            run('tc','qdisc','replace','dev',dev,'root','fq_codel',check=False)
    except BaseException:
        run('ip','link','del','dev',dev)
        raise

def recreate(dev,link,addr):
    d=link['linkinfo']['info_data']
    run('ip','link','add','name',dev,'type','gre','local',d['local'],'remote',d['remote'],'ttl',d.get('ttl',255))
    run('ip','link','set','dev',dev,'alias',link['ifalias'])
    for a in addr:
        run('ip','-4','addr','add',a,'dev',dev)
    run('ip','link','set','dev',dev,'mtu',link['mtu'],'up' if 'UP' in link['flags'] else 'down')
    if link.get('qdisc')=='fq_codel' and shutil.which('tc'):
        run('tc','qdisc','replace','dev',dev,'root','fq_codel',check=False)

def addr_list(dev):
    return [f"{a['local']}/{a['prefixlen']}" for v in ipjson('addr','show','dev',dev)
            for a in v.get('addr_info',[])]

def read_state():
    return json.loads(STATE.read_text()) if STATE.exists() else {}

def forwarding(dev):
    require(re.fullmatch(r'[A-Za-z0-9_.-]{1,15}',dev) and dev not in ('.','..'),'Invalid device')
    return Path('/proc/sys/net/ipv4/conf')/dev/'forwarding'

def set_forward(path,value,undo):
    if not path.exists(): raise RuntimeError(f'Missing {path}')
    prev=path.read_text().strip()
    if prev!=value:
        path.write_text(value+'\n')
        undo.callback(path.write_text,prev+'\n')
        require(path.read_text().strip()==value,f'Failed to set {path}')

def check_legacy(snap):
    old=any(set(bodies)&set(V2[t]) for t,(bodies,_) in snap.items())
    if old:
        require((LEGACY/'config.env').is_file() or owned('vatan-m2',links().get('vatan-m2',{})),
                'Found unknown v2 rules. Inspect before migration.')
    return old

def apply(c=None):
    ts=validate(c) if c else []
    if c: prepare(c,ts)
    current=snapshots()
    if c: check_legacy(current)
    else:
        for table,(body,jumps) in list(current.items()):
            current[table]=({k:v for k,v in body.items() if k in CHAINS[table]},
                            [j for j in jumps if OWNER in j])
    r=rules(c,ts) if c else {}
    target={table:desired(table,r) for table in CHAINS}
    changes={k:transaction(k,current[k],target[k]) for k in CHAINS}
    for cmd in changes.values(): restore(cmd,True)
    state=read_state()
    previous=state.get('forwarding',{})
    wanted={t['dev']:t for t in ts}
    keep=set()
    with ExitStack() as undo:
        def commit(table):
            if changes[table]:
                restore(changes[table])
                undo.callback(restore,transaction(table,target[table],current[table]))
        if not c: commit('nat')
        for dev,link in links().items():
            if not owned(dev,link) or (not c and link['ifalias']==OLD): continue
            t=wanted.get(dev)
            addresses=addr_list(dev)
            if (t and endpoint_matches(t,link) and addresses==[t['inner']+'/30']
                    and link['mtu']==MTU and 'UP' in link['flags']):
                keep.add(dev)
                continue
            delete_owned(dev)
            undo.callback(recreate,dev,link,addresses)
        for dev,t in wanted.items():
            if dev not in keep:
                create_link(t)
                undo.callback(delete_owned,dev)
            route=ipjson('route','get',t['other'],'from',t['inner'])
            require(route and route[0].get('dev')==dev,'Inner route not via '+dev)
        commit('mangle')
        commit('filter')
        enabled={}
        if c and c['role']=='iran':
            client=ts[0]['clientdev']
            for dev in [client,*wanted]:
                path=forwarding(dev)
                if dev==client and (dev in previous or path.read_text().strip()=='0'):
                    enabled[dev]='0'
                set_forward(path,'1',undo)
        for dev,val in previous.items():
            path=forwarding(dev)
            if dev not in enabled and path.exists() and val=='0' and path.read_text().strip()=='1':
                set_forward(path,'0',undo)
        if c:
            commit('nat')
            actual=snapshots()
            atomic(STATE,json.dumps(dict(forwarding=enabled,clientdev=ts[0]['clientdev'],config=c,fw=actual)))
        else: STATE.unlink(missing_ok=True)
        undo.pop_all()
    if c: show(c)
    else: print('Wilson GRE stopped.')

def load():
    require(CONFIG.is_file(),'Run setup first.')
    result=json.loads(CONFIG.read_text())
    validate(result)
    return result

def system(*args,check=True):
    return run('systemctl',*args,check=check,timeout=210)

def active(name):
    return system('is-active','--quiet',name,check=False).returncode==0

def locked():
    import fcntl
    lock=open('/run/gre-simple.lock','a')
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    return lock

def save_undo(path,undo,mode):
    if path.exists(): undo.callback(atomic,path,path.read_text(),mode)
    else: undo.callback(path.unlink,missing_ok=True)


def install(c):
    require(Path('/run/systemd/system').is_dir(),'This installer requires systemd.')
    old='gre-simple.service'
    previously_active=active(SERVICE)
    previous_enable=system('is-enabled','--quiet',SERVICE,check=False).returncode==0
    v2_active=active(old)
    v2_enabled=system('is-enabled','--quiet',old,check=False).returncode==0
    if v2_active or v2_enabled:
        require('ExecStart=/usr/local/sbin/gre-simple.sh --apply' in system('cat',old),
                'Unexpected legacy service definition')
    if UNIT.exists(): require('Description=Wilson GRE v3' in UNIT.read_text(),'Unit name collision')
    if EXE.exists(): require(EXE.read_text().startswith('#!/usr/bin/env bash\n# Wilson GRE v3'),'Binary name collision')
    with locked():
        existing=snapshots()
        check_legacy(existing)
        preview=validate(c)
        prepare(c,preview)
        planned=rules(c,preview)
        for table in CHAINS:
            restore(transaction(table,existing[table],desired(table,planned)),True)
    with ExitStack() as undo:
        if v2_enabled:
            system('disable',old)
            undo.callback(system,'enable',old)
        if v2_active:
            system('stop',old)
            undo.callback(system,'start',old)
        undo.callback(system,'daemon-reload')
        for path,body,mode in [(CONFIG,json.dumps(c,indent=2)+'\n',0o600),
                               (EXE,HEADER+payload+'GRE_PY\n',0o700),(UNIT,UNIT_TEXT,0o644)]:
            save_undo(path,undo,mode)
            atomic(path,body,mode)
        system('daemon-reload')
        if not previous_enable: undo.callback(system,'disable',SERVICE,check=False)
        system('enable',SERVICE)
        require(system('is-enabled','--quiet',SERVICE,check=False).returncode==0,'Boot enable failed')
        if not previously_active: undo.callback(system,'stop',SERVICE,check=False)
        system('reset-failed',SERVICE,check=False)
        system('reload' if previously_active else 'start',SERVICE)
        require(active(SERVICE),'Service not active. Check journalctl -u '+SERVICE)
        undo.pop_all()
    print('Saved and enabled:',SERVICE,'|',EXE,'--status')
    if (LEGACY/'sysctl.state').exists():
        print('Old v2 runtime sysctls may persist until reboot. No global setting overwritten.')

def status(c):
    ts=validate(c)
    state=read_state()
    ok=state.get('config')==c
    if c['role']=='iran':
        clientdev=state.get('clientdev')
        if not clientdev or number(forwarding(clientdev))!=1:
            ok=False
            print('CHECK WAN FORWARDING')
    print('Wilson GRE v3 | service:',system('is-active',SERVICE,check=False).stdout.strip(),
          '| boot:',system('is-enabled',SERVICE,check=False).stdout.strip())
    show(c)
    devices=links()
    for t in ts:
        dev=t['dev']
        link=devices.get(dev,{})
        good=owned(dev,link) and endpoint_matches(t,link) and 'UP' in link['flags'] and (
              link['mtu']==MTU and t['inner']+'/30' in addr_list(dev))
        if good:
            route=ipjson('route','get',t['other'],'from',t['inner'])
            good=bool(route and route[0].get('dev')==dev)
        if good and c['role']=='iran':
            good=forwarding(dev).read_text().strip()=='1'
        print(dev,'OK' if good else 'CHECK LINK')
        ok=ok and good
    actual=json.loads(json.dumps(snapshots()))
    if actual!=state.get('fw'):
        print('CHECK FIREWALL: missing or changed Wilson rules')
        ok=False
    for dev in state.get('forwarding',{}):
        if not forwarding(dev).exists() or forwarding(dev).read_text().strip()!='1':
            print('CHECK FORWARDING:',dev)
            ok=False
    print('Local resources OK. Use --diagnostics to check peers.' if ok else 'DEGRADED')
    return ok

def number(path):
    try: return int(Path(path).read_text())
    except (ValueError,OSError): return None

def counters(devs):
    values={}
    for dev in devs:
        for name in ('rx_bytes','tx_bytes','rx_errors','tx_errors','rx_dropped','tx_dropped'):
            values[dev+'.'+name]=number('/sys/class/net/'+dev+'/statistics/'+name)
    if shutil.which('nstat'):
        for line in run('nstat','-az',check=False).stdout.splitlines():
            parts=line.split()
            if len(parts)>1 and parts[0] in ('TcpRetransSegs','TcpOutSegs','TcpExtTCPTimeouts','IpReasmFails','IpFragFails','IpOutDiscards','TcpExtTCPBacklogDrop'):
                values[parts[0]]=int(parts[1])
    if shutil.which('conntrack'):
        for line in run('conntrack','-S',check=False).stdout.splitlines():
            for key,n in re.findall(r'\b(drop|early_drop|insert_failed)=(\d+)',line):
                values['ct.'+key]=values.get('ct.'+key,0)+int(n)
    return values

MONITOR='wilson-gre-v3-stats'

def sample(c):
    devs={t['dev'] for t in validate(c)}
    state=read_state()
    if state.get('clientdev'): devs.add(state['clientdev'])
    for item in ipjson('addr','show'):
        if any(a.get('local')==c['local'] for a in item.get('addr_info',[])):
            devs.add(item['ifname'])
    stats=counters(devs)
    stats['utc']=datetime.now(timezone.utc).isoformat(timespec='seconds')
    for k in ('count','max'):
        stats['conntrack_'+k]=number('/proc/sys/net/netfilter/nf_conntrack_'+k)
    stats['load1']=Path('/proc/loadavg').read_text().split()[0]
    if shutil.which('tc'):
        for dev in sorted(devs):
            p=run('tc','-j','-s','qdisc','show','dev',dev,check=False)
            try:
                for q in json.loads(p.stdout):
                    if q.get('root'):
                        for k in ('drops','backlog','qlen'):
                            if k in q: stats[dev+'.q_'+k]=q[k]
            except ValueError: pass
    print(json.dumps(stats,sort_keys=True,separators=(',',':')))

def monitor(action):
    if action=='--monitor-on':
        if not active(MONITOR+'.timer'):
            run('systemd-run','--unit='+MONITOR,'--on-active=5s','--on-unit-active=5min',
                '--timer-property=AccuracySec=5s',str(EXE),'--sample')
        print('Recording every 5 minutes until reboot or --monitor-off. Read with --history')
    elif action=='--monitor-off':
        if active(MONITOR+'.timer'): system('stop',MONITOR+'.timer')
        print('Monitoring stopped.')
    else:
        p=run('journalctl','--no-pager','-o','cat','-u',MONITOR+'.service','-b','-n','2000')
        entries=[]
        for line in p.splitlines():
            if line.startswith('{'):
                try: entries.append(json.loads(line))
                except ValueError: pass
        if len(entries)<2:
            print('Need two samples. Enable --monitor-on and wait at least 6 minutes.')
            return
        print('UTC | load1 | conntrack | counter changes since previous sample | queue now')
        for prev,cur in list(zip(entries,entries[1:]))[-72:]:
            changes=[]
            for key,v in cur.items():
                if key in ('load1','utc','conntrack_count','conntrack_max'): continue
                if key.endswith(('.q_backlog','.q_qlen')):
                    if v: changes.append(f'{key}={v}')
                elif isinstance(v,int) and isinstance(prev.get(key),int):
                    delta=v-prev[key]
                    if delta: changes.append(key+'='+('reset' if delta<0 else str(delta)))
            print(cur['utc'],cur['load1'],str(cur.get('conntrack_count'))+'/'+str(cur.get('conntrack_max')),' '.join(changes))

def diagnostics(c,tid):
    ts=[t for t in validate(c) if tid is None or t['id']==tid]
    require(ts,'No such ID')
    require(shutil.which('ping'),'Install iputils-ping for --diagnostics')
    print(datetime.now(timezone.utc).isoformat(),'host load:',Path('/proc/loadavg').read_text().strip())
    print('conntrack count/max:',*[number('/proc/sys/net/netfilter/nf_conntrack_'+s) for s in ('count','max')])
    tasks=[]; devs=set()
    if c['role']=='iran' and read_state().get('clientdev'):
        devs.add(read_state()['clientdev'])
    for t in ts:
        devs.add(t['dev'])
        rt=run('ip','-4','route','get',t['remote'],'from',t['local'],check=False)
        m=re.search(r'\bdev (\S+)',rt.stdout)
        if m: devs.add(m[1])
        tasks.extend([(t['dev']+' direct',t['local'],t['remote'],56),
                      (t['dev']+' GRE',t['inner'],t['other'],56),
                      (t['dev']+' GRE DF',t['inner'],t['other'],MTU-28)])
    print('Probing in parallel, ~20 seconds per batch...',flush=True)
    before=counters(devs)
    def probe(task):
        label,source,dest,size=task
        p=run('ping','-4','-n','-q','-I',source,'-M','do','-s',size,'-c','20','-W','2','-w','23',dest,
              check=False,timeout=27)
        return label+' '+dest+' | '+' '.join((p.stdout or p.stderr).splitlines()[-2:])
    with ThreadPoolExecutor(max_workers=12) as pool:
        for line in pool.map(probe,tasks): print(line,flush=True)
    after=counters(devs)
    print('Counter deltas (TCP and conntrack are host-wide):')
    for key in sorted(before.keys() & after.keys()):
        if before[key] is not None and after[key] is not None:
            print(key,after[key]-before[key])
    print('conntrack count after:',number('/proc/sys/net/netfilter/nf_conntrack_count'))
    for dev in sorted(devs):
        if shutil.which('tc'): print(run('tc','-s','qdisc','show','dev',dev,check=False).stdout.strip())
    for line in run('journalctl','-k','-b','--since','1 hour ago','--no-pager','-n','500',check=False).stdout.splitlines():
        if re.search('conntrack.*full|oom-kill|NETDEV WATCHDOG',line,re.I): print(line)


def main():
    arg=sys.argv[1] if len(sys.argv)>1 else 'setup'
    if arg in ('--help','-h'):
        print('Wilson GRE v3 | setup | --status | --diagnostics [ID] | --apply | --stop | --start | --restart | --uninstall | --check FILE | --monitor-on | --history | --monitor-off')
        return
    if arg=='--check':
        show(json.loads(Path(sys.argv[2]).read_text()))
        return
    require(os.geteuid()==0,'Run as root')
    for exe in ['ip','ss','iptables','iptables-restore','systemctl']:
        require(shutil.which(exe),'Missing: '+exe)
    if arg=='setup':
        import fcntl
        with open('/run/wilson-gre-v3.install.lock','a') as lock:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
            install(setup())
    elif arg in ('--start','--restart'):
        system('restart' if arg=='--restart' else 'start',SERVICE)
    elif arg in ('--stop','--uninstall','remove'):
        if UNIT.exists(): system('stop',SERVICE)
        with locked(): apply()
        if arg!='--stop':
            monitor('--monitor-off')
            if UNIT.exists(): system('disable',SERVICE)
            for path in (UNIT,EXE,CONFIG): path.unlink(missing_ok=True)
            system('daemon-reload')
            print('Removed Wilson GRE v3. Legacy backups retained.')
    elif arg=='--sample':
        sample(load())
    elif arg in ('--monitor-on','--monitor-off','--history'):
        monitor(arg)
    elif arg=='--diagnostics':
        diagnostics(load(),int(sys.argv[2]) if len(sys.argv)>2 else None)
    elif arg=='--status':
        if not status(load()): sys.exit(1)
    elif arg in ('--boot','--apply','--down'):
        with locked():
            if arg=='--down': apply()
            else: apply(load())
    else: raise ValueError('Unknown option. See --help')

if __name__=='__main__':
    def interrupted(*args):
        raise KeyboardInterrupt
    for sig in (getattr(signal,"SIGHUP",signal.SIGINT),signal.SIGTERM): signal.signal(sig,interrupted)
    try: main()
    except (ValueError,TypeError,KeyError,IndexError) as e:
        print('Configuration error:',e,file=sys.stderr)
        sys.exit(78)
    except (RuntimeError,OSError,subprocess.TimeoutExpired,KeyboardInterrupt) as e:
        print('Wilson GRE error:',e or 'interrupted',file=sys.stderr)
        print('Check: journalctl -u wilson-gre-v3 -b -n 40 --no-pager',file=sys.stderr)
        sys.exit(1)
# END-WILSON-3
GRE_PY
