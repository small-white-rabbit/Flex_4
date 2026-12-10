# -*- coding: utf-8 -*-
import json, io, sys

p = r'c:\Users\YH\Downloads\Flex_4\资料\UCWEB-2026-12-10-020433.ips'
lines = io.open(p, encoding='utf-8', errors='replace').read().splitlines()
d = json.loads('\n'.join(lines[1:]))

out = []
out.append('bug_type: %s' % d.get('bug_type'))
out.append('exception: %s' % json.dumps(d.get('exception', {}), ensure_ascii=False))
out.append('termination: %s' % json.dumps(d.get('termination', {}), ensure_ascii=False))
out.append('procName: %s' % d.get('procName'))
out.append('osVersion: %s' % json.dumps(d.get('osVersion', {})))
out.append('faultingThread: %s' % d.get('faultingThread'))

imgs = d.get('usedImages', [])
names = [i.get('name', '?') for i in imgs]

ft = d.get('faultingThread')
threads = d.get('threads', [])
if isinstance(ft, int) and ft < len(threads):
    t = threads[ft]
    out.append('--- faulting thread %d name=%s queue=%s ---' % (ft, t.get('name'), t.get('queue')))
    for i, f in enumerate(t.get('frames', [])[:50]):
        idx = f.get('imageIndex', -1)
        img = names[idx] if 0 <= idx < len(names) else '?'
        out.append('%3d %-28s off=%-10s %s' % (i, img, f.get('imageOffset'), f.get('symbol', '')))

# also print any thread with our symbols
out.append('--- threads mentioning FLEXing ---')
for ti, t in enumerate(threads):
    hits = []
    for f in t.get('frames', []):
        sym = f.get('symbol') or ''
        idx = f.get('imageIndex', -1)
        img = names[idx] if 0 <= idx < len(names) else ''
        if 'Flex' in sym or 'flex' in sym or 'Flex' in img or 'flex' in img:
            hits.append(f)
    if hits:
        out.append('thread %d (%s): %s' % (ti, t.get('name'), ', '.join((h.get('symbol') or str(h.get('imageOffset'))) for h in hits[:12])))

res = '\n'.join(out)
io.open(r'c:\Users\YH\Downloads\Flex_4\资料\_crash_parsed.txt', 'w', encoding='utf-8').write(res)
print('OK', len(res))
