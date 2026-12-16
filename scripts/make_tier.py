"""Write full-year 2035 input folders with the captive fleet scaled to a target size.

Same rule as scripts/smoke_suite.jl (tier_gw): every park's existing captive capacity
(Existing_Cap_MW, Existing_Cap_MWh in ip_generators.csv) and its electricity and heat demand
(demand_ip* columns of ip_demand.csv and ip_demandheat.csv) are multiplied by
tier_gw / (captive coal in all 2035 island folders). Grid inputs and time series are copied
unchanged. Islands without parks are not copied (they need no tier folder).

Usage: python3 scripts/make_tier.py <tier_gw> [data_indonesia/2035]   -> <island>_t<tier> folders
"""
import csv
import os
import re
import shutil
import sys

TIER = re.compile(r'_t\d')  # tier folders themselves, e.g. sulawesi_t25p5


def rows(path):
    with open(path, encoding='utf-8-sig', newline='') as f:
        r = csv.reader(f)
        return next(r), list(r)


def write(path, head, body):
    with open(path, 'w', encoding='utf-8', newline='') as f:
        w = csv.writer(f, lineterminator='\n')
        w.writerow(head)
        w.writerows(body)


def num(x):
    try:
        return float(x)
    except ValueError:
        return 0.0


def fmt(x):
    return ('%.6f' % x).rstrip('0').rstrip('.')


def base_islands(base):
    return [i for i in sorted(os.listdir(base)) if os.path.isdir(os.path.join(base, i)) and not TIER.search(i)]


def captive_mw(folder):
    p = os.path.join(folder, 'ip_generators.csv')
    if not os.path.isfile(p):
        return 0.0
    h, b = rows(p)
    t, e = h.index('technology'), h.index('Existing_Cap_MW')
    return sum(num(r[e]) for r in b if r[t] == 'coal_captive')


def main():
    tier = float(sys.argv[1])
    base = sys.argv[2] if len(sys.argv) > 2 else os.path.join('data_indonesia', '2035')
    isl = base_islands(base)
    total = sum(captive_mw(os.path.join(base, i)) for i in isl)
    scale = tier * 1000 / total
    tag = '_t' + fmt(tier).replace('.', 'p')
    print('captive coal in the 2035 inputs %.1f MW; tier %.1f GW; scale %.6f' % (total, tier, scale))
    for i in isl:
        src = os.path.join(base, i)
        if not os.path.isfile(os.path.join(src, 'ip_generators.csv')):
            continue
        dst = os.path.join(base, i + tag)
        if os.path.exists(dst):
            shutil.rmtree(dst)
        shutil.copytree(src, dst)
        h, b = rows(os.path.join(src, 'ip_generators.csv'))
        cols = [h.index(c) for c in ('Existing_Cap_MW', 'Existing_Cap_MWh') if c in h]
        for r in b:
            for c in cols:
                if r[c] != '':
                    r[c] = fmt(num(r[c]) * scale)
        write(os.path.join(dst, 'ip_generators.csv'), h, b)
        for f in ('ip_demand.csv', 'ip_demandheat.csv'):
            h, b = rows(os.path.join(src, f))
            cols = [k for k, c in enumerate(h) if c.startswith('demand_ip')]
            for r in b:
                for c in cols:
                    if r[c] != '':
                        r[c] = fmt(num(r[c]) * scale)
            write(os.path.join(dst, f), h, b)
        print('%-14s -> %s  captive %.1f -> %.1f MW' % (i, os.path.basename(dst), captive_mw(src), captive_mw(dst)))


if __name__ == '__main__':
    main()
