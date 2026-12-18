#!/usr/bin/env python3
"""List retained deletions or extract a verified recovery copy on the coordinator."""
import argparse,contextlib,json,os,sqlite3,tempfile
from pathlib import Path
from engine import Local,sidecar
from trash import verify_archive
import tarfile


def entries(db):
    with contextlib.closing(sqlite3.connect('file:'+str(Path(db).resolve())+'?mode=ro',uri=True)) as conn:
        return conn.execute('select pair,path,digest,created,trash from tombstones order by created desc').fetchall()


def extract(db,trash_dir,event_id,output_dir):
    if not event_id or event_id in ('.','..') or '/' in event_id or '\\' in event_id: raise ValueError('invalid event')
    matches=[r for r in entries(db) if Path(r[4]).name==event_id]
    if len(matches)!=1: raise ValueError('event not uniquely recorded in database')
    pair,path,digest,_,event=matches[0]
    root=Path(trash_dir).resolve(strict=True); event=Path(event)
    if event.is_symlink() or event.parent.resolve(strict=True)!=root: raise ValueError('event outside trash')
    manifest_path=event/'manifest.json'; archive=event/'snapshot.tar'
    if manifest_path.is_symlink() or archive.is_symlink(): raise ValueError('unsafe recovery files')
    manifest=json.loads(manifest_path.read_text())
    if (manifest.get('pair'),manifest.get('path'),manifest.get('sha256'))!=(pair,path,digest): raise ValueError('recovery manifest mismatch')
    verify_archive(archive,path,sidecar(path),digest)
    out=Path(output_dir).resolve(strict=True)
    if not out.is_dir(): raise ValueError('output is not a directory')
    temp=Path(tempfile.mkdtemp(prefix='.reading-restore-',dir=out));final=out/('recovered-'+event_id)
    with tarfile.open(archive,'r:*') as tar:tar.extractall(temp,filter='data')
    Local(out).rename(temp,final)
    return final


def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--db',required=True);p.add_argument('--config',required=True)
    group=p.add_mutually_exclusive_group(required=True);group.add_argument('--list',action='store_true');group.add_argument('--extract',metavar='EVENT')
    p.add_argument('--output');args=p.parse_args()
    if args.list:
        for pair,path,digest,created,event in entries(args.db): print(Path(event).name, pair, path, created)
        return 0
    if not args.output:p.error('--output is required with --extract')
    cfg=json.loads(Path(args.config).read_text());print(extract(args.db,cfg['trash_dir'],args.extract,args.output));return 0
if __name__=='__main__': raise SystemExit(main())
