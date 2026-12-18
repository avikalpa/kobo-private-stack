#!/usr/bin/env python3
"""Conservative local/SSH reading-folder reconciliation. See sync/README.md."""
import argparse, contextlib, ctypes, fcntl, hashlib, json, os, shlex, sqlite3, subprocess, sys, tempfile, time, socket, stat, uuid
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
def walk_error(exc): raise exc

def inventory_local(root):
    out={}
    for parent, dirs, files in os.walk(root, followlinks=False,onerror=walk_error):
        keep=[]
        for d in dirs:
            if d.startswith('.') or d.lower().endswith('.sdr'): continue
            if (Path(parent)/d).is_symlink(): raise ValueError('symlink in reading tree')
            keep.append(d)
        dirs[:]=keep
        for name in files:
            f=Path(parent)/name; rel=f.relative_to(root).as_posix()
            if f.suffix.lower() not in EXT: continue
            mode=f.lstat().st_mode
            if not stat.S_ISREG(mode): raise ValueError('reading file is not regular')
            if not safe(rel): raise ValueError('unsupported reading filename: '+rel)
            out[rel]=sha(f)
    return out

def remote_inventory_command(root, *, exclude_sidecars):
    command='for f do sha256sum "$f" || exit 1; done'
    exclude=' ! -path "*.sdr/*"' if exclude_sidecars else ''
    return ('set -eu; cd '+q(root)+'; test -z "$(find . -type l -print -quit)"; '
            'find . -type f'+exclude+' -exec sh -c '+q(command)+' sh {} +')

