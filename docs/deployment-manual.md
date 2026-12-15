# 本地模拟"线上全站"部署说明书

> 目标: 在一台 Mac 上, 用 Docker + Kubernetes(kind) 完整复刻一条真实生产网站的流量链路:
>
> **浏览器 → 外部 CDN 边缘(PoP) → 机房 Gateway(零信任 mTLS 边界) → K8s 集群 Ingress → 具体 Service Endpoint(静态资源 + 动态 API + Redis)**
>
> 链路上每个涉及 HTTPS 的节点都安装了真实(本机 Root CA 签发的)证书, PoP 与机房 Gateway 之间走**双向 mTLS**。
> 静态资源在边缘直接卸载(不回源), 动态 API 由 PoP 回源到数据中心, 用于验证"CDN 访问"与"PoP 回源"两种场景。
>
> 本文档是该环境的**完整部署说明书**, 每一章既告诉你"怎么部署", 也解释"为什么这么设计"(关键知识点),
> 并附上本 demo 实际踩过的坑(症状 → 原因 → 修复), 都已在代码/脚本注释中同步记录。

---

## 目录

1. [最终效果](#1-最终效果)
2. [架构总览](#2-架构总览)
3. [前置条件与环境准备](#3-前置条件与环境准备)
4. [一键部署](#4-一键部署)
5. [三层 PKI: 证书体系](#5-三层-pki-证书体系)
6. [mTLS 零信任边界: PoP ↔ Gateway](#6-mtls-零信任边界-pop--gateway)
7. [边缘缓存语义: HIT / MISS / STALE / BYPASS / HIT-STATIC](#7-边缘缓存语义)
8. [静态卸载 vs 动态回源](#8-静态卸载-vs-动态回源)
9. [机房入口暴露方式: NodePort vs hostPort](#9-机房入口暴露方式-nodeport-vs-hostport)
10. [K8s 侧设计要点](#10-k8s-侧设计要点)
11. [故障演练: 回源宕机 + STALE 兜底](#11-故障演练-回源宕机--stale-兜底)
12. [验证脚本说明](#12-验证脚本说明)
13. [踩坑日志(症状 → 原因 → 修复)](#13-踩坑日志)
14. [目录结构与常用操作](#14-目录结构与常用操作)

---

## 1. 最终效果

部署完成后, 在浏览器打开(或 `curl -k`):

```
https://www.shop.localhost:8443
```

会看到一个交互式演示站点, 可以现场观察:

| 功能 | 观察点 |
|---|---|
| **静态资源卡片** | 加载 `/assets/logo.png`, 响应头 `X-Cache-Status: HIT-STATIC` —— 请求没有进入机房 |
| **动态 API 卡片** | 调 `/api/v1/products`, 返回里带 `trace.pod`(哪个 K8s Pod 应答)、`trace.mtls_client`(PoP 的客户端证书 DN)、`trace.from_cdn`/`from_gw` 等全链路戳 |
| **模拟下单** | `POST /api/v1/orders`, 计数写入集群内 Redis, 响应 201 |
| **实时日志卡片** | 每次请求的缓存状态、耗时、trace 头 |

配套脚本:

```bash
./scripts/verify-chain.sh         # 逐跳自检: 31 项断言, 覆盖 HTTPS/缓存/mTLS/NodePort/部署形态/K8s 状态
./scripts/origin-failover.sh demo # 回源故障演练: MISS -> HIT -> STALE -> 恢复, 完整降级闭环
./scripts/trust-ca.sh            # (可选, 需 sudo) 让 macOS 信任本机 Root CA, 浏览器不再告警
                                  #   demo 不依赖它: 系统信任 0 条时 verify-chain 仍 31 全绿
                                  #   支持 --check / --remove; 详见 §5 与 §13-22
./scripts/cleanup.sh             # 一键清理现场: 拆容器/网络/集群/镜像/缓存卷/生成文件, 保留 Mac 上的软件
                                  #   幂等可重复; 清完直接 ./scripts/run.sh 重建。支持 --purge(连 ca/ 也清) /
                                  #   --keep-vm / --full; 详见 §14 与 §13-23
```

---

## 2. 架构总览

```
  macOS 宿主 (浏览器 / curl)
      │
      │ HTTPS, 唯一对宿主发布的端口
      ▼
 ┌───────────────────────────────────────────────────────────────────────┐
 │ shop-edge docker 网络 (模拟 "CDN 与机房之间的专线/对等 L2")          │
 │                                                                       │
 │  ┌───────────────┐        ┌──────────────────┐   ┌─── kind 节点 ───┐ │
 │  │ shop-pop      │ mTLS   │ shop-gateway     │   │ (control-plane, │ │
 │  │ (CDN 边缘)    │───────▶│ (机房零信任入口) │   │   worker 容器)  │ │
 │  │               │  双向  │                  │   └───────┬────────┘ │
 │  │ · 宿主 8443   │  验证  │ · 无宿主端口     │           │ NodePort  │
 │  │ · 静态卸载    │        │ · listen 443 ssl │           ▼ 30443/30080│
 │  │ · 边缘缓存    │        │ · 校验 ingress   │   ┌────────────────┐  │
 │  │ · 回源源站    │        └──────────────────┘   │ ingress-nginx  │  │
 │  └───────────────┘                               │ (校验 TLS 证书) │  │
 │                                                  └───────┬────────┘  │
 │                                                          ▼           │
 │                                          ┌──────────────────────────┐ │
 │                                          │ ns/shop: shop-service ×2 │ │
 │                                          │ (Go) + redis(ClusterIP)  │ │
 │                                          └──────────────────────────┘ │
 └───────────────────────────────────────────────────────────────────────┘
```

逐跳职责:

1. **浏览器 → PoP (第 1 跳)**: 宿主 8443 终结公网 HTTPS, 证书 `ca/pop-edge.crt`(SAN: `www.shop.localhost` 等)。静态资源在这层直接应答, **机房根本收不到该流量**。
2. **PoP → Gateway (第 2 跳)**: PoP 以 mTLS 客户端身份(出示 `ca/pop-client.crt`)访问 Gateway 容器 443; Gateway 强制要求客户端证书(`ssl_verify_client on`)并用 Root CA 校验。没有合法身份的公网流量在这一步 TLS 握手就失败。
3. **Gateway → kind 节点 (第 3 跳)**: Gateway 用 HTTPS 访问 `<node_ip>:30443`(NodePort), SNI = `api.shop.local`, 并校验 ingress 的证书(由同一 Root CA 签发的 `ca/ingress.crt`)。
4. **Ingress → Pod (第 4 跳)**: ingress-nginx 按 host `api.shop.local` 路由到 `shop-service`(2 副本), 写操作落 Redis。

网络模型的关键选择: 把每个 kind 节点容器 `docker network connect` 进 `shop-edge`, 使 Gateway(容器网络内)能直达节点 IP:30443 —— 等价于真实 IDC 里"机房专线对端访问 LB VIP"。而 **Gateway 故意不 publish 任何宿主端口**: 从 macOS 宿主直连节点/Gateway 地址全部超时(这正是"机房入口不对公网开放"的零信任属性的实测证据, 见 §13-14、§13-15)。

### 2.1 各组件的部署形态与通信方式

上一小节讲的是"每一跳做什么职责"; 这里回答两个问题: **每个组件跑在哪一层(部署形态)**, 以及 **它们如何找到彼此、数据如何被转发(通信方式)**。本项目刻意把同一条链路散布在 4 种不同运行时里 —— 宿主进程、Colima VM、docker 容器、K8s Pod —— 因为"部署形态"本身就是被模拟的对象之一(对照真实架构: CDN 边缘/机房入口是普通服务器, 机房内部是 K8s)。

```
  macOS 宿主 (macOS 进程层)
  │  · 浏览器 / curl / kubectl / docker / kind CLI —— 全部是宿主上的普通进程
  │  · colima 端口转发器 (ssh -L): 宿主 8443 / 51700 → VM 内同端口
  ▼
  Colima Linux VM (x86_64, 2C/6G) —— 里面跑 dockerd
  │
  │  ┌─ 扁平 docker 容器 (compose 管理) ─────────────────────────────┐
  │  │  shop-pop      172.19.0.5   nginx:1.27-alpine   publish 8443 │
  │  │  shop-gateway  172.19.0.4   nginx:1.27-alpine   无宿主端口   │
  │  └──────────────────────────────────────────────────────────────┘
  │  ┌─ kind 节点容器 (双重身份: 既是 docker 容器, 又是 K8s 节点) ───┐
  │  │  shop-dc-control-plane   kind 内网 172.18.0.3 / shop-edge 172.19.0.2
  │  │  shop-dc-worker          kind 内网 172.18.0.2 / shop-edge 172.19.0.3
  │  │  容器内: 完整 Linux + kubelet + containerd + CNI(kindnet)     │
  │  └──────────────────────────────────────────────────────────────┘
  ▼
  K8s Pod (由节点容器内的 Kubelet 调度的最小单位)
     ingress-nginx-controller (+ admission)  NodePort 30080/30443
     shop-service ×2   ClusterIP shop:80 → Pod:8080
     redis             ClusterIP redis:6379
```

*(图中 IP 为当前拓扑实测值; cleanup 重建后会重新分配, 但角色不变。)*

| 组件 | 部署形态 | 运行时 / 管理者 | 镜像 | 对外面 |
|---|---|---|---|---|
| 浏览器 / curl | 宿主进程 | macOS 用户 | — | 请求发起方 |
| Colima VM | Linux VM (Lima+QEMU) | 宿主 `colima` CLI | — | 只暴露被"发布"的宿主端口 |
| **shop-pop** | docker 容器 | VM 内 dockerd, compose 声明式管理 | `nginx:1.27-alpine` | **全链路唯一发布端口 8443**; shop-edge 内 IP `.5`, 容器内 listen `8443 ssl` |
| **shop-gateway** | docker 容器 | 同上 | `nginx:1.27-alpine` | **故意不发布任何宿主端口**; 容器内 listen `443 ssl` |
| **kind 节点 ×2** | docker 容器 + K8s 节点(双重身份) | `kind` CLI(建/删), Kubelet(跑 Pod) | `kindest/node:v1.37.0` | NodePort 落在每个节点的 eth1 上 |
| ingress-nginx | K8s Pod (Deployment) | 节点容器内 Kubelet | `registry.k8s.io/…/controller:v1.15.1@sha256:…`(digest 钉死) | NodePort 30080(http)/30443(https) |
| shop-service ×2 | K8s Pod | 同上 | `shop-service:local`(`imagePullPolicy: Never`) | 仅 ClusterIP `shop:80→8080` |
| redis | K8s Pod | 同上 | `redis:7-alpine` | 仅 ClusterIP `redis:6379` |

**形态层面的知识点:**

- **kind 节点容器身上叠了三层网络**: ① kind 自管的内网 `172.18.0.0/16`(eth0, 节点间/与 VM 通); ② `shop-edge` `172.19.0.0/16`(eth1, run.sh 显式 `docker network connect` 接进来的"专线"); ③ Pod CNI 网 `10.244.0.0/16`(kindnet 的 veth 对 + host-local IPAM: worker 段 `10.244.1.0/24`, control-plane 段 `10.244.0.0/24`)。"边缘连机房"在物理上就是 ② 与 ③ 叠在同一个容器(=同一个"机房机器")里。
- **静态内容来自宿主文件系统**: `src/web/` 以只读卷挂进 shop-pop, 缓存卷 `pop-cache` 落在 VM 磁盘 —— "CDN 已分发的静态内容"全程不过任何网络, 这就是边缘卸载的形态模拟。
- **证书按形态分两处投递**: PoP/Gateway 是把 `ca/` 目录只读挂载进容器; ingress 侧证书走 K8s 原生路径 —— run.sh 用 `kubectl create secret tls shop-ingress-tls` 灌成 Secret, ingress-nginx 从 Secret 加载 `ingress.crt`(kustomize 的路径沙箱不允许跨目录 `secretGenerator`, 见 `infra/k8s/kustomization.yaml` 注释)。

**通信矩阵(带外控制面 + 5 跳数据面):**

| # | 发起方 → 接收方 | 地址形态 | 地址如何解析 | 转发机制 | 安全(证书/身份) |
|---|---|---|---|---|---|
| 带外 | 宿主 kubectl → 集群 API | `https://127.0.0.1:51700` | kubeconfig 写死 | 宿主 `ssh -L` → VM `docker-proxy`(`127.0.0.1:51700` → 节点容器 `172.18.0.3:6443`) | TLS, API 证书 |
| 0 | 浏览器/curl → PoP | `www.shop.localhost:8443` | macOS 对 `*.localhost` → `127.0.0.1` | 宿主 8443 → colima `ssh -L` → VM `docker-proxy`(`0.0.0.0:8443` → `172.19.0.5:8443`) | 服务端 `pop-edge.crt`(SAN `www.shop.localhost`); 宿主信任钥匙串里的 Root CA |
| 1 | PoP → Gateway | `https://gateway:443` | compose 网络内嵌 DNS(服务名 `gateway` → `172.19.0.4`); PoP 配置里是 `set $dc_origin` 让 nginx **运行时**解析 | shop-edge 二层直连 | **mTLS**: 客户端出示 `pop-client.crt`(`ssl_verify_client on`), 服务端 `gateway.crt` |
| 2 | Gateway → 节点 NodePort | `https://<node_ip>:30443`(run.sh 渲染进配置) | shop-edge 二层直连; 节点 IP 取 control-plane(稳定) | **kube-proxy(iptables 模式)在每个节点 DNAT**: `30443` → ingress Pod IP:`443`(statistics 轮转) | Gateway `proxy_ssl_verify on`, SNI `api.shop.local`, 校验 `ingress.crt` |
| 3 | ingress Pod → shop-service | `shop-service.shop.svc.cluster.local:80` | CoreDNS → ClusterIP VIP; kube-proxy DNAT → Pod IP:`8080`(2 副本轮转) | 集群内 CNI(veth) | 明文 HTTP(集群内信任区; 生产可再叠 service mesh mTLS) |
| 4 | shop-service → redis | `redis.shop.svc.cluster.local:6379` | CoreDNS → ClusterIP → redis Pod | 同上 | 明文 TCP |

**通信层面的知识点:**

- **NodePort vs hostPort(实测)**: ingress Pod spec 自带 hostPort `80/443`, 但 hostPort **只在 Pod 所在节点上监听** —— 本实例 Pod 在 worker(`172.19.0.3`), 从 Gateway 实测 `172.19.0.3:443` 返回 `404`(TLS 已终结、host 无匹配规则, 属正常), 而 `172.19.0.2:443` 直接 `000`; `30443` 在**两个节点 IP 上都通**(kube-proxy 在每节点都做 DNAT, 与 Pod 调度到哪无关)。这正是 Gateway 写死 NodePort 而不是 hostPort 的原因: 固定端口 + 任意节点可达, 等价于"专线对端 LB VIP:443"。
- **宿主 → `172.19.0.4`(Gateway)必 `000`**: `172.19.0.0/16` 这个 bridge 网只存在于 VM 内, 宿主路由表根本不可路由(§13-14/15 的 verify-chain 6b 断言的就是这条)。凡是对"专线内"地址的探测都必须**从 shop-pop 容器内发起**。
- **两个镜像仓库并存, 灌法各不同**(详见 §13-24 与 `docs/speedup-registry.md`):

  | 运行时 | 镜像库 | 来源 |
  |---|---|---|
  | VM 的 dockerd | docker store | compose 拉 `nginx`; kind 拉 `kindest/node`; `docker build` 出 `shop-service:local` |
  | 节点 containerd(`k8s.io` ns) | 节点容器内 containerd | 建集群时拉系统镜像(etcd/apiserver…, registry.k8s.io); `kind load docker-image` 灌 `shop-service:local`; **run.sh 5.5** 用 `docker pull(带 digest) → docker save \| ctr import` 灌 digest 钉死的 ingress 镜像(绕开 `kind load` 对多架构 OCI index 的 import 缺陷); kubelet 冷拉 `redis:7-alpine` |

  因为 `shop-service` 与 ingress 镜像都配了 `imagePullPolicy: Never`, Pod 起容器时**零外网**: 只要上面表里"节点 containerd"一行就位, 重建集群就是秒级。

---

## 3. 前置条件与环境准备

`scripts/run.sh` 会自动检查并尽量自动准备, 但以下信息需要你先了解:

| 工具 | 用途 | 安装 |
|---|---|---|
| [Colima](https://colima.io) | macOS 上的 Linux VM, 作为 kind 节点所在环境与 Docker 守护宿主 | `brew install colima docker` |
| docker CLI / docker-compose | 边缘层(PoP/Gateway)容器; compose 语法 | `brew install docker-compose`(或 colima 自带 CLI) |
| kind / kubectl | 本地 K8s 集群 | `brew install kind kubectl` |
| jq | 验证脚本解析 JSON 响应 | `brew install jq` |
| Go ≥ 1.22(仅构建镜像时) | 编译 shop-service 静态二进制 | `brew install go`, 且 `export PATH=/usr/local/bin:$PATH` |

关键环境细节(本 demo 全部在 Colima 下跑):

```bash
# Colima 的 docker socket 不在默认路径, 必须显式导出, 否则 docker 命令全报错
export DOCKER_HOST=unix://$HOME/.colima/default/docker.sock

colima start --cpu 2 --memory 6 --disk 60   # 2 核 / 6GB / 60GB, 适配 16GB 的 Intel Mac
```

其他环境事实:

- **不是 git 仓库**, 无版本控制要求; 工作目录 `~/LLM-WS/mini-site-infra`。
- **macOS 默认 bash 是 3.2**, 不支持 bash 4 特性(关联数组、`heredoc 嵌在 $(...)` 里等), 所有脚本都兼容 3.2。
- kind 集群内节点是**容器**(名为 `shop-dc-control-plane`、`shop-dc-worker`), 它们既是 K8s 节点, 又是 docker 网络成员 —— 这是"边缘能直连机房"的物理基础。

---

## 4. 一键部署

```bash
./scripts/run.sh     # 幂等, 可反复执行
```

它按顺序做(每一步都有幂等判断, 重跑安全):

| # | 动作 | 为什么/坑 |
|---|---|---|
| 0 | 工具检查 + 启动 Colima(2/6/60) | kind 节点必须跑在 VM 里 |
| 1 | `docker network create shop-edge`(若不存在) | **必须早于 compose**: compose 里 `external: true`, 且要先把 kind 节点连进来 |
| 2 | 生成 PKI 证书(若缺失) | 全部 5 张证书同一 Root CA, 详见 §5 |
| 3 | `kind create cluster shop-dc`(若缺失) | 1 control-plane + 1 worker, 见 `infra/kind/kind-config.yaml` |
| 4 | 把每个 kind 节点容器 connect 进 `shop-edge` | 边缘→机房的"专线" |
| 5 | 记录 control-plane 在 `shop-edge` 里的 IP(`KIND_NODE_IP`) | 稍后渲染进 Gateway 配置 |
| 6 | `docker build` + `kind load docker-image shop-service:local` | kind 只用 containerd, **必须 load**; 同 tag 重建的陷阱见 §13-08 |
| 7 | apply namespace → 创建 ingress TLS Secret → `kubectl apply -k` | 顺序坑: namespace 先于 Secret; Secret 先于 ingress-nginx 渲染完成(否则用 ingress-nginx 自带自签 fallback, 我们的 Gateway 会因 SAN 不匹配拒掉它), §13-06 |
| 8 | 若镜像 ID 变化 → `rollout restart shop-service` | 同 tag + `imagePullPolicy: Never` 下 apply 是 no-op |
| 9 | 等待 ingress-nginx(240s)/shop-service(180s)就绪 | rollout status 硬等 |
| 10 | headless→ClusterIP 自愈检查 | `Service.clusterIP` 不可变, §13-09 |
| 11 | `sed` 渲染 `__KIND_ORIGIN__` → Gateway 配置, `docker compose up -d --force-recreate` | 节点 IP 可能随集群重建变化; force-recreate 保证 Gateway 配置刷新, §13-10 |
| 12 | 冒烟自检(带 `--max-time`, 防卡死) | 首页 200 + 动态 API 回源 200 |

> **知识点: 为什么 Gateway 配置要"渲染"而不是写死 IP**
> `gateway.conf.template` 里是占位符 `__KIND_ORIGIN__`, 每次部署由 run.sh 用当前 control-plane 的 shop-edge IP 替换生成 `.rendered`。
> kind 集群一旦 `kind delete` 重建, 节点 IP 会变; 写死 IP 的 Gateway 会集体 502, 且**容器配置是挂载的, 不 recreate 容器根本不生效** —— 这是本 demo 踩过的真实坑。

---

## 5. 三层 PKI: 证书体系

`ca/gen-certs.sh` 生成 1 个 Root CA + 4 张 leaf 证书(全部 SHA-256, Root 4096-bit / leaf 2048-bit, 有效期: Root 3650 天, leaf 730 天):

| 证书 | 签发主体 (CN / OU) | 扩展 | 用途 |
|---|---|---|---|
| `root-ca.crt` | Shop Root CA (OU=Infra) | CA:TRUE | 所有 leaf 的信任锚 |
| `pop-edge.crt` | www.shop.localhost (OU=CDN) | SAN: `www.shop.localhost` / `shop.localhost` / `*.shop.localhost` / `127.0.0.1` / `0.0.0.0` | PoP 对浏览器的**服务端**证书 |
| `gateway.crt` | gateway.shop.local (OU=Gateway) | SAN: `gateway.shop.local` / `*.shop.local` / `localhost` / `127.0.0.1`; EKU **serverAuth + clientAuth** | Gateway 对 PoP 的服务端证书(SNI = `gateway.shop.local`) |
| `pop-client.crt` | pop-edge.shop.local (OU=**CDN-Edge**) | **clientAuth only**, keyUsage 仅 `digitalSignature` | PoP 回源时出示的**客户端身份证书** |
| `ingress.crt` | api.shop.local (OU=K8s) | SAN: `api.shop.local` / `*.shop.local` / K8s FQDN; serverAuth | ingress-nginx 的 TLS 证书, 同时打进集群 Secret `shop-ingress-tls` |

要点(关键知识点):

- **一张证书, 两种身份**: `gateway.crt` 同时带 `serverAuth` 和 `clientAuth`, 因为 mTLS 双方各自既当服务端(出示)又当客户端(校验)。nginx 服务端配置里 `ssl_certificate` 和 `proxy_ssl_certificate` 是**两套独立的证书对**, 本 demo 里 Gateway 出示 `gateway.crt`、PoP 出示 `pop-client.crt`, 角色不混用, 便于审计。
- **客户端证书刻意不带 SAN**: `pop-client.crt` 只用于握手鉴权, 不做 SNI 匹配; Gateway 的审计日志用 `$ssl_client_s_dn` 记录其 DN(`CN=pop-edge.shop.local, OU=CDN-Edge, O=Enterprise, ...`), 这就是"哪个 CDN 进机房了"的证据。
- **`authorityKeyIdentifier=keyid,issuer` + `ssl_verify_depth 2`**: leaf ← Root 的两级链条, 深度 2 刚好覆盖; 校验链失败(包括用别的 CA 自签的证书)一律在握手阶段拒绝。
- **浏览器信任: 可选, 且 demo 不依赖它**。链路上每一跳都自带信任锚(PoP 的 `proxy_ssl_trusted_certificate`、Gateway 的 `ssl_client_certificate`/`ssl_trusted_certificate` 都直接指向 `ca/root-ca.crt`), 所以**系统钥匙串一条信任设置都没有时, `verify-chain.sh` 依然 31 项全绿**。装系统信任只解决一件事: 浏览器 / 裸 curl 打开 `https://www.shop.localhost:8443` 不再报"不受信任的颁发者"。四条路子(按省事程度):
  1. **不动系统信任(推荐)**: 浏览器点"高级 > 继续访问"; 命令行 `curl -k`(脚本全部如此)。
  2. **只喂 curl**: `curl --cacert ca/root-ca.crt https://www.shop.localhost:8443/` —— 不碰钥匙串, 实测 200(verify=0)。
  3. **Firefox**: 用自己的证书库, 系统信任对它无效, 走 设置 > 隐私与安全 > 证书 > 认证机构 > 导入 `ca/root-ca.crt`。
  4. **装进系统**: `./scripts/trust-ca.sh`(sudo, 一次性; 支持 `--check`/`--remove`)。注意三点: macOS 15 上必须写**管理员域**(`-d`), 用户域信任设置对 TLS 无效; 自签名根要用 `-r trustRoot`(用 `trustAsRoot` 会报参数非法); 装完该信任是 *pending(待批准)*, 须在 **钥匙串访问 > 系统 > 搜 "Shop Root CA" > 双击 > 信任 > 始终信任** 里批准。判据: 不带 `-k` 的 curl 翻 200(用 `./scripts/trust-ca.sh --check` 看)。**信任生效 ≠ 浏览器立刻变绿** —— Safari 会把旧的"不安全"判定缓存在那个 origin 上, 得 **⌘Q 彻底退出 Safari 重开 / 无痕窗口访问** 才消红, 详见 §13-22 症状 C。

---

## 6. mTLS 零信任边界: PoP ↔ Gateway

零信任在这里有**两个落地动作**, 缺一不可:

1. **入口只认证书, 不认地址**: Gateway `listen 443 ssl` + `ssl_verify_client on`。没有合法客户端证书的连接在 TLS 握手即失败(HTTP 400/496 或连接直接断), 业务代码从未执行。`verify-chain.sh` 跳 6 实测三种情形:
   - 不携带证书 → 被拒
   - 携带 `pop-client.crt` → 200, 且响应带 3 个审计头
   - 携带**另一张自签的伪造证书**(宿主 openssl 生成, `docker cp` 进 shop-pop 后由其 curl 出示) → 同样被拒。零信任的核心: "不看你怎么自称, 只看谁能验证你"。
2. **入口不可达公网**: Gateway **不 publish 任何宿主端口**, 只有 `shop-edge` 网络里的 PoP 能连它。从宿主 curl 节点/Gateway 地址必然超时(§13-14/15), 这是"机房不对公网开放"的拓扑保证。

Gateway 侧还做**反方向**证书校验: 用 `proxy_ssl_trusted_certificate root-ca.crt` + `proxy_ssl_verify on` + `proxy_ssl_name api.shop.local` 校验 ingress 的服务端证书 —— 即 Gateway 同样不信任它连的后端, 双向都是零信任。

审计头(Gateway 每个响应的 server 级 `add_header`):

```
X-Gateway-MTLS: active
X-Gateway-Verify: SUCCESS        ← nginx 变量 $ssl_client_verify 的原值
X-Client-DN: CN=pop-edge.shop.local,OU=CDN-Edge,O=Enterprise,...
```

Pod 侧经 `X-MTLS-Client-DN` 透传能看到同一条 DN(§2 的 trace)。

> **知识点: SNI 必须与 SAN 精确对齐**
> 回源方(PoP)用 `proxy_ssl_server_name on; proxy_ssl_name gateway.shop.local;` 发送 SNI;
> 目标证书 SAN 必须含该名字, 否则 `proxy_ssl_verify` 失败 → 502。
> 本 demo 每一跳的 SNI 与 SAN 对应关系: PoP 连 Gateway 用 `gateway.shop.local`(在 `gateway.crt` SAN 内); Gateway 连集群用 `api.shop.local`(在 `ingress.crt` SAN 内)。集群内域名 `api.shop.local` 不指向公网, 只对"专线里"的 Gateway 有意义 —— 与真实环境"机房入口 VIP + 内网域"的结构一致。

---

## 7. 边缘缓存语义

PoP 的 `nginx.conf`(`infra/compose/pop/nginx/pop.conf` + `proxy-api.conf`)模拟 CDN 节点:

### 7.1 缓存盘

```nginx
proxy_cache_path /var/cache/nginx/edge levels=1:2 keys_zone=pop_cache:128m
                 max_size=1g inactive=72h;
```

`levels=1:2` 目录散列避免单目录文件爆炸; `keys_zone` 是 128MB 共享内存的 key→元数据表(约百万 key); 满了按 LRU 淘汰。

### 7.2 状态语义(经 `map $upstream_cache_status $cache_status` 暴露为 `X-Cache-Status`)

| 值 | 含义 | 本 demo 里的触发方式 |
|---|---|---|
| `MISS` | 无副本, 已回源成功 | 全新 URL / 全新 query key |
| `HIT` | 命中**新鲜**副本, 未回源 | 紧接 MISS 再请求 |
| `STALE` | 副本已过期且**回源失败**, 用旧副本兜底 | `origin-failover.sh demo` 阶段 3 |
| `BYPASS` | 显式绕过缓存 | 任意 URL 加 `?cache_bypass=1` |
| `HIT-STATIC` | 边缘本地文件直接应答(非代理缓存产物, 由 location 手工 `add_header`) | `/`、`/assets/*` |

缓存键: `proxy_cache_key "shop-$host-$uri$is_args$args"` —— **每个 query string 都是独立条目**(演练脚本靠这一点保证可复现, §11)。`BYPASS` 的响应不入缓存(`proxy_no_cache`), 不会污染 MISS→HIT 序列。

### 7.3 防惊群(stampede)

```nginx
proxy_cache_lock on;            # 同 key 未命中时只放一个请求去回源, 其余排队
proxy_cache_lock_timeout 5s;
```

### 7.4 STALE 兜底

```nginx
proxy_cache_use_stale error timeout updating http_500 http_502 http_503 http_504;
```

回源异常时把**已存在(哪怕是过期的)**副本继续发给用户 —— 机房宕机在用户侧表现为"页面照旧 + STALE 标记"。

### 7.5 关键坑: 源站 Cache-Control 优先于 proxy_cache_valid (重要)

> **本 demo 实际踩到并修复过的 bug**: 最初 `/api/v1/stats` 源站写 `max-age=300`, 而 PoP 侧 `proxy_cache_valid 200 15s`。结果 STALE 演练**永远等不到过期** —— 因为 nginx 默认**优先信任源站的 `Cache-Control`/`Expires`**, 只有源站没写(或写了 0/负值)才回落到 `proxy_cache_valid`。副本实际新鲜 5 分钟, 18 秒后请求仍是 HIT。
>
> 修复: 源站改 `max-age=15`(与 PoP 的 15s 对齐, `src/go/cmd/main.go` 有详细注释)。
>
> 两种设计模型:
>
> - **源站说了算(本 demo 采用)**: 源站声明真实 TTL, 边缘照办。源站改 TTL 边缘立刻跟着变, 最真实。
> - **边缘说了算**: PoP 侧再加 `proxy_ignore_headers Cache-Control;`(对 stats 路由), 则无论源站写多长都按 `proxy_cache_valid` 走。CDN 厂商通常给两种开关。
>
> 排查口诀: "缓存 TTL 不符合预期"时, 先看**源站响应头里写了什么**, 再看边缘配置。

另外: `proxy_cache_valid 503 0`(stats 路由) —— 503 绝不入库, 否则故障本身被缓存。

---

## 8. 静态卸载 vs 动态回源

PoP 路由表(`pop.conf`):

| 路径 | 处理 | 结果 |
|---|---|---|
| `/`、`/assets/*`、`/favicon.ico` | `root /usr/share/nginx/html`(宿主 `src/web/` 挂载, 模拟"已分发到边缘的静态内容") | 边缘直接应答, `X-Cache-Status: HIT-STATIC`; 带指纹资源 `max-age=31536000, immutable`(浏览器连 `If-None-Match` 都不发); HTML 入口 `no-cache`(每次到边缘校验, 发布即生效) |
| `/api/v1/stats` | include `proxy-api.conf`, TTL 15s | 演练专用短 TTL |
| `/api/*` | include `proxy-api.conf`, 200 缓存 5m, 404 缓存 10s(防穿透) | 动态回源 |

`proxy-api.conf` 是"回源公共片段": 单点定义 mTLS 参数与缓存策略, 各路由只差 TTL, 避免"源站策略散落多处"。回源时注入的头:

```
X-CDN-Origin-Pull: true     ← 标记"这是 CDN 回源", Pod trace 里可见
X-Request-ID / X-Forwarded-For / X-Forwarded-Proto
Host: $host
```

---

## 9. 机房入口暴露方式: NodePort vs hostPort

官方 kind 清单(vendor 的 ingress-nginx)同时暴露两种:

- `hostPort: 80/443` —— 在 **Pod 被调度到的那台节点**开端口
- `Service type: NodePort`(30443/30080, 由 kustomize JSON Patch 固定, §13-04) —— kube-proxy 在**每个节点 IP** 上做 DNAT

`verify-chain.sh` 跳 4b **实测**(探测点: 在 shop-pop 容器内发起, 因为宿主到这些 IP 天然不通, §13-15):

| 目标 | 结果 |
|---|---|
| `<节点1>:30443`、`<节点2>:30443` | 都 200 ✅(kube-proxy DNAT, 与 Pod 位置无关) |
| `<ingress Pod 所在节点>:443` | 200 |
| `<另一节点>:443` | 超时/拒绝 ❌ |

> **结论(本 demo 的选型依据)**: 用 hostPort 当"机房入口"等于把入口地址和 Pod 调度位置绑死 —— Pod 一迁移, Gateway 全线 502。NodePort 才是"固定入口"的正确模拟, 等价于真实 IDC 的 `Gateway → 机房入口 LB VIP:443 → 集群 ingress`。固定 30443 才能写进 Gateway 配置与防火墙规则。

---

## 10. K8s 侧设计要点

`infra/k8s/` 由 kustomization 管理(namespace `shop`):

- **shop-service**(Go, 2 副本, 静态多阶段构建, `CGO_ENABLED=0 GOOS=linux`, 任何 linux 节点可跑):
  - `imagePullPolicy: Never` + `kind load docker-image shop-service:local`(kind 只有 containerd 镜像库, §13-08)
  - `env: PORT=8080, DC_NAME=shop-dc-1, REDIS_ADDR=redis.shop.svc.cluster.local:6379`
  - `readinessProbe /readyz`(3s 周期) 决定"给不给流量"; `livenessProbe /healthz`(5s) 决定"杀不杀进程"
  - 资源: 50m/32Mi ~ 200m/64Mi
- **redis**: `redis:7-alpine`, **普通 ClusterIP**(非 headless —— 单副本要稳定 VIP; headless 的 DNS 来自 EndpointSlice, Pod 没 Ready 前解析不到, §13-09), tcpSocket 就绪探针
- **Ingress**: host `api.shop.local`, `secretName: shop-ingress-tls`, `backend-protocol: HTTP`
- **ConfigMap patch**: `use-forwarded-headers: "true"`(Pod 看到真实客户端 IP)、`enable-ipv6: "false"`(kind 双栈易踩坑)

### 10.1 软依赖设计: 降级但不摘流量(本 demo 的核心设计决策)

`main.go` 的 `redisAlive()`:

- 用一个 `atomic.Bool` + 5 秒冷却重探测, 把"redis 是否可用"当**动态状态**, 而不是启动时 ping 一次定终身(那种写法的坑: Pod 早于 redis 就绪 → 永久 degraded, 必须重启 Pod)。
- 写路径下单时若 redis 写失败, 立刻 `redisOK.Swap(false)` + 强制冷却归零, 下一个请求即重探 —— 依赖恢复后**自愈**。
- `/readyz` 刻意**永远 200**: redis 挂了只影响计数, 只读接口照常服务("降级但不摘流量")。若业务要求"依赖挂就摘流量", 改成 503 即可, 两种策略都合理。
- `order_total` 区分 `-1`(依赖不可用) 与 `0`(确实没订单) —— 前端把 `-1` 当 0 会把故障伪装成"生意冷清"。

---

## 11. 故障演练: 回源宕机 + STALE 兜底

```bash
./scripts/origin-failover.sh demo
```

五阶段(每次用**全新** `?v=run<时间戳>` 缓存键, 保证从干净 15s-TTL 状态开始, §7.5):

| 阶段 | 动作 | 期望 |
|---|---|---|
| 1 | 全新键 GET ×2 | `MISS` → `HIT` |
| 2 | `kubectl scale deploy/shop-service --replicas=0`, 立刻 GET | 仍 `HIT`(副本 15s 内未过期, nginx 不需要回源 —— 机房挂了也还没事) |
| 3 | 等 18s(超过 15s TTL)再 GET | 回源 503 → **`STALE`**: 边缘用旧数据继续 200, 用户无感 |
| 4 | GET `/assets/logo.png` 与 `/` | `HIT-STATIC`: 静态完全不受机房影响 |
| 5 | 恢复 2 副本, `?cache_bypass=1` | `BYPASS`, 回源链路全通 |

> **STALE 的两个前提**(缺一都看不到): ① 边缘**曾经成功回源过**(有副本); ② 副本**已过期**。这就是为什么演练键必须"可回到未缓存状态"且短 TTL。
>
> **CDN 的价值不是"永远不回源", 而是"回源失败时手里还有旧副本可发"。**

---

## 12. 验证脚本说明

`scripts/verify-chain.sh`(31 项断言, 全绿即链路正确):

| 跳 | 验证内容 |
|---|---|
| 1 | 浏览器→PoP: 页面含 `Global Enterprise E-Commerce`, `openssl s_client` 确认证书 subject = Shop Root CA 系 |
| 2 | 静态卸载: 两次都 `HIT-STATIC` + `immutable` 头 |
| 3 | 动态回源: 200 + `shop-dc-1` 标记 + `trace.pod` 是真实 Pod 名 + mTLS DN 含 `pop-edge` + `from_cdn=true` |
| 4 | 缓存语义: 新键 BYPASS / MISS→HIT; `products` 因 `no-store` 连续 MISS |
| 4b | NodePort 双节点 IP 通 / hostPort 仅 Pod 所在节点通(在 shop-pop 内探测) |
| 5 | POST 下单 + Redis 计数增长 |
| 6 | mTLS 三态(无证/有证/伪证) + 审计头 + ingress 证书 SAN 检查 |
| 6b | 宿主直连 Gateway 必须 000(不可达即正确) |
| 6c | 部署形态与通信路径(§2.1 实证): pop 仅发布 8443 / gateway 零宿主端口 / 双节点 NAT 表含 30443 / 节点三重网络身份 / kubectl 走宿主侧 127.0.0.1 |
| 7 | K8s: shop-service/ingress-nginx/redis readyReplicas + NodePort 实际值 |

---

## 13. 踩坑日志

> 全部为**实际发生**的问题。症状 → 原因 → 修复。多数已在代码注释里同步标注。

### 13-01 nginx 写死 `proxy_pass https://gateway:443` 启动期 DNS 竞态 → 全线 502
- **症状**: `compose up --force-recreate` 后回源 502, 日志 `upstream=198.18.1.55:443 "peer closed connection in SSL handshake"`; 但容器里 `getent hosts gateway` 查出来的 IP 是**对的**。
- **原因**: 写死主机名的 `proxy_pass` 只在启动/重载时解析一次 DNS。pop 先于 gateway 起来, 那一刻 `gateway` 的 DNS 记录还不存在, 查询溢出到外部 DNS, 命中 Colima 宿主侧的 DNS 拦截器返回假 IP `198.18.1.55`, 之后一直用这个错 IP —— 手工查询(实时解析)自然正常, 极具误导性。
- **修复**: `resolver 127.0.0.11 valid=10s ipv6=off;` + 变量形式:
  ```nginx
  set $dc_origin "https://gateway:443";
  proxy_pass $dc_origin$request_uri;    # 注意: 变量形式不会自动追加 URI!
  ```
  变量形式触发运行时解析(受 resolver `valid` 控制), 源站换 IP/重建容器都不必重启边缘。

### 13-02 回源故障演练永远等不到 STALE(源站 Cache-Control 优先)
- **症状**: `stats` 副本 16s 后仍 `cache=HIT upstream=-`(新鲜度远超 15s)。
- **原因**: 源站 `max-age=300`, nginx 默认信任源站头, `proxy_cache_valid 15s` 形同虚设(§7.5)。
- **修复**: 源站改 `max-age=15` 与边缘对齐; 演练改一次性 `?v=` 键, 隔离历史 300s 残留条目。

### 13-03 演练脚本自伤: query 双 `?`
- `$SK` 已含 `?v=...`, 再拼 `"$SK?cache_bypass=1"` 得到 `?v=x?cache_bypass=1`, `$arg_cache_bypass` 永远为空, BYPASS 失效。改为 `&cache_bypass=1`。

### 13-04 kustomize strategic-merge 静默丢弃 `nodePort`
- **症状**: 想给 ingress Service 固定 NodePort, 写 YAML patch 后 apply, 端口变回随机(3xxxx)。
- **原因**: kustomize 对 list 型字段(Service.spec.ports)用 schema-aware 合并, `nodePort` 字段在 merge key 之外会被**静默丢弃**, 不报错。
- **修复**: 改用 RFC6902 JSON Patch(`op: replace` 整替 `/spec/type` 与 `/spec/ports`), 见 `infra/k8s/kustomization.yaml`。

### 13-05 kustomize secretGenerator 的"路径沙箱"
- `secretGenerator` 的 source 必须在 kustomization 目录**之内**, 无法引用 `../../ca/ingress.crt`。
- **修复**(二选一, 本 demo 选 a): a) run.sh 在 `kubectl apply -k` 前手动 `kubectl create secret tls shop-ingress-tls --cert=ca/ingress.crt --key=ca/ingress.key --dry-run=client -o yaml | apply -f -`(幂等); b) 把证书拷进 `infra/k8s/` 再引用。

### 13-06 集群内创建 Secret 的顺序坑
- `kubectl create secret -n shop` 在干净集群上报 `namespaces "shop" not found` → 先单独 apply `00-namespace.yaml`。
- 另一层: Secret 必须在 ingress-nginx **渲染出 server 之前**就位, 否则 ingress 用其自带的自签 fallback 证书, SAN 不含 `api.shop.local`, Gateway 的 `proxy_ssl_verify` 直接 502。run.sh 把两步都放在 `apply -k` 之前。

### 13-07 `Service.spec.clusterIP` 不可变
- 早期 redis 误配为 headless(`clusterIP: None`), 改回普通 ClusterIP 后 apply 报 `field can not be updated`。
- **修复**: run.sh 内置自愈: 检测到 `clusterIP == None` → delete svc + 重 apply + rollout restart。

### 13-08 同 tag 镜像 + `imagePullPolicy: Never` → apply 是 no-op, Pod 静默用旧二进制
- **症状**: 改了 Go 代码、重新 build 同名 tag `shop-service:local`, `kubectl apply` 显示成功, 但 Pod 不重启, 行为仍是旧版。
- **原因**: Deployment 的 image 字段没变(字面相同), kubelet 认为无需动作; `Never` 策略又保证不会去拉。
- **修复**: run.sh 把 `docker inspect` 的镜像 ID 记到 `data/.shop-service.image-id`, 与上次比对, 变了就 `kubectl rollout restart`。(附: kind 只有 containerd 镜像库, `docker build` 之后必须 `kind load docker-image`, 否则节点拉不到。)

### 13-09 headless Service 的 DNS 竞态(设计决策: redis 不用 headless)
- headless Service 的 DNS 记录来自 EndpointSlice, Pod 未 Ready 前**查不到 A 记录**; 依赖方启动早于被依赖方就永远解析失败。
- 单副本 redis 需要的是"稳定的服务 VIP", 普通 ClusterIP 由 kube-proxy 维护, 与 Pod 生命周期解耦 → 选 ClusterIP。

### 13-10 `docker compose up -d` 不重建 → Gateway 旧配置继续用旧节点 IP
- 节点 IP 变化后, Gateway 挂载的是**已渲染的静态文件**, 不 recreate 容器, 配置不刷新, 回源 502 且日志指向旧 IP。
- **修复**: run.sh 固定用 `--force-recreate`(幂等, 代价是每次多几秒重启)。

### 13-11 nginx:1.27-alpine 里没有 openssl(exit 127)
- **症状**: 想在容器里生成伪造证书做 mTLS 负面测试, `openssl` 直接 127。
- **修复**: 宿主机生成自签"恶意"证书, `docker cp` 进 shop-pop, 由它的 curl 出示给 Gateway。注意: 宿主 `/tmp` 对容器**不可见**(不共享文件系统), 只能走 cp。

### 13-12 `curl -w '%{http_code}'` 的 `000` 翻倍陷阱
- **症状**: 脚本输出 `000000`。
- **原因**: 连接失败时 curl **自己**就打印 `000`, 后面再 `|| echo 000` 拼成双 000, 所有字符串比较随之失效。
- **修复**: 兜底只写在**变量**上: `code="$(curl -w '%{http_code}' ... 2>/dev/null)"; code="${code:-000}"`。

### 13-13 `docker inspect` 打印网络 map 时得到一堆指针
- **症状**: `{{.NetworkSettings.Networks}}` 打印 `[0xc000...]`。
- **原因**: 该字段是 `map[string]*NetworkSettings` 指针, 模板默认打印指针。
- **修复**: 先 range 展开再取值:
  ```
  docker inspect -f 'range $k,$v := .NetworkSettings.Networks{{$v.IPAddress}}end' <ctr>
  ```

### 13-14 macOS 宿主 → kind 节点/Gateway IP: 全部超时是**正确行为**
- Colima VM 内部 bridge 网络(`172.19.0.0/16`)对 macOS 宿主不直连; 宿主默认网关到那些地址不可路由。
- **结论**: 一切针对"专线内"地址的探测必须**在 shop-pop 容器里发起**(它已在 shop-edge 上)。`verify-chain.sh` 的跳 6b 还把这个当断言: 宿主直连 Gateway 必须 000。

### 13-15 `proxy_cache_path` 的 `use_temp_dir=off` 参数不存在
- **症状**: nginx 启动 `[emerg] invalid parameter "use_temp_dir=off"` → 容器 CrashLoop。
- **原因**: 该参数不属于 `proxy_cache_path`(它属于 fastcgi/uwsgi 的 `*_cache_path` 且形式不同)。
- **修复**: 删掉不写, 用默认行为(先写临时文件再原子 rename, 本来就是为了避免半截文件被读到)。

### 13-16 `add_header` 是层层覆盖, 不是层层继承
- **症状**: `location = /gateway/healthz` 里一旦写了自己的 `add_header`, 就不再继承 server 级的 3 个 mTLS 审计头。
- **修复**: 该 location 里把 3 个审计头**重述一遍**。
- 另一个细节: `return 200 "..."` 的响应类型取自 `default_type`; 若再 `add_header Content-Type` 会出现**两条** Content-Type(实测 octet-stream + json 并存)。用 `default_type application/json;` 只出一条。

### 13-17 `gzip_types` 里再写 `text/html` → duplicate MIME 告警
- `text/html` 是 nginx 永远压缩的默认类型, 再列一次会 `[warn] duplicate MIME type "text/html"`。只列 html 之外的类型。

### 13-18 `worker_connections 4096` 超出默认 fd 上限
- **症状**: `warn: 4096 worker_connections exceed open file resource limit: 1024`。
- **修复**: compose 里 `ulimits: nofile: {soft: 1048576, hard: 1048576}`。边缘节点每请求占 2 个 fd(客户端 + 上游), 上限必须够。

### 13-19 `resolver` 缺 `valid=` 会一直用错 IP(与 §13-01 同根)
- 变量形式 `proxy_pass` 若 `resolver` 没写 `valid`, 解析结果永久缓存; 加了 `valid=10s` 后 10 秒内自动重查, 上游换 IP 自愈。

### 13-20 curl 卡死拖住脚本(冒烟自检)
- 后端 0 副本时若无超时, 脚本会挂在"等待刷新"上。所有探测命令带 `--max-time`(run.sh / verify-chain / origin-failover 统一)。

### 13-21 环境侧: `DOCKER_HOST` 必须导出
- Colima 的 socket 在 `~/.colima/default/docker.sock`, 不导出则 docker 命令连不上守护进程。

### 13-22 `security add-trusted-cert` 给自签名根传 `trustAsRoot` → `parameters ... not valid`; 以及"装好了浏览器仍不安全"
- **症状 A(装不上)**: `bash ./scripts/trust-ca.sh` 输完 sudo 密码后报 `SecTrustSettingsSetTrustSettings: One or more parameters passed to a function were not valid`, 信任没装上。
- **原因 A**: Apple 对 `-r` 的语义是 `trustRoot` = "该证书**本身就是根**, 直接信任"; `trustAsRoot` = "该证书**不是根**, 但**当作**根用"(给中间 CA 用)。`ca/root-ca.crt` 是自签名根(CA:TRUE critical + SKI), 对它传 `trustAsRoot` 是非法组合, `security` 直接拒绝。原脚本还带了 `-p smime`(S/MIME 邮件策略), 对纯 HTTPS demo 无意义。
- **修复 A**: 改 `-r trustRoot -p ssl`, 并加 `-d` 写**管理员域**: `sudo security add-trusted-cert -d -r trustRoot -p ssl -k /Library/Keychains/System.keychain ca/root-ca.crt`。

- **症状 B(装上了仍不安全)**: 上面跑完, 浏览器打开 `https://www.shop.localhost:8443/` 还是"不安全"; 裸 curl 报 `verify=20 unable to get local issuer certificate`(000), 但 `--cacert ca/root-ca.crt` 是 200。
- **原因 B(关键)**: 从 macOS 11 起, 管理员域信任设置 `add-trusted-cert -d` 写完只进入 **pending(待批准)** 状态 —— `dump-trust-settings -d` 立刻能看到那条 "Shop Root CA", 但 **SecureTransport(Safari 与系统 curl 共用) 在 GUI 显式批准前会把这个根当不存在**。`看得到设置 ≠ 已批准`, 这是本坑的真正根因。
- **修复 B**: 在 **钥匙串访问(Keychain Access)** 完成批准: 左侧选 **系统(System)** keychain(不是"登录/login")→ 搜 `Shop Root CA` → 双击 → 展开 **信任(Trust)** → "使用此证书" 选 **始终信任(Always trust)** → 关闭并输密码。批准瞬间系统可能再在「系统设置 > 证书」确认一次。**判据只看不带 `-k` 的 curl 是否翻成 200**(200 = 真生效), 不靠 `dump-trust-settings` "有条目" 自我安慰。仍 000/20 就 `sudo security delete-certificate -c "Shop Root CA" -t /Library/Keychains/System.keychain` 删掉重来。

- **症状 C(信任已生效, 浏览器仍红)**: 批准"始终信任"后, `dump-trust-settings -d` 里那条已从 1 条 pending 的 `basic` 展开成 **9 条全策略 `trustRoot`**, 裸 curl 已 **200**, 但 Safari 仍显示"不安全"。
- **原因 C**: Safari 有个缓存特性 —— 它一旦在某 origin 上判过"不安全"并弹过红条, 会**把这条判定缓存在那个 origin 上**; 你"刷新"复用的是旧会话已算好的安全上下文, 并不会重新走信任判定。系统信任与浏览器缓存是**两层独立状态**, 信任翻绿了, 浏览器里那条旧红条还在。
- **修复 C**: 让 Safari 重算即可, 按可靠度: ① **⌘Q 彻底退出 Safari 再重开**(不是只关窗口)后重新访问; ② **开无痕/隐私窗口**访问(新 profile 没有旧警告缓存, 信任已 200 则必显小锁 —— 最决定性的验证); ③ 站点数据里清掉该 origin 的 Cookie/网站数据。任一动作后红框即消失。
- 脚本侧: `--check` 走的就是"裸 curl 是否 200"这条判定; `--remove` 用 `remove-trusted-cert` / `delete-certificate`(注意 `security` **没有** `delete-trusted-cert` 子命令)。

### 13-23 清理脚本的三条易踩坑(顺序 / kind 无 --images / colima status 走 stderr)
- **坑 1 顺序**: `shop-edge` 网络在 compose 里声明 `external: true`, 且 kind 节点还连着它。删除必须**先拆容器、再断节点、最后 rm 网络**, 否则 `docker network rm` 报 "in use"。`cleanup.sh` 按 1→7 顺序走, 任何一步对象不存在即跳过(幂等)。
- **坑 2 `kind delete cluster` 没有 `--images` flag**(kind 0.33 实测 `kind delete cluster --help` 无此选项): 删集群**不会**带走 `kindest/node`(1.3GB+) 缓存镜像, 必须另行 `docker rmi`。脚本第 3 步统一清掉所有剩余 `kindest/node` tag。
- **坑 3 `colima status` 的状态行写 stderr**: 早期写法 `colima status 2>/dev/null | grep running` 把判断依据直接吞掉, 误判"VM 未运行"而漏停。正确写法 `colima status 2>&1 | grep -q "colima is running"`(运行态=1, 停止态=0)。
- **保留边界**: 清理只拆"部署过程"的产物(容器/网络/集群/镜像/卷/生成文件/colima VM), **不卸载 brew 装的软件**, 默认保留 `ca/`(复用已装系统信任, 也让 `run.sh` 重建更快), `--purge` 才动 `ca/`。`run.sh` 全程幂等, 清完直接重跑即重建完整链路(实测 24/0)。

### 13-24 cleanup 后重建 `ingress-nginx-controller` 超 progress deadline(14 分钟冷拉 > 240s 窗口)
- **症状**: `./scripts/cleanup.sh` 之后跑 `./scripts/run.sh`, 卡在 `kubectl ... rollout status deploy/ingress-nginx-controller` 报 `exceeded its progress deadline`(240s), `set -e` 让脚本中止。集群本身全绿(namespace/secret/清单都 apply 成功), 但 **compose 一步根本没执行** → `shop-pop`/`shop-gateway` 容器不存在 → 页面打不开、verify-chain 全红。表象是"重建报错", 根因不在 K8s, 在镜像。
- **根因**: ingress-nginx 的 controller/certgen 镜像来自 `registry.k8s.io`, 是**多架构 OCI index(~115MB)**, 本机网络冷拉实测 **14m26s**。cleanup 把 kind 节点容器删了, 节点 containerd 的 k8s.io ns 随之清空; 重建集群后 kubelet 要冷拉这两个镜像, 远超 `rollout status --timeout=240s` 的窗口 → 超时 → `set -e` 中止。
- **为什么拉这么慢(实测定位)**: 本机装了 FlClash 且开 TUN 模式时, colima VM 里出站的 registry 流量会被它**透明接管**: VM 内 `nslookup registry.k8s.io` 解析出 **198.18.x 保留段**(FlClash 的 fake-IP 段), 说明流量实际走 `Mac → FlClash → 代理节点 → Google`, 速度受代理节点带宽制约 —— 实测通道吞吐约 270KB/s(拉 12MB redis:alpine 用了 45s), 按此速度 60–115MB 的 controller 镜像正好落在 4–14min 量级, 与 14m26s 吻合。colima 的 docker daemon 和 VM 内**都没有**配 proxy 环境变量, 是在 TUN 更底层被捕获的, 所以 `docker pull` 也躲不开。**规避**(详见 [docs/speedup-registry.md](speedup-registry.md)): 把 FlClash 里 `registry.k8s.io`/`docker.io` 的规则指到更高带宽的代理节点; 或预烤一次 docker store 热缓存。注意 `registry-mirrors` **只**加速 Docker Hub(`kindest/node` 等), 对 `registry.k8s.io` 无效。
- **子坑(实测踩出)**: 想靠 `kind load docker-image` 绕过外网**行不通** —— kind 对每个节点跑 `ctr --namespace=k8s.io images import --all-platforms --digests`, 而 docker store 只存了**单平台**镜像(缺其它平台的 manifest blob), 一律报 `ctr: content digest sha256:...: not found`(digest 引用和 tag 引用两种写法都一样)。
- **修复(run.sh 新增 5.5 节, 在 `kubectl apply` 之前)**:
  1. 从 `infra/k8s/vendor/ingress-nginx-kind.yaml` 直接 grep 出两条 digest-pinned 镜像引用(`image: <repo>:<tag>@sha256:<index>`), 不手抄 digest(手抄会随清单升级漂移);
  2. `docker pull <repo>:<tag>@sha256:<index>`(tag+digest 是合法的 docker 引用语法)→ docker store 按纯 digest 名保存, 补一句 `docker tag <repo>@sha256:<index> <repo>:<tag>` 让 tag 可用;
  3. `docker save <repo>:<tag>` 导出**单平台** tar, 对每个 kind 节点 `docker exec -i <node> ctr -n k8s.io images import - < img.tar`。写入节点的是 **OCI index blob, 其 digest 正等于 Pod spec 里 `@sha256:` 钉住的那个**, 配合清单里的 `imagePullPolicy: IfNotPresent`, kubelet 直接命中本地、零网络;
  4. rollout 窗口从 240s 放宽到 **480s** 兜底(冷拉仍可达 14min+ 的边缘情况, 比如 docker pull 也失败时)。
  实测: 灌入后重建 controller Pod **695ms** 拉完(原 14m26s), admission job 事件 `Container image ... already present on machine`。
- **缓存边界**: 首部署的 `docker pull` 同样是冷拉(~14min), 但只发生一次; 默认 `cleanup.sh` **故意不删** registry.k8s.io 的 docker 镜像, 后续 cleanup→重建时 5.5 全走 docker store 秒级(本次实测: 节点侧重建 cluster 后 import 数秒完成, 全程 24/0)。只有清 docker store 或配镜像代理后才会再慢一次。

---

## 14. 目录结构与常用操作

```
mini-site-infra/
├── ca/                        # 三层 PKI: gen-certs.sh + 5 张证书(已生成, 幂等复用)
├── docs/
│   ├── deployment-manual.md   # 本文档
│   └── speedup-registry.md    # 首拉/冷拉加速: FlClash 快节点 / Colima registry-mirrors / 预烤缓存
├── infra/
│   ├── compose/               # 边缘层: docker-compose.yml + PoP/Gateway nginx 配置
│   │   ├── docker-compose.yml # pop(8443 发布) / gateway(不发布)
│   │   ├── pop/nginx/         # pop.conf + proxy-api.conf(回源公共片段)
│   │   └── gateway/nginx/     # gateway.conf.template → run.sh sed 渲染 .rendered
│   ├── kind/kind-config.yaml  # 1 control-plane + 1 worker
│   └── k8s/                   # kustomization + 00-namespace + 10-shop-service + 30-ingress
│       └── vendor/            # ingress-nginx 官方 kind 清单(hostPort 80/443 即来自这里)
├── scripts/
│   ├── run.sh                 # 一键部署(幂等)
│   ├── cleanup.sh             # 一键清理现场(幂等; --purge/--keep-vm/--full)
│   ├── verify-chain.sh        # 31 项逐跳自检
│   ├── origin-failover.sh     # down / up / demo(STALE 演练)
│   └── trust-ca.sh            # 可选: sudo 信任 Root CA(--check/--remove)
├── data/
│   └── .shop-service.image-id # run.sh 生成的镜像 ID stamp(用于判断强制 rollout; cleanup 会删)
└── src/
    ├── go/                    # shop-service(动态 API + Redis 计数 + 探活)
    └── web/                   # 边缘静态站点(演示 UI)
```

常用操作:

```bash
# 重部署 / 自愈(任何一步坏了都可以直接重跑)
./scripts/run.sh

# 全链路自检(期望: 31 通过, 0 失败)
./scripts/verify-chain.sh

# 回源故障演练
./scripts/origin-failover.sh demo

# 看边缘缓存/回源日志
docker logs --tail 200 shop-pop    # cache=HIT/MISS/STALE/BYPASS, upstream=...
docker logs --tail 200 shop-gateway # mtls=SUCCESS, client_dn=...

# 看 Pod 侧链路戳
kubectl --context kind-shop-dc -n shop logs deploy/shop-service --tail=50

# 一键清理现场(幂等; 清完直接 ./scripts/run.sh 重建完整链路)
#   拆: shop-pop/shop-gateway 容器 + compose_pop-cache 卷 + kind 集群(节点容器/镜像/kubectl 上下文)
#       + docker 网络 shop-edge + shop-service:local / kindest/node 镜像 + 残留卷
#       + 生成文件(gateway.conf.rendered / data/.shop-service.image-id) + colima stop
#   保留: brew 装的软件本体、ca/ 证书(默认, 便于复用已装信任)、~/.colima 的 VM 定义、
#         registry.k8s.io 的 docker 镜像(热缓存, 见 13-24; 加速首拉见 docs/speedup-registry.md)
./scripts/cleanup.sh
# 变体: --purge 连 ca/ 生成物也清(下次 run.sh 重新出 PKI, 已装信任需重做) /
#       --keep-vm 不停 colima VM / --full = --purge + colima delete(连 VM 磁盘镜像)
# 想彻底手撕(不跑脚本)才用下面这条, 一般不需要:
#   docker compose -f infra/compose/docker-compose.yml down && \
#   kind delete cluster --name shop-dc && \
#   docker network rm shop-edge && rm -rf ca/*.crt ca/*.key ca/*.csr ca/*.ext ca/*.srl
./scripts/run.sh
```

---

## 附: 每个 HTTPS 节点装了什么证书(一览)

| 节点 | 角色 | 服务端证书 | 客户端证书(mTLS) | 校验的对端证书 |
|---|---|---|---|---|
| PoP `shop-pop` | 面向浏览器 + 回源 mTLS 客户端 | `pop-edge.crt` | `pop-client.crt` | Gateway 的 `gateway.crt`(经 Root CA) |
| Gateway `shop-gateway` | 零信任边界 + 回集群 mTLS 客户端 | `gateway.crt` | (自身证书双 EKU, 不额外出示) | 客户端: Root CA 信任链; 服务端: `ingress.crt` |
| ingress-nginx | 集群南门口 | `ingress.crt`(Secret `shop-ingress-tls`) | — | Gateway 的 `gateway.crt` |
| Pod (HTTP 80) | Service Endpoint | 无(集群内明文, TLS 到 ingress 为止) | — | — |
