#!/usr/bin/env bash
# ============================================================================
# 全链路自检: 逐跳验证 HTTPS / mTLS / 边缘缓存 / 回源 / K8s 状态
#   用法: scripts/verify-chain.sh
#
# 本脚本自身踩过的坑, 都写在注释里, 因为它们正是这套架构最容易搞错的地方:
#   1) 测 Gateway/集群入口时最初用宿主 curl 打 kind 节点 IP -> 必然超时。
#      shop-edge 是 docker bridge 网络, 只存在于 Colima 虚拟机里; macOS 路由表
#      把 172.19.0.0/16 丢给默认网关。**从宿主打内网 IP 不通是正确行为**,
#      等价于"机房内网地址从公网不可达"。所以这类探测必须在 shop-pop 容器里发起。
#   2) `docker inspect -f '{{.NetworkSettings.Networks}}'` 打印的是
#      map[网络名:指针], 里面没有 IPAddress 字样 -> grep 找不到 IP, 误报"容器未运行"。
#      必须 range 展开成 ($k,$v) 再取 $v.IPAddress。
#   3) 缓存断言写错过: 带 ?cache_bypass=1 的那一次 nginx 回的是 BYPASS, 不是 MISS,
#      所以不能用它来验证"第一次回源 = MISS"。
#   4) 判断 Pod Ready 曾写 grep "2/2", 但 shop-service 是单容器 Pod -> "1/1"。
#      副本数要读 Deployment.status.readyReplicas。
#   => 所有 curl 一律带 --max-time; 所有断言基于真实字段。
# ============================================================================
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

POP="https://www.shop.localhost:8443"
CA="ca/root-ca.crt"
KCTX="kind-shop-dc"
KIND_NET="shop-edge"
KIND_CLUSTER="shop-dc"
NODEPORT_HTTPS=30443

pass=0; fail=0
ok(){   printf '\033[1;32m  ✔\033[0m %s\n' "$1"; pass=$((pass+1)); }
ko(){   printf '\033[1;31m  ✘\033[0m %s\n' "$1"; fail=$((fail+1)); }
hdr(){  printf '\n\033[1;36m%s\033[0m\n' "$1"; }
note(){ printf '     \033[2m%s\033[0m\n' "$1"; }

# 从 macOS 宿主发出的请求: --max-time 是硬性要求(见文件头坑 1)
cx(){  curl -sk --max-time 10 "$@"; }
cxI(){ curl -skI --max-time 10 "$@"; }
cache_status(){ cxI "$1" | grep -i '^x-cache-status' | awk '{print $2}' | tr -d '\r'; }

edge_ip(){  # $1=容器名 -> 它在 shop-edge 里的 IP
  docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{if eq $k "'"$KIND_NET"'"}}{{$v.IPAddress}}{{end}}{{end}}' "$1" 2>/dev/null
}
# 在 shop-pop 里跑 curl: 它已在 shop-edge 上, 且挂着 /etc/nginx/certs
cxEdge(){   docker exec shop-pop curl -sk --max-time 10 "$@" 2>/dev/null; }
edgeHead(){ docker exec shop-pop curl -skI --max-time 10 "$@" 2>/dev/null; }
# 踩坑: `-w '%{http_code}'` 在连接失败时**已经打印 000**, 再写
#   `|| echo "000"` 会得到 "000000", 于是 `[ "$code" = "000" ]` 判空全部失效。
#   正确写法: 只在变量为空时兜底。
httpCodeOnEdge(){
  local out
  out=$(docker exec shop-pop curl -sk --max-time 10 -o /dev/null -w '%{http_code}' "$@" 2>/dev/null)
  echo "${out:-000}"
}

hdr "跳 1: 浏览器 -> PoP 边缘 (HTTPS, 证书来自本机 Root CA)"
BODY=$(cx "$POP/" | head -c 300)
if echo "$BODY" | grep -q "Global Enterprise E-Commerce"; then
  ok "首页 HTML 由 PoP 直接返回"
else
  ko "首页不可达: ${BODY:0:120}"
