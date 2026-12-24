#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""按进程和代次列出一次 RuntimeManager 运行中仍有效的后台执行资格。"""

import argparse
import sys


def active_grants(lines):
    active = {}
    for line in lines:
        _, marker, event = line.partition('RuntimeBoard cpu=')
        if not marker:
            continue
        action, _, fields = event.partition(' ')
        record = dict(pair.split('=', 1) for pair in fields.split() if '=' in pair)
        if not {'pid', 'generation', 'token', 'holder', 'reason', 'start_ms', 'deadline_ms'} <= record.keys():
            continue
        if record['reason'] == 'resource':
            continue
        key = tuple(int(record[field]) for field in ('pid', 'generation', 'token'))
        if action == 'acquire':
            active[key] = record
        elif action == 'expiring':
            if key in active:
                active[key]['expiring'] = True
        else:
            active.pop(key, None)
    return active


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('log', type=argparse.FileType('r', errors='replace'), nargs='?', default=sys.stdin)
    parser.add_argument('--pid', type=int)
    args = parser.parse_args()
    for (pid, generation, token), record in sorted(active_grants(args.log).items()):
        if args.pid is not None and args.pid != pid:
            continue
        deadline = record['deadline_ms'] if record['deadline_ms'] != '0' else '等待撤销'
        warning = ' 即将到期' if record.get('expiring') else ''
        print(f"pid={pid} generation={generation} token={token} holder={record['holder']} "
              f"reason={record['reason']} start_ms={record['start_ms']} deadline_ms={deadline}{warning}")


if __name__ == '__main__':
    main()
