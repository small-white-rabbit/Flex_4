#!/usr/bin/env python3
"""Parse all .plist filter files (XML + binary) into JSON mapping."""
import os, re, json, plistlib

EXTRACT_ROOT = r"C:/Users/YH/Downloads/Flex_4/资料/_reverse/extracted"

def parse_plist(path):
    try:
        with open(path,"rb") as f:
            return plistlib.load(f)
    except Exception:
        # try XML with encoding issues - extract bundle identifiers by regex
        try:
            txt=open(path,"r",encoding="utf-8",errors="replace").read()
        except Exception:
            return None
        bundles=re.findall(r"<string>([^<]*)</string>",txt)
        return {"_raw_strings": bundles, "_parse_error": True}

def main():
    out={}
    for root, dirs, files in os.walk(EXTRACT_ROOT):
        rel=os.path.relpath(root, EXTRACT_ROOT)
        pkg=rel.split(os.sep)[0]
        for fn in files:
            if fn.endswith(".plist"):
                fp=os.path.join(root,fn)
                data=parse_plist(fp)
                key=pkg+"::"+fn
                out[key]={"package":pkg,"file":fn,"data":data}
    dest=os.path.join(os.path.dirname(EXTRACT_ROOT),"plists.json")
    with open(dest,"w",encoding="utf-8") as f:
        json.dump(out,f,ensure_ascii=False,indent=1)
    print("parsed",len(out),"plists ->",dest)
    # print a few
    for k,v in list(out.items())[:5]:
        print(k, json.dumps(v["data"],ensure_ascii=False)[:200])

if __name__=="__main__":
    main()
