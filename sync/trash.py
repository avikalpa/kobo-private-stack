"""Create and validate an immutable local backup before a book is removed."""
import hashlib, json, os, tarfile, tempfile, time, uuid
from pathlib import Path, PurePosixPath


def verify_archive(archive, book, sidecar, digest, *, max_bytes=4*1024**3):
    """Reject links, special files, traversal, duplicates and changed book bytes."""
    seen=set(); total=0; found=False
    args={'fileobj':archive} if hasattr(archive,'read') else {'name':archive}
    with tarfile.open(mode='r:*',**args) as t:
        for m in t:
            name=m.name.removeprefix('./').rstrip('/')
            parts=PurePosixPath(name).parts
            if not name or name.startswith('/') or any(p in ('..','.') for p in parts):
                raise ValueError('unsafe archive path')
            if name in seen: raise ValueError('duplicate archive member')
            seen.add(name)
            if name!=book and name!=sidecar and not name.startswith(sidecar+'/'):
                raise ValueError('unexpected archive member')
            if not (m.isdir() or m.isfile()): raise ValueError('unsupported archive type')
            total+=m.size
            if total>max_bytes: raise ValueError('archive exceeds configured size')
            if name==book:
                if not m.isfile(): raise ValueError('book is not regular')
                h=hashlib.sha256(); f=t.extractfile(m)
                for chunk in iter(lambda:f.read(1024*1024),b''): h.update(chunk)
                if h.hexdigest()!=digest: raise ValueError('book changed before backup')
                found=True
    if not found: raise ValueError('book absent from backup')
    return len(seen),total


def create_archive(endpoint, rel, digest, destination, *, pair, device):
    """Durably store a verified tar before touching the source."""
    def sidecar(path): return str(PurePosixPath(path).with_suffix('.sdr'))
    root=Path(destination)
    if not root.is_absolute(): raise ValueError('trash root must be absolute')
    # Never create or write through a symlinked component.
    current=Path(root.anchor)
    for part in root.parts[1:]:
        current=current/part
        if current.is_symlink(): raise ValueError('unsafe trash root')
        if not current.exists(): current.mkdir(mode=0o700)
        if not current.is_dir() or current.is_symlink(): raise ValueError('unsafe trash root')
    event=root/(time.strftime('%Y%m%d-%H%M%S')+'-'+uuid.uuid4().hex)
    event.mkdir(mode=0o700)
    tmp=event/'snapshot.partial'; final=event/'snapshot.tar'
    try:
        with tmp.open('xb') as f:
            endpoint.archive(rel,sidecar(rel),f)
            f.flush();os.fsync(f.fileno())
        count,size=verify_archive(tmp,rel,sidecar(rel),digest)
        meta={'version':1,'pair':pair,'device':device,'path':rel,'sha256':digest,
              'members':count,'bytes':size,'created_unix':int(time.time())}
        m=event/'manifest.json'
        with m.open('x') as f:
            json.dump(meta,f,ensure_ascii=False,indent=2);f.write('\n');f.flush();os.fsync(f.fileno())
        os.rename(tmp,final)
        fd=os.open(event,os.O_RDONLY|os.O_DIRECTORY)
        try: os.fsync(fd)
        finally: os.close(fd)
        return str(event)
    except Exception:
        # Keep a partial folder for diagnosis; no source has been touched.
        raise
