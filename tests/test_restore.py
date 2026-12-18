import hashlib,sqlite3,sys,tempfile,unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'sync'))
from engine import Local
from trash import create_archive
from restore import extract

class Restore(unittest.TestCase):
    def setUp(self):
        self.t=tempfile.TemporaryDirectory();self.addCleanup(self.t.cleanup);self.root=Path(self.t.name)
        source=self.root/'books';source.mkdir();(source/'a.epub').write_bytes(b'book');(source/'a.sdr').mkdir();(source/'a.sdr/note').write_bytes(b'notes')
        self.trash=self.root/'trash';self.hash=hashlib.sha256(b'book').hexdigest()
        self.event=Path(create_archive(Local(source),'a.epub',self.hash,self.trash,pair='p',device='reader'))
        self.db=self.root/'state.sqlite';db=sqlite3.connect(self.db);db.execute('create table tombstones (pair,path,digest,deleted_by,created,trash,quarantine)');db.execute('insert into tombstones values (?,?,?,?,?,?,?)',('p','a.epub',self.hash,'left',1,str(self.event),'x'));db.commit();db.close()
        self.out=self.root/'output';self.out.mkdir()
    def test_extracts_book_and_sidecar_without_touching_original(self):
        target=extract(self.db,self.trash,self.event.name,self.out)
        self.assertEqual((target/'a.epub').read_bytes(),b'book');self.assertEqual((target/'a.sdr/note').read_bytes(),b'notes')
        self.assertTrue((self.root/'books/a.epub').exists())
        with self.assertRaises(OSError):extract(self.db,self.trash,self.event.name,self.out)
    def test_refuses_unrecorded_or_modified_backup(self):
        with self.assertRaises(ValueError):extract(self.db,self.trash,'../x',self.out)
        (self.event/'manifest.json').write_text('{}')
        with self.assertRaises(ValueError):extract(self.db,self.trash,self.event.name,self.out)
if __name__=='__main__':unittest.main()
