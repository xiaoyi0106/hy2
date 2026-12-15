#!/bin/bash
# Hysteria2 一键配置:生成密码、写配置、启动服务、输出客户端节点
set -e
[ "$(id -u)" = 0 ] || { echo "请用 root 运行"; exit 1; }

command -v hysteria >/dev/null || bash <(curl -fsSL https://get.hy2.sh/)
read -rp "域名(已解析到本机,留空用自签证书): " DOMAIN
read -rp "端口 [443]: " PORT; PORT=${PORT:-443}
read -rp "端口跳跃范围(如 20000-30000,留空不开): " HOP
PASS=$(openssl rand -base64 18 | tr -d '/+=' | head -c 20)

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
    -subj "/CN=bing.com" -days 3650 2>/dev/null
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
  DOMAIN=$(curl -s4 ifconfig.me); SNI=bing.com; INSECURE=1
fi

# 防火墙(有 ufw/firewalld 才开,没有跳过;云厂商安全组需手动放行 $PORT/UDP)
command -v ufw >/dev/null && ufw allow $PORT/udp >/dev/null 2>&1 || true
command -v firewall-cmd >/dev/null && { firewall-cmd --permanent --add-port=$PORT/udp >/dev/null 2>&1; firewall-cmd --reload >/dev/null 2>&1; } || true

if [ -n "$HOP" ]; then
  START=${HOP%-*}; END=${HOP#*-}
  iptables -t nat -C PREROUTING -p udp --dport $START:$END -j REDIRECT --to-ports $PORT 2>/dev/null ||   iptables -t nat -A PREROUTING -p udp --dport $START:$END -j REDIRECT --to-ports $PORT
  command -v ufw >/dev/null && ufw allow $START:$END/udp >/dev/null 2>&1 || true
  command -v firewall-cmd >/dev/null && { firewall-cmd --permanent --add-port=$START-$END/udp >/dev/null 2>&1; firewall-cmd --reload >/dev/null 2>&1; } || true
  echo "端口跳跃已开: $HOP -> $PORT (云厂商安全组记得放行 $HOP/UDP)"
fi
chown -R hysteria:hysteria /etc/hysteria 2>/dev/null || chmod -R a+rX /etc/hysteria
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
