#!/usr/bin/env python3
"""
gen_external_ad_lexicon.py — 从 FLEXing_ExternalAdRules_v2.json 生成编译期内嵌表
Shared/FLEXingExternalAdLexicon.inc（只读，注入进程不读盘）。

用法：python3 tools/gen_external_ad_lexicon.py 资料/rules/FLEXing_ExternalAdRules_v2.json Shared/FLEXingExternalAdLexicon.inc

规则口径：
  * 只取 tags 含「广告」的规则；「会员/破解」「越狱检测」一律丢弃。
  * S0（开屏预防）只收：开屏语义 + 直接返回 0/NO/YES 或空实现 + 非生命周期/布局/初始化方法。
  * 强力档只收：init/alloc/shared* 返回 nil，且类属于 SDK / 自研广告族（精确类名）。
  * 数据层模板：数据层过滤规则的 KVC 键与匹配值，生成 key / key=value 规格。
"""
import json, re, sys, collections

SPLASH = re.compile(r'(?i)(splash|launch|startup|start(ad|page|view)|openscreen|flashscreen|coldstart|welcome|开屏)')
BANNED_SEL = re.compile(r'^(init|alloc|new|dealloc|copy|shared|share[A-Z]|default|viewDid|viewWill|layout|setDelegate:|hitTest:|pointInside:|application|didMoveTo|willMoveTo|awakeFromNib|setFrame:|setHidden:|setAlpha:|description|class|load$|initialize)')
STRONG_SEL = {'init', 'alloc', 'new', 'sharedInstance', 'shareInstance', 'defaultManager',
              'sharedManager', 'shared', 'instance', 'manager'}
SDK_FAMILIES_EXCLUDE = 'App 业务类(功能/UI净化)'
# 结束路径（跳过 / 关闭 / 移除）绝不在预防层拦截：上游拦截失效时会让广告无法退出。
EXIT_PATH = re.compile(r'(?i)(skip|close|dismiss|remove|hide|finish|end[A-Z:]|end$|complete|cancel|exit|quit|back)')

KIND_RET_NO, KIND_RET_YES, KIND_SKIP_LOAD, KIND_SKIP_VOID = 1, 2, 3, 4

def cstr(s):
    return '"' + s.replace('\\', '\\\\').replace('"', '\\"') + '"'

def keys_of(m):
    k = []
    for e in m.get('bundles') or []:
        k.append(e)
    for e in m.get('executables') or []:
        k.append('exe:' + e)
    return k or ['?']

