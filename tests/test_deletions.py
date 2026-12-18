import sys,unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'sync'))
from deletions import plan_removals,plan_root_recovery,Removal

class DeletePlanning(unittest.TestCase):
    def setUp(self): self.base={f'{i}.epub':str(i) for i in range(10)}
    def test_one_deleted_each_direction(self):
        left=dict(self.base); left.pop('1.epub')
        self.assertEqual(plan_removals(self.base,left,self.base)[0],[Removal('1.epub','1','left','right')])
        self.assertEqual(plan_removals(self.base,self.base,left)[0],[Removal('1.epub','1','right','left')])
    def test_empty_or_missing_root_never_becomes_deletion(self):
        self.assertFalse(plan_removals(self.base,{},self.base)[0])
        self.assertFalse(plan_removals(self.base,{},self.base,left_root_missing=True)[0])
    def test_many_missing_are_held(self):
        left=dict(self.base)
        for i in range(3): left.pop(f'{i}.epub')
        ops,held=plan_removals(self.base,left,self.base)
        self.assertFalse(ops); self.assertEqual(len(held),3)
    def test_changed_or_moved_survivor_is_held(self):
        left=dict(self.base); left.pop('1.epub'); left['1.epub']='different'
        self.assertFalse(plan_removals(self.base,left,self.base)[0])
        left.pop('1.epub'); right=dict(self.base); right.pop('1.epub');right['new.epub']='1'
        self.assertFalse(plan_removals(self.base,left,right)[0])
    def test_missing_root_restores_current_unambiguous_paths(self):
        survivor=dict(self.base);survivor.pop('1.epub');survivor['moved/1.epub']='1'
        restore,held=plan_root_recovery(self.base,survivor)
        self.assertFalse(held);self.assertEqual(restore['moved/1.epub'],'1')
    def test_missing_survivor_or_tombstone_never_recreates_root(self):
        survivor=dict(self.base);survivor.pop('1.epub')
        self.assertFalse(plan_root_recovery(self.base,survivor)[0])
        self.assertFalse(plan_root_recovery(self.base,self.base,{('1.epub','1')})[0])

if __name__=='__main__': unittest.main()
