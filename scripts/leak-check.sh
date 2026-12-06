#!/usr/bin/env bash
# 推送前泄漏检查：扫描“将被推送的提交所含文件内容 + 提交元数据”，命中词表即失败。
# 词表在仓库外：~/.config/regressbar/leak-denylist.txt（每行一个扩展正则，# 开头为注释）。
# 用法：scripts/leak-check.sh            # 扫描当前 HEAD 的全部跟踪文件与提交信息
#       scripts/leak-check.sh <range>     # 例如 origin/main..HEAD
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
LIST="${LEAK_DENYLIST:-$HOME/.config/regressbar/leak-denylist.txt}"
if [ ! -s "$LIST" ]; then echo "leak-check: 缺少词表 $LIST，拒绝放行" >&2; exit 2; fi
PAT=$(grep -v -E '^\s*(#|$)' "$LIST" | paste -sd'|' -)
RANGE="${1:-}"
fail=0
# 1) 工作树里被跟踪的文本文件
while IFS= read -r f; do
  if grep -I -n -i -E "$PAT" -- "$f" >/tmp/.leak.$$ 2>/dev/null; then
    echo "命中: $f"; sed 's/^/    /' /tmp/.leak.$$ | cut -c1-160; fail=1
  fi
done < <(git ls-files)
rm -f /tmp/.leak.$$
# 2) 提交元数据（作者、邮箱、提交信息）
LOGARGS=(--format='%an <%ae>%n%cn <%ce>%n%B')
if [ -n "$RANGE" ]; then LOGARGS+=("$RANGE"); else LOGARGS+=(HEAD); fi
if git log "${LOGARGS[@]}" | grep -n -i -E "$PAT" >/dev/null; then echo "命中: 提交元数据（作者/邮箱/提交信息）"; fail=1; fi
# 3) 图片无法文本扫描：提醒人工确认
git ls-files | grep -E '\.(png|jpg|jpeg|gif)$' | sed 's/^/提示: 图片需人工确认已打码: /' || true
[ "$fail" = 0 ] && echo "leak-check: 通过" || { echo "leak-check: 失败，未放行" >&2; exit 1; }