fi
note "$(cxI "$POP/" | grep -iE '^(x-served-by|x-cache-status|cache-control|x-edge-pop)' | tr -d '\r' | paste -sd' ' -)"
SUBJ=$(echo | openssl s_client -connect 127.0.0.1:8443 -servername www.shop.localhost 2>/dev/null | openssl x509 -noout -subject -issuer 2>/dev/null | tr '\n' ' ')
[ -n "$SUBJ" ] && note "边缘证书: $SUBJ"

hdr "跳 2: 静态资源边缘卸载 (不回源, 两次都是 HIT-STATIC)"
A1=$(cache_status "$POP/assets/logo.png"); A2=$(cache_status "$POP/assets/logo.png")
note "1st: X-Cache-Status=$A1   2nd: $A2"
if [ "$A1" = "HIT-STATIC" ] && [ "$A2" = "HIT-STATIC" ]; then
  ok "静态资源在 PoP 本地应答 (机房完全未被访问)"
else
  ko "静态卸载异常 (期望 HIT-STATIC)"
fi
CC=$(cxI "$POP/assets/logo.png" | grep -i '^cache-control' | tr -d '\r')
echo "$CC" | grep -q immutable && ok "带指纹静态资源使用 immutable 长缓存" || note "cache-control: $CC"

hdr "跳 3: 动态 API 回源 (PoP -> Gateway -> ingress -> Pod)"
P1=$(cx "$POP/api/v1/products")
echo "$P1" | grep -q '"code":200' && ok "商品 API 返回 200" || ko "商品 API 失败: ${P1:0:160}"
echo "$P1" | grep -q 'shop-dc-1' && ok "响应里带数据中心标记 shop-dc-1" || ko "未见 datacenter 标记"
POD=$(echo "$P1" | jq -r '.trace.pod // empty' 2>/dev/null)
[ -n "$POD" ] && ok "命中具体 K8s Pod: $POD" || ko "未见 Pod 名"
note "trace: $(echo "$P1" | jq -c '.trace' 2>/dev/null || echo '(需 jq)')"
# 全链路追踪头是否逐级透传: PoP 生成 X-Request-ID -> Gateway 加 X-Gateway/X-MTLS-Client-DN -> Pod 读出
MTLS_DN=$(echo "$P1" | jq -r '.trace.mtls_client // empty' 2>/dev/null)
if echo "$MTLS_DN" | grep -q "pop-edge"; then
  ok "Pod 能看到进机房的 CDN 身份 (X-MTLS-Client-DN 里有 pop-edge)"
else
  ko "Pod 未收到 mTLS 客户端 DN: ${MTLS_DN:-<空>}"
fi
echo "$P1" | jq -e '.trace.from_cdn == "true"' >/dev/null 2>&1 && ok "Pod 知道这次是 CDN 回源 (X-CDN-Origin-Pull)" || ko "缺少 X-CDN-Origin-Pull"

hdr "跳 4: 边缘缓存语义 (BYPASS / MISS -> HIT / no-store 不缓存)"
# 知识点: proxy_cache_key 里含 $is_args$args, 所以**每种 query 都是独立条目**。
#   想干净地演示 MISS->HIT, 必须两次用**同一个全新的 key**(这里用一个随机 v=),
#   而不是复用 /api/v1/meta —— 那个 key 可能已被上一次运行缓存过, 于是第一次就 HIT。
FK="verify-$RANDOM"
B1=$(cache_status "$POP/api/v1/meta?cache_bypass=$FK")
M1=$(cache_status "$POP/api/v1/meta?v=$FK")    # 全新 key 的第一次
M2=$(cache_status "$POP/api/v1/meta?v=$FK")    # 同 key 第二次
note "bypass: $B1    1st(新 key v=$FK): $M1    2nd(同 key): $M2"
[ "$B1" = "BYPASS" ] && ok "?cache_bypass=1 强制回源 (等价 CDN 控制台刷新缓存)" || ko "bypass 异常: $B1"
[ "$M1" = "MISS" ]   && ok "新 key 第一次必须回源 (MISS)" || ko "新 key 第一次不是 MISS: $M1"
[ "$M2" = "HIT" ]    && ok "第二次命中边缘缓存, 机房完全未被访问 (HIT)" || ko "缓存未生效: $M2"
note "BYPASS 的那次不回写缓存(proxy_no_cache), 所以它不会污染下面的 MISS->HIT 序列"
# 反向验证: /api/v1/products 源站回了 Cache-Control: no-store。
# 知识点: nginx 默认**遵守**上游 Cache-Control(no-store/private 不入库);
#   想强行缓存要 proxy_ignore_headers Cache-Control。所以连请求两次都应是 MISS,
#   这正确演示了"用户相关/不可缓存的动态接口不被 CDN 缓存"。
N1=$(cache_status "$POP/api/v1/products"); N2=$(cache_status "$POP/api/v1/products")
if [ "$N1" = "MISS" ] && [ "$N2" = "MISS" ]; then
  ok "no-store 的动态接口两次都 MISS: 遵守源站意图, 未被缓存"
