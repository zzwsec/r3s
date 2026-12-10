#!/usr/bin/env bash
# 检测 Linux / Alpine 最新稳定版，决定本次是否需要构建，并写入 $GITHUB_OUTPUT
#
# 上游版本源：
#   Linux:  https://www.kernel.org/releases.json
#   Alpine: https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/latest-releases.yaml
set -euo pipefail

readonly KERNEL_FEED="https://www.kernel.org/releases.json"
readonly ALPINE_FEED="https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/latest-releases.yaml"

die() { echo "[ERROR] $*" >&2; exit 1; }
log() { echo "==> [Versions] $*"; }

curl_safe() {
    curl -sS --retry 3 --retry-connrefused --connect-timeout 10 --max-time 60 "$@"
}

# 输出 Linux 最新稳定版；格式不合法（空串、null、含换行等）时 jq 返回非 0
latest_linux() {
    curl_safe -fL "$KERNEL_FEED" \
        | jq -er '.latest_stable.version | select(test("\\A\\d+(\\.\\d+){1,2}\\z"))'
}

# 输出 Alpine 最新稳定版（aarch64 minirootfs）
# 先落到变量再 grep，避免 grep -m1 提前退出导致 curl 写管道失败、被 pipefail 误判
latest_alpine() {
    local alpine_manifest
    alpine_manifest="$(curl_safe -fL "$ALPINE_FEED")" || return 1
    grep -m1 -oP 'alpine-minirootfs-\K\d+(\.\d+){2}(?=-aarch64\.tar\.gz)' <<< "$alpine_manifest"
}

# 用法: release_has_assets <release_json> <asset>...
# 非草稿，且所有 asset 都处于 uploaded 状态才算完整；缺失项输出到 stderr
release_has_assets() {
    local release_json="$1" missing
    shift

    jq -e '.draft == false' <<< "$release_json" > /dev/null \
        || { echo "[INFO] Release 仍是草稿" >&2; return 1; }

    missing="$(printf '%s\n' "$@" \
        | grep -Fxv -f <(jq -r '.assets[] | select(.state == "uploaded") | .name' <<< "$release_json") \
        || true)"

    [[ -z "$missing" ]] || { echo "[INFO] Release 缺少: ${missing//$'\n'/, }" >&2; return 1; }
}

# 用法: release_is_complete <tag> <asset>...
# 200 → 检查 assets；404 → 视为尚未发布；其他状态码 → 报错退出
release_is_complete() {
    local tag="$1" resp code body
    shift
    : "${GH_TOKEN:?GH_TOKEN 未设置}" \
      "${GITHUB_API_URL:?GITHUB_API_URL 未设置}" \
      "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY 未设置}"

    # -w 把状态码追加在响应体末尾（固定 3 位），省去临时文件
    resp="$(curl_safe -w '%{http_code}' \
        -H "Accept: application/vnd.github+json" \
        -H "Authorization: Bearer ${GH_TOKEN}" \
        "${GITHUB_API_URL}/repos/${GITHUB_REPOSITORY}/releases/tags/${tag}")" \
        || die "请求 GitHub Release 接口失败"
    code="${resp: -3}"
    body="${resp%???}"

    case "$code" in
        200) release_has_assets "$body" "$@" ;;
        404) return 1 ;;
        *)   die "查询 GitHub Release 失败 (HTTP ${code})" ;;
    esac
}


# 用法: write_outputs key value [key value]...
write_outputs() {
    [[ -n "${GITHUB_OUTPUT:-}" ]] || return 0
    printf '%s=%s\n' "$@" >> "$GITHUB_OUTPUT"
}


main() {
    local linux_source linux alpine tag image kernel build=true

    linux_source="$(latest_linux)" || die "无法从 kernel.org 发布清单读取有效的 Linux 最新稳定版"
    alpine="$(latest_alpine)" || die "无法从 Alpine 发布清单读取 ARM64 minirootfs 版本"
    linux="$linux_source"
    if [[ "${linux#*.}" != *.* ]]; then
        linux+=".0"
    fi
    tag="r3s-alpine-${alpine}-linux-${linux}"
    image="nanopi-r3s-${alpine}-${linux}.img.xz"
    kernel="nanopi-r3s-linux-${linux}.tar.xz"

    # 定时任务在该版本组合已完整发布时跳过，手动触发始终构建
    if [[ "${GITHUB_EVENT_NAME:-}" == "schedule" ]] && release_is_complete "$tag" \
            "$image" "$image.sha256" "$kernel" "$kernel.sha256"; then
        build=false
    fi

    if [[ "$build" == true ]]; then
        log "构建 Linux ${linux} + Alpine ${alpine}"
    else
        log "Alpine ${alpine} + Linux ${linux} 已完整发布，跳过本次定时构建"
    fi

    write_outputs linux "$linux" linux_source "$linux_source" alpine "$alpine" release_tag "$tag" \
        image_archive "$image" kernel_archive "$kernel" build "$build"
}

main "$@"
