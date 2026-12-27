#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAG_PREFIX="v"

usage() {
  cat <<EOF
用法: $0 <patch|minor|major|版本号>

示例:
  $0 patch          # v1.0.2 -> v1.0.3
  $0 minor          # v1.0.2 -> v1.1.0
  $0 major          # v1.0.2 -> v2.0.0
  $0 1.2.3          # 直接发布 v1.2.3

流程: 基于当前最新 tag 计算新版本 -> 交互确认 -> lint/test 质量门禁 -> 创建 annotated tag -> 推送到远端
EOF
  exit 1
}

# 版本号统一由 script/version.sh 推导(AGENTS.md「单一事实来源」:run.sh、截图脚本与本脚本共用同一份)。
# 此前 release.sh 自带一份 `latest_semver_tag`,tag 匹配模式与 version.sh 不同,存在口径漂移风险。
# 这里保留 release 特有的 fail-fast:version.sh 对 git 故障是"告警 + 回退 0.0.0"
# (run 场景不该被版本号卡住),而发布路径把故障当成"无 tag"会算出误导性的 v0.0.1 并真的推出去。
VERSION_SCRIPT="${ROOT_DIR}/script/version.sh"
if [[ ! -f "$VERSION_SCRIPT" ]]; then
  echo "错误: 找不到版本推导脚本 $VERSION_SCRIPT" >&2
  exit 1
fi

read_current_version() {
  if ! git -C "$ROOT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    echo "错误: 读取 git 仓库状态失败,请检查仓库" >&2
    exit 1
  fi
  bash "$VERSION_SCRIPT"
}

# 版本号数值比较:$1 < $2 时返回 0。
# 不依赖 `sort -V`:那是较新 BSD sort 才有的选项,旧机器上命令替换会取到空串,
# 把"相等"误判成"回退发布"从而拒绝合法发布(见下方回退守卫)。
version_is_lower() {
  local -a lhs rhs
  IFS='.' read -r -a lhs <<< "$1"
  IFS='.' read -r -a rhs <<< "$2"
  local i
  for i in 0 1 2; do
    if (( ${lhs[$i]:-0} < ${rhs[$i]:-0} )); then return 0; fi
    if (( ${lhs[$i]:-0} > ${rhs[$i]:-0} )); then return 1; fi
  done
  return 1
}

BUMP="${1:-patch}"