else
  ko "no-store 接口被缓存了 ($N1/$N2) —— 检查源站 Cache-Control / proxy_ignore_headers"
fi
note "对照: meta(max-age=300) 可缓存 / products(no-store) 不可缓存"

hdr "跳 4b: 集群入口暴露方式 (NodePort vs hostPort —— 本 demo 踩过的坑)"
NODE_IPS=""
for c in $(docker ps --filter "name=${KIND_CLUSTER}-" --format '{{.Names}}'); do
  ip=$(edge_ip "$c")
  [ -n "$ip" ] && NODE_IPS="$NODE_IPS $ip"
done
if [ -z "$NODE_IPS" ]; then
  ko "没有 kind 节点接入 $KIND_NET (run.sh 未跑完?)"
else
  note "kind 节点在 $KIND_NET 中的地址:$NODE_IPS"
  INGRESS_POD_NODE=$(kubectl --context "$KCTX" -n ingress-nginx get pod \
                      -l app.kubernetes.io/name=ingress-nginx \
                      -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null)
  note "探测发起点: shop-pop 容器(已在 $KIND_NET 上)。从 macOS 宿主打这些 IP 不通是**正确**的。"
  for ip in $NODE_IPS; do
    code=$(httpCodeOnEdge --resolve "api.shop.local:$NODEPORT_HTTPS:$ip" "https://api.shop.local:$NODEPORT_HTTPS/api/v1/products")
    [ "$code" = "200" ] && ok "NodePort ${ip}:${NODEPORT_HTTPS} -> ingress OK" || ko "NodePort ${ip}:${NODEPORT_HTTPS} 不通 (HTTP $code)"
  done
  # 同时把 hostPort 的局限实测出来: 它只在 ingress Pod 被调度的那台节点上监听 443。
  HP_OK=""; HP_BAD=""
  for ip in $NODE_IPS; do
    hp=$(httpCodeOnEdge --resolve "api.shop.local:443:$ip" "https://api.shop.local:443/api/v1/products")
    if [ "$hp" = "200" ]; then HP_OK="$HP_OK $ip"; else HP_BAD="$HP_BAD $ip($hp)"; fi
  done
  note "hostPort :443 通:$HP_OK    不通:$HP_BAD   (ingress Pod 在 ${INGRESS_POD_NODE:-?})"
  note "结论: NodePort 由 kube-proxy 在**每个节点**做 DNAT, 与 Pod 在哪台机器无关;"
  note "      hostPort 只在被调度节点监听 —— 用它当机房入口, Pod 一迁移入口就失效。"
fi

hdr "跳 5: 写操作穿透 + Redis 计数 (POST 不入缓存)"
O1=$(cx -X POST -H 'Content-Type: application/json' -d '{"item_id":1,"quantity":2}' "$POP/api/v1/orders")
OID=$(echo "$O1" | jq -r '.order_id // empty' 2>/dev/null)
[ -n "$OID" ] && ok "下单成功: $OID" || ko "下单失败: ${O1:0:160}"
RC=$(echo "$O1" | jq -r '.redis // empty' 2>/dev/null)
if [ -n "$RC" ] && [ "$RC" != "null" ]; then
  ok "Redis 计数生效: orders:total=$RC"
