"""Write ip_connection.csv into each 2035 island folder from citra-site's grid distances.

citra-site (Power-Lab/citra-site) records, for every captive coal site, the straight-line
distance to the nearest PLN substation of 150 kV and above (data/site_substations.csv), and
which model park each site corresponds to (data/model_crosswalk.csv: island, ip -> site_id).
The model reads ip_connection.csv (Industrial_Park, distance_km, sea_crossing); parks that are
not in the table keep the hubdist fallback of functions/input_data.jl.

Usage: python3 scripts/build_ip_connection.py <citra-site data dir> [data_indonesia/2035]
"""
import csv
import os
import sys


def main():
    src = sys.argv[1]
    base = sys.argv[2] if len(sys.argv) > 2 else os.path.join('data_indonesia', '2035')
    sub = {r['site_id']: r for r in csv.DictReader(open(os.path.join(src, 'site_substations.csv'), encoding='utf-8'))}
    cw = list(csv.DictReader(open(os.path.join(src, 'model_crosswalk.csv'), encoding='utf-8')))
    for isl in sorted(os.listdir(base)):
        gen = os.path.join(base, isl, 'ip_generators.csv')
        if not os.path.isfile(gen):
            continue
        parks = sorted({int(r['Industrial_Park']) for r in csv.DictReader(open(gen, encoding='utf-8-sig'))})
        site = {int(r['ip']): r['site_id'] for r in cw if r['island'] == isl}
        rows, missing = [], []
        for ip in parks:
            s = site.get(ip)
            if s and s in sub and sub[s]['distance_km']:
                rows.append({'Industrial_Park': ip, 'site_id': s, 'substation': sub[s]['substation'], 'kv': sub[s]['kv'],
                             'distance_km': sub[s]['distance_km'], 'sea_crossing': int(sub[s]['sea_crossing'] or 0)})
            else:
                missing.append(ip)
        with open(os.path.join(base, isl, 'ip_connection.csv'), 'w', newline='', encoding='utf-8') as f:
            w = csv.DictWriter(f, fieldnames=['Industrial_Park', 'site_id', 'substation', 'kv', 'distance_km', 'sea_crossing'])
            w.writeheader()
            w.writerows(rows)
        print('%-14s %2d parks, %2d from citra-site, hubdist fallback for %s' % (isl, len(parks), len(rows), missing or 'none'))


if __name__ == '__main__':
    main()
