#!/usr/bin/env python3
"""
regress_external_rules.py — 用外部插件规则 v2 当「考卷」，回归 ads 的类名判据与 SDK 前缀表。

用法：python3 tools/regress_external_rules.py 资料/rules/FLEXing_ExternalAdRules_v2.json
输出：数据层 AD 整词判据 / SDK 前缀表对「已验证广告类」的覆盖率，以及对「界面净化类」的误中数。
SDK 前缀直接从 Patches/FLEXingAdSDKPresets.m 的 FLEXingSDKGroups 解析，改表后重跑即可。
"""
import json, re, sys, os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STRONG = ["hcad", "gdt", "buad", "csj", "pangle", "noahad", "sigmob", "mintegral", "applovin", "unityads",
          "vungle", "ironsource", "baidumob", "inmobi", "mopub", "chartboost", "tapjoy", "adcolony", "fyber",
          "ksad", "kwaiads", "advert"]

def has_ad_word(n):
    L = len(n)
    for i in range(L - 1):
        if n[i] != 'A' or n[i + 1] not in 'Dd':
            continue
        p = n[i - 1] if i > 0 else ''
        q = n[i + 2] if i + 2 < L else ''
        before = p == '' or p in '._' or p.islower() or p.isdigit() or (p.isupper() and n[i + 1] == 'd')
        after = q == '' or q in '._' or q.isupper() or q.isdigit()
        if before and after:
            return True
        if n[i + 1] == 'd' and q == 's':
            a = n[i + 3] if i + 3 < L else ''
            if (p == '' or p in '._' or p.isalnum()) and (a == '' or a in '._' or a.isupper() or a.isdigit()):
                return True
    return False

def df_looks_ad(n):
    return has_ad_word(n) or any(s in n.lower() for s in STRONG)

def sdk_prefixes():
    src = open(os.path.join(ROOT, 'Patches', 'FLEXingAdSDKPresets.m'), encoding='utf-8').read()
    i = src.find('FLEXingSDKGroups')
    j = src.find('return groups;', i)
    out = []
    for m in re.finditer(r'@"classPrefixes":\s*@\[(.*?)\]', src[i:j], re.S):
        out += re.findall(r'@"([^"]+)"', m.group(1))
    return out

def main(path):
    J = json.load(open(path, encoding='utf-8'))
    rules = J['rules']
    ad = sorted({m['cls'].lstrip('+') for m in rules if '广告' in m['tags'] and m['family'] != 'App 业务类(功能/UI净化)'})
    sdk = sorted({m['cls'].lstrip('+') for m in rules if '广告' in m['tags'] and m['family'] not in
                  ('App 业务类(功能/UI净化)', 'App 自研广告/运营类')})
    clean = sorted({m['cls'].lstrip('+') for m in rules if m['tags'] == ['界面净化/其他']})
    pre = sdk_prefixes()
    sdk_hit = lambda n: any(n.startswith(p) for p in pre)
    print(f'数据层 AD 判据：广告类覆盖 {sum(map(df_looks_ad, ad))}/{len(ad)}，'
          f'净化类误中 {sum(map(df_looks_ad, clean))}/{len(clean)}')
    print(f'SDK 前缀表（{len(pre)} 个前缀）：SDK 类覆盖 {sum(map(sdk_hit, sdk))}/{len(sdk)}，'
          f'净化类误中 {sum(map(sdk_hit, clean))} → {[n for n in clean if sdk_hit(n)][:20]}')

if __name__ == '__main__':
    main(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, '资料', 'rules', 'FLEXing_ExternalAdRules_v2.json'))
