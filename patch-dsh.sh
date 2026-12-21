#!/usr/bin/env bash
# 设置 DSH_AUTH_PROXY=1 时跳过 dsh 的启动 token / cookie 校验(思路与 1Panel 镜像相同)
# 用法:patch-dsh.sh <npm 安装目录>
#
# 新版 dsh(>=0.3)的认证链路:
#   1. 浏览器首次访问 /?token=<launchToken>,token 校验通过后签发签名 cookie;
#   2. 此后每个请求由 ConnectionAuthentication 校验 cookie,取出对应的 Peer;
#   3. 所有 host/API 请求还要通过 Host/Origin 信任检查(只信任回环地址)。
# 容器里由 Caddy 反代并改写 Host 为 127.0.0.1:3080,所以 (3) 天然满足;
# 这里把 (1) 的 token 校验和 (2) 的 cookie 校验都短路掉,实现"反代已认证"。
#
# 依赖:perl(Dockerfile 中已安装)。任何一处补丁没打上都会直接报错退出,
# 避免产出"看起来构建成功、实际仍要 token"的镜像。
set -Eeuo pipefail

prefix="${1:?usage: patch-dsh.sh <npm-prefix>}"
marker='DSH_AUTH_PROXY'
# perl 替换串里用 $DSH_MARKER 占位,避免 bash 展开与 perl 转义冲突
export DSH_MARKER="$marker"
patched=0

# 在 npm 前缀里定位某个包的主入口(优先 lib/index.js)
find_entry() {
  local pkg="$1" dir
  dir="$(find "$prefix" -type d -path "*/node_modules/@deepseek-ai/$pkg" -print -quit)"
  if [[ -z "$dir" ]]; then
    printf 'patch-dsh: package @deepseek-ai/%s not found under %s\n' "$pkg" "$prefix" >&2
    return 1
  fi
  for candidate in "$dir/lib/index.js" "$dir/lib/index.mjs" "$dir/index.js"; do
    if [[ -f "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  printf 'patch-dsh: no entry file for @deepseek-ai/%s under %s\n' "$pkg" "$dir" >&2
  return 1
}

# 在文件中用 perl 做多行精确替换,替换后必须出现 marker,否则报错
patch_file() {
  local file="$1" name="$2" script="$3"
  if grep -q "$marker" "$file"; then
    printf 'patch-dsh: %s already patched\n' "$name"
    patched=$((patched + 1))
    return 0
  fi
  perl -0777 -i -pe "$script" "$file"
  if ! grep -q "$marker" "$file"; then
    printf 'patch-dsh: failed to patch %s (%s); upstream layout changed\n' "$name" "$file" >&2
    return 1
  fi
  printf 'patch-dsh: patched %s\n' "$name"
  patched=$((patched + 1))
}

# ── 1. token 插件:放行 index 访问、放行 cookie 校验、生成免 token 的入口 URL ──
# 代理模式下合成一个固定的"代理登录"凭证:同一个浏览器/API 客户端始终映射到同一个
# 设备 ID 和 Peer,避免每次请求都新建 Peer 导致设备列表膨胀。
token_entry="$(find_entry dsh-host-authentication-token)"
patch_file "$token_entry" 'host-authentication-token' '
  s/\t\tconst browser = this\.verifiedBrowser\(req, secure\);\n/
    \t\tif (process.env.DSH_AUTH_PROXY === "1") return true; \/\/ $ENV{DSH_MARKER}\n$&/
  or die "authorizeIndex: verifiedBrowser not found\n";

  s/(\tauthenticateBrowser\(request, secure\) \{\n)/
    $1\t\tif (process.env.DSH_AUTH_PROXY === "1") { \/\/ $ENV{DSH_MARKER}\n\t\t\tconst now = Date.now();\n\t\t\tconst id = request.headers?.["x-dsh-proxy-client"] ?? "proxy";\n\t\t\treturn { state: "allowed", nonce: "proxy", credential: { version: 1, authority: requestAudience(request.headers, secure) ?? "", issuedAt: now, expiresAt: now + 86400000, deviceId: `proxy-${id}`, deviceKind: "browser", fingerprint: `proxy-${id}` } };\n\t\t}\n/
  or die "authenticateBrowser: method not found\n";

  s/(\t\tconst browser = auth\.authenticateBrowser\(request, secure\);\n)/
    $1\t\tif (process.env.DSH_AUTH_PROXY === "1") { \/\/ $ENV{DSH_MARKER}\n\t\t\tconst now = Date.now();\n\t\t\tconst id = request.headers?.["x-dsh-proxy-client"] ?? "proxy";\n\t\t\treturn peers.admit(request, { authority: requestAudience(request.headers, secure) ?? "", issuedAt: now, expiresAt: now + 86400000, deviceId: `proxy-${id}`, deviceKind: "browser", fingerprint: `proxy-${id}` }, { id: `proxy-${id}`, kind: "browser", secure });\n\t\t}\n/
  or die "provider authenticate: authenticateBrowser call not found\n";

  s/(\tauthenticatedUrl\(baseUrl\) \{\n)/
    $1\t\tif (process.env.DSH_AUTH_PROXY === "1") return baseUrl; \/\/ $ENV{DSH_MARKER}\n/
  or die "authenticatedUrl: method not found\n";
'

# ── 2. connection:反代场景下信任任意 Host(容器内只暴露给 Caddy) ──
# 注意只改 isTrustedApiRequest 里的 Host 判定,保留后面的 sec-fetch-site / Origin
# 同源检查,这样跨站写请求仍然会被拒绝(403),而不是被一并放行。
connection_entry="$(find_entry dsh-client-connection)"
patch_file "$connection_entry" 'client-connection' '
  s/(\tif \(!isLoopbackHostname\(hostUrl\.hostname\) && !isTrustedAuthority\(hostUrl, trustedHosts, protocol\) && !isBindAddressAuthority\(hostUrl, bindHost\)\) return false;\n)/
    $1\tif (process.env.DSH_AUTH_PROXY !== "1" && !isLoopbackHostname(hostUrl.hostname) && !isTrustedAuthority(hostUrl, trustedHosts, protocol) && !isBindAddressAuthority(hostUrl, bindHost)) return false; \/\/ $ENV{DSH_MARKER}\n/
  or die "isTrustedApiRequest: host fence not found\n";
'

printf 'patch-dsh: patched %d file(s) under %s\n' "$patched" "$prefix"
