"""Build an absent reading root in a separate directory, then publish atomically."""
import hashlib, io, os, tarfile, tempfile
from pathlib import Path, PurePosixPath
from trash import verify_archive


def sha_stream(f):
    h=hashlib.sha256()
    for chunk in iter(lambda:f.read(1024*1024),b''): h.update(chunk)
    return h.hexdigest()


def archive_fingerprints(stream):
    stream.seek(0);out={}
    with tarfile.open(fileobj=stream,mode='r:*') as tar:
        for member in tar:
            name=member.name.removeprefix('./').rstrip('/')
            if member.isfile():
                with tar.extractfile(member) as data: out[name]=sha_stream(data)
            elif member.isdir(): out[name]='/directory/'
            else: raise ValueError('unsupported annotation archive type')
    stream.seek(0);return out


def add_book(source, stage, rel, digest, *, confirm_stability=False):
    """Verify source archive and carry its sidecar into an otherwise empty stage."""
    companion=str(PurePosixPath(rel).with_suffix('.sdr'))
    with tempfile.TemporaryFile() as snapshot, tempfile.TemporaryFile() as extras:
        source.archive(rel,companion,snapshot);snapshot.flush();snapshot.seek(0)
        verify_archive(snapshot,rel,companion,digest);snapshot.seek(0)
        if confirm_stability:
            with tempfile.TemporaryFile() as again:
                source.archive(rel,companion,again);again.flush();again.seek(0)
                verify_archive(again,rel,companion,digest)
                if archive_fingerprints(snapshot)!=archive_fingerprints(again):
                    raise RuntimeError('open book annotations changed during backup; retry later')
        expected={}
        with tarfile.open(fileobj=snapshot,mode='r:*') as src, tarfile.open(fileobj=extras,mode='w') as out:
            for m in src:
                name=m.name.removeprefix('./').rstrip('/')
                if any(ord(c)<32 or c in '<>:"\\|?*' for c in name): raise ValueError('unsupported annotation filename')
                if any(p.endswith((' ','.')) for p in PurePosixPath(name).parts): raise ValueError('unsupported annotation filename')
                m.name=name; m.uid=0;m.gid=0;m.uname='';m.gname='';m.mode=0o700 if m.isdir() else 0o600
                if name==rel:
                    with src.extractfile(m) as data, tempfile.TemporaryFile() as book:
                        while chunk:=data.read(1024*1024): book.write(chunk)
                        book.seek(0);stage.put(rel,digest,book)
                    expected[name]=digest
                elif m.isdir(): out.addfile(m)
                else:
                    with src.extractfile(m) as data:
                        # spool each member to compute its digest before repacking
                        with tempfile.TemporaryFile() as file:
                            while chunk:=data.read(1024*1024): file.write(chunk)
                            file.seek(0);expected[name]=sha_stream(file);file.seek(0);out.addfile(m,file)
        extras.seek(0);stage.install_sidecar(companion,extras)
        return expected


def copy_orphan_sidecar(source, stage, rel):
    """Copy a sidecar with no present book, never replacing a destination."""
    with tempfile.TemporaryFile() as snapshot, tempfile.TemporaryFile() as again, tempfile.TemporaryFile() as clean:
        source.archive_sidecar(rel,snapshot);snapshot.flush();snapshot.seek(0)
        source.archive_sidecar(rel,again);again.flush();again.seek(0)
        expected={}; seen=set();total=0
        with tarfile.open(fileobj=snapshot,mode='r:*') as src, tarfile.open(fileobj=clean,mode='w') as out:
            for m in src:
                name=m.name.removeprefix('./').rstrip('/')
                parts=PurePosixPath(name).parts
                if not name or name.startswith('/') or any(p in ('.','..') for p in parts): raise ValueError('unsafe sidecar archive path')
                if name!=rel and not name.startswith(rel+'/'): raise ValueError('unexpected sidecar archive member')
                if name in seen or not (m.isdir() or m.isfile()): raise ValueError('unsafe sidecar archive member')
                if any(ord(c)<32 or c in '<>:"\\|?*' for c in name) or any(p.endswith((' ','.')) for p in parts): raise ValueError('unsupported sidecar filename')
                seen.add(name);total+=m.size
                if total>4*1024**3: raise ValueError('sidecar archive too large')
                m.name=name;m.uid=0;m.gid=0;m.uname='';m.gname='';m.mode=0o700 if m.isdir() else 0o600
                if m.isdir():out.addfile(m)
                else:
                    with src.extractfile(m) as data,tempfile.TemporaryFile() as file:
                        while chunk:=data.read(1024*1024):file.write(chunk)
                        file.seek(0);expected[name]=sha_stream(file);file.seek(0);out.addfile(m,file)
        snapshot.seek(0);again.seek(0)
        if archive_fingerprints(snapshot)!=archive_fingerprints(again): raise RuntimeError('sidecar changed during backup')
        clean.seek(0);stage.install_sidecar(rel,clean)
        return expected


def build_stage(source, stage, restore):
    expected={}
    directories,sidecars=source.list_dirs()
    for rel in directories: stage.mkdir_dir(rel)
    for rel,digest in sorted(restore.items()):
        is_open=hasattr(source,'is_open') and source.is_open(rel)
        expected.update(add_book(source,stage,rel,digest,confirm_stability=is_open))
    associated={str(PurePosixPath(rel).with_suffix('.sdr')) for rel in restore}
    for rel in sidecars:
        if rel not in associated: expected.update(copy_orphan_sidecar(source,stage,rel))
    if stage.inventory_all()!=expected: raise RuntimeError('recovery staging checksum mismatch')
    if stage.list_dirs()!=(directories,sidecars): raise RuntimeError('recovery directory mismatch')
    if source.list_dirs()!=(directories,sidecars): raise RuntimeError('source directories changed during recovery')
    return expected

def restore_root(source, target, restore, identity, stage):
    build_stage(source,stage,restore)
    target.finish_recovery(stage,identity)
