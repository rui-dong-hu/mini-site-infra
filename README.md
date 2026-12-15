# mini-site-infra: 本地模拟"线上全站"流量链路

在一台 Mac 上用 Docker + K8s(kind) 完整复刻真实生产链路:

**浏览器 → 外部 CDN 边缘(PoP) → 机房 Gateway(零信任 mTLS 边界) → K8s Ingress → Service Endpoint(静态资源 + 动态 API + Redis)**

链路上每个 HTTPS 节点都装了本机 Root CA 签发的真实证书, PoP↔Gateway 走双向 mTLS;
静态资源在边缘直接卸载, 动态 API 由 PoP 回源到数据中心。

## 快速开始

```bash
# 0) 准备环境(一次性)
brew install colima docker kind kubectl docker-compose jq
export DOCKER_HOST=unix://$HOME/.colima/default/docker.sock

# 1) 一键部署(幂等, 可反复执行)
./scripts/run.sh

# 2) 打开浏览器
https://www.shop.localhost:8443

# 3) 逐跳自检(期望 31 通过 0 失败) / 回源故障演练(期望 STALE)
./scripts/verify-chain.sh
./scripts/origin-failover.sh demo

# 4) 一键清理现场(拆容器/集群/镜像/网络/缓存卷/生成文件, 保留 Mac 上的软件; 幂等)
./scripts/cleanup.sh
# 清完再 ./scripts/run.sh 即可快速重建; 变体 --purge / --keep-vm / --full 见脚本头部注释
```

## 一键清理

`./scripts/cleanup.sh` 拆掉 `run.sh` 创建的所有"现场"(容器、kind 集群、docker 网络、
镜像、缓存卷、生成的 conf/rendered 与 `data/`), 但**不卸载** brew 装的软件,
默认保留 `ca/` 证书(复用已装系统信任)。幂等可重复, 清完直接 `./scripts/run.sh` 重建。

## 详细文档

完整部署说明书(含每个关键知识点解释 + 踩坑日志): **[docs/deployment-manual.md](docs/deployment-manual.md)**
