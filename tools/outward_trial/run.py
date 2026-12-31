#!/usr/bin/env python3
"""Engine trial of the four-direction outward roads (#74 T7) in a disposable world.

Creates a scratch v7 world, copies the neighbouring Towns mod (and the mods the Towns
workshop world loads) read-only into its `worldmods/`, links this Roads checkout, and
installs the scratch helper mod `roads_outward_trial`. The real Towns coordinator builds a
medieval settlement; a scripted player stands near it and either automatic outward roads
(`--mode auto`) or the manual `/roads_outward list` and `all` (`--mode manual`) build the
roads through the real service. The helper inspects each road against the real nodes and
hashes the town footprint before and after. Nothing in any existing world, the installed
mods or the game is written. UDP port 30126 is used by default.

    python3 tools/outward_trial/run.py --luanti /path/to/luanti --mode auto --map-seed 2014
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HELPER = Path(__file__).resolve().parent
USER_DATA = Path.home() / 'Library/Application Support/minetest'


def copy_mods(source_world_mt, worldmods, towns_dir):
    lines = []
    for line in source_world_mt.read_text().splitlines():
        m = re.match(r'^\s*load_mod_([^=\s]+)\s*=\s*(.+?)\s*$', line)
        if not m or m.group(1) in ('towns', 'country_roads'):
            continue
        name, value = m.groups()
        src = Path(value) if Path(value).is_absolute() else USER_DATA / value
        if not (src / 'mod.conf').is_file():
            raise SystemExit('mod %s not found at %s' % (name, src))
        shutil.copytree(src, worldmods / name, ignore=shutil.ignore_patterns('.git', '__pycache__'))
        lines.append('load_mod_%s = true' % name)
    shutil.copytree(towns_dir, worldmods / 'towns', ignore=shutil.ignore_patterns('.git', '__pycache__', 'tools', 'docs', 'tests'))
    lines.append('load_mod_towns = true')
    return lines


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--luanti', default='/Applications/luanti.app/Contents/MacOS/luanti')
    ap.add_argument('--towns', type=Path, default=ROOT.parent / 'towns' if (ROOT.parent / 'towns').is_dir()
                    else USER_DATA / 'mods/towns', help='Towns mod source directory (read only)')
    ap.add_argument('--settings-from', type=Path, default=USER_DATA / 'worlds/TownsWorkshop',
                    help='world whose world.mt names the mods to copy (only world.mt is read)')
    ap.add_argument('--mode', choices=('auto', 'manual', 'paths'), default='auto')
    ap.add_argument('--map-seed', default='2014')
    ap.add_argument('--port', type=int, default=30126)
    ap.add_argument('--max-cells', type=int, default=12)
    ap.add_argument('--timeout', type=int, default=3600)
    ap.add_argument('--road-wait', type=int, default=900)
    ap.add_argument('--stop-in-paths', action='store_true',
                    help='auto mode: stop the server as soon as the first local path is being planned (restart trial)')
    ap.add_argument('--resume', type=Path, help='world directory kept by a --stop-in-paths run: start the server again on it')
    args = ap.parse_args()

    if args.resume:
        work = args.resume
        conf = (work / 'trial.conf').read_text().replace('roads_trial_stop_in_paths = 1', 'roads_trial_stop_in_paths = 0')
        (work / 'trial.conf').write_text(conf + 'roads_trial_resume = true\n')
        first = work / 'outward-trial.json'
        if first.exists():
            first.rename(work / 'outward-part1.json')
        return run_server(args, work, 'resumed')
    work = Path(tempfile.mkdtemp(prefix='roads-outward-trial-'))
    worldmods = work / 'worldmods'
    worldmods.mkdir()
    lines = ['gameid = mineclone2', 'backend = sqlite3', 'player_backend = sqlite3',
             'auth_backend = sqlite3', 'mod_storage_backend = sqlite3', 'creative_mode = true',
             'enable_damage = false', 'server_announce = false']
    lines += copy_mods(args.settings_from / 'world.mt', worldmods, args.towns)
    (worldmods / 'country_roads').symlink_to(ROOT, target_is_directory=True)
    helper = worldmods / 'roads_outward_trial'
    helper.mkdir()
    for name in ('init.lua', 'mod.conf'):
        shutil.copy2(HELPER / name, helper / name)
    lines += ['load_mod_country_roads = true', 'load_mod_roads_outward_trial = true']
    (work / 'world.mt').write_text('\n'.join(lines) + '\n')
    (work / 'map_meta.txt').write_text('mg_name = v7\nseed = %s\nchunksize = 5\n[end_of_params]\n' % args.map_seed)
    (work / 'trial.conf').write_text(
        'enable_ipv6 = false\nbind_address = 127.0.0.1\nserver_announce = false\n'
        'max_forceloaded_blocks = 4096\ntowns_auto_mode = on\n'
        'roads_growth_automatic = false\nroads_outward_automatic = %s\n'
        'roads_trial_mode = %s\nroads_trial_max_cells = %d\nroads_trial_road_wait = %d\n'
        'roads_trial_stop_in_paths = %d\n'
        % ('true' if args.mode == 'auto' else 'false', args.mode, args.max_cells, args.road_wait,
           1 if args.stop_in_paths else 0))
    # A private user directory, so mods installed in the real one (including another checkout of
    # Roads or Towns) cannot override the copies under test. Only the games directory is linked.
    user = work / 'user'
    (user / 'mods').mkdir(parents=True)
    (user / 'games').symlink_to(USER_DATA / 'games', target_is_directory=True)
    env = dict(os.environ, MINETEST_USER_PATH=str(user), LUANTI_USER_PATH=str(user))
    print('Scratch world (%s mode, map seed %s): %s' % (args.mode, args.map_seed, work), flush=True)
    return run_server(args, work, args.mode, env)


def run_server(args, work, label, env=None):
    if env is None:
        user = work / 'user'
        env = dict(os.environ, MINETEST_USER_PATH=str(user), LUANTI_USER_PATH=str(user))
    print('Starting the server (%s) on %s' % (label, work), flush=True)
    try:
        result = subprocess.run(
            [args.luanti, '--server', '--world', str(work), '--gameid', 'mineclone2',
             '--config', str(work / 'trial.conf'), '--port', str(args.port), '--logfile', str(work / 'engine.log')],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=args.timeout, env=env)
        (work / 'stdout.log').write_text(result.stdout)
    except subprocess.TimeoutExpired:
        print('engine timed out; the partial report is used')
    path = work / 'outward-trial.json'
    if not path.exists():
        raise SystemExit('no report written; see %s' % (work / 'engine.log'))
    report = json.loads(path.read_text())
    # The automatic state (per-direction attempts and outcomes) lives in Roads' mod storage.
    try:
        import sqlite3
        db = sqlite3.connect('file:%s?mode=ro' % (work / 'mod_storage.sqlite'), uri=True)
        rows = db.execute("select key, value from entries where modname = 'country_roads' and key like 'outward_auto%'").fetchall()
        report['auto_state'] = {k: (v.decode() if isinstance(v, bytes) else v) for k, v in rows}
    except Exception as exc:  # the storage layout is the engine's; a failure is only reported
        report['auto_state'] = 'unreadable: %s' % exc
    print(json.dumps(report.get('final'), indent=1, sort_keys=True))
    print('AUTO_STATE', report.get('auto_state'))
    for line in report.get('log') or []:
        print('  ' + line)
    for e in report.get('errors') or []:
        print('  ERROR:', e)
    print('status=%s; report: %s' % (report.get('status'), path))
    raise SystemExit(0 if report.get('status') in ('done', 'restart') else 1)


if __name__ == '__main__':
    main()
