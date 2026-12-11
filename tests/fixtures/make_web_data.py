#!/usr/bin/env python3
"""Write a tiny, synthetic /web_data for tests/run.sh (no real station data).

The app reads four data files when it is imported (app1.py and app_debug_page.py) and does not
start without them. Their paths come from app/.env.${APP_ENV} through config.py, so this
script imports config.py the same way the app does and writes a synthetic file at each path:

  TASK_INFO_FILE       feather, one row per acquisition (3 rows, gradient, 100 % complete)
  BAT_STATS_FILE       feather, daily battery voltage min/max
  SUPPLY_DAT_FTR_FILE  feather, supply voltage time series with power and comment columns
  LS_LOG_FILE          text, Terrameter log lines "YYYY-mm-dd HH:MM:SS(GMT) <text>"

GRADIENT_INVERSION_PATH and FLASK_STATICS_FOLDER are created as empty folders if they lie
under /web_data (the app only checks for files there and falls back to no_inversion.png).
The four files must lie under /web_data, the bind mount in production.

Run it with the app folder as the working directory and the app's python, e.g. in a container
of the image (the default --root /web_data):

  docker run --rm -e APP_ENV=production -v <empty dir>:/web_data -v <tests/fixtures>:/fixtures:ro \
      <image> python /fixtures/make_web_data.py

--root DIR writes the files to DIR/<path below /web_data> instead (for a run without Docker)
and --env-out FILE then writes NAME=<new path> lines to FILE, to be set in the environment of
the app (environment variables win over the .env file). The paths themselves are never
printed, only the setting names.
"""

import argparse
import datetime as dt
import os
import sys
from pathlib import Path, PurePosixPath

WEB_DATA = PurePosixPath('/web_data')
FILES = ('TASK_INFO_FILE', 'BAT_STATS_FILE', 'SUPPLY_DAT_FTR_FILE', 'LS_LOG_FILE')
FOLDERS = ('GRADIENT_INVERSION_PATH', 'FLASK_STATICS_FOLDER')

DAYS = [dt.datetime(2024, 7, 1), dt.datetime(2024, 7, 2), dt.datetime(2024, 7, 3)]


def task_info():
    import pandas as pd

    rows = []
    for i, day in enumerate(DAYS):
        started = day + dt.timedelta(hours=1)
        completed = started + dt.timedelta(hours=2, minutes=30)
        rows.append(
            {
                'proj_date': pd.Timestamp(day),
                'proj_name': f'fixture_{day:%Y%m%d}',
                'configuration': 'gradient',
                'completed_pct': 100.0,
                'nDipoles': 100 + i,
                'nominal': 100 + i,
                'Started': pd.Timestamp(started),
                'Completed': pd.Timestamp(completed),
                'Quit': pd.NaT,
                'first_log_event': pd.Timestamp(started - dt.timedelta(minutes=5)),
                'last_log_event': pd.Timestamp(completed + dt.timedelta(minutes=5)),
            }
        )
    return pd.DataFrame(rows)


def bat_stats():
    import pandas as pd

    return pd.DataFrame(
        {
            'DateTime': [d.date() for d in DAYS],
            'Voltage_min': [12.1, 12.0, 11.9],
            'Voltage_max': [13.4, 13.3, 13.2],
        }
    )


def supply_dat():
    import pandas as pd

    times = [DAYS[0] + dt.timedelta(hours=h) for h in range(0, 24 * len(DAYS), 6)]
    return pd.DataFrame(
        {
            'DateTime': pd.to_datetime(times),
            'Voltage': [12.5 + 0.1 * (i % 5) for i in range(len(times))],
            'Power on': [0.0 if i % 4 == 1 else float('nan') for i in range(len(times))],
            'Comment': [' start_ls_measure' if i % 4 == 1 else '' for i in range(len(times))],
        }
    )


def ls_log():
    lines = ['Terrameter log (synthetic test fixture)\n']
    for day in DAYS:
        t = day + dt.timedelta(minutes=55)
        lines.append(f'{t:%Y-%m-%d %H:%M:%S}(GMT) GO SCRIPT STARTED\n')
        lines.append(f'{t + dt.timedelta(minutes=5):%Y-%m-%d %H:%M:%S}(GMT) measurement started\n')
        lines.append(f'{t + dt.timedelta(hours=2, minutes=35):%Y-%m-%d %H:%M:%S}(GMT) measurement completed\n')
    return ''.join(lines)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--root', default=str(WEB_DATA), help='folder that stands for /web_data')
    parser.add_argument('--env-out', help='write NAME=<path below --root> lines to this file')
    args = parser.parse_args(argv)

    # config.py loads .env.${APP_ENV} relative to the working directory (the app folder)
    sys.path.insert(0, os.getcwd())
    from config import settings  # noqa: E402

    root = Path(args.root)
    targets = {}
    for name in FILES + FOLDERS:
        value = getattr(settings, name)
        if value is None:
            if name in FILES:
                sys.exit(f'{name} is not set')
            continue
        path = PurePosixPath(Path(value).resolve())  # relative paths are relative to the app folder
        try:
            rel = path.relative_to(WEB_DATA)
        except ValueError:
            # Files must be in /web_data. A folder elsewhere is left alone: the app only
            # checks for files in it (no_inversion.png is the fallback).
            if name in FILES:
                sys.exit(f'{name} is not below {WEB_DATA}')
            print(f'fixture: {name} is not below {WEB_DATA}, not created')
            continue
        targets[name] = root.joinpath(*rel.parts)

    writers = {
        'TASK_INFO_FILE': lambda p: task_info().to_feather(p),
        'BAT_STATS_FILE': lambda p: bat_stats().to_feather(p),
        'SUPPLY_DAT_FTR_FILE': lambda p: supply_dat().to_feather(p),
        'LS_LOG_FILE': lambda p: p.write_text(ls_log(), encoding='utf-8'),
    }
    for name, target in targets.items():
        if name in FILES:
            target.parent.mkdir(parents=True, exist_ok=True)
            writers[name](target)
        else:
            target.mkdir(parents=True, exist_ok=True)
        print(f'fixture: {name}')

    if args.env_out:
        with open(args.env_out, 'w', encoding='utf-8') as f:
            for name, target in targets.items():
                f.write(f'{name}={target}\n')
    return 0


if __name__ == '__main__':
    sys.exit(main())
