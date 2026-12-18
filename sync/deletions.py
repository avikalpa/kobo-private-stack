"""Plan recoverable removals without confusing a missing root with a deletion."""
from collections import Counter, defaultdict
from dataclasses import dataclass
import math

@dataclass(frozen=True)
class Removal:
    path: str
    digest: str
    missing_side: str
    surviving_side: str


def plan_removals(base, left, right, *, left_root_missing=False,
                  right_root_missing=False, max_fraction=0.20):
    """Return safe individual removal candidates and explicit holds.

    Inventories must be complete, verified scans. This function never mutates
    files and does not infer a deletion from a missing sync root. A candidate
    requires one unchanged, uniquely identified survivor, with no competing
    content at the missing path.
    """
    if left_root_missing or right_root_missing:
        return [], [('root', 'missing root requires recovery')]
    if base and (not left or not right):
        return [], [('root', 'existing empty root requires review')]
    lc,rc,bc=Counter(left.values()),Counter(right.values()),Counter(base.values())
    candidates,held=[],[]
    for path,digest in sorted(base.items()):
        lp=[p for p,h in left.items() if h==digest]
        rp=[p for p,h in right.items() if h==digest]
        if bc[digest]!=1 or lc[digest]>1 or rc[digest]>1: continue
        if not lp and rp==[path]:
            if path in left: held.append((path,'missing side has changed content'))
            else: candidates.append(Removal(path,digest,'left','right'))
        elif not rp and lp==[path]:
            if path in right: held.append((path,'missing side has changed content'))
            else: candidates.append(Removal(path,digest,'right','left'))
        elif not lp and not rp:
            held.append((path,'no surviving tracked copy'))
        elif (not lp and rp!=[path]) or (not rp and lp!=[path]):
            held.append((path,'deletion conflicts with a move'))
    limit=max(1,math.floor(len(base)*max_fraction))
    for side in ('left','right'):
        group=[x for x in candidates if x.missing_side==side]
        if len(group)>limit:
            held.extend((x.path,'large deletion requires review') for x in group)
            candidates=[x for x in candidates if x.missing_side!=side]
    return candidates,held


def plan_root_recovery(base, survivor, tombstones=()):
    """Return paths safe to restore from a complete surviving inventory.

    The caller must first prove the registered root is absent on an online,
    enrolled filesystem. Do not recreate it from an empty or incomplete peer.
    """
    if not survivor: return {}, [('root','surviving folder empty')]
    counts=Counter(survivor.values()); base_counts=Counter(base.values())
    by_hash=defaultdict(list)
    for path,digest in survivor.items(): by_hash[digest].append(path)
    tombstones=set(tombstones); restore={}; held=[]
    for old,digest in sorted(base.items()):
        found=by_hash.get(digest,[])
        if base_counts[digest]!=1 or counts[digest]!=1:
            held.append((old,'tracked book missing or ambiguous')); continue
        path=found[0]
        if (path,digest) in tombstones or (old,digest) in tombstones:
            held.append((path,'book is tombstoned')); continue
        restore[path]=digest
    # Stop rather than create a deceptively incomplete recovered library.
    if held: return {},held
    known=set(base.values())
    for path,digest in survivor.items():
        if digest not in known and (path,digest) in tombstones:
            held.append((path,'reappearing deleted book requires review'))
        elif digest not in known and counts[digest]==1:
            restore[path]=digest
        elif digest not in known and counts[digest]>1:
            held.append((path,'new book has duplicate content'))
    if held: return {},held
    return restore,[]
