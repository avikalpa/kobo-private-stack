#!/usr/bin/env python3
"""Plan conservative book reconciliation from two inventories and a common base.

Keys are relative POSIX paths; values are SHA-256 hex strings.  Operations are
proposals only. Callers must verify current file identity and no-replace moves.
"""
from collections import defaultdict
from dataclasses import dataclass

@dataclass(frozen=True)
class Operation:
    kind: str
    side: str
    src: str
    dst: str
    digest: str


def plan(base, left, right, *, left_authoritative=False):
    """Return operations and conflicts. Never infer a move for duplicated bytes.

    A missing book is held for review, not treated as an instruction to delete
    or as a new copy. Simultaneous, incompatible moves are held as conflicts.
    """
    ops, conflicts = [], []
    def reverse(tree):
        out = defaultdict(list)
        for path, digest in tree.items(): out[digest].append(path)
        return out
    li, ri, bi = reverse(left), reverse(right), reverse(base)
    def occupied(tree, path): return any(p.casefold() == path.casefold() for p in tree)
    claimed_l, claimed_r = set(), set()
    for old, digest in sorted(base.items()):
        ls, rs = li.get(digest, []), ri.get(digest, [])
        if len(bi[digest]) != 1 or len(ls) > 1 or len(rs) > 1:
            conflicts.append((old, 'ambiguous duplicate')); continue
        lp, rp = (ls[0] if ls else None), (rs[0] if rs else None)
        if lp: claimed_l.add(lp)
        if rp: claimed_r.add(rp)
        if lp == rp and lp is not None: continue
        if lp is None or rp is None:
            conflicts.append((old, 'missing or changed content')); continue
        if lp == old and rp != old and not left_authoritative:
            if occupied(left,rp): conflicts.append((rp, 'destination occupied'))
            else: ops.append(Operation('move', 'left', lp, rp, digest))
        elif rp == old and lp != old:
            if occupied(right,lp): conflicts.append((lp, 'destination occupied'))
            else: ops.append(Operation('move', 'right', rp, lp, digest))
        else: conflicts.append((old, 'concurrent moves'))
    known = set(bi)
    for digest in sorted(set(li) | set(ri)):
        if digest in known: continue
        ls, rs = li.get(digest, []), ri.get(digest, [])
        if len(ls) > 1 or len(rs) > 1:
            conflicts.append((digest[:12], 'ambiguous new duplicate')); continue
        lp, rp = (ls[0] if ls else None), (rs[0] if rs else None)
        if lp and rp:
            if lp != rp: conflicts.append((lp, 'same new content at different paths'))
        elif lp:
            if occupied(right,lp): conflicts.append((lp, 'different content at destination'))
            else: ops.append(Operation('copy', 'right', lp, lp, digest))
        elif rp and not left_authoritative:
            if occupied(left,rp): conflicts.append((rp, 'different content at destination'))
            else: ops.append(Operation('copy', 'left', rp, rp, digest))
    return ops, conflicts
