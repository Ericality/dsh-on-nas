#!/bin/sh
# 默认方案: dsh web (127.0.0.1:3081) + auth-proxy.js 双端口 (0.0.0.0)
#   :3080 HTTP  给 Cloudflare Tunnel 回源 / SSH 隧道 / localhost (免证书)
#   :8443 HTTPS 给局域网直连 (设置 HTTPS_ACCESS_HOST 后启用, 自签名证书,
#               浏览器首次访问点一次"继续前往"; HTTPS 是安全上下文, UI 才能用)
set -eu

# ---- launch token 桥 (2026-11-25, 生产迁移 d.4) ----
# dsh web 启动时打印一行 `dsh web: http://…/?token=<进程 launch token>`; 本脚本
# 把输出同时落 LAUNCH_LOG 与容器 stdout, 解析该 token 写入 TOKEN_FILE (0600),
# 供 auth-proxy.js 在容器内自动换取 dsh 浏览器会话 cookie (用户只需输登录页密码)。
# 旧形态是本地插件 dsh-remote-settings 经宿主 API 写同一路径; 迁移后该插件删除,
# 桥改由部署件承担 → 不依赖任何插件即可登录。
# 约定: 每次启动先清旧 token 再重写 (token 随进程重新生成, 旧值必失效);
#       解析失败只告警, 不阻塞启动 (auth-proxy 读不到 token 时按旧行为 401 透传)。
TOKEN_FILE="${DSH_LAUNCH_TOKEN_FILE:-/data/dsh/.dsh-launch-token}"
LAUNCH_LOG="${DSH_WEB_LAUNCH_LOG:-/data/dsh/log/dsh-web-launch.log}"
# 等待 dsh 打印 token 的上限 = TRIES × 0.5s, 仅用于避免登录页首个请求撞上"token 未就绪"
TOKEN_WAIT_TRIES="${DSH_LAUNCH_TOKEN_WAIT_TRIES:-40}"

