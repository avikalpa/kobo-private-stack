import sys
from pathlib import Path
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'sync'))
from reconcile import plan, Operation

class Reconciliation(unittest.TestCase):
    def test_addition_and_both_move_directions(self):
        b={'CR/a.epub':'a'}
        self.assertEqual(plan(b, {'CR/a.epub':'a','QR/b.epub':'b'}, {'CR/a.epub':'a'})[0], [Operation('copy','right','QR/b.epub','QR/b.epub','b')])
        self.assertEqual(plan(b, {'new/a.epub':'a'}, {'CR/a.epub':'a'})[0], [Operation('move','right','CR/a.epub','new/a.epub','a')])
        self.assertEqual(plan(b, {'CR/a.epub':'a'}, {'new/a.epub':'a'})[0], [Operation('move','left','CR/a.epub','new/a.epub','a')])
    def test_divergence_and_missing_never_overwrite(self):
        for l,r in [({'x.epub':'a'},{'y.epub':'a'}), ({},{'old.epub':'a'}), ({'old.epub':'b'},{'old.epub':'a'}), ({'old.epub':'a','copy.epub':'a'},{'old.epub':'a'})]:
            ops, conflicts=plan({'old.epub':'a'},l,r)
            self.assertFalse(ops); self.assertTrue(conflicts)
    def test_phone_is_follower(self):
        b={'a.epub':'a'}
        self.assertFalse(plan(b, {'a.epub':'a'}, {'other.epub':'a'}, left_authoritative=True)[0])
        self.assertEqual(plan(b, {'next/a.epub':'a'}, {'a.epub':'a'}, left_authoritative=True)[0][0].side,'right')

if __name__ == '__main__': unittest.main()
