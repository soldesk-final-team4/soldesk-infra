#!/usr/bin/env python3
"""Compare k6 acknowledged and ambiguous writes with a quiescent TSV DB export."""
import argparse
import csv
import json
from collections import Counter, defaultdict
from datetime import datetime
from decimal import Decimal


def stamp(s):
    d = datetime.fromisoformat(s.replace('Z', '+00:00'))
    if d.tzinfo is None:
        raise ValueError('Timezone required for timestamps')
    return d


def key(r):
    return (int(r['restaurant_id']), int(r['menu_id']), r['visit_date'], r['visit_time'][:5], int(r['guests']))


def read_events(path):
    with open(path, encoding='utf-8') as f:
        for line in f:
            if 'HA_EVENT ' in line:
                # k6 --log-format json wraps console.log in a JSON message.
                if line.lstrip().startswith('{'):
                    line = json.loads(line)['msg']
                tail = line.split('HA_EVENT ', 1)[1]
                event = json.JSONDecoder().raw_decode(tail)[0]
                if type(event['ok']) is not bool or stamp(event['end']) < stamp(event['start']):
                    raise ValueError('Invalid k6 sample')
                yield event


def compare(events, rows, t0=None):
    attempts = [e for e in events if e['kind'] == 'write']
    keys = Counter(key(e) for e in attempts)
    if any(v != 1 for v in keys.values()):
        raise ValueError('Duplicate test keys; use a new date range for every run')
    actual = defaultdict(list)
    for r in rows:
        actual[key(r)].append(r)
    missing, mismatched, ambiguous_present, ambiguous_absent, duplicates = [], [], [], [], []
    for e in attempts:
        match = actual[key(e)]
        if len(match) > 1:
            duplicates.append(e)
        if e['ok']:
            if not match:
                missing.append(e)
            elif not any(int(r['id']) == e['id'] and
                         Decimal(r['unit_price']) == Decimal(str(e['unit_price'])) and
                         r['status'] == e['expected_status'] for r in match):
                mismatched.append(e)
        elif match:
            ambiguous_present.append(e)
        else:
            ambiguous_absent.append(e)
    extras = [r for k, group in actual.items() if k not in keys for r in group]
    pre = [e for e in attempts if e['ok'] and t0 and stamp(e['end']) <= t0]
    pre_bad = [e for e in missing + mismatched if t0 and stamp(e['end']) <= t0]
    report = dict(attempted=len(attempts), acknowledged=sum(e['ok'] for e in attempts),
                  missing_ack=missing, mismatched_ack=mismatched, duplicate_keys=duplicates,
                  unacknowledged_but_present=ambiguous_present, unacknowledged_absent=ambiguous_absent,
                  unexpected_rows=extras, pre_fault_ack=len(pre) if t0 else None,
                  pre_fault_missing_or_mismatched=len(pre_bad) if t0 else None,
                  oldest_affected_ack=min((e['end'] for e in pre_bad), key=stamp, default=None))
    if t0 and pre:
        # A bound for sampled acknowledged writes only, never a global RPO.
        report['sampled_affected_ack_window_seconds'] = max(
            (round((t0-stamp(e['end'])).total_seconds(), 3) for e in pre_bad), default=0)
    return report


def recovery(events, t0, until):
    result = {}
    for kind in ('ready', 'read', 'write'):
        ev = sorted((e for e in events if e['kind'] == kind and t0 <= stamp(e['start']) and
                     (until is None or stamp(e['end']) <= until)), key=lambda e: stamp(e['end']))
        bad = [i for i,e in enumerate(ev) if not e['ok']]
        if not ev:
            result[kind] = {'result':'no_samples'}; continue
        stats = {'attempts':len(ev), 'success':sum(e['ok'] for e in ev),
                 'availability_pct':round(100*sum(e['ok'] for e in ev)/len(ev), 3),
                 'status_counts':dict(Counter(str(e['code']) for e in ev))}
        if not bad:
            stats['result'] = 'no_failure_observed'
        elif len(ev) - bad[-1] - 1 < 3:
            stats['result'] = 'recovery_not_confirmed'
        else:
            first, third = ev[bad[-1]+1], ev[bad[-1]+3]
            stats.update(result='three_successes_after_last_failure', first_failure=ev[bad[0]]['start'],
                         recovered_at=first['end'], confirmed_at=third['end'],
                         fault_to_recovery_seconds=round((stamp(first['end'])-t0).total_seconds(),3),
                         first_failure_to_recovery_seconds=round((stamp(first['end'])-stamp(ev[bad[0]]['start'])).total_seconds(),3))
        result[kind] = stats
    return result


def main():
    p = argparse.ArgumentParser()
    p.add_argument('log'); p.add_argument('snapshot'); p.add_argument('--t0', type=stamp); p.add_argument('--until', type=stamp)
    args = p.parse_args()
    if args.until and (not args.t0 or args.until <= args.t0):
        p.error('--until must be after --t0')
    events = list(read_events(args.log))
    if not any(e['kind']=='write' for e in events):
        p.error('No write attempts in log')
    with open(args.snapshot, encoding='utf-8-sig', newline='') as f:
        reader = csv.DictReader(f, delimiter='\t')
        if reader.fieldnames != 'id restaurant_id menu_id visit_date visit_time guests unit_price status'.split():
            p.error('Invalid snapshot header')
        rows = list(reader)
    report = compare(events, rows, args.t0)
    incomplete = not report['acknowledged']
    if args.t0:
        report['recovery'] = recovery(events,args.t0,args.until)
        incomplete = (incomplete or not report['pre_fault_ack'] or
                      any(v['result'] in ('no_samples', 'recovery_not_confirmed')
                          for v in report['recovery'].values()))
    report['incomplete'] = incomplete
    print(json.dumps(report, indent=2, ensure_ascii=False))
    if any(report[k] for k in ('missing_ack','mismatched_ack','duplicate_keys','unexpected_rows')):
        return 1
    return 2 if incomplete else 0

if __name__ == '__main__':
    raise SystemExit(main())
