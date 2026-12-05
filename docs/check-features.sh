#!/usr/bin/env bash
# check-features.sh —— 校验 docs/FEATURES.zh.md 里声明的菜单路径与 kctl 命令是否真实存在。
#
# 只读：不执行面板、不改任何文件、不需要 root。
# 用法： bash docs/check-features.sh        （在仓库根目录或任意目录都行）
# 退出码：0 全部通过 / 1 有失败项
#
# 核对的两类声明（来自 FEATURES.zh.md 里的 <!-- VERIFY ... --> 块）：
#   menu <函数> <按键> <被调函数>   → hy2-panel-b.sh 里该函数的 case 中确有 "<按键>)" 分支，
#                                     且分支附近确实调到 <被调函数>
#   kctl <命令...>                  → kctl.sh 里确有对应分发分支
# 另外顺带检查：文档里所有 `文件名:行号` 引用不越界。

set -u

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
DOC="$REPO/docs/FEATURES.zh.md"
PANEL="$REPO/hy2-panel-b.sh"
KCTL="$REPO/kctl.sh"

RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; PLAIN=$'\033[0m'
pass=0 fail=0

ok()   { pass=$((pass+1)); }
bad()  { fail=$((fail+1)); printf '%sFAIL%s  %s\n' "$RED" "$PLAIN" "$*"; }

# 取 bash 函数体（含定义行），按花括号配平到函数末尾
body_of() {  # $1=函数名 $2=文件
  awk -v fn="$1" '
    inside == 0 {
      if ($0 ~ ("^" fn "\\(\\)[ \t]*\\{")) { inside = 1; depth = 0 }
      else next
    }
    inside {
      line = $0
      opens = gsub(/\{/, "x", line)
      closes = gsub(/\}/, "x", line)
      depth += opens - closes
      print
      if (depth <= 0 && NR > 0) exit
    }
  ' "$2"
}

# 在函数体里找 case 分支：支持 "1)" 与 "delete|remove)" / "b|B)" 这类多键写法
arm_line() {  # $1=函数体 $2=按键 → 打印匹配到的行号（没有则空）
  printf '%s\n' "$1" | grep -nE "^[[:space:]]*([A-Za-z0-9_]+\\|)*${2}(\\||\\))" | head -1 | cut -d: -f1
}

# 在给定文本里找 case 分支 "<key>) "，并确认其附近出现 <target>
arm_calls() {  # $1=函数体文本 $2=按键 $3=期望出现的符号
  local body="$1" key="$2" target="$3" ln
  ln=$(arm_line "$body" "$key")
  if [[ -z "$ln" ]]; then
    printf '    ↳ 找不到 case 分支 "%s)"\n' "$key"
    return 1
  fi
  if ! printf '%s\n' "$body" | sed -n "${ln},$((ln+15))p" | grep -qE "(^|[^A-Za-z0-9_])${target}([^A-Za-z0-9_]|$)"; then
    printf '    ↳ 分支 "%s)" 附近(%s..%s 行)没有出现 %s\n' "$key" "$ln" "$((ln+15))" "$target"
    return 1
  fi
  return 0
}

echo "== 1) 菜单路径 =="
menu_total=0
while IFS= read -r line; do
  set -- $line                     # menu FN KEY TARGET
  [[ "${1:-}" == "menu" ]] || continue
  fn="${2:-}"; key="${3:-}"; target="${4:-}"
  menu_total=$((menu_total+1))
  [[ -n "$fn" && -n "$key" && -n "$target" ]] || { bad "menu 行格式不对: $line"; continue; }
  body="$(body_of "$fn" "$PANEL")"
  if [[ -z "$body" ]]; then bad "hy2-panel-b.sh 里没有函数 $fn"; continue; fi
  if arm_calls "$body" "$key" "$target"; then
    ok; printf '  ok   %-18s %-2s → %s\n' "$fn" "$key" "$target"
  else
    bad "菜单 $fn → $key → $target"
  fi
done < <(sed -n '/<!-- VERIFY/,/VERIFY -->/p' "$DOC")

echo "== 2) kctl 命令 =="
kctl_total=0
MAIN_BODY="$(body_of main "$KCTL")"
SERVER_BODY="$(body_of _kctl_server "$KCTL")"
SERVICE_BODY="$(body_of _kctl_cmd_service "$KCTL")"
while IFS= read -r line; do
  set -- $line                     # kctl ...
  [[ "${1:-}" == "kctl" ]] || continue
  shift
  kctl_total=$((kctl_total+1))
  cmd="$*"
  first="${1:-}"
  if [[ "$first" == "server" ]]; then
    sub2="${2:-}"; sub3="${3:-}"
    if [[ -z "$sub2" ]]; then bad "kctl server 缺子命令: $cmd"; continue; fi
    if [[ -z "$(arm_line "$SERVER_BODY" "$sub2")" ]]; then
      bad "kctl: _kctl_server 里没有 \"${sub2})\" 分支 ($cmd)"; continue
    fi
    if [[ -n "$sub3" ]] && [[ -z "$(arm_line "$SERVER_BODY" "$sub3")" ]]; then
      bad "kctl: _kctl_server 里没有 \"${sub3})\" 分支 ($cmd)"; continue
    fi
    ok; printf '  ok   kctl %s\n' "$cmd"
  elif [[ "$first" == "service" ]]; then
    sub2="${2:-status}"
    if [[ -n "$(arm_line "$SERVICE_BODY" "$sub2")" ]]; then
      ok; printf '  ok   kctl %s\n' "$cmd"
    else
      bad "kctl: _kctl_cmd_service 里没有 \"${sub2})\" 分支 ($cmd)"
    fi
  else
    if [[ -n "$(arm_line "$MAIN_BODY" "$first")" ]]; then
      ok; printf '  ok   kctl %s\n' "$cmd"
    else
      bad "kctl: main() 里没有 \"${first})\" 分支 ($cmd)"
    fi
  fi
done < <(sed -n '/<!-- VERIFY/,/VERIFY -->/p' "$DOC")

echo "== 3) 文档里的 文件:行号 引用 =="
ref_total=0; ref_bad=0
while IFS= read -r ref; do
  f="${ref%:*}"; n="${ref##*:}"
  ref_total=$((ref_total+1))
  path="$REPO/$f"
  if [[ ! -f "$path" ]]; then
    ref_bad=$((ref_bad+1)); bad "引用的文件不存在: $f (:$n)"; continue
  fi
  total=$(wc -l < "$path")
  if [[ "$n" =~ ^[0-9]+$ ]] && (( n > total )); then
    ref_bad=$((ref_bad+1)); bad "$f:$n 越界（文件只有 $total 行）"
  fi
done < <(grep -oE '`?(hy2-panel-b\.sh|hy2-panel\.sh|kctl\.sh|log\.sh|unlog\.sh|fast-hy2\.sh):[0-9]+' "$DOC" \
         | tr -d '`' | sort -u)
[[ $ref_bad -eq 0 ]] && { ok; echo "  ok   $ref_total 个行号引用全部在文件范围内"; }

echo
echo "结果: 菜单 $menu_total 条 / kctl $kctl_total 条 / 行号引用 $ref_total 个"
if (( fail == 0 )); then
  printf '%s全部通过%s (%d 项)\n' "$GREEN" "$PLAIN" "$pass"
  exit 0
else
  printf '%s失败 %d 项%s（通过 %d 项）\n' "$RED" "$fail" "$PLAIN" "$pass"
  exit 1
fi
