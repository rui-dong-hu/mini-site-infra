#!/usr/bin/env bash
# ============================================================================
# 回源故障演练: 模拟"数据中心宕机", 观察边缘 CDN 用 STALE 缓存兜底
#   用法:  scripts/origin-failover.sh down | up | demo
#     down : 摘除后端 (shop-service -> 0 副本), ingress 返回 503
#     up   : 恢复 (回到 2 副本)
#     demo : 完整演示 MISS -> HIT -> (过期) -> STALE -> 恢复  (推荐)
#
# 知识点(这个演练真正演示的东西):
#   proxy_cache_use_stale error timeout updating http_503 ...
#     => 回源**失败**时, nginx 允许把已经过期/仍存的旧副本继续发给用户。
#     于是"机房挂了"在用户侧表现为正常页面, 只是 X-Cache-Status: STALE。
#   STALE 的两个前提, 缺一个就看不到:
#     1) 边缘**曾经成功回源过**(有副本);
#     2) 副本**已过期**。否则 nginx 直接 HIT, 压根不尝试回源 —— 这也是正确行为,
#        但演示里看不出降级, 所以本脚本用 /api/v1/stats(源站 TTL=15s) 而不是 /meta(5m)。
#   为什么必须用"全新缓存键"(下面 demo 里带 ?v=xxx):
#     * 边缘缓存 key = shop-$host-$uri$is_args$args, 带 query 就是不同的条目。
#     * 历史上(修复前)源站曾发 max-age=300, 那个 300s 条目会一直留在边缘,
#       18s 后仍然没过期 => 永远看不到 STALE。用一次性 ?v= 键与历史条目隔离,
#       保证每次 demo 都从"必然 15s 短 TTL"的干净状态开始, 可复现。
#   为什么源站改 max-age=15 就够了(而不是只改 proxy_cache_valid):
#     * nginx **默认信任源站的 Cache-Control/Expires**, 它比 proxy_cache_valid 优先。
#       只有源站没写(或写了 0/负值)时, 才回落到 proxy_cache_valid。
#       想让边缘 TTL 完全由配置说了算, 得再加 proxy_ignore_headers Cache-Control
#       (见 docs/deployment-manual.md 的缓存章节)。本 demo 走"源站说了算"的真实模型。
#   所有 curl 带 --max-time: 后端 0 副本时 ingress 会快速回 503,
#   没有超时的话脚本仍可能挂在刷新等待上。
# ============================================================================
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
POP="https://www.shop.localhost:8443"
KCTX="kind-shop-dc"
K(){ kubectl --context "$KCTX" "$@"; }

cx(){ curl -sk --max-time 10 "$@"; }
cxI(){ curl -skI --max-time 10 "$@"; }
cs(){ cxI "$1" | grep -i '^x-cache-status' | awk '{print $2}' | tr -d '\r'; }
hc(){ local o; o=$(curl -sk --max-time 10 -o /dev/null -w '%{http_code}' "$@"); echo "${o:-000}"; }

# 演练路由: 短 TTL(15s), 且后端不可用时自己返回 503
STATS="$POP/api/v1/stats"

scale_to() {
  K scale deploy/shop-service -n shop --replicas="$1" >/dev/null
  K rollout status deploy/shop-service -n shop --timeout=90s >/dev/null 2>&1 || true
}

