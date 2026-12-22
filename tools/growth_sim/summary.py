#!/usr/bin/env python3
"""Summarise results: summary.py LABEL  |  summary.py BASE_LABEL OTHER_LABEL  (paired).

Results are read from --out (default ~/Library/Caches/roads-growth-sim/results).
To add a counter: emit count('name') in simhost/sim.lua (it lands in each ROAD
record as name=N) and add 'name' to COUNTERS below."""
import argparse, glob, os, random, statistics, sys

CACHE = os.path.expanduser('~/Library/Caches/roads-growth-sim')
WORLDS = ['testlandia', 'world5', 'world4', 'creative', 'seed120', 'seed777']
# (row name, ROAD key, how to show).  'sum' = total over roads, 'roads' = roads with count > 0.
# A key ending in * adds up every counter with that prefix.
COUNTERS = [('bridges built', 'target:bridge:composed', 'sum'),
            ('docks built', 'target:dock:composed', 'sum'),
            ('partial segments', 'target:partial:segment', 'sum'),
            ('track attempts', 'target:track:*', 'sum'),
            ('tracks built', 'target:track:composed', 'sum'),
            ('track nodes', 'track:nodes', 'sum'),
            ('track climb', 'track:climb', 'sum'),
            ('footbridges built', 'fb:built', 'sum'),
            ('footbridge nodes', 'fb:cells', 'sum'),
            ('footbridges over water', 'fb:water', 'sum'),
            ('footbridges over air', 'fb:air', 'sum')]
GRID = {}