# 多余的位置参数此前被静默忽略,极易掩盖"想传 minor 却多敲了参数"的失误。
if [[ $# -gt 1 ]]; then
  echo "错误: 参数过多,只接受一个位置参数(patch|minor|major|x.y.z)" >&2
  exit 2
fi

if ! git -C "$ROOT_DIR" diff --quiet || ! git -C "$ROOT_DIR" diff --cached --quiet; then
  echo "错误: 工作区有未提交的修改，请先提交或暂存" >&2
  exit 1
fi

# --- 分支防护:只允许在默认分支上发布 ---
# 此前在 feature 分支执行会把该分支全部历史 `push origin HEAD` 并打 tag 触发发布。
branch="$(git -C "$ROOT_DIR" branch --show-current)"
if [[ -z "$branch" ]]; then
  echo "错误: 当前处于游离 HEAD,请先切回分支" >&2
  exit 1
fi
default_branch="$(git -C "$ROOT_DIR" symbolic-ref refs/remotes/origin/HEAD --short 2>/dev/null | sed 's#^origin/##')" || true
if [[ -z "$default_branch" ]]; then
  echo "错误: 无法确定远端默认分支(origin/HEAD 缺失),请先: git remote set-head origin -a" >&2
  exit 1
fi
if [[ "$branch" != "$default_branch" ]]; then
  echo "错误: 只允许在默认分支 '$default_branch' 上发布,当前分支为 '$branch'" >&2
  exit 1
fi

# 先同步远端 tag/分支:不 fetch 时与远端已发版本撞号只能靠 push 拒绝兜底,
# 且本地算出的"最新 tag"可能落后于远端。fetch 失败(离线/网络)直接终止:
# 反正后续 push 也需要网络,带着过期信息走下去只会更糟。
if ! git -C "$ROOT_DIR" fetch --tags origin; then
  echo "错误: git fetch --tags origin 失败,无法基于最新远端 tag 计算版本" >&2
  exit 1
fi

# 本地 HEAD 必须包含远端默认分支的全部内容(fast-forward 前提):
# 落后于远端时直接 push 会 non-FF 失败,但更糟的是版本号可能基于过期 tag 序列。
remote_head="$(git -C "$ROOT_DIR" ls-remote origin "refs/heads/${branch}" 2>/dev/null | awk 'NR==1{print $1}')" || true
if [[ -n "$remote_head" ]] && ! git -C "$ROOT_DIR" merge-base --is-ancestor "$remote_head" HEAD; then
  echo "错误: 本地 ${branch} 落后或已与远端分叉(远端 $remote_head 不是 HEAD 的祖先),请先 rebase/merge 远端变更" >&2
  exit 1
fi

CURRENT_VERSION="$(read_current_version)"

IFS='.' read -r MAJOR MINOR PATCH <<< "$CURRENT_VERSION"

case "$BUMP" in
  patch)
    NEW_VERSION="$MAJOR.$MINOR.$((PATCH + 1))"
    ;;
  minor)
    NEW_VERSION="$MAJOR.$((MINOR + 1)).0"
    ;;
  major)
    NEW_VERSION="$((MAJOR + 1)).0.0"
    ;;
  *)
    if [[ "$BUMP" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      NEW_VERSION="$BUMP"
    else
      echo "错误: 无效的版本号格式 '$BUMP'，需要 X.Y.Z 格式" >&2
      usage
    fi
    ;;
esac

TAG_NAME="${TAG_PREFIX}${NEW_VERSION}"

if git -C "$ROOT_DIR" rev-parse "$TAG_NAME" >/dev/null 2>&1; then
  echo "错误: tag $TAG_NAME 已存在" >&2
  exit 1
fi

if [[ "$CURRENT_VERSION" == "$NEW_VERSION" ]]; then
  echo "错误: 新版本与当前版本相同 ($NEW_VERSION)" >&2
  exit 1
fi

# 禁止版本回退发布(主要防护显式版本号模式):v1.0.3 之后再发 1.0.1
# 会破坏 "latest release" 语义——GitHub 的 latest 由 tag 创建时间决定,回退号会让旧语义的新 tag 反而不是最新。
if version_is_lower "$NEW_VERSION" "$CURRENT_VERSION"; then
  echo "错误: 新版本 $NEW_VERSION 低于当前最新发布 $CURRENT_VERSION,禁止回退发布" >&2
  exit 1
fi

echo "当前版本: $CURRENT_VERSION"
echo "新版本:   $NEW_VERSION"
echo "Git tag:  $TAG_NAME"
echo ""
if [[ -t 0 ]]; then
  # `|| CONFIRM=""` 与非交互分支同款兜底:终端 Ctrl-D(EOF)时 read 返回非零,
  # 无兜底会被 set -e 直接 `exit 1` 掉——既没有"已取消"提示,也和按 N 的
  # 取消语义(exit 0)不一致,门禁位置的说明随之全部落空。
  read -r -p "确认发布？(y/N) " CONFIRM || CONFIRM=""
else
  # 非交互环境（stdin 不是终端）：不从终端读，改为接受管道传入的确认字符，
  # 避免 read 在 stdin 关闭时静默失败
  echo "提示: 非交互环境运行；自动确认请用: echo y | $0 $BUMP" >&2
  read -r CONFIRM || CONFIRM=""
fi
if [[ "$CONFIRM" != [yY] ]]; then
  echo "已取消"
  exit 0
fi

# --- 质量门禁:创建 tag/提交之前先本地过 lint + test ---
# 此前门禁只在 push 之后由 release.yml 执行,失败需要手工删远端 tag + 回滚空提交;
# 放在交互确认之后而不是之前:按 N 取消时不白跑几分钟的 lint+test;仍在 commit/tag
# 之前——尚未创建提交与 tag、也未向远端推送任何内容,失败直接中止即可。
# 措辞按"发布产物"计:上面 :68 的 `git fetch --tags origin` 可能已经同步/改写本地
# tag 引用,说"没有任何本地变更"并不准确。
echo "=> 发布前质量门禁: run.sh lint && run.sh test ..."
if ! "$ROOT_DIR/run.sh" lint || ! "$ROOT_DIR/run.sh" test; then
  echo "错误: 发布前门禁(lint/test)未通过,已中止(未创建提交/tag、未推送任何内容)" >&2
  exit 1
fi

git -C "$ROOT_DIR" commit --allow-empty -m "chore(release): $TAG_NAME"
git -C "$ROOT_DIR" tag -a "$TAG_NAME" -m "Release $TAG_NAME"
# 回滚命令全部容错:回滚本身失败(如 tag 已被并发删除)不该在 set -e 下
# 半途中断吞掉错误信息,留下"tag 已删但空提交还在"的中间态。
rollback_release_commit() {
  git -C "$ROOT_DIR" tag -d "$TAG_NAME" >/dev/null 2>&1 || true
  git -C "$ROOT_DIR" reset --soft HEAD~1 >/dev/null 2>&1 || true
}
# 分两步推送且先推 HEAD:此前一条 `push origin HEAD tag` 若 tag 先推成功、HEAD 后失败,
# 会留下指向不存在的本地历史的悬空远端 tag,并且已经触发了 Release 流水线。
if ! git -C "$ROOT_DIR" push origin HEAD; then
  # 推送报错不等于远端无变更(服务端已接受但响应丢失等):
  # 远端分支若已包含发布提交,回滚反而会让下次 push 变 non-FF 被拒。
  branch="$(git -C "$ROOT_DIR" branch --show-current)"
  # ls-remote 与 push 同网络,失败时绝不能因 set -e 直接退出:那样会跳过下面的本地 tag/提交回滚,
  # 下次发布撞"tag 已存在"。失败按"远端无该提交"处理,继续走回滚分支。
  remote_head="$(git -C "$ROOT_DIR" ls-remote origin "refs/heads/${branch}" 2>/dev/null | awk 'NR==1{print $1}' || true)"
  if [[ -n "$remote_head" && "$remote_head" == "$(git -C "$ROOT_DIR" rev-parse HEAD)" ]]; then
    echo "错误: 推送报错但远端分支已包含发布提交(疑似服务端已接受)。tag 未推送,不回滚;可直接重试: git -C $ROOT_DIR push origin $TAG_NAME" >&2
    exit 1
  fi
  # HEAD 没推上去,tag 必然未发布:回滚本地 tag 与发布提交,工作区回到发布前状态,
  # 避免反复失败累积空提交、下次运行被"tag 已存在"拒绝。
  rollback_release_commit
  echo "错误: 推送发布提交失败,已回滚本地 tag $TAG_NAME 与发布提交(远端未产生变更)" >&2
  exit 1
fi
if ! git -C "$ROOT_DIR" push origin "$TAG_NAME"; then
  # HEAD 已在远端,只是 tag 没推上:保留本地 tag 与提交,直接重试
  # `git push origin $TAG_NAME` 即可完成发布,不需要重新走一遍版本计算。
  echo "错误: tag 推送失败。发布提交已推送,本地 tag $TAG_NAME 已保留,可直接重试: git -C $ROOT_DIR push origin $TAG_NAME" >&2
  exit 1
fi

echo ""
echo "发布完成！"
echo "  已创建并推送 tag: $TAG_NAME"
echo "  GitHub Actions 将基于该 tag 触发发布流程"
