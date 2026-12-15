#!/usr/bin/env bash
# ============================================================================
# 一键部署脚本: 从零到完整链路可访问
#   Colima VM (kind 节点) + shop-edge 网络 + PoP/Gateway 容器 + ingress-nginx
#   用法:  scripts/run.sh            (幂等, 可重复执行)
#
# 注意: 本仓库用 colima 时, 如果 shell 里没有自动导出 DOCKER_HOST, 需要先
#   export DOCKER_HOST=unix:///Users/$USER/.colima/default/docker.sock
# ============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

KIND_NET="shop-edge"
KIND_CLUSTER="shop-dc"
KCTX="kind-$KIND_CLUSTER"
NODEPORT_HTTP=30080
NODEPORT_HTTPS=30443

log() { printf '\033[1;34m[shop-infra]\033[0m %s\n' "$*"; }
err() { printf '\033[1;31m[shop-infra]\033[0m %s\n' "$*" >&2; }

# --------------------------------------------------------------------------
# 0. 工具就绪性检查
# --------------------------------------------------------------------------
need() {
  local t="$1"
  if ! command -v "$t" >/dev/null 2>&1; then
    err "缺少工具: $t  (brew install $t)"
    exit 1
  fi
}
need docker; need kind; need kubectl; need docker-compose; need jq

# --------------------------------------------------------------------------
# 1. Colima (docker 运行时) — 2 CPU / 6GB / 60GB, 适配 Intel 16GB 机器
# --------------------------------------------------------------------------
if ! docker info >/dev/null 2>&1; then
  log "启动 colima (虚拟机 + docker 守护)..."
  colima start --cpu 2 --memory 6 --disk 60 2>&1 | tail -5 || colima start
fi
docker version --format 'docker OK: client={{.Client.Version}} server={{.Server.Version}}'

# --------------------------------------------------------------------------
# 2. 共享边缘网络 (PoP/Gateway/kind 节点同在一个 L2, 模拟专线)
# --------------------------------------------------------------------------
# 知识点: 必须在 `docker compose up` **之前**存在。compose 文件里声明了
#   `external: true`, 所以 compose 不会自己创建它 —— 这条顺序是刻意的:
#   run.sh 先建网络 -> 把 kind 节点接进来 -> 才启动 Gateway(它要连节点 IP)。
if ! docker network inspect "$KIND_NET" >/dev/null 2>&1; then
  log "创建 docker 网络 $KIND_NET"
  docker network create "$KIND_NET"
fi

# --------------------------------------------------------------------------
# 3. 证书 (幂等: 已存在则跳过)
# --------------------------------------------------------------------------
if [ ! -f ca/pop-edge.crt ]; then
  log "生成 PKI 证书 (Root CA + 各级 leaf)"
  bash ca/gen-certs.sh >/dev/null
fi

# --------------------------------------------------------------------------
# 4. kind 集群
# --------------------------------------------------------------------------
if ! kubectl cluster-info --context "$KCTX" >/dev/null 2>&1; then
  log "创建 kind 集群 $KIND_CLUSTER (control-plane + worker)"
  kind create cluster --name "$KIND_CLUSTER" --config infra/kind/kind-config.yaml 2>&1 | tail -4
fi

# 把 kind 节点加入边缘网络 (幂等)
for node in $(docker ps --filter "name=${KIND_CLUSTER}" --format '{{.Names}}'); do
  if ! docker inspect "$node" --format '{{.NetworkSettings.Networks}}' | grep -q "$KIND_NET"; then
    log "将 kind 节点 $node 接入 $KIND_NET"
    docker network connect "$KIND_NET" "$node"
  fi
done
KIND_NODE_IP="$(docker inspect "${KIND_CLUSTER}-control-plane" \
  | jq -r ".[0].NetworkSettings.Networks[\"$KIND_NET\"].IPAddress")"
# 知识点: 用 NodePort 时**哪台节点的 IP 都行** —— kube-proxy 在集群每个节点上
#   都开了 30443 并 DNAT 到 ingress Pod。所以这里挑 control-plane 只是为了
#   "IP 稳定"(它不会被重新调度)。详见 gateway.conf.template 里的 hostPort 踩坑。
log "机房入口(集群侧): ${KIND_NODE_IP}:${NODEPORT_HTTPS} (NodePort, 任意节点可达)"

# --------------------------------------------------------------------------
# 5. 构建 shop-service 镜像, 注入 kind 各节点的 containerd
# --------------------------------------------------------------------------
log "构建 shop-service 镜像 (Go + go-redis)"
docker build -t shop-service:local -f src/go/Dockerfile src/go

