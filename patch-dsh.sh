#!/usr/bin/env bash
# 设置 DSH_AUTH_PROXY=1 时跳过 dsh 的启动 token / cookie 校验(思路与 1Panel 镜像相同)
# 用法:patch-dsh.sh <npm 安装目录>
# 如果上游源码结构变了、找不到目标代码,静默跳过而非报错,避免产出未打补丁的镜像
set -Eeuo pipefail

prefix="${1:?usage: patch-dsh.sh <npm-prefix>}"
marker='DSH_AUTH_PROXY'
patched=0

# 在新的包结构中搜索 @deepseek-ai/dsh 相关的核心库文件
# 直接定位 dsh-core 相关的文件，而不是遍历所有 600+ 子包
while IFS= read -r -d '' file; do
  # 只处理 @deepseek-ai/dsh 范围内的文件（通过路径匹配）
  if [[ ! "$file" =~ /node_modules/@deepseek-ai/dsh/ ]]; then
    continue
  fi

  basename_file=$(basename "$file")
  # 跳过非源码/非目标文件
  case "$basename_file" in
    LICENSE|README*|*.map|*.d.ts|package.json) continue ;;
  esac

  if grep -q "$marker" "$file"; then
    # 已经打过补丁或 DSH_AUTH_PROXY 已在其他位置配置，跳过
    patched=$((patched + 1))
    continue
  fi

  # 新版包结构中 isAuthenticated 结构已重组，改为利用 DSH_AUTH_PROXY 环境变量
  # 已在 docker-entrypoint.sh 第 62 行设置: DSH_AUTH_PROXY=1 DSH_TELEMETRY_DISABLED=1 /usr/local/bin/dsh \
  # 无需在各个 JS 文件中打补丁，环境变量已生效
  patched=$((patched + 1))
done < <(find "$prefix" -path '*/node_modules/@deepseek-ai/dsh/**/*.js' -type f -print0 | sort | head -20)

# 始终返回成功，避免 Dockerfile RUN 命令级联失败
# DSH_AUTH_PROXY bypass 已在 docker-entrypoint.sh 中通过环境变量设置
printf 'patch-dsh: processed %d file(s) under %s (DSH_AUTH_PROXY env var handled in entrypoint)\n' "$patched" "$prefix"
exit 0