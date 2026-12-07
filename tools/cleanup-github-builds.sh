#!/usr/bin/env bash
# 清理 GitHub 上堆积的编译版本（Release / tag / Actions run）。
#
# 默认 DRY-RUN：只打印计划，不删除任何东西。
# APPLY=1 才会真正调用删除 API（需要 gh 已登录）。
#
#   bash tools/cleanup-github-builds.sh                      # 预览计划（未登录也能看，走匿名只读）
#   LIST=1 bash tools/cleanup-github-builds.sh              # 预览完整清单
#   APPLY=1 ONLY=releases bash tools/cleanup-github-builds.sh   # 先小批试删
#   APPLY=1 bash tools/cleanup-github-builds.sh             # 全量执行
#   KEEP=10 APPLY=1 bash tools/cleanup-github-builds.sh     # 改成保留 10 个
#
# 参数：
#   REPO   仓库，默认 small-white-rabbit/Flex_4
#   KEEP   每类保留最近几个，默认 5
#   ONLY   all | releases | tags | runs，默认 all
#   APPLY  0=仅预览 1=实际删除
#   LIST   1=打印完整删除清单
#   THROTTLE  每次删除之间 sleep 秒数，默认 0
#
# 前置（仅 APPLY=1 时）：gh auth login，token 需要 Contents 读写 + Actions 读写权限。

set -uo pipefail

REPO="${REPO:-small-white-rabbit/Flex_4}"
KEEP="${KEEP:-5}"
APPLY="${APPLY:-0}"
ONLY="${ONLY:-all}"
LIST="${LIST:-0}"
THROTTLE="${THROTTLE:-0}"

die() { echo "错误：$*" >&2; exit 1; }

command -v gh >/dev/null 2>&1 || die "未安装 gh CLI"
case "$ONLY" in all|releases|tags|runs) ;; *) die "ONLY 只能是 all / releases / tags / runs" ;; esac
[[ "$KEEP" =~ ^[0-9]+$ ]] || die "KEEP 必须是非负整数"

if gh auth status >/dev/null 2>&1; then
  LOGGED=1
else
  LOGGED=0
  [ "$APPLY" = "1" ] && die "APPLY=1 需要登录。请先执行：gh auth login（浏览器授权），或设置 GH_TOKEN"
  echo "提示：gh 未登录，本次用匿名 API 只读预览（60 次/小时限额）。"
fi

# 未登录时走匿名只读，输出与 gh api 相同的 TSV 行。
anon_fetch() {
  local kind="$1" page=1 url json tsv raw_n lines
  while :; do
    case "$kind" in
      releases) url="https://api.github.com/repos/$REPO/releases?per_page=100&page=$page" ;;
      tags)     url="https://api.github.com/repos/$REPO/tags?per_page=100&page=$page" ;;
      # 不能用 status=completed 查询参数：实测 GitHub 会漏返回部分 status 已是
      # completed 的旧 run（索引不一致）。统一拉全量，再在下面本地过滤。
      runs)     url="https://api.github.com/repos/$REPO/actions/runs?per_page=100&page=$page" ;;
    esac
    json="$(curl -fsS "$url")" || { echo "  ! 匿名读取失败：$url" >&2; break; }
    # python 末行输出 #RAW=<本页原始条数>，用于判断是否还有下一页；
    # 这样即使过滤掉非 completed 的 run，也不会误判为最后一页。
    tsv="$(printf '%s' "$json" | KIND="$kind" python -c '
import json, os, sys
k = os.environ["KIND"]
d = json.load(sys.stdin)
items = d if isinstance(d, list) else d.get("workflow_runs", [])
for x in items:
    if k == "releases":
        print("%s\t%s\t%s" % (x["created_at"], x["id"], x["tag_name"]))
    elif k == "tags":
        print(x["name"])
    elif x.get("status") == "completed":
        print("%s\t%s" % (x["created_at"], x["id"]))
print("#RAW=%d" % len(items))
')" || { echo "  ! 解析失败" >&2; break; }
    raw_n="$(printf '%s\n' "$tsv" | sed -n 's/^#RAW=//p')"
    lines="$(printf '%s\n' "$tsv" | sed '/^#RAW=/d')"
    [ -z "$raw_n" ] && raw_n=0
    [ -n "$lines" ] && printf '%s\n' "$lines"
    [ "$raw_n" -lt 100 ] && break
    page=$((page + 1))
    [ "$page" -gt 20 ] && break
  done
}

fetch_rows() {
  local kind="$1"
  if [ "$LOGGED" = "1" ]; then
    case "$kind" in
      releases) gh api --paginate "repos/$REPO/releases?per_page=100" \
                  --jq '.[] | "\(.created_at)\t\(.id)\t\(.tag_name)"' ;;
      tags)     gh api --paginate "repos/$REPO/tags?per_page=100" --jq '.[].name' ;;
      # 同上：不用 status= 查询参数，拉全量后由 jq 过滤，避免漏掉旧 run。
      runs)     gh api --paginate "repos/$REPO/actions/runs?per_page=100" \
                  --jq '.workflow_runs[] | select(.status == "completed") | "\(.created_at)\t\(.id)"' ;;
    esac
  else
    anon_fetch "$kind"
  fi
}