# 知识点: kind 节点容器内部**没有 dockerd/docker CLI**, 只有 containerd。
#   所以 `docker cp` + `docker exec docker load` 这条路是走不通的(本脚本曾经踩坑)。
#   `kind load docker-image` 才是官方路径: 它把镜像导出为 tar, 拷进每个节点,
#   再用节点内的 ctr 工具导入 containerd 的 k8s.io namespace。
#   配合清单里的 imagePullPolicy: Never, Pod 就能用本地镜像启动, 不需要外网 registry。
log "kind load docker-image -> 各节点 containerd"
kind load docker-image shop-service:local --name "$KIND_CLUSTER" 2>&1 | tail -2

# 知识点(很容易踩, 而且症状是"改了代码却像没改"):
#   清单里用的是固定 tag `shop-service:local` + imagePullPolicy: Never。
#   重建镜像只换了 tag 背后的 image ID, **Deployment 的 spec 字符串没变**,
#   于是 kubectl apply 认为无变化, 老 Pod 继续跑旧二进制 —— 你改了 Go 代码,
#   Pod 里的行为却完全没变, 还不报错。
#   生产环境的解法是"tag 里带内容指纹"(digest / git sha), 让 spec 真的变。
#   本地 demo 用同样思路: 比较 image ID, 变了就显式 rollout restart。
IMAGE_ID="$(docker inspect -f '{{.Id}}' shop-service:local)"
IMAGE_STAMP="data/.shop-service.image-id"
if [ -f "$IMAGE_STAMP" ] && [ "$(cat "$IMAGE_STAMP")" = "$IMAGE_ID" ]; then
  log "shop-service 镜像未变化, 跳过 rollout"
else
  log "shop-service 镜像已更新($IMAGE_ID), 强制 rollout (同 tag 不会自动更新 Pod)"
  NEED_ROLLOUT=1
fi

# --------------------------------------------------------------------------
# 5.5 预加载 ingress-nginx 镜像到 kind 节点 (国内/CN 网络下的关键防坑)
#     —— 必须在 `kubectl apply` **之前**, 让 Pod 起来时镜像已就位
# --------------------------------------------------------------------------
# 踩坑(真实发生): ingress-nginx 的 controller 镜像来自 registry.k8s.io, 是
#   多架构 OCI index (~110MB), 在本机网络下冷拉取实测 14m26s; 而 rollout
#   status 默认 240s 直接超时 -> run.sh 因 set -e 中止, compose 步骤根本没跑
#   -> 集群看着全绿, 但 shop-pop/shop-gateway 容器不存在, verify-chain 全红。
# 解法: 集群起来后、apply 之前, 把镜像灌进各节点 containerd 的 k8s.io ns。
#   两个坑都是实测出来的:
#   (1) 不能 `kind load docker-image`: 它对每个节点跑
#       `ctr import --all-platforms --digests`, 对 registry.k8s.io 这种多架构
#       OCI index 会报 "content digest sha256:... not found"(docker 只存了
#       单平台, 缺其它平台的 manifest blob)。手动 `docker save|ctr import`
#       只导单平台, 且把 index blob(= spec 里 @sha256 指的那个)写进节点,
#       使 digest-pinned 的 Pod spec 按 IfNotPresent 直接命中本地, 不再走网络。
#       实测: 灌入后 controller Pod 重建仅 695ms 起(原本 14m26s)。
#   (2) docker 侧先 `docker pull`(带 digest 的引用), 首部署冷拉同样 ~14min,
#       但只发生一次; 之后命中 docker store, 秒级。默认 cleanup.sh **不删**
#       registry.k8s.io 镜像, 所以下次重建这里也秒级。
log "预加载 ingress-nginx 镜像到 kind 节点 (registry.k8s.io 多架构 index, 冷拉实测 14min)"
# 镜像清单直接从 vendor 清单抓(带 digest 的引用), 不手写: 手抄 digest 会随清单
#   升级漂移, 抄错一次就变成"预加载了一个不存在/不对的镜像", 白做功还看不出问题。
mapfile -t INGRESS_IMAGES < <(
  grep -Eo 'image: [^@ ]+@sha256:[0-9a-f]+' infra/k8s/vendor/ingress-nginx-kind.yaml \
    | sed 's/^image: //' | sort -u
)
if [ "${#INGRESS_IMAGES[@]}" = 0 ]; then
  err "没从 vendor 清单解析出带 digest 的镜像, 预加载跳过(首部署可能很慢)"
