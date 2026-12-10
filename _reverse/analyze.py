#!/usr/bin/env python3
"""Mach-O (arm64) string/ObjC extraction for iOS ad-blocking dylibs."""
import os, re, struct, sys, json, collections

EXTRACT_ROOT = r"C:/Users/YH/Downloads/Flex_4/资料/_reverse/extracted"

# ---------- Mach-O section reader ----------
# Mach-O 64 magic
MH_MAGIC_64 = 0xfeedfacf
MH_CIGAM_64 = 0xcffaedfe

def fat_slices(data):
    """If data is a FAT(universal) binary, return list of (cputype, slice_bytes)."""
    if len(data) < 8:
        return [(None, data)]
    magic_be = struct.unpack_from(">I", data, 0)[0]
    if magic_be in (0xcafebabe, 0xcafebabf):  # FAT_MAGIC / FAT_MAGIC_64
        nfat = struct.unpack_from(">I", data, 4)[0]
        is64 = (magic_be == 0xcafebabf)
        out = []
        entry_size = 32 if is64 else 20
        for i in range(nfat):
            off = 8 + i*entry_size
            if off + entry_size > len(data):
                break
            cputype = struct.unpack_from(">I", data, off)[0]
            if is64:
                sub, slice_off, slice_size = struct.unpack_from(">QQQ", data, off+8)
            else:
                sub, slice_off, slice_size = struct.unpack_from(">III", data, off+4)
            if slice_off < len(data):
                out.append((cputype, data[slice_off:slice_off+slice_size]))
        return out if out else [(None, data)]
    return [(None, data)]

def read_sections(data):
    """Return dict section_name -> bytes, by parsing all Mach-O slices' load commands."""
    allsecs = {}
    for cputype, sl in fat_slices(data):
        s = _read_sections_macho(sl)
        for k, v in s.items():
            allsecs.setdefault(k, []).append(v)
    return {k: b"".join(v) for k, v in allsecs.items()}

def _read_sections_macho(data):
    if len(data) < 32:
        return {}
    magic = struct.unpack_from("<I", data, 0)[0]
    if magic == MH_MAGIC_64:
        endian = "<"
    elif magic == MH_CIGAM_64:
        endian = ">"
    else:
        return {}
    # header: magic(4) cputype(4) cpusubtype(4) filetype(4) ncmds(4) sizeofcmds(4) flags(4) reserved(4)
    ncmds = struct.unpack_from(endian+"I", data, 16)[0]
    sizeofcmds = struct.unpack_from(endian+"I", data, 20)[0]
    pos = 32
    sections = {}
    segments = []
    for _ in range(ncmds):
        if pos + 8 > len(data):
            break
        cmd, cmdsize = struct.unpack_from(endian+"II", data, pos)
        if cmd == 0x19:  # LC_SEGMENT_64
            # segment_command_64: cmd,cmdsize,segname[16],vmaddr,vmsize,fileoff,filesize,...
            segname = data[pos+8:pos+24].split(b"\0")[0].decode("ascii","replace")
            nsects = struct.unpack_from(endian+"I", data, pos+64)[0]
            sect_off = pos + 72
            for i in range(nsects):
                so = sect_off + i*80
                if so + 80 > len(data):
                    break
                sectname = data[so:so+16].split(b"\0")[0].decode("ascii","replace")
                segname2 = data[so+16:so+32].split(b"\0")[0].decode("ascii","replace")
                addr, size, offset = struct.unpack_from(endian+"QQI", data, so+32)
                # align/reloff/nreloc/flags later
                if size and offset+size <= len(data):
                    sections.setdefault(sectname, []).append(data[offset:offset+size])
                elif size and offset <= len(data):
                    sections.setdefault(sectname, []).append(data[offset:offset+max(0,min(size,len(data)-offset))])
            segments.append(segname)
        pos += cmdsize
        if cmdsize == 0 or pos > 32+sizeofcmds:
            break
    return {k: b"".join(v) for k,v in sections.items()}

def split_cstrings(blob):
    if not blob:
        return []
    return [s.decode("utf-8","replace") for s in blob.split(b"\0") if s]

# ---------- generic byte strings (fallback) ----------
ASCII_RE = re.compile(rb"[\x20-\x7e]{4,}")

def generic_ascii(data, minlen=4):
    return [m.group().decode("ascii","replace") for m in ASCII_RE.finditer(data) if len(m.group())>=minlen]

