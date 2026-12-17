#!/usr/bin/env bash
# 推送前泄漏检查：扫描“将被推送的提交所含文件内容 + 提交元数据”，命中词表即失败。
# 词表在仓库外：~/.config/regressbar/leak-denylist.txt（每行一个扩展正则，# 开头为注释）。
# 用法：scripts/leak-check.sh            # 扫描 HEAD 可达的所有版本与提交信息
#       scripts/leak-check.sh <range>     # 例如 origin/main..HEAD
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
LIST="${LEAK_DENYLIST:-$HOME/.config/regressbar/leak-denylist.txt}"
if [ ! -s "$LIST" ]; then echo "leak-check: 缺少词表 $LIST，拒绝放行" >&2; exit 2; fi
tmp=$(mktemp -d "${TMPDIR:-/tmp}/regressbar-check.XXXXXX")
trap 'rm -f "$tmp/patterns" "$tmp/objects" "$tmp/content"; rmdir "$tmp"' EXIT
grep -vE '^[[:space:]]*(#|$)' "$LIST" > "$tmp/patterns" || {
  echo "leak-check: 无有效规则" >&2
  exit 2
}

# 直接读取待推送的对象，覆盖中间提交、文件名、提交元数据与附注标签。
# 只显示对象编号，避免把匹配到的敏感文本写进日志。
git rev-list --objects --no-object-names "${1:-HEAD}" > "$tmp/objects"
fail=0
images=0
while read -r oid; do
  kind=$(git cat-file -t "$oid")
  git -c core.quotePath=false cat-file -p "$oid" > "$tmp/content"
  if grep -aiE -f "$tmp/patterns" "$tmp/content" >/dev/null; then
    echo "leak-check: 命中 $kind $oid" >&2
    fail=1
  else
    rc=$?
    if [ "$rc" -ne 1 ]; then exit "$rc"; fi
  fi
  if [ "$kind" = tree ] && grep -Ei '\.(png|jpe?g|gif|webp|icns)$' "$tmp/content" >/dev/null; then
    images=1
  fi
done < "$tmp/objects"
if [ "$images" -eq 1 ]; then echo "提示: 图片需人工确认已脱敏"; fi
if [ "$fail" -ne 0 ]; then exit 1; fi
echo "leak-check: 通过"