fi
NODES="$(docker ps --format '{{.Names}}' | grep -E "^${KIND_CLUSTER}-(control-plane|worker)$" || true)"
[ -n "$NODES" ] || err "找不到 ${KIND_CLUSTER} 节点容器, 无法导入(请确认集群已创建)"
loaded=0
for img in "${INGRESS_IMAGES[@]}"; do
  tagref="${img%@sha256:*}"     # registry.k8s.io/.../controller:v1.15.1
  index="${img##*@sha256:}"     # 594ceea...
  repo="${tagref%:*}"           # registry.k8s.io/.../controller
  log "   ${img##*/}"
  # 1) docker 侧缓存 (首部署 ~14min, 之后命中 docker store 秒级)
  if ! docker pull "$img" >/dev/null 2>&1; then
    err "    docker pull 失败: $img (网络/registry 不可达); 本次跳过, rollout 已放宽到 480s, 若超时请配镜像代理后重跑"
    continue
  fi
  # 2) docker 把 digest 引用存成纯 digest 名, tag 不一定在; 补 tag 便于 docker save
  docker tag "${repo}@sha256:${index}" "$tagref" 2>/dev/null || true
  # 3) 导出单平台 tar, 灌进每个节点 (绕过 kind load 的多架构 import 缺陷)
  tmp="$(mktemp -d)"
  if docker save "$tagref" -o "$tmp/img.tar" 2>/dev/null; then
    for node in $NODES; do
      docker exec -i "$node" ctr -n k8s.io images import - < "$tmp/img.tar" >/dev/null 2>&1 \
        || err "    ctr import 失败: $tagref -> $node"
    done
    loaded=$((loaded+1))
  else
    err "    docker save 失败: $tagref"
  fi
  rm -rf "$tmp"
done
[ "$loaded" -gt 0 ] && log "ingress-nginx 镜像已预加载 ($loaded 个, 节点 containerd k8s.io ns)"

# --------------------------------------------------------------------------
# 6. 应用 K8s 清单 (namespace -> TLS Secret -> 其余全部)
# --------------------------------------------------------------------------
# 顺序说明(两条都是真实踩过的坑):
#  (a) Secret 需要 namespace 先存在。`kubectl create secret -n shop` 在干净集群上
#      会报 "namespaces "shop" not found", 所以先单独 apply namespace。
#  (b) Secret 要在 ingress-nginx 起来之前就位, 否则 ingress 第一次渲染 server 时
#      拿不到我们的 ingress.crt, 会用它自带的自签 fallback 证书 —— 那张证书 SAN
#      不匹配 api.shop.local, Gateway 的 proxy_ssl_verify 就会失败。
log "确保 shop namespace 存在"
kubectl --context "$KCTX" apply -f infra/k8s/00-namespace.yaml >/dev/null

log "创建/更新 ingress TLS Secret (ca/ingress.crt -> shop-ingress-tls)"
kubectl --context "$KCTX" create secret tls shop-ingress-tls \
  --cert=ca/ingress.crt --key=ca/ingress.key -n shop \
  --dry-run=client -o yaml | kubectl --context "$KCTX" apply -f - >/dev/null

log "应用 K8s 清单 (kubectl apply -k infra/k8s)"
kubectl --context "$KCTX" apply -k infra/k8s 2>&1 | tail -16

if [ "${NEED_ROLLOUT:-0}" = "1" ]; then
  log "重启 shop-service Pod 以加载新镜像"
  kubectl --context "$KCTX" -n shop rollout restart deploy/shop-service >/dev/null
fi

log "等待 ingress-nginx 就绪"
kubectl --context "$KCTX" -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout=480s
log "等待 shop-service 就绪"
kubectl --context "$KCTX" -n shop rollout status deploy/shop-service --timeout=180s
# 知识点: stamp 文件记录"当前 Pod 里跑的镜像 ID", 用来判断要不要强制 rollout。
#   mkdir -p 是刻意的: 全新克隆或 cleanup 后 data/ 可能不存在(踩过: 假设它存在直接
#   echo > 会因 "No such file or directory" 在 set -e 下中断, compose/冒烟全没跑)。
mkdir -p data
echo "$IMAGE_ID" > "$IMAGE_STAMP"

