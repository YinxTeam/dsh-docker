#!/usr/bin/env bash
# 设置 DSH_AUTH_PROXY=1 且提供 DSH_PROXY_TOKEN 时,放行反代(由 Caddy 注入
# X-Dsh-Proxy-Token 请求头)的请求,跳过 dsh 的启动 token / cookie 校验。
# 思路与 1Panel 镜像相同:不改认证插件,只在 dsh-client-connection 里额外注册
# 一个认证 provider——ConnectionAuthentication 按注册顺序取第一个成功的 provider,
# 因此带正确 token 头的请求直接对应到一个固定的 owner Peer。
# 用法:patch-dsh.sh <npm 安装目录>
#
# 依赖:perl(Dockerfile 中已安装)。补丁没打上会直接报错退出,避免产出
# "看起来构建成功、实际仍要 token"的镜像。
set -Eeuo pipefail

prefix="${1:?usage: patch-dsh.sh <npm-prefix>}"
marker='DSH_AUTH_PROXY'
export DSH_MARKER="$marker"
patched=0

connection_entry="$(find "$prefix" -type f -path '*/node_modules/@deepseek-ai/dsh-client-connection/lib/index.js' -print -quit)"
if [[ -z "$connection_entry" ]]; then
  printf 'patch-dsh: dsh-client-connection not found under %s\n' "$prefix" >&2
  exit 1
fi

if grep -q "$marker" "$connection_entry"; then
  printf 'patch-dsh: %s already patched\n' "$connection_entry"
  exit 0
fi

perl -0777 -i -pe '
  s/(\t\tconnectionCtx\.inject\(\["webServer"\], \(webCtx\) => \{\n)/
    $1\t\t\tconst proxyToken = process.env.DSH_PROXY_TOKEN; \/\/ $ENV{DSH_MARKER}\n\t\t\tif (process.env.DSH_AUTH_PROXY === "1" \&\& proxyToken \&\& webCtx.webServer.host === "127.0.0.1") {\n\t\t\t\tconst proxyPeer = webCtx.connection.createPeer({ principal: { kind: "owner" } });\n\t\t\t\twebCtx.connection.authentication.register({\n\t\t\t\t\tauthenticate({ headers, method, url }) {\n\t\t\t\t\t\tif (header(headers, "x-dsh-proxy-token") === proxyToken) return proxyPeer;\n\t\t\t\t\t\tif (method !== "GET" || !url || header(headers, "host") !== "127.0.0.1:" + webCtx.webServer.port) return;\n\t\t\t\t\t\tconst target = new URL(url);\n\t\t\t\t\t\tif (target.pathname === "\/" \&\& !target.search) return proxyPeer;\n\t\t\t\t\t}\n\t\t\t\t});\n\t\t\t}\n/
  or die "dsh-client-connection: webServer inject hook not found\n";
' "$connection_entry"

if ! grep -q "$marker" "$connection_entry"; then
  printf 'patch-dsh: failed to patch %s; upstream layout changed\n' "$connection_entry" >&2
  exit 1
fi
patched=$((patched + 1))
printf 'patch-dsh: patched %d file(s) under %s\n' "$patched" "$prefix"
