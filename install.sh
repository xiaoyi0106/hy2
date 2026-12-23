#!/bin/bash
# Hysteria2 一键配置:生成密码、写配置、启动服务、输出客户端节点
set -e
[ "$(id -u)" = 0 ] || { echo "请用 root 运行"; exit 1; }
export PATH="$PATH:/usr/sbin:/sbin"

# 端口跳跃靠 iptables;最小版系统常没装。按包管理器自动装,装不上就明说原因,
# 不要静默失败后在后面报一句 command not found。
ensure_iptables() {
  command -v iptables >/dev/null 2>&1 && return 0
  echo "未检测到 iptables,正在安装..."
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update && apt-get install -y iptables
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y iptables
  elif command -v yum >/dev/null 2>&1; then
    yum install -y iptables
  elif command -v apk >/dev/null 2>&1; then
    apk add iptables
  else
    echo "❌ 没找到 apt-get/dnf/yum/apk,不知道怎么装 iptables。系统信息:"
    cat /etc/os-release 2>/dev/null || true
    exit 1
  fi
  hash -r
  command -v iptables >/dev/null 2>&1 || { echo "❌ iptables 安装后仍找不到,请把上面的安装输出截图发来"; exit 1; }
  echo "iptables 已就绪: $(command -v iptables)"
}

command -v hysteria >/dev/null || bash <(curl -fsSL https://get.hy2.sh/)
read -rp "域名(已解析到本机,留空用自签证书): " DOMAIN
read -rp "端口 [443]: " PORT; PORT=${PORT:-443}
read -rp "端口跳跃范围(如 20000-30000,留空不开): " HOP
case "$PORT" in *[!0-9]*|'') echo "端口只能填单个数字(如 443),跳跃范围填下一项"; exit 1;; esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || { echo "端口要在 1-65535 之间"; exit 1; }
if [ -n "$HOP" ]; then
  case "$HOP" in [0-9]*-[0-9]*) ;; *) echo "跳跃范围格式不对,应如 20000-30000"; exit 1;; esac
  HOP_START=${HOP%-*}; HOP_END=${HOP#*-}
  case "$HOP_START$HOP_END" in *[!0-9]*) echo "跳跃范围格式不对,应如 20000-30000"; exit 1;; esac
  [ "$HOP_START" -ge 1 ] && [ "$HOP_END" -le 65535 ] && [ "$HOP_START" -lt "$HOP_END" ] || { echo "跳跃范围要在 1-65535 之间且前小后大,如 20000-30000"; exit 1; }
  ensure_iptables
fi
# 重跑脚本时沿用旧密码,避免已配好的客户端节点失效
PASS=""
if [ -f /etc/hysteria/config.yaml ]; then
  PASS=$(sed -n 's/^[[:space:]]*password:[[:space:]]*//p' /etc/hysteria/config.yaml | head -n1)
fi
[ -n "$PASS" ] || PASS=$(openssl rand -base64 18 | tr -d '/+=' | head -c 20)

mkdir -p /etc/hysteria
if [ -n "$DOMAIN" ]; then
  read -rp "邮箱(ACME 用): " EMAIL
  cat > /etc/hysteria/config.yaml <<EOF
listen: :$PORT
acme:
  domains:
    - $DOMAIN
  email: $EMAIL
auth:
  type: password
  password: $PASS
masquerade:
  type: proxy
  proxy:
    url: https://www.bing.com
    rewriteHost: true
EOF
  SNI=$DOMAIN; INSECURE=0
else
  openssl req -x509 -nodes -newkey ec:<(openssl ecparam -name prime256v1) \
    -keyout /etc/hysteria/server.key -out /etc/hysteria/server.crt \
    -subj "/CN=www.bing.com" -days 3650 2>/dev/null
  cat > /etc/hysteria/config.yaml <<EOF
listen: :$PORT
tls:
  cert: /etc/hysteria/server.crt
  key: /etc/hysteria/server.key
auth:
  type: password
  password: $PASS
masquerade:
  type: proxy
  proxy:
    url: https://www.bing.com
    rewriteHost: true
EOF
  DOMAIN=$(curl -s4 ifconfig.me); SNI=www.bing.com; INSECURE=1
fi

# 防火墙(有 ufw/firewalld 才开,没有跳过;云厂商安全组需手动放行 $PORT/UDP)
command -v ufw >/dev/null && ufw allow $PORT/udp >/dev/null 2>&1 || true
command -v firewall-cmd >/dev/null && { firewall-cmd --permanent --add-port=$PORT/udp >/dev/null 2>&1; firewall-cmd --reload >/dev/null 2>&1; } || true