# ---------- classifiers ----------
URL_RE = re.compile(r"https?://|//[a-zA-Z0-9._-]+\.(com|cn|net|org|io|cc|tv|me|info|biz)", re.I)
DOMAIN_RE = re.compile(r"\b(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}\b")
IP_RE = re.compile(r"\b\d{1,3}(?:\.\d{1,3}){3}\b")
OBJC_CLASS_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]{2,}$")
# ad-related heuristics
AD_WORDS = re.compile(r"(ad|ads|advert|banner|splash|launch|popup|pop|reward|interstitial|native.?ad|feed.?ad|gdt|pangle|buad|csj|gromore|sigmob|noah|admob|googlemobileads|moPub|inmobi|unityads|vungle|applovin|mintegral|adcolony|tapjoy|facebookads|fbad|tencentad|qqad|baiduad|jingdong|jdad|ksad|kuaishou|toutiao|bytead|qads|hyad|wmad|ylh|adservice|adcore|adview|adview|adloader|admanager|adcontroller|admodel|adcell|adview|adwebview|adimage|adtext|adbutton|adclose|adskip|adcount|adtime)", re.I)

def analyze_dylib(path):
    with open(path,"rb") as f:
        data = f.read()
    secs = read_sections(data)
    result = {
        "path": path,
        "size": len(data),
        "sections": {k: len(v) for k,v in secs.items()},
        "classnames": [],
        "methnames": [],
        "cstrings": [],
        "ustring": [],
        "protocol": [],
        "ivars": [],
        "urls": [],
        "domains": [],
        "ips": [],
        "chinese": [],
        "ad_cstrings": [],
        "ad_classes": [],
        "all_ascii": [],
    }
    # ObjC metadata (section names include __ prefix)
    def S(name):
        return secs.get("__"+name, secs.get(name))
    cn = S("objc_classname")
    if cn:
        result["classnames"] = split_cstrings(cn)
    mn = S("objc_methname")
    if mn:
        result["methnames"] = split_cstrings(mn)
    cs = S("cstring")
    if cs:
        result["cstrings"] = split_cstrings(cs)
    us = S("ustring")
    if us:
        result["ustring"] = split_cstrings(us)
    # fallback generic ascii over whole file if sections empty
    pool = set()
    pool.update(result["cstrings"])
    pool.update(result["ustring"])
    pool.update(result["classnames"])
    pool.update(result["methnames"])
    if not result["cstrings"] and not result["classnames"]:
        result["all_ascii"] = generic_ascii(data)
        pool.update(result["all_ascii"])
    for s in pool:
        s = s.strip()
        if not s:
            continue
        if URL_RE.search(s) or "http" in s.lower():
            result["urls"].append(s)
        for d in DOMAIN_RE.findall(s):
            if "." in d and len(d) > 3:
                result["domains"].append(d)
        for ip in IP_RE.findall(s):
            result["ips"].append(ip)
        if AD_WORDS.search(s):
            if s in result["classnames"]:
                result["ad_classes"].append(s)
            else:
                result["ad_cstrings"].append(s)
        if re.search(r"[\u4e00-\u9fff]", s):
            result["chinese"].append(s)
    # dedupe
    for key in ["urls","domains","ips","chinese","ad_cstrings","ad_classes"]:
        seen=set(); out=[]
        for x in result[key]:
            if x not in seen:
                seen.add(x); out.append(x)
        result[key]=out
    return result

def main():
    results=[]
    for root, dirs, files in os.walk(EXTRACT_ROOT):
        for fn in files:
            if fn.endswith(".dylib"):
                fp=os.path.join(root,fn)
                try:
                    results.append(analyze_dylib(fp))
                except Exception as e:
                    print("ERR", fp, e, file=sys.stderr)
    out=os.path.join(os.path.dirname(EXTRACT_ROOT),"analysis.json")
    with open(out,"w",encoding="utf-8") as f:
        json.dump(results,f,ensure_ascii=False)
    print("analyzed", len(results), "dylibs ->", out)
    # summary
    tot_cls=sum(len(r["classnames"]) for r in results)
    tot_meth=sum(len(r["methnames"]) for r in results)
    tot_url=sum(len(r["urls"]) for r in results)
    tot_dom=sum(len(r["domains"]) for r in results)
    tot_adc=sum(len(r["ad_classes"]) for r in results)
    tot_chn=sum(len(r["chinese"]) for r in results)
    print(f"total classnames={tot_cls} methnames={tot_meth} urls={tot_url} domains={tot_dom} ad_classes={tot_adc} chinese={tot_chn}")
    # which have ObjC metadata
    withmeta=sum(1 for r in results if r["classnames"])
    print("dylibs with objc_classname:", withmeta)

if __name__=="__main__":
    main()
