#!/usr/bin/env python3
"""Tables from qres/*.txt (qpq runs, run.sh). usage: sum_q.py <qres dir> [tag ...]"""
import collections, glob, os, re, statistics, sys

def kv(s):
    return dict(re.findall(r'(\w+)=(\S+)', s))

tags = sys.argv[2:] or sorted(os.path.basename(p)[:-4] for p in glob.glob(os.path.join(sys.argv[1], '*.txt')))
for tag in tags:
    lines = open(os.path.join(sys.argv[1], tag + '.txt')).read().splitlines()
    runs = [kv(l) for l in lines if l.startswith('# run')]
    rc = collections.Counter((r.get('pe0_rc'), r.get('pe1_rc')) for r in runs)
    print('%s: runs=%d rc(pe0,pe1)=%s lib=%s' % (tag, len(runs), dict(rc), sorted({l.split('lib=')[1].strip() for l in lines if l.startswith('# run')})))
    it = [kv(l) for l in lines if l.startswith('ITER')]
    if it:
        q = [float(x['quiet_us']) for x in it]
        print('  iters=%d quiet_us median %.1f [%.1f-%.1f] tail_ok_after_quiet=%d status=%s' % (
            len(it), statistics.median(q), min(q), max(q), sum(x['tail_ok_after_quiet'] == '1' for x in it),
            dict(collections.Counter(x['status'] for x in it))))
        ck = [kv(l) for l in lines if l.startswith('CHECK')]
        print('  target check: %d of %d with bad_words=0' % (sum(x['bad_words'] == '0' for x in ck), len(ck)))
    steps = collections.OrderedDict()
    for l in lines:
        if l.startswith('STEP'):
            d = kv(l)
            steps.setdefault(l.split()[1], []).append(d)
    for name, ds in steps.items():
        n = int(ds[0]['threads'])
        agg = lambda k: sum(int(d[k]) for d in ds)
        print('  %-24s runs=%d threads=%d st_ok=%d st_err=%d st_none=%d raw_err=%d/%d op=%s synd=%s t0_us_median=%.1f' % (
            name, len(ds), n, agg('st_ok'), agg('st_err'), agg('st_none'), agg('raw_err'), n * len(ds),
            dict(collections.Counter(d['raw0_op'] for d in ds)), dict(collections.Counter(d['synd'] for d in ds)),
            statistics.median(float(d['t0_us']) for d in ds)))
    for l in lines:
        if l.startswith(('RETRY', 'DFLT', 'PRE', '  !')):
            print('  ' + l.strip())