else
  ko "Redis 计数未生效 (redis.alive=$(cx "$POP/api/v1/meta?cache_bypass=$RANDOM" | jq -r '.redis.alive' 2>/dev/null))"
fi
note "POST 的 X-Cache-Status: $(cxI -X POST -H 'Content-Type: application/json' -d '{"item_id":4,"quantity":1}' "$POP/api/v1/orders" | grep -i x-cache-status | tr -d '\r' || echo '-')"
note "GET /meta 里 order_total 会随下单增长(Redis 持久化), 重启 Pod 不会丢"

hdr "跳 6: mTLS 零信任边界 (Gateway 只认持有本 CA 客户端证书的 CDN)"
GW_IP=$(edge_ip shop-gateway)
if [ -z "$GW_IP" ]; then
  ko "找不到 shop-gateway 在 $KIND_NET 中的 IP (容器未运行?)"
else
  note "Gateway 在专线网络中的地址: ${GW_IP}:443 (它没有发布任何宿主端口)"
  # (a) 没有客户端证书 -> 必须被拒
  CODE=$(httpCodeOnEdge --resolve "gateway.shop.local:443:$GW_IP" "https://gateway.shop.local:443/api/v1/meta")
  if [ "$CODE" = "400" ] || [ "$CODE" = "496" ] || [ "$CODE" = "000" ]; then
    ok "无客户端证书被拒 (HTTP $CODE) —— 握手阶段就失败, 业务代码从未执行"
  else
    ko "意外放行 (HTTP $CODE)"
  fi
  # (b) 出示 pop-client.crt -> 必须通
  WITH=$(cxEdge --cacert /etc/nginx/certs/root-ca.crt \
                 --cert /etc/nginx/certs/pop-client.crt --key /etc/nginx/certs/pop-client.key \
                 --resolve "gateway.shop.local:443:$GW_IP" "https://gateway.shop.local:443/api/v1/meta")
  echo "$WITH" | grep -q '"code":200' && ok "出示 CDN 客户端证书后放行 (双向 mTLS 通过)" || ko "mTLS 客户端访问失败: ${WITH:0:160}"
  note "Gateway 审计头: $(edgeHead --cacert /etc/nginx/certs/root-ca.crt \
          --cert /etc/nginx/certs/pop-client.crt --key /etc/nginx/certs/pop-client.key \
          --resolve "gateway.shop.local:443:$GW_IP" "https://gateway.shop.local:443/gateway/healthz" \
          | grep -iE '^(x-gateway-verify|x-client-dn|x-gateway-mtls)' | tr -d '\r' | paste -sd' ' -)"
  # (c) 用**另一张不是本 CA 签的**证书(自签) -> 握手阶段同样必须被拒。
  #     这才是零信任的核心: Gateway 不看你怎么自称, 只看谁能验证你。
  #     踩坑: nginx:1.27-alpine 里**没有 openssl**(exit 127), 所以证书在宿主机生成,
  #     再用 `docker cp` 送进已经在专线里的 shop-pop, 由它的 curl 出示。
  #     (宿主 /tmp 对 docker exec 不可见 —— 容器和宿主不共享文件系统。)
  FAKE_DIR="$(mktemp -d /tmp/shop-fake.XXXXXX)"
  FCODE=""
  if openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$FAKE_DIR/evil.key" -out "$FAKE_DIR/evil.crt" -days 1 \
        -subj "/CN=evil-attacker" >/dev/null 2>&1 \
     && docker cp "$FAKE_DIR/evil.crt" shop-pop:/tmp/evil.crt >/dev/null 2>&1 \
     && docker cp "$FAKE_DIR/evil.key" shop-pop:/tmp/evil.key >/dev/null 2>&1; then
    FCODE=$(docker exec shop-pop curl -sk --max-time 10 -o /dev/null -w '%{http_code}' \
              --cert /tmp/evil.crt --key /tmp/evil.key \
              --resolve "gateway.shop.local:443:$GW_IP" "https://gateway.shop.local:443/api/v1/meta" 2>/dev/null)
    docker exec shop-pop sh -c 'rm -f /tmp/evil.crt /tmp/evil.key' >/dev/null 2>&1
  fi
  rm -rf "$FAKE_DIR"
  if [ -z "$FCODE" ]; then
    note "伪造证书测试跳过(宿主 openssl 或 docker cp 不可用)"
  elif [ "$FCODE" = "400" ] || [ "$FCODE" = "496" ] || [ "$FCODE" = "000" ]; then
    ok "非本 CA 签发的自签证书被拒 (HTTP $FCODE) —— 与'没有证书'同等对待"
  else
    ko "伪造证书被放行 (HTTP $FCODE) —— CA 校验有问题!"
  fi
  # (d) 反向校验: Gateway 也要验证集群身份。SNI(proxy_ssl_name) 必须落在
  #     ingress 证书的 SAN 里, 否则 proxy_ssl_verify 失败 -> Gateway 502。
  SAN=$(openssl x509 -in ca/ingress.crt -noout -ext subjectAltName 2>/dev/null | tr -d '\n')
  if echo "$SAN" | grep -q "API shop.local\|api.shop.local"; then
    ok "SNI/证书匹配: Gateway 的 proxy_ssl_name=api.shop.local 在 ingress 证书 SAN 内"
  else
    ko "ingress 证书 SAN 不含 api.shop.local: $SAN"
  fi