case "${1:-demo}" in
  down)
    echo ">> 模拟数据中心后端宕机: shop-service 缩到 0 副本"
    scale_to 0
    sleep 2
    echo "   此时 GET $STATS => HTTP $(hc "$STATS") / X-Cache-Status: $(cs "$STATS")"
    echo "   (边缘有副本 -> STALE 兜底; 无副本 -> 真 5xx)"
    ;;
  up)
    echo ">> 恢复数据中心: shop-service 回到 2 副本"
    scale_to 2
    sleep 2
    echo "   bypass 回源 => X-Cache-Status: $(cs "$STATS?cache_bypass=1")"
    ;;
  demo)
    # 一次性缓存键: 每次 demo 都用 ?v=run<时间戳> 这个全新 key, 保证 STALE 相关的
    # 阶段(1/2/3)从"必然 15s 短 TTL"的干净状态开始 —— 不会被历史遗留的旧条目
    # (例如修复前 300s 的条目)干扰。带 query 的 key 与不带 query 的 key 是相互
    # 独立的缓存条目(proxy_cache_key 里有 $is_args$args), 所以互不影响。
    FRESH="run$$"
    SK="$STATS?v=$FRESH"   # 短 TTL 演练键(带 query)

    echo "== 阶段 1: 新鲜回源 (MISS -> HIT), 用全新键 $SK =="
    echo "   1st: $(cs "$SK")   (新 key 必回源 => MISS)"
    echo "   2nd: $(cs "$SK")   (命中边缘, 机房未被访问 => HIT)"
    echo "   副本内容: $(cx "$SK" | jq -c '{order_total,redis_keys}' 2>/dev/null)"

    echo "== 阶段 2: 摘除后端 (origin down), 但副本仍在 15s 有效期内 =="
    scale_to 0
    sleep 2
    echo "   GET => HTTP $(hc "$SK") / X-Cache-Status: $(cs "$SK")"
    echo "   ^ 这里是 HIT: 副本没过期, nginx 根本不需要回源。机房挂了也还用不着 STALE。"

    echo "== 阶段 3: 等副本过期 (15s TTL), 再请求 => 回源 503 => STALE =="
    echo "   等待 18s ..."
    sleep 18
    CS=$(cs "$SK"); CODE=$(hc "$SK")
    echo "   GET => HTTP $CODE / X-Cache-Status: $CS"
    if [ "$CS" = "STALE" ]; then
      echo "   ✔ STALE 兜底生效: 边缘用 15s 前的旧数据继续 200 应答, 用户完全无感(经典 CDN 降级)"
      echo "     返回体: $(cx "$SK" | jq -c '{order_total,server_time}' 2>/dev/null)"
    elif [ "$CS" = "HIT" ]; then
      echo "   ⚠ 仍是 HIT —— 源站声明的 TTL 比预期长(查 main.go /api/v1/stats 的 Cache-Control),"
      echo "      或副本刚被别的请求刷新过。确认源站 max-age=15 后, 换个键重跑: $0 demo"
    else
      echo "   未看到 STALE ($CS): 可能边缘无副本或缓存被清, 重跑本 demo 的阶段 1 再试"
    fi

    echo "== 阶段 4: 静态资源完全不受影响(边缘本地文件, 与机房无关) =="
    echo "   /assets/logo.png => HTTP $(hc "$POP/assets/logo.png") / $(cs "$POP/assets/logo.png")"
    echo "   /               => HTTP $(hc "$POP/")            / $(cs "$POP/")"

    echo "== 阶段 5: 恢复后端 (origin up), 强制 bypass 验证回源链路 =="
    scale_to 2
    sleep 3
    CS2=$(cs "$SK&cache_bypass=1")
    echo "   bypass 回源 => X-Cache-Status: $CS2"
    [ "$CS2" = "BYPASS" ] && echo "   ✔ 回源链路已恢复(PoP -> Gateway -> ingress -> Pod 全通)" \
                          || echo "   ⚠ 回源仍异常, 查 ingress-nginx / shop-gateway 日志"
    echo
    echo "演练结论:"
    echo "  * CDN 的价值不在'永远不回源', 而在'回源失败时仍有副本可发'。"
    echo "  * 源站 Cache-Control 决定真实 TTL(nginx 默认信任它), 想让边缘 TTL 完全由"
    echo "    配置说了算, 再加 proxy_ignore_headers Cache-Control(见说明书缓存章节)。"
    ;;
  *)
    echo "用法: $0 [down|up|demo]"; exit 1;;
esac
