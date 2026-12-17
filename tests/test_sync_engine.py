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
