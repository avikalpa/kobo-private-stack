#!/usr/bin/env python3
"""Conservative local/SSH reading-folder reconciliation. See sync/README.md."""
import argparse, contextlib, ctypes, fcntl, hashlib, json, os, shlex, sqlite3, subprocess, sys, tempfile, time, socket, stat
from pathlib import Path, PurePosixPath
from reconcile import plan

EXT={'.epub','.pdf','.djvu','.cbz','.fb2','.txt','.md','.html','.htm'}
def safe(p, *, allow_sidecar=False):
    if not p or p.startswith('/') or any(c in p for c in '\n\r\x00\\'): return False
    parts=p.split('/')
    return all(x not in ('','.','..') and not x.startswith('.') and not x.endswith((' ', '.')) and not any(c in '<>:"|?*' or ord(c)<32 for c in x) and (allow_sidecar or not x.lower().endswith('.sdr')) for x in parts)
def sha(path):
    h=hashlib.sha256()
    with open(path,'rb') as f:
        for chunk in iter(lambda:f.read(1024*1024),b''): h.update(chunk)
    return h.hexdigest()
def sidecar(path): return str(PurePosixPath(path).with_suffix('.sdr'))
def call(cmd, **kw): return subprocess.run(cmd, check=True, **kw)
def q(value): return shlex.quote(str(value))
def inventory_local(root):
    out={}
    for parent, dirs, files in os.walk(root, followlinks=False):
        dirs[:]=[d for d in dirs if not d.startswith('.') and not d.lower().endswith('.sdr') and not (Path(parent)/d).is_symlink()]
        for name in files:
            f=Path(parent)/name; rel=f.relative_to(root).as_posix()
            if f.suffix.lower() in EXT and f.is_file() and not f.is_symlink():
                if not safe(rel): raise ValueError('unsupported reading filename: '+rel)
                out[rel]=sha(f)
    return out

class Local:
    def __init__(self, root):
        self.root=Path(root).resolve(strict=True)
        if not self.root.is_dir(): raise ValueError('root not directory')
    def inventory(self): return inventory_local(self.root)
    def sidecar_occupied(self, rel):
        p=self.path(sidecar(rel)); return p.exists() or p.is_symlink()
    def open_read(self, rel): return open(self.path(rel), 'rb')
    def path(self, rel):
        if not safe(rel, allow_sidecar=rel.lower().endswith('.sdr')): raise ValueError('unsafe path')
        p=self.root
        for part in rel.split('/'):
            p=p/part
            if p.is_symlink(): raise ValueError('symlink in path')
        return p
    def mkdir(self, rel):
        if not safe(rel): raise ValueError('unsafe path')
        parent=self.root
        for component in rel.split('/')[:-1]:
            parent=parent/component
            try: mode=parent.lstat().st_mode
            except FileNotFoundError:
                parent.mkdir()
                mode=parent.lstat().st_mode
            if not stat.S_ISDIR(mode): raise ValueError('destination parent is not a real directory')
    def rename(self, src, dst):
        lib=ctypes.CDLL(None,use_errno=True)
        f=lib.renameat2; f.argtypes=[ctypes.c_int,ctypes.c_char_p,ctypes.c_int,ctypes.c_char_p,ctypes.c_uint]
        if f(-100,os.fsencode(src),-100,os.fsencode(dst),1):
            e=ctypes.get_errno(); raise OSError(e,os.strerror(e))
    def move(self, src, dst, digest):
        a,b=self.path(src),self.path(dst); self.mkdir(dst)
        if not a.is_file() or sha(a)!=digest or b.exists(): raise RuntimeError('move precondition failed')
        sa,sb=self.path(sidecar(src)),self.path(sidecar(dst))
        if sb.exists() or sb.is_symlink(): raise RuntimeError('sidecar destination occupied')
        moved=False
        try:
            if sa.exists(): self.rename(sa,sb); moved=True
            self.rename(a,b)
        except Exception:
            if moved: self.rename(sb,sa)
            raise
    def put(self, rel, digest, stream):
        self.mkdir(rel); target=self.path(rel)
        if target.exists() or self.path(sidecar(rel)).exists(): raise RuntimeError('destination occupied')
        fd,name=tempfile.mkstemp(prefix='.reading-sync-',dir=target.parent)
        try:
            with os.fdopen(fd,'wb') as f:
                while chunk:=stream.read(1024*1024): f.write(chunk)
                f.flush(); os.fsync(f.fileno())
            if sha(name)!=digest: raise RuntimeError('copy changed during transfer')
            self.rename(name,target)
        finally:
            if os.path.exists(name): os.unlink(name)