def grid(data, w):
    """Height/water grid for a world: first N*N bytes surface height, then water flag."""
    f = f'{data}/height.{w}.bin'
    if not os.path.exists(f):
        lo, hi, ylo, yhi = map(int, open(f'{data}/{w}/meta.txt').read().split())
        N = hi - lo + 1
        names = open(f'{data}/{w}/palette.txt').read().split('\n')
        soft = {i + 1 for i, n in enumerate(names) if n == 'air' or (any(k in n for k in (
            'leaves', 'tree', 'flower', 'grass', 'fern', 'vine', 'mushroom', 'snow', 'bamboo', 'reeds', 'cocoa',
            'bush', 'clover', 'seagrass', 'kelp', 'log')) and 'dirt' not in n and n != 'mcl_core:snowblock')}
        wat = {i + 1 for i, n in enumerate(names) if 'water' in n or n == 'mcl_core:ice'}
        cls = bytes((0 if i in soft else 2 if i in wat else 1) for i in range(256))
        d = open(f'{data}/{w}/nodes.bin', 'rb').read().translate(cls)
        C, NY = N // 80, (yhi - ylo + 1) // 80
        HT, WT = bytearray(N * N), bytearray(N * N)
        for cx in range(C):
            for cz in range(C):
                for x in range(80):
                    for z in range(80):
                        for cy in range(NY - 1, -1, -1):
                            o = (((cx * C + cz) * NY + cy) * 6400 + x * 80 + z) * 80
                            s = d[o:o + 80]
                            k = max(s.rfind(b'\x01'), s.rfind(b'\x02'))
                            if k >= 0:
                                i = (cz * 80 + z) * N + cx * 80 + x
                                HT[i] = min(255, cy * 80 + k); WT[i] = s[k] == 2
                                break
        open(f, 'wb').write(bytes(HT) + bytes(WT))
    if w not in GRID:
        b = open(f, 'rb').read()
        GRID[w] = (b, int((len(b) // 2) ** .5))
    return GRID[w]


def sea_ahead(data, w, x, z, dx, dz):
    """True when the area ahead of a stuck endpoint is mostly water (432 = dump half-width)."""
    b, N = grid(data, w)
    wat = tot = 0
    for a in range(8, 73, 4):
        for l in range(-32, 33, 4):
            X, Z = x + a * dx - l * dz + 432, z + a * dz + l * dx + 432
            if 0 <= X < N and 0 <= Z < N:
                tot += 1; wat += b[N * N + Z * N + X]
    return tot > 0 and wat / tot >= .6


def load(out, data, label):
    """{(world, start): road dict}; start failures appear as {'end': 'nostart'}."""
    R, files = {}, glob.glob(f'{out}/{label}.*.txt')
    if not files:
        sys.exit(f'no results for label {label} in {out}')
    for f in sorted(files):
        w = os.path.basename(f)[len(label) + 1:].split('.')[0]
        if w not in WORLDS:
            continue
        done = False
        for line in open(f):
            p = line.rstrip('\n').split('\t')
            if p[0] == 'END':
                done = True
            elif p[0] == 'START_FAIL':
                R[(w, int(p[1]))] = {'end': 'nostart', 'adv': 0, 'cpu': 0.0, 'why': p[4], 'c': {}}
            elif p[0] == 'ROAD':
                r = dict(kv.split('=', 1) for kv in p[1:])
                c = {k: int(v) for k, v in r.items() if ':' in k}
                fin = r['final']
                if fin in ('stopped', 'track_then_stuck', 'refused'):
                    fin = 'sea' if sea_ahead(data, w, int(r['ex']), int(r['ez']), int(r['dx']), int(r['dz'])) else 'land'
                elif fin == 'terminal':
                    fin = 'dock'
                else:
                    fin = 'growing'   # still open after the cycles, or reached the edge of the dump
                R[(w, int(r['start']))] = {'end': fin, 'adv': max(0, int(r['adv'])), 'cpu': float(r['cpu']),
                                           'why': r['why'], 'c': c}
        if not done:
            print(f'warning: {f} is incomplete', file=sys.stderr)
    return R


def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(q * len(xs)))] if xs else 0


def boot(d):
    random.seed(1)
    m = sorted(sum(random.choice(d) for _ in d) / len(d) for _ in range(2000))
    return m[50], m[1949]


def table(R, keys):
    roads = [R[k] for k in keys if R[k]['end'] != 'nostart']
    n = len(roads)
    E = lambda e: sum(r['end'] == e for r in roads)
    adv = [r['adv'] for r in roads]
    cpu = [r['cpu'] for r in roads]
    t = [('roads started', f'{n}/{len(keys)}'),
         ('still growing', f'{E("growing") / n:.0%}'), ('stopped on land', f'{E("land") / n:.0%}'),
         ('stopped at water', f'{E("sea") / n:.0%}'), ('ended in dock', f'{E("dock") / n:.0%}'),
         ('mean nodes grown', f'{sum(adv) / n:.0f}'), ('reach 400 nodes', f'{sum(x >= 400 for x in adv) / n:.0%}')]
    for name, key, how in COUNTERS:
        if key.endswith('*'):
            v = [sum(n for k, n in r['c'].items() if k.startswith(key[:-1])) for r in roads]
        else:
            v = [r['c'].get(key, 0) for r in roads]
        t.append((name, str(sum(v)) if how == 'sum' else str(sum(x > 0 for x in v))))
    t += [('cpu/road typical', f'{statistics.median(cpu):.1f}s'), ('cpu/road p90', f'{pct(cpu, .9):.1f}s'),
          ('cpu/road max', f'{max(cpu):.1f}s'), ('cpu total', f'{sum(cpu):.0f}s')]
    return t, roads


def reasons(roads, prefix):
    tot = {}
    for r in roads:
        for k, v in r['c'].items():
            if k.startswith(prefix):
                tot[k[len(prefix):]] = tot.get(k[len(prefix):], 0) + v
    return tot


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('labels', nargs='+')
    ap.add_argument('--data', default=os.environ.get('GROWTH_SIM_DATA', CACHE + '/data'))
    ap.add_argument('--out', default=os.environ.get('GROWTH_SIM_OUT', CACHE + '/results'))
    a = ap.parse_args()
    if len(a.labels) > 2:
        sys.exit('give one label, or two for a paired comparison')
    Rs = [load(a.out, a.data, l) for l in a.labels]
    keys = sorted(set.intersection(*[set(R) for R in Rs])) if len(Rs) == 2 else sorted(Rs[0])
    tabs = [table(R, keys) for R in Rs]
    print(f'{len(keys)} starts ({len(WORLDS)} worlds)' + ('; paired on all starts present in both' if len(Rs) == 2 else ''))
    w = max(len(k) for k, _ in tabs[0][0])
    print(f'{"":{w}s}  ' + '  '.join(f'{l:>14s}' for l in a.labels))
    for i, (k, _) in enumerate(tabs[0][0]):
        print(f'{k:{w}s}  ' + '  '.join(f'{t[0][i][1]:>14s}' for t in tabs))
        if k == 'mean nodes grown' and len(Rs) == 2:
            # Starts that got a road in either run, as in the means above.
            d = [Rs[1][x]['adv'] - Rs[0][x]['adv'] for x in keys
                 if Rs[0][x]['end'] != 'nostart' or Rs[1][x]['end'] != 'nostart']
            lo, hi = boot(d)
            print(f'{"  paired difference":{w}s}  {sum(d) / len(d):+14.0f}  (95% range {lo:+.0f} to {hi:+.0f})')
    for title, prefix in (('stop reasons', 'stop:'), ('search rejections (stopped cycles)', 'reject:'),
                           ('bridge discovery (sites, qualified, rejection reasons)', 'bridge:'),
                          ('dock phase', 'dock:'),
                          ('dock planner rejections', 'dockrej:')):
        print(f'\n{title}:')
        names = sorted(set().union(*[reasons(t[1], prefix) for t in tabs]))
        for nme in names:
            print(f'  {nme:34s}' + '  '.join(f'{reasons(t[1], prefix).get(nme, 0):>8d}' for t in tabs))


main()
