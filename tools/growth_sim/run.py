#!/usr/bin/env python3
"""Run the growth services over captured terrain.  See README.md.

  run.py LABEL [--src DIR] [--data DIR] [--out DIR] [--jobs N] [key=value ...]

key=value pairs are passed to simhost/sim.lua (e.g. wet=3)."""
import argparse, glob, os, shutil, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
CACHE = os.path.expanduser('~/Library/Caches/roads-growth-sim')
WORLDS = ['testlandia', 'world5', 'world4', 'creative', 'seed120', 'seed777']
LUANTI = os.environ.get('LUANTI', '/Applications/luanti.app/Contents/MacOS/luanti')

ap = argparse.ArgumentParser()
ap.add_argument('label')
ap.add_argument('--src', default=os.path.join(HERE, '..', '..', 'src'))
ap.add_argument('--data', default=os.environ.get('GROWTH_SIM_DATA', CACHE + '/data'))
ap.add_argument('--out', default=os.environ.get('GROWTH_SIM_OUT', CACHE + '/results'))
ap.add_argument('--worlds', default=','.join(WORLDS))
ap.add_argument('--n', type=int, default=20, help='starts per world')
ap.add_argument('--parts', type=int, default=4, help='worker processes per world')
ap.add_argument('--cycles', type=int, default=6)
ap.add_argument('--seed', type=int, default=4242)
ap.add_argument('--jobs', type=int, default=int(os.environ.get('J', '9')))
ap.add_argument('extra', nargs='*')
a = ap.parse_args()

src, data, out = [os.path.abspath(p) for p in (a.src, a.data, a.out)]
worlds = a.worlds.split(',')
for w in worlds:
    if not os.path.exists(f'{data}/{w}/nodes.bin'):
        sys.exit(f'missing terrain {data}/{w}; see README.md')
if not os.path.isdir(src):
    sys.exit(f'no such src: {src}')
os.makedirs(out, exist_ok=True)
for f in glob.glob(f'{out}/{a.label}.*.txt*'):
    os.remove(f)

# Private user path (own nullgame + simhost) so the real mod install is never loaded.
work = tempfile.mkdtemp(prefix='growth-sim-')
user = f'{work}/user'
os.makedirs(f'{user}/games/nullgame/mods')
open(f'{user}/games/nullgame/game.conf', 'w').write('title = nullgame\n')
os.symlink(f'{HERE}/simhost', f'{user}/games/nullgame/mods/simhost')
shutil.copytree(src, f'{work}/src')   # snapshot, so edits during a run do not leak in


def one(job):
    i, (w, p) = job
    tag = f'{a.label}.{w}.{p}'
    d = f'{work}/{tag}'
    os.makedirs(d)
    res = f'{out}/{tag}.txt'
    opts = dict(src=f'{work}/src', world=f'{data}/{w}', sim=f'{HERE}/simhost', out=f'{d}/out.txt')
    lua = ','.join(f'{k}=[[{v}]]' for k, v in opts.items())
    lua += f',n={a.n},part={p},parts={a.parts},cycles={a.cycles},seed={a.seed}'
    lua += ''.join(',' + x for x in a.extra)
    open(f'{d}/args.lua', 'w').write('return {' + lua + '}')
    open(f'{d}/world.mt', 'w').write('gameid = nullgame\nbackend = dummy\nplayer_backend = dummy\nauth_backend = files\nmod_storage_backend = dummy\n')
    port = 20000 + (os.getpid() * 37 + i) % 20000
    open(f'{d}/c.conf', 'w').write(f'sim_args = args.lua\nmg_name = singlenode\nserver_announce = false\nsecure.trusted_mods = simhost\nbind_address = 127.0.0.1\nport = {port}\n')
    env = dict(os.environ, LUANTI_USER_PATH=user, MINETEST_USER_PATH=user)
    r = subprocess.run([LUANTI, '--server', '--world', d, '--config', f'{d}/c.conf', '--logfile', ''],
                       env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if os.path.exists(f'{d}/out.txt.err'):
        return tag + ' ERROR ' + open(f'{d}/out.txt.err').read()[:1500]
    if not os.path.exists(f'{d}/out.txt'):
        return tag + ' NO OUTPUT ' + r.stdout[-1500:]
    shutil.move(f'{d}/out.txt', res)

t = time.time()
bad = 0
with ThreadPoolExecutor(a.jobs) as ex:
    for m in ex.map(one, enumerate([(w, p) for w in worlds for p in range(a.parts)])):
        if m:
            bad += 1
            print(m)
shutil.rmtree(work, ignore_errors=True)
print(f'{a.label}: {time.time() - t:.0f}s, results in {out}' + (f', {bad} FAILED' if bad else ''))
sys.exit(1 if bad else 0)