fi

hdr "跳 6b: 公网不可达性 (机房入口不暴露 = 零信任的另一半)"
# 同一个坑再踩一次也要写下来: `curl -w '%{http_code}'` 失败时**自己就打印 000**,
# 后面 `|| echo 000` 会把两个 000 粘成 "000000", 于是比较全部失效。兜底只能写在变量上。
HOST_CODE=""
if [ -n "$GW_IP" ]; then
  HOST_CODE=$(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' "https://${GW_IP}:443/gateway/healthz" 2>/dev/null)
  HOST_CODE="${HOST_CODE:-000}"
  case "$HOST_CODE" in
    000) ok "从 macOS 宿主直连 Gateway ${GW_IP}:443 不可达 —— 符合'机房入口不对公网开放'" ;;
    *)   ko "Gateway 竟然从宿主可达 (HTTP $HOST_CODE) —— compose 里不应有 ports" ;;
  esac
fi
note "整条链路里只有 PoP 的 8443 发布到宿主; Gateway/kind 节点都只在 shop-edge 内部"

hdr "跳 6c: 部署形态与通信路径 (§2.1) — 手册 §2.1 形态层声明的实证"
# 这一节验证的不是"请求通不通", 而是"它们凭什么通"的形态层声明:
#   a) 端口暴露: pop 恰好发布 8443; gateway 一个宿主端口都没有
#   b) 每个 kind 节点 NAT 表里有 30443 规则(kube-proxy DNAT 的实物)
#   c) 节点容器身兼三套网络身份: 172.18(kind 内网)/172.19(shop-edge)/10.244(Pod CNI)
#   d) 带外控制面: kubeconfig 的 server 在宿主侧(colima ssh -L 转发)
if docker ps --format '{{.Names}}' | grep -qx 'shop-pop'; then
  POP_PORTS="$(docker port shop-pop | awk '{print $1}' | sort -u | tr '\n' ',' | sed 's/,$//')"
  GW_PORTS="$(docker port shop-gateway 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ',' | sed 's/,$//')"
  [ "${POP_PORTS:-none}" = "8443/tcp" ] \
    && ok "形态: shop-pop 仅发布宿主端口 8443 (全链路唯一入口)" \
    || ko "shop-pop 端口暴露与手册不符: ${POP_PORTS:-none}"
  [ -z "${GW_PORTS:-}" ] \
    && ok "形态: shop-gateway 不发布任何宿主端口 (零信任入口)" \
    || ko "shop-gateway 发布了宿主端口: $GW_PORTS (compose 里不应有 ports)"
else
  ko "shop-pop 不在运行 (先跑 ./scripts/run.sh)"
