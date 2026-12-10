#!/usr/bin/env python3
"""Final: build comprehensive per-dylib rule inventory + global rule tables."""
import os, re, json, collections

BASE = r"C:/Users/YH/Downloads/Flex_4/资料/_reverse"
d = json.load(open(os.path.join(BASE,"analysis.json"),encoding="utf-8"))
plists = json.load(open(os.path.join(BASE,"plists.json"),encoding="utf-8"))

def basename(p): return p.replace("\\","/").split("/")[-1]

# dylib stem -> bundles
name2bundles=collections.defaultdict(set)
for k,v in plists.items():
    data=v["data"]; bundles=[]
    if isinstance(data,dict):
        f=data.get("Filter")
        if isinstance(f,dict): bundles=f.get("Bundles",[])
        if not bundles and "_raw_strings" in data: bundles=data["_raw_strings"]
    stem=v["file"][:-len(".plist")]
    name2bundles[stem].update(bundles)

# dedupe dylibs by stem (prefer richest across packages)
by_name={}
for r in d:
    stem=basename(r["path"])[:-len(".dylib")]
    score=len(r["cstrings"])+len(r["classnames"])
    if stem not in by_name or score>len(by_name[stem]["cstrings"])+len(by_name[stem]["classnames"]):
        r2=dict(r); r2["stem"]=stem; by_name[stem]=r2

# --------- classification patterns ---------
SDK_PREFIX = re.compile(r"^(GDT|Qad|QAD|CSJ|BU|ABU|Pangle|Gromore|BaiduMob|BD(Banner|Splash|Inter|Native|Reward|Full|NCS)|JD|JAD|KS(Ad|Splash|Reward|Native|Inter|Feed)|Sigmob|Wind|Inmobi|MTG|Mintegral|UnityAds|Vungle|AppLovin|ALI|AQY|WH[_-]?|WH$|GM(Native|Splash)|QS|HY|NAD|NML|XM|MTB|ZHF|MS|SS|TBCL|TripMob|DD|QH|QY|FLY|MN|AD|CD|AP|FC|SW|SG|TU|YD|RS|HR|LT)", re.I)
AD_KEYWORD = re.compile(r"(Splash|Banner|Reward|Interstitial|Inter|NativeAd|FeedAd|DrawAd|FullVideo|Express|AdView|AdModel|AdCell|AdManager|AdSlot|AdSDK|AdAdapter|AdSource|AdLoader|AdController|AdService|AdTracker|AdMediator|Advertise|LaunchAd|LaunchView|StartAD|OpenScreen|Popup|Flotage|FloatAd|Incensive|Incentive)", re.I)

def is_ad_class(s):
    if not re.match(r"^[A-Za-z_][A-Za-z0-9_]{2,}$", s) or len(s)>64: return False
    if SDK_PREFIX.match(s): return True
    if AD_KEYWORD.search(s) and re.match(r"^[A-Z]", s): return True
    return False

# app-specific classes = dotted or app-prefixed, not SDK
def is_app_specific(s):
    return ("." in s and re.match(r"^[A-Za-z]",s)) or (s.startswith("QMAd") or "AdView" in s or "Splash" in s)

# --------- per dylib ---------
per_dylib=[]
for stem,r in by_name.items():
    cset=set(r["cstrings"])|set(r["classnames"])
    ad_classes=sorted([s for s in cset if is_ad_class(s)])
    meths=sorted(set(r["methnames"]))
    # hook selectors: ad related
    ad_meths=sorted([m for m in meths if re.search(r"(ad|Ad|AD|banner|Banner|splash|Splash|reward|Reward|inter|Inter|native|Native|feed|Feed|gdt|GDT|csj|CSJ|buad|popup|skip|Skip|close|Close|show|Show|load|Load)",m) and ":" in m and len(m)>3])
    per_dylib.append({
        "name":stem,
        "bundles":sorted(name2bundles.get(stem,[])),
        "size":r["size"],
        "ad_classes":ad_classes,
        "hook_selectors":ad_meths,
        "all_method_count":len(meths),
        "chinese":sorted(set(r["chinese"])),
        "urls":sorted(set(u for u in r["urls"] if "http" in u.lower() and "apple.com/DTD" not in u)),
    })

# --------- global tables ---------
glob_classes=collections.Counter()
class_apps=collections.defaultdict(set)
glob_meths=collections.Counter()
meth_apps=collections.defaultdict(set)
for e in per_dylib:
    for c in e["ad_classes"]:
        glob_classes[c]+=1; class_apps[c].update(e["bundles"] or [e["name"]])
    for m in e["hook_selectors"]:
        glob_meths[m]+=1; meth_apps[m].update(e["bundles"] or [e["name"]])

out={
    "summary":{
        "packages":3,
        "dylibs_total":len(by_name),
        "unique_bundles":len(set(b for e in per_dylib for b in e["bundles"])),
        "global_ad_classes":len(glob_classes),
        "global_hook_selectors":len(glob_meths),
    },
    "global_ad_classes":[{"class":c,"dylib_count":n,"apps":sorted(class_apps[c])[:40]} for c,n in glob_classes.most_common()],
    "global_hook_selectors":[{"selector":m,"dylib_count":n,"apps":sorted(meth_apps[m])[:40]} for m,n in glob_meths.most_common()],
    "per_dylib":sorted(per_dylib,key=lambda x:(-len(x["ad_classes"]),-len(x["hook_selectors"]))),
}
json.dump(out,open(os.path.join(BASE,"final_rules.json"),"w",encoding="utf-8"),ensure_ascii=False,indent=1)
print("summary:",out["summary"])
print("wrote final_rules.json")
