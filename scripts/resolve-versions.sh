#!/usr/bin/env bash
set -euo pipefail

readonly KERNEL_FEED="https://www.kernel.org/releases.json"
readonly ALPINE_FEED="https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/latest-releases.yaml"

die() { echo "[ERROR] $*" >&2; exit 1; }
log() { echo "==> [Versions] $*"; }

curl_safe() {
    curl -sS --connect-timeout 10 -m 30 "$@"
}

latest_linux() {
    curl_safe -fL "$KERNEL_FEED" \
        | jq -er '.latest_stable.version | select(test("\\A\\d+(\\.\\d+){1,2}\\z"))'
}

latest_alpine() {
    curl_safe -fL "$ALPINE_FEED" \
        | grep -E 'file: alpine-minirootfs-[0-9]+(\.[0-9]+){2}-aarch64\.tar\.gz$' \
        | cut -d- -f3
}

release_is_complete() {
    local tag="$1" resp
    shift

    resp="$(curl_safe -w '%{http_code}' \
        -H "Accept: application/vnd.github+json" \
        -H "Authorization: Bearer ${GH_TOKEN}" \
        "${GITHUB_API_URL}/repos/${GITHUB_REPOSITORY}/releases/tags/${tag}")" \
        || die "请求 GitHub Release 接口失败"

    case "${resp: -3}" in
        404) return 1 ;;
        200) ;;
        *) die "查询 GitHub Release 失败 (HTTP ${resp: -3})" ;;
    esac

    # jq -e returns 1 for false. A failed query must not trigger a release.
    jq -e --args '
        [.assets[] | select(.state == "uploaded").name] as $files
        | .draft == false and .prerelease == false and ($ARGS.positional - $files == [])
    ' "$@" <<< "${resp%???}" >/dev/null || {
        [[ $? == 1 ]] || die "无法解析 GitHub Release 响应"
        return 1
    }
}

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