def main(src, dst):
    J = json.load(open(src, encoding='utf-8'))
    rules = [m for m in J['rules'] if '广告' in m.get('tags', [])]
    sdk_classes = set()
    app_classes = collections.defaultdict(set)
    splash = collections.OrderedDict()
    strong = collections.OrderedDict()
    filters = []
    for m in rules:
        cls, sel = m['cls'], m['sel']
        if not cls or not sel or cls.startswith('<'):
            continue
        bare = cls.lstrip('+')
        fam = m.get('family', '')
        if fam not in (SDK_FAMILIES_EXCLUDE, 'App 自研广告/运营类'):
            sdk_classes.add(bare)
        for b in keys_of(m):
            app_classes[b].add(bare)
        cat, ret = m['category'], m.get('ret')
        # ── S0 开屏预防 ──
        if (SPLASH.search(cls) or SPLASH.search(sel)) and not BANNED_SEL.match(sel) and not cls.startswith('+'):
            kind = 0
            if cat == '直接返回常量' and ret in (None, '0/nil/NO', '0(float)'):
                kind = KIND_RET_NO
            elif cat == '直接返回常量' and ret == '1/YES':
                kind = KIND_RET_YES
            elif cat == '空实现拦截':
                kind = KIND_SKIP_LOAD if re.search(r'(?i)(load|request|fetch|preload)', sel) else KIND_SKIP_VOID
            if kind in (KIND_SKIP_LOAD, KIND_SKIP_VOID) and EXIT_PATH.search(sel):
                kind = 0
            if kind and sel.count(':') <= 4:
                for b in keys_of(m):
                    if b != '?':
                        splash[(b, cls, sel)] = kind
        # ── 强力档 ──
        if cat == '直接返回常量' and ret in (None, '0/nil/NO') and (sel in STRONG_SEL or sel.startswith('initWith')) \
                and fam != SDK_FAMILIES_EXCLUDE:
            for b in keys_of(m):
                if b != '?':
                    strong[(b, cls, sel)] = 1
        # ── 数据层模板 ──
        if cat == '数据层过滤':
            cd = m.get('conds') or {}
            specs = []
            lits = cd.get('literals') or []
            for k in cd.get('keys') or []:
                if lits:
                    for v in lits[:3]:
                        specs.append(f'{k}={v}')
                else:
                    specs.append(k)
            for b in keys_of(m):
                filters.append((b, cls, sel, ','.join(specs), ','.join(cd.get('isKindOf') or [])))
    # ── App 专章（v2 顶层 app blocks，如 hongguofn）──
    # 这些是人工复核过的「App 广告类 + 服务端广告配置键」，不依赖 tags，
    # 直接并入 app 词库与数据层字段词库，避免因为标签写成「界面净化」而被丢掉。
    app_config_keys = []
    for _name, sec in J.items():
        if not isinstance(sec, dict):
            continue
        bundle = sec.get('bundle')
        if not isinstance(bundle, str) or not bundle:
            continue
        for c in sec.get('adClasses') or []:
            if isinstance(c, str) and c:
                app_classes[bundle].add(c)
        for k in sec.get('adConfigKeys') or []:
            if isinstance(k, str) and k:
                app_config_keys.append((bundle, k))
    gates = {}
    for k, v in (J.get('gates') or {}).items():
        ver = [g for g in v if g.startswith('版本比较')]
        if ver:
            gates[k.split(':', 1)[1]] = ver[0].replace('版本比较 ', '')
    plugin_bundle = {}
    for m in J['rules']:
        for p in m.get('plugins', []):
            for b in keys_of(m):
                plugin_bundle.setdefault(p, b)
    gate_rows = sorted({(plugin_bundle.get(p, '?'), ver) for p, ver in gates.items() if plugin_bundle.get(p)})

    out = []
    out.append('// 自动生成：tools/gen_external_ad_lexicon.py —— 请勿手改')
    out.append(f'// 来源：FLEXing_ExternalAdRules_v2.json（{len(rules)} 条广告规则）')
    out.append('')
    out.append('static const char * const kFLEXingExtSDKClasses[] = {')
    for c in sorted(sdk_classes):
        out.append(f'    {cstr(c)},')
    out.append('    NULL };')
    out.append('')
    out.append('static const FLEXingExtPair kFLEXingExtAppClasses[] = {')
    for b in sorted(app_classes):
        for c in sorted(app_classes[b]):
            out.append(f'    {{{cstr(b)}, {cstr(c)}}},')
    out.append('    {NULL, NULL} };')
    out.append('')
    out.append('// kind: 1=返回 NO/0/nil  2=返回 YES  3=拦截加载+失败回调  4=拦截展示(void)+调用 dismiss block')
    out.append('static const FLEXingExtSplashEntry kFLEXingExtSplash[] = {')
    for (b, c, s), k in splash.items():
        out.append(f'    {{{cstr(b)}, {cstr(c)}, {cstr(s)}, {k}}},')
    out.append('    {NULL, NULL, NULL, 0} };')
    out.append('')
    out.append('static const FLEXingExtSplashEntry kFLEXingExtStrong[] = {')
    for (b, c, s) in strong:
        out.append(f'    {{{cstr(b)}, {cstr(c)}, {cstr(s)}, 1}},')
    out.append('    {NULL, NULL, NULL, 0} };')
    out.append('')
    out.append('static const FLEXingExtFilterEntry kFLEXingExtFilters[] = {')
    for b, c, s, k, kinds in filters:
        out.append(f'    {{{cstr(b)}, {cstr(c)}, {cstr(s)}, {cstr(k)}, {cstr(kinds)}}},')
    out.append('    {NULL, NULL, NULL, NULL, NULL} };')
    out.append('')
    out.append('// App 专章里的服务端广告配置键（KVC / JSON 字段名），用于学习型数据层判据')
    out.append('static const FLEXingExtPair kFLEXingExtAdConfigKeys[] = {')
    for b, k in app_config_keys:
        out.append(f'    {{{cstr(b)}, {cstr(k)}}},')
    out.append('    {NULL, NULL} };')
    out.append('')
    out.append('static const FLEXingExtPair kFLEXingExtGates[] = {')
    for b, v in gate_rows:
        out.append(f'    {{{cstr(b)}, {cstr(v)}}},')
    out.append('    {NULL, NULL} };')
    out.append('')
    open(dst, 'w', encoding='utf-8').write('\n'.join(out))
    print(f'sdk={len(sdk_classes)} apps={len(app_classes)} appClassPairs={sum(len(v) for v in app_classes.values())} '
          f'splash={len(splash)} strong={len(strong)} filters={len(filters)} gates={len(gate_rows)} '
          f'adConfigKeys={len(app_config_keys)}')

if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2])
