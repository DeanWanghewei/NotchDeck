#!/usr/bin/env bash
# 从本地独立市场的工作区读取插件。预览不安装插件，也不修改市场工作区。
set -euo pipefail

usage() {
    printf '%s\n' '用法  scripts/preview-card.sh <市场根目录> <插件 id> [输出目录]' \
        '示例  scripts/preview-card.sh ../NotchDeck-Plugins team-clock' \
        '默认输出到主仓库 build/card-previews/<id>/'
}

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    exit 0
fi
if (( $# < 2 || $# > 3 )); then
    usage >&2
    exit 2
fi

fail_preview() {
    printf '无法预览。%s\n' "$1" >&2
    exit 2
}

id=$2
[[ $id =~ ^[a-z0-9-]{1,64}$ ]] || fail_preview '插件 id 只能包含 1 至 64 个小写英文字母、数字或连字符。'
project=$(cd -P -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
output=${3-"$project/build/card-previews/$id"}
for path in "$1" "$output"; do
    [[ -n $path && $path != //* && $path != *://* ]] || fail_preview '请使用本地目录路径。'
done

# 在切换到主仓库前解析路径，便于从独立市场目录直接运行。
root=$(cd -P -- "$1" && pwd -P) || fail_preview '找不到市场根目录。'
[[ -f "$root/plugins/$id/manifest.json" ]] || fail_preview "未找到 plugins/$id/manifest.json。"
[[ $output == /* ]] || output="$PWD/$output"
mkdir -p "$output"
output=$(cd -P -- "$output" && pwd -P)

cd "$project"
xcodegen generate
TEST_RUNNER_NOTCHDECK_CARD_ROOT="$root" \
TEST_RUNNER_NOTCHDECK_CARD_ID="$id" \
TEST_RUNNER_NOTCHDECK_CARD_OUTPUT="$output" \
    xcodebuild -project NotchDeck.xcodeproj -scheme NotchDeck -destination 'platform=macOS' \
        CODE_SIGNING_ALLOWED=NO test -only-testing:NotchDeckTests/CardPreviewTests/testPreviewLocalCardWhenRequested

for image in card-light card-dark settings-light settings-dark; do
    [[ -s "$output/$image.png" ]] || fail_preview "缺少 $image.png，请检查测试运行器是否传递环境变量。"
done
printf '已生成 %s 的卡片与设置预览，保存至 %s\n' "$id" "$output"
