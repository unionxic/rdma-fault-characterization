#!/usr/bin/env python3
"""Tables from results/*.txt (one line per E5 trial, written by run_e5.sh). usage: summarize.py <results dir>"""
import collections, glob, os, re, statistics, sys

def kv(s):
    return dict(re.findall(r'(\w+)=(\S+)', s))

def med(xs):
    return '%.0f [%.0f-%.0f]' % (statistics.median(xs), min(xs), max(xs)) if xs else '-'

for path in sorted(glob.glob(os.path.join(sys.argv[1], '*.txt'))):
    tag = os.path.basename(path)[:-4]
    if tag == 'e1q' or tag.startswith(('pilot', 'diag')):
        continue
    rows, extra = [], []
    for line in open(path):
        if line.startswith('  '):
            extra.append(line.strip())
            continue
        parts = line.split(' | ')
        t = kv(parts[0]) if parts[0].startswith('TRIAL mode') else {}
        f = kv(parts[1]) if parts[1].startswith('FINAL bad') else {}
        rows.append((t, f, parts[2], kv(' '.join(parts[3:]))))
    lost = sum(1 for t, f, w, r in rows if not t)  # launch failed before PE 0 printed TRIAL (see the logs)
    rows = [x for x in rows if x[0]]
    n = len(rows)
    ok = sum(1 for t, f, w, r in rows if t and f and f['bad_blocks'] == '0' and f['bad_versions'] == '0'
             and t['stage'] == '6' and r.get('barrier2_ok') == '2' and r['pe0_rc'] == '0' and r['pe1_rc'] == '0')
    T = [t for t, f, w, r in rows if t]
    F = [f for t, f, w, r in rows if f]
    k = int(T[0]['k']) if T else -1
    mode = T[0]['mode'] if T else '?'
    c = lambda key, val: sum(1 for t in T if t[key] == val)
    s = lambda rowset, key: sum(int(x[key]) for x in rowset)
    num = lambda key: [float(t[key]) for t in T]
    print('%-26s n=%d end_to_end_ok=%d (runs without a TRIAL line, not counted: %d)' % (tag, n, ok, lost))
    if mode != 'N':
        print('  detected(dev_class>0)=%d dev(class,synd,vendor)=%s host(class,synd,vendor)=%s dev_wqe=%s' % (
            sum(1 for t in T if int(t['dev_class']) > 0),
            dict(collections.Counter((t['dev_class'], t['dev_synd'], t['dev_vendor']) for t in T)),
            dict(collections.Counter((t['host_class'], t['host_synd'], t['host_vendor']) for t in T)),
            dict(collections.Counter(t['dev_wqe'] for t in T))))
        print('  detected_after_issue_nonzero=%d dev_qpn==host_qpn: %d' % (
            sum(1 for t in T if t['detected_after_issue'] not in ('0', '-1')), sum(1 for t in T if t['dev_qpn'] == t['host_qpn'])))
        print('  psn(acked,next)=%s' % dict(collections.Counter(re.sub(r'.*(acked_psn=\S+ next_psn=\S+|psn=unavailable|none).*', r'\1', w)
                                                                    for t, f, w, r in rows)))
    if mode == 'F':
        print('  committed_before==k: %d (values %s)  delivered_after: %s  resent_blocks: %s' % (
            c('committed_before', str(k)), dict(collections.Counter(t['committed_before'] for t in T)),
            dict(collections.Counter(t['delivered_after'] for t in T)), dict(collections.Counter(t['resent_blocks'] for t in T))))
        if T and T[0]['snap'] == '1':
            print('  snapshot sums: ok=%d old=%d ver_set_data_not_new=%d data_without_ver=%d other=%d' % tuple(
                s(T, x) for x in ('s_ok', 's_old', 's_badver', 's_dataonly', 's_other')))
    if mode == 'W':
        print('  resent_blocks: %s' % dict(collections.Counter(t['resent_blocks'] for t in T)))
    if F:
        print('  final: bad_blocks=%d bad_versions=%d bad_words=%d | reader: accepted=%d violations=%d max_bad=%d hot=%d weird=%d' % (
            s(F, 'bad_blocks'), s(F, 'bad_versions'), s(F, 'bad_words'), s(F, 'reader_accepted'), s(F, 'reader_violations'),
            max(int(f['reader_max_bad_words']) for f in F), s(F, 'reader_hot'), s(F, 'reader_weird')))
    print('  default_qp_get==2: %d  resent_bytes=%s' % (c('default_qp_get', '2'), sorted(set(t['resent_bytes'] for t in T))))
    print('  us median [min-max]: issue %s detect %s disc %s snap %s resend %s bad_to_end %s total %s quiet_all %s' % tuple(
        med(num(x)) for x in ('issue_us', 'detect_us', 'disc_us', 'snap_us', 'resend_us', 'bad_to_end_us', 'total_us', 'quiet_all_us')))
    if 'poll_class' in (T[0] if T else {}):
        print('  poll_class=%s poll_us %s' % (dict(collections.Counter(t['poll_class'] for t in T)), med(num('poll_us'))))
    for e in extra[:5]:
        print('  !', e)
