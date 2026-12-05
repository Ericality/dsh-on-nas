# ============================================================
# 自建 DeepSeek Harness 镜像 — 无 Caddy / 无强制 HTTPS / 可追新版本
#
# 与原 ghcr.io/kanzuori197/deepseek-harness-nas 的区别:
#   - 去掉 Caddy + 自签名 HTTPS + basic auth 弹窗
#   - 改为纯 Node 认证代理 (auth-proxy.js): 前端登录页面 + 会话 Cookie
#   - 对外访问 http://NAS_IP:3080, 不再有证书警告
#   - dsh 版本用 ARG 控制, 配合 GitHub Actions / build.sh 可一键追最新版本
#
# 为什么还要一层反代? 官方 dsh web 出于安全考虑禁止绑定 0.0.0.0
# ("would expose remote code execution to the network"), host 只接受
# 127.0.0.1, 所以必须由本地代理对外提供服务。auth-proxy.js 零依赖,
# 只做登录 + 转发, 无 TLS。
#
# 端口分配 (避免监听冲突):
#   - dsh web        127.0.0.1:3081  (仅回环)
#   - auth-proxy     0.0.0.0:3080    (对外, 登录页 + 转发)
#
# 用法: docker build -t dsh-nas:<dsh版本>-node24 .
#   生产必须与现役 dsh 版本一致: --build-arg DSH_VERSION=0.2.2-rc.1
#   (ARG 默认值 0.2.2-rc.5 只用于追新构建; 不传会把 dsh 本体一并升级)
# ============================================================

# 基础镜像: node:24 LTS (Krypton)。dsh 0.2.2 起 engines.node >= 24.9.0, node:22 不再受支持。
# digest 固定 = node 24.22.3 (2026-11-12 发布); 复核周期: 每月一次, 下次 2026-12-19。
FROM node:24-bookworm@sha256:9d266751ca3d7fdbe651c878ffd5ad0a42fed49a18c283509267c97f025b7496

ARG DSH_VERSION=0.2.2-rc.5
ARG NPM_REGISTRY=https://registry.npmjs.org

ENV HOME=/data/dsh \
    DSH_HOME=/data/dsh \
    DSH_TELEMETRY_DISABLED=1

# 构建依赖 (dsh 部分插件需要原生编译) + openssl (启动时生成自签名证书)
RUN echo '#!/bin/sh\nexit 0' > /usr/sbin/policy-rc.d \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
       ca-certificates \
       git \
       python3 \
       make \
       g++ \
       openssl \
    && rm -f /usr/sbin/policy-rc.d \
    && rm -rf /var/lib/apt/lists/*

# 从 npm 官方源安装 dsh (DSH_VERSION 决定版本, 不会锁死旧 rc)
RUN npm install --global --no-audit --no-fund --registry="${NPM_REGISTRY}" "@deepseek-ai/dsh@${DSH_VERSION}" \
    && dsh --help >/dev/null

# 预装 pnpm: 官方 bundle 形态的 profile 由 pnpm 管理, 旧镜像只有 npm 无 pnpm/corepack
# (生产迁移计划 d.1 二选一之"重建镜像时装"). 版本跟随基线环境 npm i -g pnpm@10 口径;
# 迁移窗口内临时装会引入网络与权限不确定性, 故固化进镜像。
ARG PNPM_VERSION=10
RUN npm install --global --no-audit --no-fund --registry="${NPM_REGISTRY}" "pnpm@${PNPM_VERSION}" \
    && pnpm --version

COPY entrypoint.sh /usr/local/bin/dsh-entrypoint
COPY auth-proxy.js /usr/local/lib/dsh-auth-proxy.js
COPY seed/ /opt/dsh-seed/
RUN sed -i 's/\r$//' /usr/local/bin/dsh-entrypoint \
    && chmod 0755 /usr/local/bin/dsh-entrypoint \
    && mkdir -p /data/dsh /workspace

WORKDIR /workspace
EXPOSE 3080
ENTRYPOINT ["/usr/local/bin/dsh-entrypoint"]
