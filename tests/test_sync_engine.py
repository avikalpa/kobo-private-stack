import json, sqlite3, sys, tempfile, unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'sync'))
import engine

class SyncEngine(unittest.TestCase):
    def setUp(self):
        self.t=tempfile.TemporaryDirectory(); self.addCleanup(self.t.cleanup)
        self.root=Path(self.t.name); self.a=self.root/'a'; self.b=self.root/'b'; self.a.mkdir(); self.b.mkdir()
        self.db=str(self.root/'base.sqlite')
        self.cfg={'pairs':[{'name':'test','left':{'type':'local','root':str(self.a)},'right':{'type':'local','root':str(self.b)}}]}
    def write(self, root, name, content):
        p=root/name; p.parent.mkdir(parents=True,exist_ok=True); p.write_bytes(content)
    def test_add_and_move_sidecars_both_directions(self):
        self.write(self.a,'a.epub',b'book'); self.write(self.b,'a.epub',b'book')
        self.write(self.a,'a.sdr/metadata.epub.lua',b'left'); self.write(self.b,'a.sdr/metadata.epub.lua',b'right')
        self.assertEqual(engine.run(self.cfg,self.db),0)
        self.write(self.a,'new.epub',b'new'); self.assertEqual(engine.run(self.cfg,self.db),0)
        self.assertEqual((self.b/'new.epub').read_bytes(),b'new')
        (self.a/'moved').mkdir(); (self.a/'a.epub').rename(self.a/'moved/a.epub'); (self.a/'a.sdr').rename(self.a/'moved/a.sdr')
        self.assertEqual(engine.run(self.cfg,self.db),0)
        self.assertEqual((self.b/'moved/a.sdr/metadata.epub.lua').read_bytes(),b'right')
        self.assertFalse((self.b/'a.epub').exists())
        (self.b/'new.epub').rename(self.b/'renamed.epub')
        self.assertEqual(engine.run(self.cfg,self.db),0)
        self.assertEqual((self.a/'renamed.epub').read_bytes(),b'new')
    def test_missing_and_conflict_never_delete_or_replace(self):
        self.write(self.a,'a.epub',b'book'); self.write(self.b,'a.epub',b'book'); engine.run(self.cfg,self.db)
        (self.a/'a.epub').unlink(); self.write(self.a,'a.epub',b'changed')
        self.assertEqual(engine.run(self.cfg,self.db),1)
        self.assertEqual((self.b/'a.epub').read_bytes(),b'book')
    def test_deletion_waits_then_backups_and_quarantines_sidecar(self):
        import tarfile
        pair=self.cfg['pairs'][0]; pair.update(delete_enabled=True,delete_grace_seconds=0)
        self.cfg['trash_dir']=str(self.root/'trash')
        for i in range(10):
            self.write(self.a,f'{i}.epub',f'book{i}'.encode());self.write(self.b,f'{i}.epub',f'book{i}'.encode())
        self.write(self.b,'1.sdr/note.lua',b'notes on reader')
        self.assertEqual(engine.run(self.cfg,self.db),0)
        (self.a/'1.epub').unlink()
        self.assertEqual(engine.run(self.cfg,self.db),1)
        self.assertTrue((self.b/'1.epub').exists())
        self.assertEqual(engine.run(self.cfg,self.db),0)
        self.assertFalse((self.b/'1.epub').exists())
        db=sqlite3.connect(self.db); row=db.execute('select path,trash,quarantine from tombstones').fetchone();db.close()
        self.assertEqual(row[0],'1.epub')
        with tarfile.open(Path(row[1])/'snapshot.tar') as t:self.assertEqual(t.extractfile('1.sdr/note.lua').read(),b'notes on reader')
        self.assertEqual((Path(row[2])/'sidecar/note.lua').read_bytes(),b'notes on reader')
    def test_offline_reader_does_not_block_phone_copy(self):
        import subprocess
        from unittest.mock import patch
        self.write(self.a,'new.epub',b'book')
        pair=self.cfg['pairs'][0]
        self.cfg['pairs']=[{'name':'offline','left':pair['left'],'right':{'type':'ssh','host':'unavailable','root':'/tmp/unused','rename_command':'unused'}},
                           {'name':'phone','left':pair['left'],'right':pair['right'],'left_authoritative':True}]
        original=engine.connect
        def select(config):
            if config['type']=='ssh':raise subprocess.CalledProcessError(255,['ssh'])
            return original(config)
        with patch('engine.connect',side_effect=select):self.assertEqual(engine.run(self.cfg,self.db),1)
        self.assertEqual((self.b/'new.epub').read_bytes(),b'book')
    def test_three_device_deletion_keeps_distinct_reader_notes(self):
        import tarfile
        phone=self.root/'phone';phone.mkdir()
        self.cfg['trash_dir']=str(self.root/'trash')
        self.cfg['pairs'][0].update(delete_enabled=True,delete_grace_seconds=0)
        self.cfg['pairs'].append({'name':'phone','left':{'type':'local','root':str(self.a)},'right':{'type':'local','root':str(phone)},'left_authoritative':True,'delete_enabled':True,'delete_grace_seconds':0})
        for i in range(10):
            for root in (self.a,self.b,phone): self.write(root,f'{i}.epub',f'book{i}'.encode())
        self.write(self.b,'1.sdr/note',b'kobo notes');self.write(phone,'1.sdr/note',b'phone notes')
        engine.run(self.cfg,self.db);(self.a/'1.epub').unlink();engine.run(self.cfg,self.db)
        self.assertEqual(engine.run(self.cfg,self.db),0)
        self.assertFalse((self.b/'1.epub').exists());self.assertFalse((phone/'1.epub').exists())
        db=sqlite3.connect(self.db);rows=db.execute('select pair,trash from tombstones').fetchall();db.close();self.assertEqual(len(rows),2)
        notes={}
        for pair,event in rows:
            with tarfile.open(Path(event)/'snapshot.tar') as t: notes[pair]=t.extractfile('1.sdr/note').read()
        self.assertEqual(notes,{'test':b'kobo notes','phone':b'phone notes'})
    def test_bulk_delete_and_existing_empty_root_are_held(self):
        pair=self.cfg['pairs'][0];pair.update(delete_enabled=True,delete_grace_seconds=0)
        self.cfg['trash_dir']=str(self.root/'trash')
        for i in range(10):
            self.write(self.a,f'{i}.epub',f'book{i}'.encode());self.write(self.b,f'{i}.epub',f'book{i}'.encode())
        engine.run(self.cfg,self.db)
        for p in self.a.glob('*.epub'):p.unlink()
        self.assertEqual(engine.run(self.cfg,self.db),1);self.assertEqual(engine.run(self.cfg,self.db),1)
        self.assertEqual(len(list(self.b.glob('*.epub'))),10)
        self.assertFalse((self.root/'trash').exists())
    def test_undo_during_backup_does_not_remove_other_copy(self):
        from unittest.mock import patch
        import trash
        pair=self.cfg['pairs'][0];pair.update(delete_enabled=True,delete_grace_seconds=0);self.cfg['trash_dir']=str(self.root/'trash')
        for i in range(10):
            self.write(self.a,f'{i}.epub',f'book{i}'.encode());self.write(self.b,f'{i}.epub',f'book{i}'.encode())
        engine.run(self.cfg,self.db);(self.a/'1.epub').unlink();engine.run(self.cfg,self.db)
        original=trash.create_archive
        def undo(*args,**kwargs):
            event=original(*args,**kwargs);self.write(self.a,'1.epub',b'book1');return event
        with patch('trash.create_archive',side_effect=undo):self.assertEqual(engine.run(self.cfg,self.db),1)
        self.assertEqual((self.a/'1.epub').read_bytes(),b'book1');self.assertEqual((self.b/'1.epub').read_bytes(),b'book1')
        db=sqlite3.connect(self.db);self.assertEqual(db.execute('select count(*) from pending').fetchone()[0],0);db.close()
    def test_reappearing_file_cancels_observed_deletion(self):
        pair=self.cfg['pairs'][0];pair.update(delete_enabled=True,delete_grace_seconds=0)
        self.cfg['trash_dir']=str(self.root/'trash')
        for i in range(10):
            self.write(self.a,f'{i}.epub',f'book{i}'.encode());self.write(self.b,f'{i}.epub',f'book{i}'.encode())
        engine.run(self.cfg,self.db); (self.a/'1.epub').unlink();engine.run(self.cfg,self.db)
        self.write(self.a,'1.epub',b'book1');self.assertEqual(engine.run(self.cfg,self.db),0)
        db=sqlite3.connect(self.db);self.assertEqual(db.execute('select count(*) from deletion_observations').fetchone()[0],0);db.close()
    def test_missing_root_rebuilt_atomically_with_sidecars(self):
        import shutil
        self.write(self.a,'deep/a.epub',b'book');self.write(self.b,'deep/a.epub',b'book')
        self.write(self.b,'deep/a.sdr/note.lua',b'ink')
        marker=self.root/'.device';marker.write_text('token')
        self.cfg['pairs'][0]['left']['identity']={'path':str(marker),'token':'token'}
        self.assertEqual(engine.run(self.cfg,self.db),0)
        shutil.rmtree(self.a)
        self.assertEqual(engine.run(self.cfg,self.db),0)
        self.assertEqual((self.a/'deep/a.epub').read_bytes(),b'book')
        self.assertEqual((self.a/'deep/a.sdr/note.lua').read_bytes(),b'ink')
    def test_follower_cannot_rebuild_primary_root(self):
        import shutil
        self.write(self.a,'a.epub',b'book');self.write(self.b,'a.epub',b'book')
        marker=self.root/'.device';marker.write_text('token')
        pair=self.cfg['pairs'][0];pair['left']['identity']={'path':str(marker),'token':'token'};pair['left_authoritative']=True
        engine.run(self.cfg,self.db);shutil.rmtree(self.a)
        self.assertEqual(engine.run(self.cfg,self.db),1);self.assertFalse(self.a.exists())
    def test_missing_root_is_not_rebuilt_from_partial_peer(self):
        import shutil
        self.write(self.a,'a.epub',b'a');self.write(self.a,'b.epub',b'b')
        self.write(self.b,'a.epub',b'a');self.write(self.b,'b.epub',b'b')
        marker=self.root/'.device';marker.write_text('token')
        self.cfg['pairs'][0]['left']['identity']={'path':str(marker),'token':'token'}
        engine.run(self.cfg,self.db);shutil.rmtree(self.a);(self.b/'b.epub').unlink()
        self.assertEqual(engine.run(self.cfg,self.db),1);self.assertFalse(self.a.exists())
    def test_interrupted_deletion_after_quarantine_completes_ledger(self):
        from trash import create_archive
        pair=self.cfg['pairs'][0];pair.update(delete_enabled=True,delete_grace_seconds=0);self.cfg['trash_dir']=str(self.root/'trash')
        for i in range(10):
            self.write(self.a,f'{i}.epub',f'book{i}'.encode());self.write(self.b,f'{i}.epub',f'book{i}'.encode())
        engine.run(self.cfg,self.db);(self.a/'1.epub').unlink()
        h=engine.sha(self.b/'1.epub');endpoint=engine.Local(self.b)
        event=create_archive(endpoint,'1.epub',h,self.cfg['trash_dir'],pair='test',device='right')
        endpoint.quarantine('1.epub',h,Path(event).name)
        detail={'kind':'trash','path':'1.epub','digest':h,'missing_side':'left','surviving_side':'right','event':event}
        db=sqlite3.connect(self.db);db.execute('insert into pending values (?,?)',('test',json.dumps(detail)));db.commit();db.close()
        self.assertEqual(engine.run(self.cfg,self.db),0)
        db=sqlite3.connect(self.db);self.assertEqual(db.execute('select count(*) from tombstones').fetchone()[0],1);self.assertEqual(db.execute('select count(*) from pending').fetchone()[0],0);db.close()
        self.assertFalse((self.b/'1.epub').exists())
    def test_interrupted_deletion_with_partial_sidecar_is_held(self):
        from trash import create_archive
        pair=self.cfg['pairs'][0];pair.update(delete_enabled=True,delete_grace_seconds=0);self.cfg['trash_dir']=str(self.root/'trash')
        self.write(self.a,'a.epub',b'book');self.write(self.b,'a.epub',b'book');self.write(self.b,'a.sdr/note',b'note');engine.run(self.cfg,self.db)
        (self.a/'a.epub').unlink();h=engine.sha(self.b/'a.epub');ep=engine.Local(self.b)
        event=create_archive(ep,'a.epub',h,self.cfg['trash_dir'],pair='test',device='right')
        q=self.root/'.reading-sync-quarantine'/Path(event).name;q.mkdir(parents=True);(self.b/'a.sdr').rename(q/'sidecar')
        detail={'kind':'trash','path':'a.epub','digest':h,'missing_side':'left','surviving_side':'right','event':event}
        db=sqlite3.connect(self.db);db.execute('insert into pending values (?,?)',('test',json.dumps(detail)));db.commit();db.close()
        with self.assertRaisesRegex(RuntimeError,'unfinished deletion'):engine.run(self.cfg,self.db)
        self.assertTrue((self.b/'a.epub').exists());self.assertEqual((q/'sidecar/note').read_bytes(),b'note')
    def test_interrupted_root_build_is_held_without_erasing_stage(self):
        import shutil
        self.write(self.a,'a.epub',b'book');self.write(self.b,'a.epub',b'book')
        marker=self.root/'.device';marker.write_text('token')
        self.cfg['pairs'][0]['left']['identity']={'path':str(marker),'token':'token'}
        engine.run(self.cfg,self.db);shutil.rmtree(self.a)
        stage=self.root/'.reading-sync-recovery-old';stage.mkdir();(stage/'partial').write_text('keep')
        db=sqlite3.connect(self.db);db.execute('insert into pending values (?,?)',('test',json.dumps({'kind':'recover-root','target':'left','stage':str(stage)})));db.commit();db.close()
        with self.assertRaisesRegex(RuntimeError,'unfinished root recovery'):engine.run(self.cfg,self.db)
        self.assertTrue((stage/'partial').exists());self.assertFalse(self.a.exists())
    def test_completed_root_rename_is_acknowledged_after_crash(self):
        import hashlib
        self.write(self.a,'a.epub',b'book');self.write(self.b,'a.epub',b'book')
        marker=self.root/'.device';marker.write_text('token')
        self.cfg['pairs'][0]['left']['identity']={'path':str(marker),'token':'token'}
        engine.run(self.cfg,self.db)
        expected={'a.epub':hashlib.sha256(b'book').hexdigest()}
        db=sqlite3.connect(self.db);db.execute('insert into pending values (?,?)',('test',json.dumps({'kind':'recover-root','target':'left','stage':'unused','expected':expected})));db.commit();db.close()
        self.assertEqual(engine.run(self.cfg,self.db),0)
        db=sqlite3.connect(self.db);self.assertEqual(db.execute('select count(*) from pending').fetchone()[0],0);db.close()
    def test_unexpected_root_during_recovery_is_never_replaced(self):
        self.write(self.a,'a.epub',b'different');self.write(self.b,'a.epub',b'book')
        marker=self.root/'.device';marker.write_text('token')
        self.cfg['pairs'][0]['left']['identity']={'path':str(marker),'token':'token'}
        engine.run(self.cfg,self.db)
        db=sqlite3.connect(self.db);db.execute('insert into pending values (?,?)',('test',json.dumps({'kind':'recover-root','target':'left','stage':'unused','expected':{'a.epub':'0'*64}})));db.commit();db.close()
        with self.assertRaisesRegex(RuntimeError,'unfinished root recovery'):engine.run(self.cfg,self.db)
        self.assertEqual((self.a/'a.epub').read_bytes(),b'different')
    def test_absent_root_requires_enrolled_sibling_marker(self):
        marker=self.root/'.identity';marker.write_text('device-id')
        self.b.rmdir();ep=engine.Local(self.b)
        with self.assertRaises(ValueError): ep.root_status()
        with self.assertRaises(ValueError): ep.root_status({'path':str(marker),'token':'wrong'})
        identity={'path':str(marker),'token':'device-id'}
        self.assertEqual(ep.root_status(identity),'missing')
        stage=ep.recovery_stage();(stage.root/'x').write_text('safe')
        ep.finish_recovery(stage,identity)
        self.assertEqual((self.b/'x').read_text(),'safe')
    def test_recovery_never_replaces_a_root_that_reappeared(self):
        marker=self.root/'.identity';marker.write_text('device-id');self.b.rmdir()
        ep=engine.Local(self.b);identity={'path':str(marker),'token':'device-id'};stage=ep.recovery_stage()
        self.b.mkdir();(self.b/'new').write_text('do not overwrite')
        with self.assertRaises(RuntimeError):ep.finish_recovery(stage,identity)
        self.assertEqual((self.b/'new').read_text(),'do not overwrite')
    def test_source_scan_error_cannot_look_like_deletion(self):
        import os,subprocess
        self.write(self.a,'a.epub',b'book')
        fake=self.root/'fake';fake.mkdir();tool=fake/'sha256sum';tool.write_text('#!/bin/sh\nexit 42\n');tool.chmod(0o755)
        command=engine.remote_inventory_command(str(self.a),exclude_sidecars=True)
        result=subprocess.run(['sh','-c',command],env={**os.environ,'PATH':str(fake)+':'+os.environ['PATH']},stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        self.assertNotEqual(result.returncode,0)
    def test_symlinked_book_or_directory_stops_scan(self):
        outside=self.root/'outside';outside.mkdir();(outside/'a.epub').write_bytes(b'book')
        (self.a/'linked').symlink_to(outside,target_is_directory=True)
        with self.assertRaises(ValueError):engine.inventory_local(self.a)
        (self.a/'linked').unlink();(self.a/'a.epub').symlink_to(outside/'a.epub')
        with self.assertRaises(ValueError):engine.inventory_local(self.a)
    def test_destination_parent_symlink_is_rejected(self):
        other=self.root/'outside'; other.mkdir(); (self.b/'escape').symlink_to(other, target_is_directory=True)
        self.write(self.a,'escape/new.epub',b'book')
        with self.assertRaises(ValueError): engine.run(self.cfg,self.db)
        self.assertFalse((other/'new.epub').exists())
    def test_invalid_destination_name_stops_scan(self):
        self.write(self.a,'book:bad.epub',b'book')
        with self.assertRaises(ValueError): engine.run(self.cfg,self.db)

    def test_sidecar_collision_does_not_block_other_books(self):
        self.write(self.a,'a.epub',b'book'); self.write(self.b,'a.sdr/metadata.epub.lua',b'notes')
        self.write(self.a,'b.epub',b'another')
        self.assertEqual(engine.run(self.cfg,self.db),1)
        self.assertEqual((self.b/'a.sdr/metadata.epub.lua').read_bytes(),b'notes')
        self.assertFalse((self.b/'a.epub').exists())
        self.assertEqual((self.b/'b.epub').read_bytes(),b'another')

if __name__=='__main__': unittest.main()