class Local:
    def __init__(self, root):
        requested=Path(root)
        if not requested.is_absolute() or requested.name in ('','.','..'): raise ValueError('invalid root')
        self.root=requested.parent.resolve(strict=True)/requested.name
        if self.root.is_symlink() or (self.root.exists() and not self.root.is_dir()): raise ValueError('root not a real directory')
    def root_status(self, identity=None):
        if identity:
            marker=Path(identity['path'])
            if marker.parent!=self.root.parent or not marker.name.startswith('.'): raise ValueError('marker must be a hidden sibling of root')
            if marker.is_symlink() or not marker.is_file() or marker.read_text().strip()!=identity['token']: raise ValueError('storage identity unavailable')
        if self.root.is_symlink(): raise ValueError('unsafe root')
        if self.root.is_dir(): return 'present'
        if self.root.exists(): raise ValueError('root is not a directory')
        if not identity: raise ValueError('missing root has no enrolled storage identity')
        return 'missing'
    def recovery_stage(self):
        stage=self.root.parent/('.reading-sync-recovery-'+uuid.uuid4().hex)
        stage.mkdir(mode=0o700)
        return Local(stage)
    def finish_recovery(self, stage, identity):
        if self.root_status(identity)!='missing': raise RuntimeError('root appeared during recovery')
        self.rename(stage.root,self.root)
    def inventory(self):
        if not self.root.is_dir(): raise ValueError('root unavailable')
        return inventory_local(self.root)
    def list_dirs(self):
        regular=[];sidecars=[]
        for parent,dirs,files in os.walk(self.root,followlinks=False,onerror=walk_error):
            keep=[]
            for name in sorted(dirs):
                p=Path(parent)/name;rel=p.relative_to(self.root).as_posix()
                if p.is_symlink(): raise ValueError('symlink in reading tree')
                if name.startswith('.'): continue
                if name.lower().endswith('.sdr'):
                    if not safe(rel,allow_sidecar=True): raise ValueError('unsupported sidecar folder')
                    sidecars.append(rel)
                else:
                    if not safe(rel): raise ValueError('unsupported directory name')
                    regular.append(rel);keep.append(name)
            dirs[:]=keep
        return sorted(regular),sorted(sidecars)
    def mkdir_dir(self,rel):
        if not safe(rel): raise ValueError('unsafe directory')
        self.mkdir(rel+'/placeholder')
    def archive_sidecar(self, rel, out):
        import tarfile
        folder=self.path(rel)
        if folder.is_symlink() or not folder.is_dir(): raise ValueError('sidecar unavailable')
        with tarfile.open(fileobj=out,mode='w|') as tar:tar.add(folder,arcname=rel,recursive=True)
    def inventory_all(self):
        out={}
        for parent,dirs,files in os.walk(self.root,followlinks=False,onerror=walk_error):
            for name in dirs+files:
                if (Path(parent)/name).is_symlink(): raise ValueError('symlink in recovery stage')
            for name in files:
                p=Path(parent)/name
                if not p.is_file(): raise ValueError('unsafe recovery file')
                out[p.relative_to(self.root).as_posix()]=sha(p)
        return out
    def install_sidecar(self, rel, stream):
        import tarfile
        if self.path(rel).exists(): raise RuntimeError('sidecar already exists')
        with tarfile.open(fileobj=stream,mode='r:*') as tar:
            tar.extractall(self.root,filter='data')
    def sidecar_occupied(self, rel):
        p=self.path(sidecar(rel)); return p.exists() or p.is_symlink()
    def archive(self, rel, companion, out):
        import tarfile
        book=self.path(rel); folder=self.path(companion)
        if not book.is_file() or book.is_symlink(): raise ValueError('source book unavailable')
        with tarfile.open(fileobj=out,mode='w|') as tar:
            tar.add(book,arcname=rel,recursive=False)
            if folder.exists():
                if folder.is_symlink() or not folder.is_dir(): raise ValueError('unsafe sidecar')
                tar.add(folder,arcname=companion,recursive=True)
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
    def quarantine_status(self, rel, digest, token):
        if not token or any(c not in '0123456789abcdef-' for c in token): raise ValueError('bad quarantine token')
        book=self.path(rel); qdir=self.root.parent/'.reading-sync-quarantine'/token
        if qdir.is_symlink() or (qdir.exists() and not qdir.is_dir()): return 'ambiguous'
        original=book.is_file() and not book.is_symlink() and sha(book)==digest
        saved=qdir/'book'; saved_good=saved.is_file() and not saved.is_symlink() and sha(saved)==digest
        side=qdir/'sidecar'
        if saved_good and not book.exists() and not book.is_symlink(): return 'done'
        if original and not saved.exists() and not side.exists(): return 'not_started'
        return 'ambiguous'
    def quarantine(self, rel, digest, token):
        if not token or any(c not in '0123456789abcdef-' for c in token): raise ValueError('bad quarantine token')
        book=self.path(rel); companion=self.path(sidecar(rel))
        if not book.is_file() or book.is_symlink() or sha(book)!=digest: raise RuntimeError('book changed before removal')
        base=self.root.parent/'.reading-sync-quarantine'
        if base.is_symlink(): raise ValueError('unsafe quarantine folder')
        base.mkdir(mode=0o700,exist_ok=True)
        if base.is_symlink() or not base.is_dir(): raise ValueError('unsafe quarantine folder')
        dest=base/token; dest.mkdir(mode=0o700)
        target=dest/'book'; target_side=dest/'sidecar'
        moved=False
        try:
            if companion.exists():
                if companion.is_symlink() or not companion.is_dir(): raise ValueError('unsafe sidecar')
                self.rename(companion,target_side); moved=True
            if sha(book)!=digest: raise RuntimeError('book changed before removal')
            self.rename(book,target)
        except Exception:
            if moved: self.rename(target_side,companion)
            raise
        return str(dest)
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
    def __init__(self, host, root, rename_command, check_open=False, tunnel=None, protect_existing=False):
        if not host or host.startswith('-') or not root.startswith('/') or '\n' in root: raise ValueError('unsafe remote config')
        self.host,self.root,self.renamer=host,root,rename_command
        self.check_open=check_open
        self.protect_existing=protect_existing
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
    def root_status(self, identity=None):
        root=PurePosixPath(self.root); parent=str(root.parent)
        script='set -eu; test -d '+q(parent)+'; test ! -L '+q(parent)+'; '
        if identity:
            marker=PurePosixPath(identity['path'])
            if marker.parent!=root.parent or not marker.name.startswith('.'): raise ValueError('marker must be a hidden sibling of root')
            script+='test -f '+q(marker)+'; test ! -L '+q(marker)+'; test "$(cat '+q(marker)+')" = '+q(identity['token'])+'; '
        script+='if [ -L '+q(root)+' ]; then exit 2; elif [ -d '+q(root)+' ]; then echo present; elif [ -e '+q(root)+' ]; then exit 2; else echo missing; fi'
        status=self.run(script,stdout=subprocess.PIPE,stderr=subprocess.PIPE).stdout.decode().strip()
        if status not in ('present','missing') or (status=='missing' and not identity): raise ValueError('missing root has no enrolled storage identity')
        return status
    def recovery_stage(self):
        path=str(PurePosixPath(self.root).parent/('.reading-sync-recovery-'+uuid.uuid4().hex))
        self.run('mkdir '+q(path),stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
        clone=Remote(self.host,path,self.renamer,self.check_open)
        clone.ssh=self.ssh[:]
        return clone
    def finish_recovery(self, stage, identity):
        if self.root_status(identity)!='missing': raise RuntimeError('root appeared during recovery')
        self.run(self.rename_line(stage.root,self.root)+'; sync',stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
    def run(self, script, **kw): return call(self.ssh+['sh','-c',q(script)],**kw)
    def prefix(self, rel):
        if not safe(rel, allow_sidecar=rel.lower().endswith('.sdr')): raise ValueError('unsafe path')
        return self.root.rstrip('/')+'/'+rel
    def inventory(self):
        script=remote_inventory_command(self.root,exclude_sidecars=True)
        data=self.run(script,stdout=subprocess.PIPE,stderr=subprocess.PIPE).stdout.decode('utf-8')
        result={}
        for line in data.splitlines():
            if len(line)<68 or line[64:67]!='  .' or line.startswith('\\'): raise ValueError('unsupported inventory filename')
            digest, rel=line[:64],line[68:]
            if PurePosixPath(rel).suffix.lower() in EXT:
                if not safe(rel): raise ValueError('unsupported reading filename: '+rel)
                result[rel]=digest
        return result
    def list_dirs(self):
        script='set -eu; cd '+q(self.root)+'; test -z "$(find . -type l -print -quit)"; find . -type d -print'
        lines=self.run(script,stdout=subprocess.PIPE,stderr=subprocess.PIPE).stdout.decode('utf-8').splitlines()
        regular=[];sidecars=[]
        for line in lines:
            if line=='.': continue
            if not line.startswith('./'): raise ValueError('unsupported directory name')
            rel=line[2:];parts=rel.split('/')
            if any(x.startswith('.') for x in parts): continue
            indices=[i for i,x in enumerate(parts) if x.lower().endswith('.sdr')]
            if indices:
                if indices[0]!=len(parts)-1: continue
                if not safe(rel,allow_sidecar=True): raise ValueError('unsupported sidecar folder')
                sidecars.append(rel)
            else:
                if not safe(rel): raise ValueError('unsupported directory name')
                regular.append(rel)
        return sorted(regular),sorted(sidecars)
    def mkdir_dir(self,rel):
        if not safe(rel): raise ValueError('unsafe directory')
        self.run('set -eu; '+self.check_parents(rel+'/placeholder'),stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
    def archive_sidecar(self, rel, out):
        path=self.prefix(rel)
        script='set -eu; cd '+q(self.root)+'; test -d '+q('./'+rel)+'; test ! -L '+q('./'+rel)+'; tar -cf - '+q('./'+rel)
        self.run(script,stdout=out,stderr=subprocess.PIPE)
    def inventory_all(self):
        script=remote_inventory_command(self.root,exclude_sidecars=False)
        data=self.run(script,stdout=subprocess.PIPE,stderr=subprocess.PIPE).stdout.decode('utf-8')
        result={}
        for line in data.splitlines():
            if len(line)<68 or line[64:67]!='  .' or line.startswith('\\'): raise ValueError('unsupported recovery filename')
            result[line[68:]]=line[:64]
        return result
    def install_sidecar(self, rel, stream):
        dest=self.prefix(rel)
        self.run('set -eu; test ! -e '+q(dest)+'; test ! -L '+q(dest)+'; tar -xf - -C '+q(self.root),stdin=stream,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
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
    def quarantine_status(self, rel, digest, token):
        if not token or any(c not in '0123456789abcdef-' for c in token): raise ValueError('bad quarantine token')
        book=self.prefix(rel); qdir=str(PurePosixPath(self.root).parent/'.reading-sync-quarantine'/token)
        saved=qdir+'/book'; side=qdir+'/sidecar'
        cmd=('set -eu; if [ -L '+q(qdir)+' ]; then echo ambiguous; exit; fi; '
             'if [ -f '+q(saved)+' ] && [ ! -L '+q(saved)+' ] && [ "$(sha256sum '+q(saved)+' | cut -d " " -f1)" = '+q(digest)+
             ' ] && [ ! -e '+q(book)+' ] && [ ! -L '+q(book)+' ]; then echo done; '
             'elif [ -f '+q(book)+' ] && [ ! -L '+q(book)+' ] && [ "$(sha256sum '+q(book)+' | cut -d " " -f1)" = '+q(digest)+
             ' ] && [ ! -e '+q(saved)+' ] && [ ! -e '+q(side)+' ]; then echo not_started; else echo ambiguous; fi')
        status=self.run(cmd,stdout=subprocess.PIPE,stderr=subprocess.PIPE).stdout.decode().strip()
        if status not in ('done','not_started','ambiguous'): raise ValueError('invalid quarantine state')
        return status
    def quarantine(self, rel, digest, token):
        if not token or any(c not in '0123456789abcdef-' for c in token): raise ValueError('bad quarantine token')
        book=self.prefix(rel); companion=self.prefix(sidecar(rel))
        base=str(PurePosixPath(self.root).parent/'.reading-sync-quarantine'); dest=base+'/'+token
        cmd=('set -eu; test -f '+q(book)+'; test ! -L '+q(book)+
             '; test "$(sha256sum '+q(book)+' | cut -d " " -f1)" = '+q(digest)+
             '; if [ ! -e '+q(base)+' ]; then mkdir '+q(base)+'; fi; test -d '+q(base)+'; test ! -L '+q(base)+
             '; mkdir '+q(dest)+'; moved=0; if [ -e '+q(companion)+' ]; then test -d '+q(companion)+'; test ! -L '+q(companion)+
             '; '+self.rename_line(companion,dest+'/sidecar')+'; moved=1; fi; '+
             'if [ "$(sha256sum '+q(book)+' | cut -d " " -f1)" != '+q(digest)+' ] || ! '+self.rename_line(book,dest+'/book')+
             '; then if [ "$moved" = 1 ]; then '+self.rename_line(dest+'/sidecar',companion)+' || :; fi; exit 1; fi; sync')
        self.run(cmd,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
        return dest
    def put(self, rel, digest, stream):
        dest=self.prefix(rel); side=self.prefix(sidecar(rel)); parent=str(PurePosixPath(dest).parent)
        script=('set -eu; '+self.check_parents(rel)+'; test ! -e '+q(dest)+'; test ! -L '+q(dest)+
                '; test ! -e '+q(side)+'; test ! -L '+q(side)+'; t=$(mktemp '+q(parent+'/.reading-sync-XXXXXX')+'); '+
                'trap \'rm -f "$t"\' EXIT; cat > "$t"; test "$(sha256sum "$t" | cut -d " " -f1)" = '+q(digest)+
                '; '+self.renamer+' "$t" '+q(dest))
        self.run(script,stdin=stream,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
    def archive(self, rel, companion, out):
        self.prefix(rel); self.prefix(companion)
        script=('set -eu; cd '+q(self.root)+'; test -f '+q('./'+rel)+'; test ! -L '+q('./'+rel)+
                '; if [ -e '+q('./'+companion)+' ]; then test -d '+q('./'+companion)+'; test ! -L '+q('./'+companion)+
                '; tar -cf - '+q('./'+rel)+' '+q('./'+companion)+
                '; else tar -cf - '+q('./'+rel)+'; fi')
        self.run(script,stdout=out,stderr=subprocess.PIPE)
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
    if config['type']=='ssh': return Remote(config['host'],config['root'],config['rename_command'],config.get('check_open',False),config.get('tunnel'),config.get('protect_existing',False))
    raise ValueError('unknown endpoint')

def run(config, dbfile):
    with contextlib.closing(sqlite3.connect(dbfile)) as db:
        return run_with_db(config,db)

def run_with_db(config,db):
    db.execute('create table if not exists base (pair text, path text, digest text, primary key(pair,path))')
    db.execute('create table if not exists pending (pair text, detail text)')
    db.execute('create table if not exists tombstones (pair text, path text, digest text, deleted_by text, created integer, trash text, quarantine text, primary key(pair,path,digest))')
    db.execute('create table if not exists deletion_observations (pair text, path text, digest text, missing_side text, first_seen integer, count integer, primary key(pair,path,digest,missing_side))')
    db.commit()
    pending=db.execute('select pair,detail from pending').fetchall()
    if pending:
        if len(pending)!=1: raise RuntimeError('multiple unfinished operations require inspection')
        pair_name,raw=pending[0]; detail=json.loads(raw)
        match=[p for p in config['pairs'] if p['name']==pair_name]
        if len(match)!=1: raise RuntimeError('unfinished operation requires inspection')
        if detail.get('kind')=='recover-root':
            target_config=match[0][detail['target']]; target=connect(target_config)
            status=target.root_status(target_config.get('identity'))
            if status=='missing':
                # A partial stage may contain the only copy of a late annotation.
                # Preserve it and stop rather than leak a new stage every run.
                raise RuntimeError('unfinished root recovery requires inspection')
            elif detail.get('expected') is not None and target.inventory_all()==detail['expected']:
                db.execute('delete from pending');db.commit()
            else: raise RuntimeError('unfinished root recovery requires inspection')
        elif detail.get('kind')=='trash':
            event=detail.get('event')
            if not event:
                # An incomplete backup is retained; repeated retries could fill
                # the filesystem with partial archives.
                raise RuntimeError('unfinished backup requires inspection')
            else:
                from trash import verify_archive
                root=Path(config['trash_dir']).resolve(strict=True); event_path=Path(event)
                if event_path.parent.resolve(strict=True)!=root or event_path.is_symlink(): raise RuntimeError('unsafe trash receipt')
                verify_archive(event_path/'snapshot.tar',detail['path'],sidecar(detail['path']),detail['digest'])
                survivor=connect(match[0][detail['surviving_side']]);state=survivor.quarantine_status(detail['path'],detail['digest'],event_path.name)
                if state=='not_started': db.execute('delete from pending');db.commit()
                elif state=='done':
                    quarantine=str(PurePosixPath(str(survivor.root)).parent/'.reading-sync-quarantine'/event_path.name)
                    with db:
                        db.execute('insert or replace into tombstones values (?,?,?,?,?,?,?)',(pair_name,detail['path'],detail['digest'],detail['missing_side'],int(time.time()),event,quarantine))
                        db.execute('delete from base where pair=? and path=? and digest=?',(pair_name,detail['path'],detail['digest']))
                        db.execute('delete from deletion_observations where pair=? and path=? and digest=?',(pair_name,detail['path'],detail['digest']))
                        db.execute('delete from pending')
                else: raise RuntimeError('unfinished deletion requires inspection')
        else: raise RuntimeError('unfinished operation requires inspection')
    errors=[]
    for pair in config['pairs']:
        name=pair['name']
        try:
            left,right=connect(pair['left']),connect(pair['right'])
            base=dict(db.execute('select path,digest from base where pair=?',(name,)))
            ls=left.root_status(pair['left'].get('identity')); rs=right.root_status(pair['right'].get('identity'))
            if ls=='missing' and rs=='missing':
                errors.append((name,'root','both roots are missing'));continue
            if ls=='missing' and pair.get('left_authoritative',False):
                errors.append((name,'root','follower cannot rebuild the primary root'));continue
            if ls=='missing' or rs=='missing':
                from deletions import plan_root_recovery
                from recovery import build_stage
                target=left if ls=='missing' else right
                source=right if ls=='missing' else left
                target_config=pair['left'] if ls=='missing' else pair['right']
                survivor=source.inventory()
                tombstones=db.execute('select path,digest from tombstones where pair=?',(name,)).fetchall()
                restore,holds=plan_root_recovery(base,survivor,tombstones)
                if holds:
                    errors.extend((name,*h) for h in holds);continue
                # Books with the same stem would share a sidecar. Refuse the
                # ambiguous layout rather than overwrite one book's annotations.
                stems=[str(PurePosixPath(path).with_suffix('')).casefold() for path in restore]
                if len(stems)!=len(set(stems)):
                    errors.append((name,'root','ambiguous sidecar names'));continue
                stage=target.recovery_stage()
                detail={'kind':'recover-root','target':'left' if ls=='missing' else 'right','stage':str(stage.root)}
                db.execute('insert into pending values (?,?)',(name,json.dumps(detail)));db.commit()
                expected=build_stage(source,stage,restore)
                if source.inventory()!=survivor: raise RuntimeError('source changed during root recovery')
                detail['expected']=expected
                db.execute('update pending set detail=? where pair=?',(json.dumps(detail),name));db.commit()
                target.finish_recovery(stage,target_config['identity'])
                db.execute('delete from pending');db.commit()
                print(f'{name}: restored {len(restore)} books into missing root',flush=True)
            li,ri=left.inventory(),right.inventory()
            removal_holds=[]; removed=0
            if pair.get('delete_enabled',False):
                from deletions import plan_removals
                from trash import create_archive
                trash_dir=config.get('trash_dir')
                if not trash_dir or not Path(trash_dir).is_absolute(): raise ValueError('absolute trash_dir required')
                for endpoint in (left,right):
                    if isinstance(endpoint,Local) and (Path(trash_dir)==endpoint.root or endpoint.root in Path(trash_dir).parents):
                        raise ValueError('trash must be outside the synchronized root')
                removals,removal_holds=plan_removals(base,li,ri,max_fraction=pair.get('max_delete_fraction',0.20))
                keys={(r.path,r.digest,r.missing_side) for r in removals}
                for path,digest,side in db.execute('select path,digest,missing_side from deletion_observations where pair=?',(name,)).fetchall():
                    if (path,digest,side) not in keys:
                        db.execute('delete from deletion_observations where pair=? and path=? and digest=? and missing_side=?',(name,path,digest,side))
                for removal in removals:
                    now=int(time.time())
                    row=db.execute('select first_seen,count from deletion_observations where pair=? and path=? and digest=? and missing_side=?',
                                   (name,removal.path,removal.digest,removal.missing_side)).fetchone()
                    if row is None:
                        db.execute('insert into deletion_observations values (?,?,?,?,?,?)',(name,removal.path,removal.digest,removal.missing_side,now,1));db.commit()
                        removal_holds.append((removal.path,'deletion awaiting confirmation scan'));continue
                    db.execute('update deletion_observations set count=count+1 where pair=? and path=? and digest=? and missing_side=?',
                               (name,removal.path,removal.digest,removal.missing_side));db.commit()
                    if now-row[0] < pair.get('delete_grace_seconds',120):
                        removal_holds.append((removal.path,'deletion awaiting confirmation scan'));continue
                    # Recheck both full trees immediately before archiving; transient
                    # scans or a newly reopened root must not be treated as deletion.
                    fresh_l,fresh_r=left.inventory(),right.inventory()
                    fresh,_=plan_removals(base,fresh_l,fresh_r,max_fraction=pair.get('max_delete_fraction',0.20))
                    if removal not in fresh:
                        removal_holds.append((removal.path,'deletion changed during verification'));continue
                    survivor=left if removal.surviving_side=='left' else right
                    if isinstance(survivor,Remote) and survivor.protect_existing:
                        removal_holds.append((removal.path,'reader activity cannot be verified; deletion deferred'));continue
                    if isinstance(survivor,Remote) and survivor.is_open(removal.path):
                        removal_holds.append((removal.path,'book is open; deletion deferred'));continue
                    detail={'kind':'trash','path':removal.path,'digest':removal.digest,'surviving_side':removal.surviving_side,'missing_side':removal.missing_side}
                    db.execute('insert into pending values (?,?)',(name,json.dumps(detail)));db.commit()
                    event=create_archive(survivor,removal.path,removal.digest,trash_dir,pair=name,device=removal.surviving_side)
                    detail['event']=event
                    db.execute('update pending set detail=? where pair=?',(json.dumps(detail),name));db.commit()
                    # Archiving can take time. Recheck that the deletion has not
                    # been undone and that the survivor remains the agreed version.
                    again_l,again_r=left.inventory(),right.inventory()
                    again,_=plan_removals(base,again_l,again_r,max_fraction=pair.get('max_delete_fraction',0.20))
                    if removal not in again or (isinstance(survivor,Remote) and survivor.is_open(removal.path)):
                        db.execute('delete from pending');db.commit()
                        removal_holds.append((removal.path,'deletion changed while backing up'));continue
                    # Preserve the source as well as its verified archive; a crash or
                    # a late application write cannot silently destroy the only copy.
                    quarantine=survivor.quarantine(removal.path,removal.digest,Path(event).name)
                    with db:
                        db.execute('insert or replace into tombstones values (?,?,?,?,?,?,?)',
                                   (name,removal.path,removal.digest,removal.missing_side,int(time.time()),event,quarantine))
                        db.execute('delete from base where pair=? and path=? and digest=?',(name,removal.path,removal.digest))
                        db.execute('delete from pending')
                        db.execute('delete from deletion_observations where pair=? and path=? and digest=?',(name,removal.path,removal.digest))
                    removed+=1
                if removed:
                    base=dict(db.execute('select path,digest from base where pair=?',(name,)))
                    li,ri=left.inventory(),right.inventory()
            ops,conflicts=plan(base,li,ri,left_authoritative=pair.get('left_authoritative',False))
            conflicts+=removal_holds
            applied=0
            for op in ops:
                endpoint=left if op.side=='left' else right
                source=right if op.side=='left' else left
                if op.kind=='copy' and isinstance(source,Local) and time.time()-source.path(op.src).stat().st_mtime < pair.get('min_file_age_seconds', 0):
                    conflicts.append((op.src, 'new file is still settling'))
                    continue
                if op.kind=='move' and isinstance(endpoint,Remote) and endpoint.protect_existing:
                    conflicts.append((op.src,'reader activity cannot be verified; move deferred'))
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
                # A deliberate re-addition is an undo once both copies agree.
                db.execute('delete from tombstones where pair=? and path=? and digest=?',(name,path,digest))
            db.commit()
            print(f'{name}: {applied} applied, {removed} safely removed, {len(conflicts)} held',flush=True)
            errors += [(name,*c) for c in conflicts]
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired, ConnectionError) as exc:
            # An uncertain write must stop all later work. A disconnected peer
            # before a write must not prevent an independent pair syncing.
            if db.execute('select count(*) from pending').fetchone()[0]: raise
            errors.append((name,'unavailable',str(exc)))
            print(f'{name}: unavailable; other pairs can continue',file=sys.stderr,flush=True)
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