# 自愈: 老版本清单把 redis Service 写成 headless(clusterIP: None)。
# Service.spec.clusterIP 是**不可变字段**, 所以从 headless 改成 ClusterIP 时
# `kubectl apply` 会报: `spec.clusterIP: Invalid value: "": field is immutable`。
# 处理办法只有一种: 先 delete 再 apply。这里自动识别并修好, 顺便重启业务 Pod,
# 让它们重新走一遍 DNS(踩坑细节见 10-shop-service.yaml 的注释)。
REDIS_CLUSTERIP="$(kubectl --context "$KCTX" get svc redis -n shop -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)"
if [ "$REDIS_CLUSTERIP" = "None" ]; then
  log "检测到 headless redis Service(历史遗留), 删除重建为 ClusterIP"
  kubectl --context "$KCTX" -n shop delete svc redis --ignore-not-found >/dev/null
  kubectl --context "$KCTX" apply -f infra/k8s/10-shop-service.yaml >/dev/null
  kubectl --context "$KCTX" -n shop rollout restart deploy/shop-service >/dev/null
  kubectl --context "$KCTX" -n shop rollout status deploy/shop-service --timeout=180s
fi

# --------------------------------------------------------------------------
# 7. 渲染并启动 PoP + Gateway 容器
# --------------------------------------------------------------------------
log "渲染 gateway 配置 (集群 origin: ${KIND_NODE_IP}:${NODEPORT_HTTPS})"
sed "s/__KIND_ORIGIN__/${KIND_NODE_IP}/g" \
  infra/compose/gateway/nginx/gateway.conf.template \
  > infra/compose/gateway/nginx/gateway.conf.rendered

# 为什么 --force-recreate 而不是"已存在就跳过": gateway 用的配置文件里写死了
# kind 节点 IP。集群重建后 IP 会变, 旧容器还指着老 IP, 现象就是
# "集群全绿但 Gateway 502"。重建最省事, 也保证配置与当前拓扑一致。
log "启动/重建 PoP + Gateway (docker compose)"
cd infra/compose
docker compose up -d --force-recreate 2>&1 | tail -6
cd "$ROOT"

# --------------------------------------------------------------------------
# 8. 冒烟自检 (部署脚本自己确认链路通, 不让人再去猜)
# --------------------------------------------------------------------------
log "冒烟自检"
sleep 4
smoke() {  # 每个 curl 都带 --max-time, 否则一处不通会让整个脚本卡死(曾经卡了 120s)
  curl -sk --max-time 10 -o /dev/null -w '%{http_code}' "$@"
}
H1=$(smoke https://www.shop.localhost:8443/)
H2=$(smoke https://www.shop.localhost:8443/api/v1/products)
log "  PoP 首页      : HTTP $H1"
log "  动态 API 回源 : HTTP $H2"
if [ "$H1" != "200" ] || [ "$H2" != "200" ]; then
  err "链路未通。排查顺序: kubectl -n ingress-nginx logs deploy/ingress-nginx-controller; docker logs shop-gateway; docker logs shop-pop"
  exit 1
fi

# --------------------------------------------------------------------------
# 9. 汇总
# --------------------------------------------------------------------------
echo
log "================ 部署完成 ================"
cat <<EOF
 浏览器入口   : https://www.shop.localhost:8443
                (证书由本机 Root CA 签发; 首次建议在钥匙串信任 ca/root-ca.crt,
                 或先用 curl -k / 浏览器"继续访问")

 完整链路:
   浏览器 --HTTPS(www.shop.localhost:8443)--> PoP 容器 [唯一发布宿主端口]
          --mTLS(gateway.shop.local:443, 出示 pop-client.crt)--> Gateway 容器 [不发布端口]
          --HTTPS(api.shop.local:${NODEPORT_HTTPS}, 校验 ingress.crt)--> kind 节点 IP
          --> ingress-nginx --> shop-service (2 Pod) + redis

 验证:
   curl -k https://www.shop.localhost:8443/                  # 首页(边缘静态)
   curl -kI  https://www.shop.localhost:8443/assets/logo.png # X-Cache-Status: HIT-STATIC
   curl -k   https://www.shop.localhost:8443/api/v1/products # 动态回源 + Pod 名/trace 头
   curl -kI  https://www.shop.localhost:8443/api/v1/meta     # 连跑两次看 MISS -> HIT
   ./scripts/verify-chain.sh                                  # 逐跳自检 + mTLS 演练
   ./scripts/origin-failover.sh down / up                     # 回源故障演练(STALE 兜底)
   ./scripts/trust-ca.sh                                      # (可选) 让系统信任本 CA
===================================================
EOF