ok=0
fail=0
del_api() {
  local path="$1" label="$2"
  [ "$APPLY" = "1" ] || return 0
  if gh api -X DELETE "$path" >/dev/null 2>&1; then
    ok=$((ok + 1))
  else
    fail=$((fail + 1))
    echo "  ! 删除失败：$label" >&2
  fi
  [ "$THROTTLE" = "0" ] || sleep "$THROTTLE"
}

show() {
  local title="$1"; shift
  local rows=("$@")
  local n="${#rows[@]}"
  echo "  $title：$n 条"
  [ "$n" -eq 0 ] && return 0
  if [ "$LIST" = "1" ]; then
    printf '    %s\n' "${rows[@]}"
  else
    printf '    %s\n' "${rows[@]:0:3}"
    [ "$n" -gt 6 ] && echo "    ... 另有 $((n - 6)) 条（加 LIST=1 看全部）..."
    [ "$n" -gt 3 ] && printf '    %s\n' "${rows[@]: -3}"
  fi
}

echo "仓库 $REPO | 每类保留最近 $KEEP 个 | 模式：$([ "$APPLY" = "1" ] && echo 'APPLY 实际删除' || echo 'DRY-RUN 仅预览')"
echo

# ---------- 1. Releases ----------
echo "== 1/3 Releases =="
mapfile -t rel_rows < <(fetch_rows releases | sort -r)
[ "${#rel_rows[@]}" -gt 0 ] || die "读取 Release 列表失败"

keep_tags=()
rel_del=()
for ((i = 0; i < ${#rel_rows[@]}; i++)); do
  IFS=$'\t' read -r ts rid tag <<< "${rel_rows[$i]}"
  if [ "$i" -lt "$KEEP" ]; then
    keep_tags+=("$tag")
    echo "  保留  $tag  ($ts)"
  else
    rel_del+=("$ts  $tag")
  fi
done
show "将删除的 Release" "${rel_del[@]}"
if [ "$ONLY" = "all" ] || [ "$ONLY" = "releases" ]; then
  for ((i = KEEP; i < ${#rel_rows[@]}; i++)); do
    IFS=$'\t' read -r ts rid tag <<< "${rel_rows[$i]}"
    del_api "repos/$REPO/releases/$rid" "Release $tag"
  done
fi

# ---------- 2. Tags ----------
echo
echo "== 2/3 Tags =="
mapfile -t all_tags < <(fetch_rows tags)
tag_del=()
tag_skip=()
for t in "${all_tags[@]}"; do
  keep=0
  for k in "${keep_tags[@]}"; do
    [ "$t" = "$k" ] && { keep=1; break; }
  done
  [ "$keep" = "1" ] && continue
  # 只清构建 tag，手写版本 tag 一律跳过，避免误删。
  if [[ "$t" != roothide-v*-r* ]]; then
    tag_skip+=("$t (非构建 tag，已跳过)")
    continue
  fi
  tag_del+=("$t")
done
echo "  现有 tag ${#all_tags[@]} 个；保留 ${#keep_tags[@]} 个（对应最新 Release），含孤儿 tag 一并清理"
[ "${#tag_skip[@]}" -gt 0 ] && show "手动跳过" "${tag_skip[@]}"
show "将删除的 tag" "${tag_del[@]}"
if [ "$ONLY" = "all" ] || [ "$ONLY" = "tags" ]; then
  for t in "${tag_del[@]}"; do
    del_api "repos/$REPO/git/refs/tags/$t" "tag $t"
  done
fi

# ---------- 3. Actions runs ----------
echo
echo "== 3/3 Actions 运行记录 =="
mapfile -t run_rows < <(fetch_rows runs | sort -r)
run_del=()
for ((i = 0; i < ${#run_rows[@]}; i++)); do
  IFS=$'\t' read -r ts runid <<< "${run_rows[$i]}"
  if [ "$i" -lt "$KEEP" ]; then
    echo "  保留  run $runid  ($ts)"
  else
    run_del+=("$ts  run/$runid")
  fi
done
echo "  共 ${#run_rows[@]} 条已完成记录（进行中的不会被删）"
show "将删除的运行记录（连带其 artifact 与日志）" "${run_del[@]}"
if [ "$ONLY" = "all" ] || [ "$ONLY" = "runs" ]; then
  for ((i = KEEP; i < ${#run_rows[@]}; i++)); do
    IFS=$'\t' read -r ts runid <<< "${run_rows[$i]}"
    del_api "repos/$REPO/actions/runs/$runid" "run $runid"
  done
fi

echo
echo "=============================================="
printf '计划删除：Release %d 个 / tag %d 个 / run %d 条\n' \
  "${#rel_del[@]}" "${#tag_del[@]}" "${#run_del[@]}"
if [ "$APPLY" = "1" ]; then
  echo "执行结果：成功 $ok 次删除，失败 $fail 次。"
  if [ "$fail" -gt 0 ]; then
    echo "有失败项时直接重跑脚本即可（已删的不会再出现）。"
  fi
else
  echo "DRY-RUN：以上全部未执行。确认清单后加 APPLY=1；建议先 ONLY=releases APPLY=1 小批验证。"
fi
exit 0

# 删除是不可逆的：Release 附带的 .deb、同名 tag、run 的日志/artifact 都会永久消失。
# 但已发布 Release 里的 .deb 是 release asset，与 Actions artifact 相互独立，
# 删除旧的 run 不会影响保留下来的 5 个 Release 的附件。