class Remote:
    def __init__(self, host, root, rename_command, check_open=False, tunnel=None):
        if not host or host.startswith('-') or not root.startswith('/') or '\n' in root: raise ValueError('unsafe remote config')
        self.host,self.root,self.renamer=host,root,rename_command
        self.check_open=check_open
        self.ssh=['ssh','-o','BatchMode=yes','-o','ConnectTimeout=8',host]
        if tunnel:
            try:
                with socket.create_connection(('127.0.0.1',int(tunnel['port'])),timeout=1): pass
            except OSError: pass
            else:
                self.ssh=['ssh','-o','BatchMode=yes','-o','ConnectTimeout=8',
                          '-o','StrictHostKeyChecking=yes','-o','IdentitiesOnly=yes',
                          '-o','HostKeyAlias='+tunnel['host_key_alias'],
                          '-i',tunnel['identity'],'-p',str(int(tunnel['port'])),
                          tunnel['user']+'@127.0.0.1']
    def run(self, script, **kw): return call(self.ssh+['sh','-c',q(script)],**kw)
    def prefix(self, rel):
        if not safe(rel, allow_sidecar=rel.lower().endswith('.sdr')): raise ValueError('unsafe path')
        return self.root.rstrip('/')+'/'+rel
    def inventory(self):
        script='cd '+q(self.root)+' && find . -type f ! -path "*.sdr/*" -exec sha256sum "{}" \\;'
        data=self.run(script,stdout=subprocess.PIPE,stderr=subprocess.PIPE).stdout.decode('utf-8')
        result={}
        for line in data.splitlines():
            if len(line)<68 or line[64:67]!='  .' or line.startswith('\\'): raise ValueError('unsupported inventory filename')
            digest, rel=line[:64],line[68:]
            if PurePosixPath(rel).suffix.lower() in EXT:
                if not safe(rel): raise ValueError('unsupported reading filename: '+rel)
                result[rel]=digest
        return result
    def is_open(self, rel):
        if not self.check_open: return False
        script='list=$(lsof 2>/dev/null) || exit 2; printf \"%s\\n\" \"$list\" | grep -F -- '+q(self.prefix(rel))+' >/dev/null'
        rc=subprocess.run(self.ssh+['sh','-c',q(script)],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode
        if rc not in (0,1): raise RuntimeError('could not check whether the book is open')
        return rc == 0
    def sidecar_occupied(self, rel):
        path=self.prefix(sidecar(rel))
        script='[ -e '+q(path)+' ] || [ -L '+q(path)+' ]'
        rc=subprocess.run(self.ssh+['sh','-c',q(script)],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode
        if rc not in (0,1): raise RuntimeError('could not check destination annotations')
        return rc == 0
    def check_parents(self, rel):
        parts=rel.split('/')[:-1]; p=self.root.rstrip('/'); checks=['test -d '+q(p),'test ! -L '+q(p)]
        for part in parts:
            p+='/'+part; checks += ['if [ ! -e '+q(p)+' ]; then mkdir '+q(p)+'; fi','test -d '+q(p),'test ! -L '+q(p)]
        return '; '.join(checks)
    def rename_line(self, src, dst):
        return self.renamer+' '+q(src)+' '+q(dst)
    def move(self, src, dst, digest):
        a,b=self.prefix(src),self.prefix(dst); sa,sb=self.prefix(sidecar(src)),self.prefix(sidecar(dst))
        # Rename sidecar first, rollback if the book rename fails. Pending DB intent
        # forces a stop if interrupted between the two steps.
        cmd=('set -eu; '+self.check_parents(dst)+'; test -f '+q(a)+'; test ! -L '+q(a)+
             '; test "$(sha256sum '+q(a)+' | cut -d " " -f1)" = '+q(digest)+
             '; test ! -e '+q(b)+'; test ! -L '+q(b)+'; test ! -e '+q(sb)+'; test ! -L '+q(sb)+
             '; moved=0; if [ -e '+q(sa)+' ]; then test ! -L '+q(sa)+'; '+self.rename_line(sa,sb)+'; moved=1; fi; '+
             'if ! '+self.rename_line(a,b)+'; then if [ "$moved" = 1 ]; then '+self.rename_line(sb,sa)+' || :; fi; exit 1; fi')
        self.run(cmd,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
    def put(self, rel, digest, stream):
        dest=self.prefix(rel); side=self.prefix(sidecar(rel)); parent=str(PurePosixPath(dest).parent)
        script=('set -eu; '+self.check_parents(rel)+'; test ! -e '+q(dest)+'; test ! -L '+q(dest)+
                '; test ! -e '+q(side)+'; test ! -L '+q(side)+'; t=$(mktemp '+q(parent+'/.reading-sync-XXXXXX')+'); '+
                'trap \'rm -f "$t"\' EXIT; cat > "$t"; test "$(sha256sum "$t" | cut -d " " -f1)" = '+q(digest)+
                '; '+self.renamer+' "$t" '+q(dest))
        self.run(script,stdin=stream,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
    def open_read(self, rel):
        p=subprocess.Popen(self.ssh+['cat',q(self.prefix(rel))],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        return p

@contextlib.contextmanager
def source_stream(endpoint, rel):
    if isinstance(endpoint,Local):
        with endpoint.open_read(rel) as f: yield f
    else:
        p=endpoint.open_read(rel)
        try:
            yield p.stdout
            p.stdout.close(); err=p.stderr.read(); rc=p.wait()
            if rc: raise RuntimeError('remote read failed: '+err.decode(errors='replace')[:500])
        finally:
            if p.poll() is None: p.kill(); p.wait()

def connect(config):
    if config['type']=='local': return Local(config['root'])
    if config['type']=='ssh': return Remote(config['host'],config['root'],config['rename_command'],config.get('check_open',False),config.get('tunnel'))
    raise ValueError('unknown endpoint')

def run(config, dbfile):
    db=sqlite3.connect(dbfile)
    db.execute('create table if not exists base (pair text, path text, digest text, primary key(pair,path))')
    db.execute('create table if not exists pending (pair text, detail text)'); db.commit()
    if db.execute('select count(*) from pending').fetchone()[0]: raise RuntimeError('unfinished operation requires inspection')
    errors=[]
    for pair in config['pairs']:
        name=pair['name']; left,right=connect(pair['left']),connect(pair['right'])
        base=dict(db.execute('select path,digest from base where pair=?',(name,)))
        li,ri=left.inventory(),right.inventory()
        ops,conflicts=plan(base,li,ri,left_authoritative=pair.get('left_authoritative',False))
        applied=0
        for op in ops:
            endpoint=left if op.side=='left' else right
            source=right if op.side=='left' else left
            if op.kind=='copy' and isinstance(source,Local) and time.time()-source.path(op.src).stat().st_mtime < pair.get('min_file_age_seconds', 0):
                conflicts.append((op.src, 'new file is still settling'))
                continue
            if endpoint.sidecar_occupied(op.dst):
                conflicts.append((op.dst, 'destination annotations already exist'))
                continue
            if op.kind=='move' and isinstance(endpoint,Remote) and endpoint.is_open(op.src):
                conflicts.append((op.src, 'book is open; move deferred'))
                continue
            db.execute('insert into pending values (?,?)',(name,json.dumps(op.__dict__))); db.commit()
            try:
                endpoint=left if op.side=='left' else right
                if op.kind=='move': endpoint.move(op.src,op.dst,op.digest)
                else:
                    source=right if op.side=='left' else left
                    with source_stream(source,op.src) as stream: endpoint.put(op.dst,op.digest,stream)
                db.execute('delete from pending'); db.commit(); applied+=1
            except Exception:
                # Retain the intent: a remote failure can occur after the remote
                # rename succeeded, so automated retry could make matters worse.
                raise
        li,ri=left.inventory(),right.inventory()
        # Advance only identities confirmed to have converged at one identical path.
        for path,digest in sorted(li.items()):
            if ri.get(path)!=digest or list(li.values()).count(digest)!=1 or list(ri.values()).count(digest)!=1: continue
            db.execute('delete from base where pair=? and digest=?',(name,digest))
            db.execute('insert or replace into base values (?,?,?)',(name,path,digest))
        db.commit()
        print(f'{name}: {applied} applied, {len(conflicts)} held',flush=True)
        errors += [(name,*c) for c in conflicts]
    for error in errors: print('held:',*error,file=sys.stderr)
    return 1 if errors else 0

def main():
    p=argparse.ArgumentParser(); p.add_argument('--config',required=True); p.add_argument('--db',required=True); args=p.parse_args()
    config=json.loads(Path(args.config).read_text())
    Path(args.db).parent.mkdir(parents=True,exist_ok=True)
    with open(args.db+'.lock','w') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        return run(config,args.db)
if __name__=='__main__':
    try: sys.exit(main())
    except Exception as e: print('reading sync failed:',e,file=sys.stderr); sys.exit(2)