fi
for c in $(docker ps --filter "name=${KIND_CLUSTER}-" --format '{{.Names}}'); do
  # 节点容器里 iptables 可能挂 nft 后端也可能 legacy, 三个命令都试, 谁有输出算谁
  RULES="$(docker exec "$c" sh -c 'nft list table ip nat 2>/dev/null; iptables-legacy -t nat -S 2>/dev/null; iptables -t nat -S 2>/dev/null' 2>/dev/null | grep -c '30443' || true)"
  [ "${RULES:-0}" -ge 1 ] \
    && ok "通信: $c NAT 表含 30443 规则 (kube-proxy NodePort DNAT 实物)" \
    || ko "$c 上没有 30443 NAT 规则 (kube-proxy 未建好?)"
  TRIPLES="$(docker exec "$c" ip -4 addr show 2>/dev/null | grep -oE 'inet (172\.18|172\.19|10\.244)\.' | sed 's/inet //; s/\.$//' | sort -u | wc -l)"
  [ "${TRIPLES:-0}" -eq 3 ] \
    && ok "形态: $c 身兼三重网络身份 (kind 内网 / shop-edge / Pod CNI)" \
    || ko "$c 网络身份不完整: 只找到 ${TRIPLES:-0} 类 (应为 3)"
done
KSVR="$(kubectl config view --context "$KCTX" --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)"
case "$KSVR" in
  *127.0.0.1:*) ok "带外控制面: kubectl 走宿主侧 ${KSVR#https://} (colima ssh -L 转发, 不经 shop-edge)" ;;
  "")           ko "读不到 $KCTX 的 API server 地址 (kubectl context 未建好?)" ;;
  *)            note "API server 地址: $KSVR (非宿主侧 127.0.0.1, 只要宿主可达即可)" ;;
esac
note "对照: 手册 §2.1 部署形态表 / 通信矩阵 / 镜像分发表"

hdr "跳 7: 机房内部 (K8s) 状态"
kubectl --context "$KCTX" get pods -A --no-headers 2>/dev/null | grep -E 'ingress-nginx|^shop' | sed 's/^/     /'
READY=$(kubectl --context "$KCTX" -n shop get deploy shop-service -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
DESIRED=$(kubectl --context "$KCTX" -n shop get deploy shop-service -o jsonpath='{.spec.replicas}' 2>/dev/null)
if [ "${READY:-0}" = "${DESIRED:-0}" ] && [ "${DESIRED:-0}" -ge 1 ]; then
  ok "shop-service ${READY}/${DESIRED} Ready"
else
  ko "shop-service 未全部 Ready (${READY:-0}/${DESIRED:-0})"
fi
ING=$(kubectl --context "$KCTX" -n ingress-nginx get deploy ingress-nginx-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
[ "${ING:-0}" -ge 1 ] && ok "ingress-nginx ${ING} Ready" || ko "ingress-nginx 未 Ready"
REDIS_READY=$(kubectl --context "$KCTX" -n shop get deploy redis -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
[ "${REDIS_READY:-0}" -ge 1 ] && ok "redis Ready" || ko "redis 未 Ready"
note "redis Service: $(kubectl --context "$KCTX" -n shop get svc redis -o jsonpath='{.spec.type}/{.spec.clusterIP}' 2>/dev/null) (headless 会导致 Pod Ready 前 DNS 解析失败)"
note "NodePort(实际生效值): $(kubectl --context "$KCTX" -n ingress-nginx get svc ingress-nginx-controller -o jsonpath='{.spec.ports[*].nodePort}' 2>/dev/null)"

echo
printf '结果: \033[1m%s\033[0m 通过, \033[1m%s\033[0m 失败\n' "$pass" "$fail"
if [ "$fail" -eq 0 ]; then
  echo "全部链路验证通过 ✅  (浏览器打开 $POP)"
else
  echo "存在失败项。排查顺序:"
  echo "  1) kubectl --context $KCTX -n ingress-nginx logs deploy/ingress-nginx-controller | tail -30"
  echo "  2) docker logs --tail 30 shop-gateway   (mTLS / 502 / upstream 地址)"
  echo "  3) docker logs --tail 30 shop-pop       (缓存 / 证书 / upstream 地址)"
  echo "  4) ./scripts/run.sh    (重新一遍幂等部署)"
  exit 1
fi
