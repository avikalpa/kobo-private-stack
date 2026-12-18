import hashlib,sys,tempfile,unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'sync'))
from engine import Local
from recovery import restore_root

class RootRecovery(unittest.TestCase):
    def setUp(self):
        self.t=tempfile.TemporaryDirectory();self.addCleanup(self.t.cleanup)
        self.root=Path(self.t.name);self.src=self.root/'src';self.src.mkdir()
        self.dst=self.root/'dst';self.marker=self.root/'.device-id';self.marker.write_text('token')
        self.identity={'path':str(self.marker),'token':'token'}
    def test_restores_books_and_annotations_in_one_root_rename(self):
        (self.src/'deep').mkdir();(self.src/'deep/a.epub').write_bytes(b'book')
        (self.src/'deep/a.sdr').mkdir();(self.src/'deep/a.sdr/note.lua').write_bytes(b'notes')
        h=hashlib.sha256(b'book').hexdigest();target=Local(self.dst);stage=target.recovery_stage()
        restore_root(Local(self.src),target,{'deep/a.epub':h},self.identity,stage)
        self.assertEqual((self.dst/'deep/a.epub').read_bytes(),b'book')
        self.assertEqual((self.dst/'deep/a.sdr/note.lua').read_bytes(),b'notes')
        self.assertFalse(stage.root.exists())
    def test_orphan_sidecars_and_empty_directories_survive(self):
        (self.src/'a.epub').write_bytes(b'book')
        (self.src/'old.sdr').mkdir();(self.src/'old.sdr/marker.txt').write_bytes(b'notes marker')
        (self.src/'empty'/'deeper').mkdir(parents=True)
        target=Local(self.dst);stage=target.recovery_stage()
        restore_root(Local(self.src),target,{'a.epub':hashlib.sha256(b'book').hexdigest()},self.identity,stage)
        self.assertEqual((self.dst/'old.sdr/marker.txt').read_bytes(),b'notes marker')
        self.assertTrue((self.dst/'empty/deeper').is_dir())
    def test_changed_book_does_not_publish_incomplete_root(self):
        (self.src/'a.epub').write_bytes(b'new');target=Local(self.dst);stage=target.recovery_stage()
        with self.assertRaises(ValueError):restore_root(Local(self.src),target,{'a.epub':hashlib.sha256(b'old').hexdigest()},self.identity,stage)
        self.assertFalse(self.dst.exists())
    def test_open_book_snapshot_must_be_stable(self):
        (self.src/'a.epub').write_bytes(b'book');(self.src/'a.sdr').mkdir();(self.src/'a.sdr/note').write_bytes(b'first')
        class ChangingSource(Local):
            def __init__(self,root): super().__init__(root);self.calls=0
            def is_open(self,rel): return True
            def archive(self,rel,companion,out):
                super().archive(rel,companion,out);self.calls+=1
                if self.calls==1:(self.root/'a.sdr/note').write_bytes(b'changed')
        target=Local(self.dst);stage=target.recovery_stage()
        with self.assertRaisesRegex(RuntimeError,'changed during backup'):
            restore_root(ChangingSource(self.src),target,{'a.epub':hashlib.sha256(b'book').hexdigest()},self.identity,stage)
        self.assertFalse(self.dst.exists())
    def test_unsafe_sidecar_never_published(self):
        (self.src/'a.epub').write_bytes(b'book');(self.src/'a.sdr').mkdir();(self.src/'a.sdr/link').symlink_to('/etc/passwd')
        target=Local(self.dst);stage=target.recovery_stage()
        with self.assertRaises(ValueError):restore_root(Local(self.src),target,{'a.epub':hashlib.sha256(b'book').hexdigest()},self.identity,stage)
        self.assertFalse(self.dst.exists())
if __name__=='__main__':unittest.main()
