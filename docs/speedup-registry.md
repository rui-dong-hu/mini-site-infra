# 让首部署不再拉 14 分钟:镜像加速指南(registry.k8s.io / docker.io)

**适用场景**: 全新机器 / 清空过 docker store / 代理通道慢, 导致 `run.sh` 5.5 预加载
(controller + certgen 共 ~130MB, 来自 `registry.k8s.io`)要拉很久, 或 kind 拉
`kindest/node`(Docker Hub, 1GB+)慢。默认链路下这只发生**一次**, 之后走 docker
store 热缓存秒级 —— 本指南是把"一次"也压下来。

先定位你慢在哪、慢在哪类 registry:

```bash
# 在 colima VM 里实测吞吐(抓的是底层通道速度, 与是否走 TUN/代理有关)
export DOCKER_HOST=unix://$HOME/.colima/default/docker.sock
docker run --rm -t --name regtest alpine:3.20 sh -c '
  apk add --no-cache curl >/dev/null 2>&1
  echo -n "registry.k8s.io 通道: "
  time curl -so /dev/null -w "%{speed_download} B/s\n" \
    https://registry.k8s.io/v2/ingress-nginx/controller/manifests/v1.15.1
'
# < ~50KB/s 基本是代理通道太慢; 几百 KB/s 以上, 130MB 也就一两分钟, 不用折腾
```

## 方案 A: FlClash 里给镜像流量指个快节点(对本机推荐, 覆盖全部 registry)

本机装了 FlClash 且开 TUN 时, VM 里对 `registry.k8s.io`/`docker.io` 的 DNS 和流量
会被 TUN 透明劫持(VM 内 `nslookup registry.k8s.io` 解析到 198.18.x fake-IP 保留段),
速度由 FlClash **当前选中的代理节点**决定。操作:

1. 在 FlClash(Clash 系)规则里给 `registry.k8s.io`、`*.docker.io`、`*.gcr.io`、
   `k8s.io`、`github.com` 配一条规则, 指向**带宽最高**的节点(能直连通就 `DIRECT`);
2. TUN/fake-IP 模式下确认这些域名进 fake-IP 段(默认 `198.18.0.0/16`), 且节点选中
   的是高带宽线路 —— "TUN 开着 + 节点慢"就是 14min 冷拉的典型状态;
3. 改完重跑上面的定位命令, 吞吐上来即完成。

> 网络层透明生效: 不改任何容器/VM 配置, 对 `registry.k8s.io` **和** `docker.io`
> 同时有效, 可逆。

## 方案 B: Colima 的 docker daemon 配 registry-mirrors(只加速 Docker Hub)

> ⚠️ 准确性说明:`registry-mirrors` 是 `daemon.json` 的键, **只对 Docker Hub
> (docker.io) 的拉取生效** —— 对本项目即 `kindest/node`、`redis`、`nginx` 这些。
> `registry.k8s.io` **不走** registry-mirrors, 加速它请用方案 A 或下方"registry.k8s.io
> 专用"。

colima 0.10 用 Colimafile 管理配置, `docker:` 段**直接映射为 VM 内
`/etc/docker/daemon.json`**(colima 模板注释原话, 键名同为 kebab-case):

```bash
# 1. 生成/编辑模板(colima 0.10 无 `colima config` 子命令, 老资料里的写法已过时)
colima template                    # 生成 ~/.colima/_templates/default.yaml ($EDITOR 打开)

# 2. 文件里加(当前模板里是注释掉的 EXAMPLE, docker: 段默认是 {}):
#    docker:
#      registry-mirrors:
#        - https://<还活着的国内镜像源>

# 3. 重启 VM 生效, 再验证
colima stop && colima start
colima ssh -- docker info | grep -A4 'Registry Mirrors'   # 看到配进去即生效
```

> 国内公共镜像源时效性差(频繁失效/限流), 配之前搜当月还活着的, 配完立刻验证。
> 配了失效源不会报错, 只是回源 Docker Hub —— 不会比不配更糟, 但也没变快。

## registry.k8s.io 专用: 官方 mirror `mirror.gcr.io`

Google 给 k8s 镜像提供的官方备用源。做法是把 vendor 清单里的引用
`registry.k8s.io/ingress-nginx/...` 改写成 `mirror.gcr.io/ingress-nginx/...`
(内容相同, `@sha256:` 钉的 digest 不变, `imagePullPolicy` 逻辑不变)。
属于改动 `infra/k8s/vendor/` 清单, 影响面比方案 A 大 —— 建议**先用方案 A/C**,
只有完全无法走代理时才考虑改清单。

## 方案 C: 预烤热缓存(最省事, 覆盖全部镜像)

既然 `run.sh` 5.5 的 `docker pull` 幂等, 可以**单独**提前把两个 ingress 镜像拉进
docker store(挑网络好的时候跑一次), 之后任意 cleanup → run.sh 全秒级:

```bash
export DOCKER_HOST=unix://$HOME/.colima/default/docker.sock
colima start --cpu 2 --memory 6 --disk 60   # 幂等, 已在跑则秒过
for ref in \
  registry.k8s.io/ingress-nginx/controller:v1.15.1@sha256:594ceea76b01c592858f803f9ff4d2cb40542cae2060410b2c95f75907d659e1 \
  registry.k8s.io/ingress-nginx/kube-webhook-certgen:v1.6.9@sha256:01038e7de14b78d702d2849c3aad72fd25903c4765af63cf16aa3398f5d5f2dd; do
  docker pull "$ref"
done
# 慢就慢这一次; 清缓存 = docker rmi 这两条 + 对应 digest 名
```

> 默认 `cleanup.sh` **故意不删** registry.k8s.io 的 docker 镜像(热缓存), 所以
> 首部署之后, 日常 cleanup→重建其实不需要本指南。

## 对照

| | 覆盖 | 改动面 | 可逆性 |
|---|---|---|---|
| A FlClash 快节点 | registry.k8s.io + docker.io + github | 只动 FlClash 规则 | 随时 |
| B registry-mirrors | **仅 Docker Hub** | Colimafile + colima 重启 | stop/start 还原 |
| mirror.gcr.io 改写 | 仅 registry.k8s.io | 改 vendor 清单 | git 级回滚 |
| C 预烤缓存 | 全部 | 只多拉一次 | `docker rmi` 即还原 |

最省事的组合: **A(平时走快节点)+ C(首次烤好缓存)**, 之后无感。

## 与 `run.sh` 的关系

上述任何一项做完, `run.sh` 5.5 的 `docker pull` 自动走快通道/本地缓存, **不用改
脚本一行**; 只有方案 B 需要 `colima stop && colima start` 让新 daemon.json 生效
(run.sh 里 "启动 colima" 的自愈只判断 docker 可达, 不会重复 start 已运行的 VM)。