# 重跑时先清掉旧的端口跳跃:旧 iptables 规则 + 开机恢复服务,
# 否则改端口/关跳跃后旧重定向还在,重启还会恢复。
if [ -f /etc/systemd/system/hy2-port-hop.service ]; then
  OLD_RANGE=$(sed -n 's/.*--dport \([0-9]*:[0-9]*\).*/\1/p' /etc/systemd/system/hy2-port-hop.service | head -n1)
  OLD_PORT=$(sed -n 's/.*--to-ports \([0-9]*\).*/\1/p' /etc/systemd/system/hy2-port-hop.service | head -n1)
  if [ -n "$OLD_RANGE" ] && [ -n "$OLD_PORT" ]; then
    ensure_iptables
    while iptables -t nat -C PREROUTING -p udp --dport "$OLD_RANGE" -j REDIRECT --to-ports "$OLD_PORT" 2>/dev/null; do
      iptables -t nat -D PREROUTING -p udp --dport "$OLD_RANGE" -j REDIRECT --to-ports "$OLD_PORT"
    done
  fi
  systemctl disable hy2-port-hop >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/hy2-port-hop.service
  systemctl daemon-reload
fi

if [ -n "$HOP" ]; then
  ensure_iptables
  START=${HOP%-*}; END=${HOP#*-}
  iptables -t nat -C PREROUTING -p udp --dport $START:$END -j REDIRECT --to-ports $PORT 2>/dev/null ||   iptables -t nat -A PREROUTING -p udp --dport $START:$END -j REDIRECT --to-ports $PORT
  command -v ufw >/dev/null && ufw allow $START:$END/udp >/dev/null 2>&1 || true
  command -v firewall-cmd >/dev/null && { firewall-cmd --permanent --add-port=$START-$END/udp >/dev/null 2>&1; firewall-cmd --reload >/dev/null 2>&1; } || true
  # iptables 规则重启会丢,用 systemd 服务在开机时自动补回
  IPT=$(command -v iptables)
  cat > /etc/systemd/system/hy2-port-hop.service <<EOF
[Unit]
Description=Hysteria2 port hopping iptables redirect
After=network.target
Before=hysteria-server.service
[Service]
Type=oneshot
ExecStart=/bin/sh -c "$IPT -t nat -C PREROUTING -p udp --dport $START:$END -j REDIRECT --to-ports $PORT 2>/dev/null || $IPT -t nat -A PREROUTING -p udp --dport $START:$END -j REDIRECT --to-ports $PORT"
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable hy2-port-hop >/dev/null 2>&1 || true
  echo "端口跳跃已开: $HOP -> $PORT (已做开机自恢复;云厂商安全组记得放行 $HOP/UDP)"
fi
# config.yaml 含密码、server.key 是私钥,不能给所有人读
if id hysteria >/dev/null 2>&1; then
  chown -R hysteria:hysteria /etc/hysteria
  chmod 750 /etc/hysteria
  chmod 640 /etc/hysteria/config.yaml
  [ -f /etc/hysteria/server.key ] && chmod 640 /etc/hysteria/server.key
  [ -f /etc/hysteria/server.crt ] && chmod 644 /etc/hysteria/server.crt
else
  chmod 700 /etc/hysteria
  chmod 600 /etc/hysteria/config.yaml
  [ -f /etc/hysteria/server.key ] && chmod 600 /etc/hysteria/server.key
fi
systemctl restart hysteria-server
systemctl enable hysteria-server >/dev/null 2>&1 || true
sleep 2
systemctl is-active hysteria-server >/dev/null && echo "✅ 服务已启动" || { echo "❌ 启动失败,看日志:"; journalctl -u hysteria-server -n 20 --no-pager; exit 1; }

echo
echo "===== 客户端节点 ====="
echo "地址: $DOMAIN  端口: $PORT  密码: $PASS  SNI: $SNI  跳过验证: $INSECURE"
[ -n "$HOP" ] && echo "分享链接: hysteria2://$PASS@$DOMAIN:$PORT/?sni=$SNI&insecure=$INSECURE&mport=$HOP#hy2" || echo "分享链接: hysteria2://$PASS@$DOMAIN:$PORT/?sni=$SNI&insecure=$INSECURE#hy2"
echo "Loon 节点行:"
echo "hy2 = hysteria2, $DOMAIN, $PORT, password=$PASS, sni=$SNI, skip-cert-verify=$([ $INSECURE = 1 ] && echo true || echo false), udp=true$([ -n "$HOP" ] && echo ", ports=$HOP")"
echo "Surge 节点行:"
echo "hy2 = hysteria2, $DOMAIN, $PORT, password=$PASS, sni=$SNI, skip-cert-verify=$([ $INSECURE = 1 ] && echo true || echo false)$([ -n "$HOP" ] && echo ", port-hopping=$HOP")"