# ---- 可选: 首次启动释放本地自定义插件 (DSH_DEPLOY_PLUGINS=1 才启用) ----
# 默认不释放; 配置为 1 时只在第一次启动时"只补不覆盖"地播种进 /data/dsh,
# 之后重启由 .seeded 标记跳过, 不会动已有数据。
# 涉及密钥的插件 (notify 群晖 webhook 等) 需在播种后到配置文件里填写才生效,
# 详见 /workspace/docs/插件部署手册.md 与 seed/cordis.patch.yml 注释。
if [ "${DSH_DEPLOY_PLUGINS:-0}" = "1" ] && [ -d /opt/dsh-seed ] && [ ! -f /data/dsh/.seeded ]; then
  echo ">> DSH_DEPLOY_PLUGINS=1: 首次释放本地插件与配置 ..."
  # 注意顺序: 必须先落地插件包和 patch, 再初始化 profile —— 初始化只会生成
  # 空 patch, 而 cp -n 不会覆盖已存在文件, 顺序反了 seed 的 patch 会被跳过。
  mkdir -p /data/dsh/profiles/web/node_modules/@deepseek-ai
  cp -rn /opt/dsh-seed/plugins/@deepseek-ai/* /data/dsh/profiles/web/node_modules/@deepseek-ai/ 2>/dev/null || true
  cp -rn /opt/dsh-seed/cordis.patch.yml /data/dsh/profiles/web/ 2>/dev/null || true
  cp -rn /opt/dsh-seed/settings.yaml    /data/dsh/ 2>/dev/null || true
  cp -rn /opt/dsh-seed/.agent-presets   /data/dsh/ 2>/dev/null || true
  cp -rn /opt/dsh-seed/AGENTS.md        /data/dsh/ 2>/dev/null || true
  cp -rn /opt/dsh-seed/ENV.md.template  /workspace/ENV.md 2>/dev/null || true
  cp -rn /opt/dsh-seed/assets           /workspace/ 2>/dev/null || true
  cp -rn /opt/dsh-seed/rescue           /data/dsh/ 2>/dev/null || true
  # 初始化 web profile (生成 cordis.yml/package.json 等; 已存在的 patch 不会被覆盖)
  dsh --profile web --dump-config >/dev/null 2>&1 || true
  touch /data/dsh/.seeded
  echo ">> 播种完成 (标记 /data/dsh/.seeded, 后续重启不再释放)"
fi

# 清旧 token + 重建启动日志: 旧 token 属于上一个进程, 留着会被 auth-proxy 当有效值反复交换失败。
rm -f "$TOKEN_FILE"
mkdir -p "$(dirname "$TOKEN_FILE")" "$(dirname "$LAUNCH_LOG")"
(umask 077; : > "$LAUNCH_LOG")   # 日志里有 token URL, 0600, 每次启动重写

# dsh web 只监听回环 (官方禁止 0.0.0.0), 端口 3081 避免与对外端口冲突。
# --no-open: 容器内无浏览器, 禁止 dsh web 每次启动尝试打开默认浏览器 (异常源之一)。
# 输出落 LAUNCH_LOG 供解析 token; tail -F 把它同步到容器 stdout, 保留 docker logs 可见性。
dsh web --port 3081 --no-open > "$LAUNCH_LOG" 2>&1 &
dsh_pid=$!
tail -n +1 -F "$LAUNCH_LOG" 2>/dev/null &
log_tail_pid=$!

# 解析 launch token (dsh 打印的 URL 形如 http://127.0.0.1:3081/?token=<base64url>)
i=0
token=""
while [ "$i" -lt "$TOKEN_WAIT_TRIES" ]; do
  token=$(grep -oE 'token=[A-Za-z0-9_-]{16,256}' "$LAUNCH_LOG" 2>/dev/null | head -1 | cut -d= -f2-)
  [ -n "$token" ] && break
  kill -0 "$dsh_pid" 2>/dev/null || break   # dsh 已退出, 不再等
  i=$((i + 1))
  sleep 0.5
done
if [ -n "$token" ]; then
  if printf '%s' "$token" | grep -Eq '^[A-Za-z0-9_-]{16,256}$'; then
    (umask 077; printf '%s\n' "$token" > "$TOKEN_FILE")
    chmod 0600 "$TOKEN_FILE"
    echo ">> launch token 已写入 $TOKEN_FILE (0600), auth-proxy 将自动换取 dsh 浏览器会话 cookie"
  else
    echo ">> [WARN] 解析到的 launch token 不合法, 未写入 $TOKEN_FILE; 不阻塞启动" >&2
  fi
else
  echo ">> [WARN] 未从 $LAUNCH_LOG 解析到 launch token (等待 ${TOKEN_WAIT_TRIES}×0.5s);" \
       "不阻塞启动, auth-proxy 将暂时读不到 token (兜底: 用 dsh web 打印的带 ?token= 的 URL 手动登录一次)" >&2
fi
unset token i

# ---- ssh 别名全局生效: ssh 客户端按 passwd 家目录 (/root/.ssh/config) 读配置,
# 不读 $HOME 指定的 /data/dsh/.ssh/config → 软链让 `ssh ubuntu-vm` 等别名可用。
# (2026-08-29 排查"密码错误"根因时发现; 软链在容器层, 重建镜像后由本行重建)
mkdir -p /root/.ssh
ln -sfn /data/dsh/.ssh/config /root/.ssh/config

# 可选: 生成自签名证书, 启用 8443 HTTPS 端口
if [ -n "${HTTPS_ACCESS_HOST:-}" ]; then
  mkdir -p /etc/dsh-tls
  case "$HTTPS_ACCESS_HOST" in
    *[!0-9.]*) SAN="DNS:${HTTPS_ACCESS_HOST}" ;;  # 域名
    *)          SAN="IP:${HTTPS_ACCESS_HOST}" ;;  # 纯 IP
  esac
  openssl req -x509 -newkey rsa:2048 -nodes -days 825 \
    -keyout /etc/dsh-tls/key.pem -out /etc/dsh-tls/cert.pem \
    -subj "/CN=${HTTPS_ACCESS_HOST}" \
    -addext "subjectAltName=${SAN}" >/dev/null 2>&1
  export DSH_TLS=1 DSH_TLS_CERT=/etc/dsh-tls/cert.pem DSH_TLS_KEY=/etc/dsh-tls/key.pem
  echo ">> HTTPS 已启用: https://${HTTPS_ACCESS_HOST}:8443 (局域网直连用, 自签名证书)"
else
  echo ">> 未设置 HTTPS_ACCESS_HOST -> 无 HTTPS 端口; 局域网直连请改用 Cloudflare 隧道或 SSH 隧道"
fi

# auth-proxy: 登录页 + 会话 Cookie + 转发 (改写 Host/Origin 通过信任围栏)
node /usr/local/lib/dsh-auth-proxy.js &
proxy_pid=$!

terminate() {
  kill "$dsh_pid" "$proxy_pid" "$log_tail_pid" 2>/dev/null || true
}

trap terminate INT TERM EXIT

while kill -0 "$dsh_pid" 2>/dev/null && kill -0 "$proxy_pid" 2>/dev/null; do
  sleep 2
done

if ! kill -0 "$dsh_pid" 2>/dev/null; then
  wait "$dsh_pid"
else
  wait "$proxy_pid"
fi
