#!/usr/bin/env python3
"""Aggregate extracted strings into structured ad-block rule tables."""
import os, re, json, collections

BASE = r"C:/Users/YH/Downloads/Flex_4/资料/_reverse"
d = json.load(open(os.path.join(BASE,"analysis.json"),encoding="utf-8"))
plists = json.load(open(os.path.join(BASE,"plists.json"),encoding="utf-8"))

def basename(p): return p.replace("\\","/").split("/")[-1]

# map dylib name -> bundles (aggregate across packages, union)
name2bundles=collections.defaultdict(set)
name2pkgs=collections.defaultdict(set)
for k,v in plists.items():
    pkg=v["package"]; fn=v["file"]; data=v["data"]
    bundles=[]
    if isinstance(data,dict):
        bundles=data.get("Filter",{}).get("Bundles",[]) if isinstance(data.get("Filter"),dict) else []
        if not bundles and "_raw_strings" in data:
            bundles=data["_raw_strings"]
    stem=fn[:-len(".plist")]
    name2bundles[stem].update(bundles)
    name2pkgs[stem].add(pkg)

# dedupe dylibs by basename (arm64 vs arm64e duplicates); keep max info
by_name={}
for r in d:
    n=basename(r["path"])
    stem=n[:-len(".dylib")]
    if stem not in by_name or len(r["cstrings"])+len(r["classnames"])>len(by_name[stem]["cstrings"])+len(by_name[stem]["classnames"]):
        by_name[stem]=r

SDK_FAMILIES = {
    "GDT/腾讯广点通": ["GDT","Qad","QQAD","TencentAd","TAD"],
    "CSJ/穿山甲": ["CSJ","BUAD","BU","Pangle","Gromore","ABU"],
    "BAIDU/百度": ["BaiduMob","BD","BDSplash","BDReward","BDInter","BDNative","BDFull"],
    "JD/京东": ["JD","JAD"],
    "KS/快手": ["KSAd","KS","Kwai"],
    "Sigmob": ["Sigmob","Wind"],
    "Inmobi": ["Inmobi","IM"],
    "Mintegral": ["MTG","Mintegral"],
    "Unity": ["UnityAds","USAd"],
    "Vungle": ["Vungle"],
    "Applovin": ["AppLovin","AL"],
    "Adaptive/Adservice": ["AD","Ad","advert"],
    "WH(广告聚合)": ["WH"],
    "GM/GA": ["GM","GA"],
    "QS/其他": ["QS"],
    "HY/恒雅": ["HY"],
    "ALI/阿里": ["ALI"],
    "AQY/爱奇艺": ["AQY"],
}

# collect all class-name-like strings from cstrings + classnames
all_class_strings=collections.Counter()  # string -> number of dylibs containing it
class_to_dylibs=collections.defaultdict(set)
for stem,r in by_name.items():
    cset=set(r["cstrings"])|set(r["classnames"])
    for s in cset:
        s=s.strip()
        if not s: continue
        # class name heuristic: CamelCase-ish, starts uppercase, length>=3, no spaces/slashes
        if re.match(r"^[A-Z][A-Za-z0-9_]{2,}$",s) and len(s)<=60:
            all_class_strings[s]+=1
            class_to_dylibs[s].add(stem)

# ad-looking class names
ad_class_re=re.compile(r"(^GDT|^Qad|^QQAD|^CSJ|^BUAD|^BU|^ABU|^Pangle|^Gromore|^BaiduMob|^BD(Splash|Reward|Inter|Native|Full|Banner)|^JD|^JAD|^KS(Ad|Splash|Reward|Native|Inter|Feed)|^Sigmob|^Wind|^Inmobi|^MTG|^Mintegral|^UnityAds|^Vungle|^AppLovin|^AL(I|I)|^WH|^GM(Native|Splash)|^QS|^HY|^AQY|Ad$|Ads$|AdView|AdAdapter|AdManager|AdModel|AdCell|AdSplash|AdBanner|AdReward|AdInter|AdNative|SplashAd|BannerAd|RewardAd|InterAd|NativeAd|FeedAd|DrawAd|FullVideo|ExpressAd|AdData|AdSource|AdLoader|AdController|AdService|AdTracker|AdMediator|AdImp|AdViewSource)",re.I)

ad_classes={s:c for s,c in all_class_strings.items() if ad_class_re.search(s)}

# hook method names - all methods that appear, count by dylib
meth_count=collections.Counter()
meth_to_dylibs=collections.defaultdict(set)
for stem,r in by_name.items():
    for m in set(r["methnames"]):
        meth_count[m]+=1
        meth_to_dylibs[m].add(stem)

# ad-related selectors
ad_meth_re=re.compile(r"(ad|Ad|AD|banner|splash|reward|interstitial|native|feed|gdt|csj|buad|pangle|popup|pop|skip|close|adapter|loadData|show)",re.I)
ad_methods={m:c for m,c in meth_count.items() if ad_meth_re.search(m) and len(m)>2}

# URLs/domains
all_urls=collections.Counter()
all_domains=collections.Counter()
for stem,r in by_name.items():
    for u in set(r["urls"]): all_urls[u]+=1
    for dm in set(r["domains"]): all_domains[dm]+=1

# chinese
all_chinese=collections.Counter()
for stem,r in by_name.items():
    for c in set(r["chinese"]): all_chinese[c]+=1

result={
    "dylib_count":len(by_name),
    "bundle_count":len(set(b for bs in name2bundles.values() for b in bs)),
    "name2bundles":{k:sorted(v) for k,v in name2bundles.items()},
    "name2pkgs":{k:sorted(v) for k,v in name2pkgs.items()},
    "ad_classes":dict(sorted(ad_classes.items(),key=lambda x:-x[1])),
    "ad_methods":dict(sorted(ad_methods.items(),key=lambda x:-x[1])),
    "all_urls":dict(all_urls.most_common()),
    "all_domains":dict(all_domains.most_common()),
    "all_chinese":dict(all_chinese.most_common()),
    "class_to_dylibs":{k:sorted(v) for k,v in class_to_dylibs.items() if k in ad_classes},
    "meth_to_dylibs":{k:sorted(v) for k,v in meth_to_dylibs.items() if k in ad_methods},
}
out=os.path.join(BASE,"rules.json")
json.dump(result,open(out,"w",encoding="utf-8"),ensure_ascii=False,indent=1)
print("Wrote",out)
print("dylibs:",result["dylib_count"],"bundles:",result["bundle_count"])
print("ad_classes:",len(ad_classes),"ad_methods:",len(ad_methods),"urls:",len(all_urls),"domains:",len(all_domains),"chinese:",len(all_chinese))
