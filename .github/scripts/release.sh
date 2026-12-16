#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
version="$(node "$script_dir/version.cjs")"
if [[ "${1:-}" == "version" ]]; then
  printf '%s\n' "$version"
  exit 0
fi

: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${GITHUB_SHA:?GITHUB_SHA is required}"
tag="v$version"
asset="codex-desktop-in-vscode-$version.vsix"
prerelease=false
if [[ "${version%%+*}" == *-* ]]; then prerelease=true; fi
owner="${GITHUB_REPOSITORY%%/*}"
repository="${GITHUB_REPOSITORY#*/}"
if [[ -z "$owner" || -z "$repository" || "$repository" == "$GITHUB_REPOSITORY" || "$repository" == */* ]]; then
  echo 'GITHUB_REPOSITORY 的格式不正确。' >&2
  exit 1
fi

if [[ "$(git rev-parse HEAD)" != "$GITHUB_SHA" ]]; then
  echo '当前检出提交与发布目标不一致。' >&2
  exit 1
fi

release_json=''
release_exists=false
lookup_release() {
  local response release_id
  if ! response="$(gh api graphql \
    -f 'query=query($owner: String!, $name: String!, $tag: String!) { repository(owner: $owner, name: $name) { release(tagName: $tag) { databaseId } } }' \
    -f "owner=$owner" -f "name=$repository" -f "tag=$tag")"; then
    return 1
  fi
  if ! release_id="$(printf '%s' "$response" | node -e '
    const result = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
    if (result.errors?.length || !result.data?.repository || !("release" in result.data.repository)) {
      throw new Error("无法查询 GitHub Release。");
    }
    const release = result.data.repository.release;
    if (release === null) process.exit(0);
    if (!Number.isSafeInteger(release.databaseId) || release.databaseId <= 0) throw new Error("Release ID 无效。");
    process.stdout.write(String(release.databaseId));
  ')"; then
    return 1
  fi
  if [[ -n "$release_id" ]]; then
    if ! release_json="$(gh api "repos/$GITHUB_REPOSITORY/releases/$release_id")"; then return 1; fi
    release_exists=true
  else
    release_json=''
    release_exists=false
  fi
}

require_release() {
  for attempt in 1 2 3 4 5; do
    lookup_release
    if [[ "$release_exists" == true ]]; then return 0; fi
    sleep 1
  done
  echo "无法找到 Release $tag。" >&2
  return 1
}

lookup_release

release_field() {
  printf '%s' "$release_json" | node -e '
    const release = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
    const [field, name] = process.argv.slice(1);
    if (!Array.isArray(release.assets) || typeof release.draft !== "boolean" || typeof release.prerelease !== "boolean") {
      throw new Error("Release 数据不完整。");
    }
    const assets = release.assets.filter((item) => item.name === name);
    const value = {
      draft: release.draft,
      prerelease: release.prerelease,
      tag: release.tag_name,
      target: release.target_commitish,
      assetCount: assets.length,
      assetState: assets[0]?.state || "",
      assetDigest: assets[0]?.digest || ""
    }[field];
    if (value === undefined || value === null) throw new Error("Release 数据不完整：" + field);
    process.stdout.write(String(value));
  ' "$1" "$asset"
}

if [[ "$release_exists" == true ]]; then
  if [[ "$(release_field tag)" != "$tag" ]]; then
    echo 'GitHub 返回的 Release 标签不一致。' >&2
    exit 1
  fi
  asset_count="$(release_field assetCount)"
  if (( asset_count > 1 )); then
    echo 'Release 中存在重复的 VSIX 附件，请人工检查。' >&2
    exit 1
  fi
  if [[ "$(release_field draft)" == false && "$asset_count" == 1 && "$(release_field assetState)" == uploaded ]]; then
    echo "$tag 已发布且包含 VSIX，跳过。"
    exit 0
  fi
  if [[ "$(release_field prerelease)" != "$prerelease" ]]; then
    echo "Release $tag 的预发布状态与版本号不一致。" >&2
    exit 1
  fi
fi

tag_found=false
if git show-ref --verify --quiet "refs/tags/$tag"; then
  tag_found=true
  if [[ "$(git rev-parse "refs/tags/$tag^{commit}")" != "$GITHUB_SHA" ]]; then
    echo "标签 $tag 指向其他提交，拒绝为其上传当前构建。" >&2
    exit 1
  fi
fi

check_remote_tag() {
  local refs object reference tag_commit=''
  if ! refs="$(git ls-remote origin "refs/tags/$tag" "refs/tags/$tag^{}")"; then return 1; fi
  while IFS=$'\t' read -r object reference; do
    if [[ "$reference" == "refs/tags/$tag^{}" ]]; then
      tag_commit="$object"
      break
    elif [[ "$reference" == "refs/tags/$tag" ]]; then
      tag_commit="$object"
    fi
  done <<< "$refs"
  if [[ -n "$tag_commit" ]]; then
    tag_found=true
    if [[ "$tag_commit" != "$GITHUB_SHA" ]]; then
      echo "标签 $tag 指向其他提交，拒绝为其上传当前构建。" >&2
      return 1
    fi
  fi
}

check_remote_tag
if [[ "$tag_found" == false && "$release_exists" == true && "$(release_field target)" != "$GITHUB_SHA" ]]; then
  echo "Release $tag 的目标提交与当前提交不一致。" >&2
  exit 1
fi

if [[ ! -x bin/codex-window-bridge ]]; then
  echo '缺少可执行的 macOS 窗口助手，请先在 macOS 上运行 npm run build:macos。' >&2
  exit 1
fi

npm test
npx --yes @vscode/vsce@4.1.1 package --no-dependencies --allow-missing-repository --out "$asset"
if [[ ! -f "$asset" ]]; then
  echo "未生成安装包 $asset。" >&2
  exit 1
fi
digest="$(node -e 'const fs = require("node:fs"); const crypto = require("node:crypto"); process.stdout.write("sha256:" + crypto.createHash("sha256").update(fs.readFileSync(process.argv[1])).digest("hex"));' "$asset")"

if [[ "$release_exists" == false ]]; then
  release_options=(--draft --generate-notes)
  if [[ "$prerelease" == true ]]; then release_options+=(--prerelease); fi
  gh release create "$tag" "$asset" --repo "$GITHUB_REPOSITORY" --target "$GITHUB_SHA" --title "$tag" "${release_options[@]}"
  require_release
else
  if [[ "$(release_field assetCount)" == 0 ]]; then
    gh release upload "$tag" "$asset" --repo "$GITHUB_REPOSITORY"
    require_release
  fi
fi

if [[ "$(release_field prerelease)" != "$prerelease" ]]; then
  echo "Release $tag 的预发布状态与版本号不一致。" >&2
  exit 1
fi
if [[ "$(release_field assetCount)" != 1 || "$(release_field assetState)" != uploaded || "$(release_field assetDigest)" != "$digest" ]]; then
  echo "Release $tag 的 VSIX 附件不存在或校验值不匹配，保留现有状态。" >&2
  exit 1
fi

check_remote_tag
if [[ "$(release_field draft)" == true ]]; then
  gh release edit "$tag" --repo "$GITHUB_REPOSITORY" --draft=false
  require_release
fi
if [[ "$(release_field draft)" != false || "$(release_field assetDigest)" != "$digest" ]]; then
  echo "Release $tag 发布后的状态不符合预期。" >&2
  exit 1
fi
echo "已发布 ${tag}，附件 ${asset}（${digest}）。"
