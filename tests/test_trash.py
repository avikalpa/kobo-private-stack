import hashlib,io,sys,tarfile,tempfile,unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'sync'))
from trash import verify_archive,create_archive
from engine import Local

class ArchiveSafety(unittest.TestCase):
    def setUp(self):
        self.t=tempfile.TemporaryDirectory();self.addCleanup(self.t.cleanup);self.p=Path(self.t.name)/'a.tar'
    def archive(self,items):
        with tarfile.open(self.p,'w') as f:
            for name,kind,data in items:
                i=tarfile.TarInfo(name)
                if kind=='file': i.size=len(data);f.addfile(i,io.BytesIO(data))
                else: i.type=tarfile.SYMTYPE;i.linkname='elsewhere';f.addfile(i)
    def test_verified_book_and_annotation(self):
        self.archive([('deep/a.epub','file',b'book'),('deep/a.sdr/note.lua','file',b'note')])
        self.assertEqual(verify_archive(self.p,'deep/a.epub','deep/a.sdr',hashlib.sha256(b'book').hexdigest())[0],2)
    def test_archive_endpoint_preserves_annotations_before_mutation(self):
        source=Path(self.t.name)/'books';source.mkdir();(source/'a.epub').write_bytes(b'book')
        (source/'a.sdr').mkdir();(source/'a.sdr'/'note.lua').write_bytes(b'handwriting')
        h=hashlib.sha256(b'book').hexdigest()
        event=Path(create_archive(Local(source),'a.epub',h,Path(self.t.name)/'trash',pair='pair',device='reader'))
        self.assertTrue((source/'a.epub').exists())
        with tarfile.open(event/'snapshot.tar') as t:
            self.assertEqual(t.extractfile('a.sdr/note.lua').read(),b'handwriting')
        self.assertTrue((event/'manifest.json').exists())
    def test_quarantine_after_verified_backup_preserves_reader_state(self):
        source=Path(self.t.name)/'books';source.mkdir();(source/'a.epub').write_bytes(b'book')
        (source/'a.sdr').mkdir();(source/'a.sdr'/'note.lua').write_bytes(b'private notes')
        h=hashlib.sha256(b'book').hexdigest(); ep=Local(source)
        event=Path(create_archive(ep,'a.epub',h,Path(self.t.name)/'trash',pair='p',device='reader'))
        quarantine=Path(ep.quarantine('a.epub',h,event.name))
        self.assertFalse((source/'a.epub').exists());self.assertFalse((source/'a.sdr').exists())
        self.assertEqual((quarantine/'book').read_bytes(),b'book')
        self.assertEqual((quarantine/'sidecar'/'note.lua').read_bytes(),b'private notes')
        with tarfile.open(event/'snapshot.tar') as t:self.assertEqual(t.extractfile('a.sdr/note.lua').read(),b'private notes')
    def test_changed_book_never_quarantined(self):
        source=Path(self.t.name)/'books';source.mkdir();(source/'a.epub').write_bytes(b'new')
        with self.assertRaises(RuntimeError): Local(source).quarantine('a.epub',hashlib.sha256(b'old').hexdigest(),'abc-123')
        self.assertEqual((source/'a.epub').read_bytes(),b'new')
    def test_archive_refuses_symlink_annotation(self):
        source=Path(self.t.name)/'books';source.mkdir();(source/'a.epub').write_bytes(b'book')
        (source/'a.sdr').mkdir();(source/'a.sdr'/'link').symlink_to('/etc/passwd')
        with self.assertRaises(ValueError): create_archive(Local(source),'a.epub',hashlib.sha256(b'book').hexdigest(),Path(self.t.name)/'trash',pair='pair',device='reader')
        self.assertTrue((source/'a.epub').exists())
    def test_reject_links_traversal_changed_bytes_and_extra(self):
        h=hashlib.sha256(b'book').hexdigest()
        for items in ([('deep/a.epub','file',b'bad')],[('deep/a.epub','file',b'book'),('deep/a.sdr/link','link',b'')],[('../evil','file',b'x')],[('deep/a.epub','file',b'book'),('other','file',b'x')]):
            self.archive(items)
            with self.assertRaises(ValueError):verify_archive(self.p,'deep/a.epub','deep/a.sdr',h)
if __name__=='__main__':unittest.main()
