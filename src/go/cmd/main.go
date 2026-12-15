// Command shop-service: the demo's "service endpoint" that runs inside the
// Kubernetes datacenter.
//
// It exposes:
//   - static-ish cacheable data:  GET /api/v1/meta   (PoP caches this)
//   - dynamic data:               GET /api/v1/products (DB-backed catalog)
//   - writes:                     POST /api/v1/orders  (persists counters in Redis)
//   - liveness/readiness probes
//
// The interesting part for this demo: every response is stamped with the Pod
// that answered, the datacenter name and the upstream trace headers
// (X-CDN-Origin-Pull / X-Gateway / X-MTLS-Client-DN) so you can watch a
// request travel PoP -> Gateway -> Ingress -> Pod.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"sync/atomic"
	"time"

	"github.com/redis/go-redis/v9"
)

var (
	startTime   = time.Now()
	redisClient *redis.Client

	// 知识点: 依赖的启动顺序问题(本 demo 真的踩到了)。
	// 原来这里是一个 init() 里 ping 一次就定终身 的 `redisOK bool`。
	// 如果 Pod 比 redis 先 Ready(或者 Service 的 DNS 还没就绪), 这个 Pod 就
	// 永远停留在 "counters disabled", 即使 redis 早就好了 —— 必须重启 Pod 才行。
	// 正确做法: 把"依赖是否可用"当成**动态状态**, 带冷却地重新探测, 依赖恢复后
	// 自动恢复功能(自愈)。这也是"优雅降级 + 自动恢复"的标准写法。
	redisOK       atomic.Bool
	lastRedisPing atomic.Int64
)

// redisAlive 返回 redis 当前是否可用, 最多每 5 秒真正探测一次(避免每个请求都 ping)。
// 副作用: 一旦探测成功, 就把降级状态翻回可用, 计数器功能自动恢复。
func redisAlive() bool {
	if time.Now().Unix()-lastRedisPing.Load() < 5 {
		return redisOK.Load()
	}
	lastRedisPing.Store(time.Now().Unix())

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if err := redisClient.Ping(ctx).Err(); err != nil {
		if redisOK.Swap(false) {
			log.Printf("[redis] went down: %v (degrading: counters disabled)", err)
		}
		return false
	}
	if !redisOK.Swap(true) {
		log.Printf("[redis] back up at %s (counters re-enabled)", redisAddr())
	}
	return true
}

type product struct {
	ID     int     `json:"id"`
	Name   string  `json:"name"`
	Price  float64 `json:"price"`
	Stock  int     `json:"stock"`
	SKU    string  `json:"sku"`
}

// catalog is the "database" (in a real site this would be Postgres + ORM).
var catalog = []product{
	{ID: 1, Name: "MacBook Pro M4 Max (Demo)", Price: 24999.00, Stock: 88, SKU: "MBP-16-2026"},
	{ID: 2, Name: "Zero-Trust Gateway Appliance", Price: 12888.00, Stock: 15, SKU: "ZT-EDGE-X1"},
	{ID: 3, Name: "Global CDN Edge Accelerator License", Price: 5999.00, Stock: 230, SKU: "CDN-EDGE-200"},
	{ID: 4, Name: "Distributed KV Cluster (Redis)", Price: 888.00, Stock: 1024, SKU: "KV-CLUSTER-8"},
	{ID: 5, Name: "PostgreSQL HA Cluster", Price: 1688.00, Stock: 360, SKU: "PG-HA-3N"},
}

func init() {
	addr := os.Getenv("REDIS_ADDR")
	if addr == "" {
		addr = "redis:6379"
	}
	redisClient = redis.NewClient(&redis.Options{Addr: addr})

	// 启动时探测一次只为日志好看; 真正的可用性判定交给 redisAlive()
	if redisAlive() {
		log.Printf("[init] redis %s ready", addr)
	} else {
		log.Printf("[init] redis %s unavailable: starting degraded, will retry automatically", addr)
	}
}

func jsonOut(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	if code != 0 {
		w.WriteHeader(code)
	}
	_ = json.NewEncoder(w).Encode(v)
}

// traceStamps returns the upstream-provenance headers so the UI can show
// where a request has already been.
func traceStamps(r *http.Request) map[string]string {
	host, _ := os.Hostname()
	return map[string]string{
		"pod":         host,
		"datacenter":  envOr("DC_NAME", "shop-dc-1"),
		"request_id":  r.Header.Get("X-Request-ID"),
		"from_cdn":    r.Header.Get("X-CDN-Origin-Pull"),
		"from_gw":     r.Header.Get("X-Gateway"),
		"mtls_client": r.Header.Get("X-MTLS-Client-DN"),
		"xff":         r.Header.Get("X-Forwarded-For"),
	}
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

func main() {
	mux := http.NewServeMux()

	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		jsonOut(w, 0, map[string]any{"status": "UP", "pod": traceStamps(r)["pod"], "uptime_sec": int(time.Since(startTime).Seconds())})
	})
	// 知识点: readiness 与 liveness 的分工。
	//   /readyz 控制"要不要把流量给这个 Pod" —— 依赖(redis)没就绪时返回 503,
	//           Pod 会被从 Service Endpoint 摘掉, 但**不会被杀**。
	//   /healthz 控制"这个进程还活着吗" —— 进程本身正常就返回 200。
	// 把"依赖故障"接到 readiness 而不是 liveness, 是 K8s 里避免"依赖抖动导致
	// 整个 Deployment 反复重启(重启风暴)"的关键设计。
	// 注意: 因为本服务对 redis 是软依赖(下单计数), 这里刻意**保持 ready**,
	//   让只读接口不受影响 —— 演示"降级但不摘流量"的选择。若把下面改成 503,
	//   就变成"redis 挂 -> 全部摘流量", 两种策略都合理, 取决于业务要求。
	mux.HandleFunc("/readyz", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("READY"))
	})

	// ---- dynamic, cacheable-by-PoP metadata (5 min edge cache) ----
	mux.HandleFunc("GET /api/v1/meta", func(w http.ResponseWriter, r *http.Request) {
		st := traceStamps(r)
		alive := redisAlive() // 注意: 读动态状态, 不是读那个 bool
		w.Header().Set("Cache-Control", "public, max-age=300") // PoP honors proxy_cache_valid
		jsonOut(w, 0, map[string]any{
			"code": 200,
			"site": "Global E-Commerce Enterprise Demo",
			"redis": map[string]any{
				"addr":  redisAddr(),
				"alive": alive,
			},
			"order_total": readOrderTotal(),
			"server_time": time.Now().UTC().Format(time.RFC3339),
			"trace":       st,
		})
	})

	// ---- cacheable "hot key" snapshot, with NO query string ----
	// 为什么单独开这个路由(它和 /meta 的区别只在"可清空"):
	//   边缘缓存演示里最难办的是**时序**。/meta 不带 query, 一旦被缓存, 5 分钟内
	//   你怎么都看不到 MISS; 想造 MISS 只能加 ?v=xxx, 但那又制造了新 key。
	//   于是故障演练需要一个"可以随时回到未缓存状态"的只读路由:
	//     1) GET 它两次 -> MISS -> HIT(可重复, 不依赖历史)
	//     2) DEL 它     -> 边缘回到"没有副本", 再 GET 才能观察到 STALE
	//   数据本身是 Redis 热键, 所以后端挂 = 该 key 读不到 = 503, 适合做回源故障演示。
	mux.HandleFunc("GET /api/v1/stats", func(w http.ResponseWriter, r *http.Request) {
		if !redisAlive() {
			// 依赖不可用时故意 503: 让 PoP 的 proxy_cache_use_stale 有东西可"失败"
			jsonOut(w, http.StatusServiceUnavailable, map[string]any{
				"code": 503, "message": "dependency unavailable (redis down)",
				"trace": traceStamps(r),
			})
			return
		}
		keys, err := redisClient.Keys(context.Background(), "orders:*").Result()
		if err != nil {
			jsonOut(w, http.StatusServiceUnavailable, map[string]any{"code": 503, "message": err.Error()})
			return
		}
		// 知识点: 这里必须是 15s, 与 PoP 侧 proxy_cache_valid 15s 对齐。
		//   nginx 默认**优先信任源站的 Cache-Control/Expires**, 只有源站没写
		//   (或写了 0/负值) 时才回落到 proxy_cache_valid。本 demo 走的是
		//   "源站说了算"的真实模型: 源站声明 max-age=15, 边缘实际就存 15s。
		//   proxy_cache_valid 15s 是双保险 —— 源站哪天不写头了, 边缘仍按 15s 走。
		//   若想反过来"边缘说了算"(无论源站写多长都强制 15s), 需再配
		//   proxy_ignore_headers Cache-Control(见说明书缓存章节)。若这里写 300,
		//   回源故障演练里 15s 后副本仍是新鲜的, 永远看不到 STALE —— 踩过的坑。
		w.Header().Set("Cache-Control", "public, max-age=15")
		jsonOut(w, 0, map[string]any{
			"code":        200,
			"order_total": readOrderTotal(),
			"redis_keys":  len(keys),
			"server_time": time.Now().UTC().Format(time.RFC3339),
			"trace":       traceStamps(r),
		})
	})

	// ---- dynamic product list (origin-pull demo; no-store) ----
	mux.HandleFunc("GET /api/v1/products", func(w http.ResponseWriter, r *http.Request) {
		log.Printf("[api] GET /products from=%s xff=%s", r.RemoteAddr, r.Header.Get("X-Forwarded-For"))
		st := traceStamps(r)
		w.Header().Set("Cache-Control", "no-store")
		jsonOut(w, 0, map[string]any{
			"code": 200,
			"data": catalog,
			"trace": st,
		})
	})

	// ---- writes: increment counters in Redis (not cacheable) ----
	mux.HandleFunc("POST /api/v1/orders", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			jsonOut(w, http.StatusMethodNotAllowed, map[string]any{"code": 405, "message": "POST only"})
			return
		}
		var in struct {
			ItemID   int `json:"item_id"`
			Quantity int `json:"quantity"`
		}
		if err := json.NewDecoder(r.Body).Decode(&in); err != nil {
			in.ItemID, in.Quantity = 1, 1
		}
		st := traceStamps(r)

		orderID := fmt.Sprintf("ORD-%d-%04x", time.Now().UnixNano(), randHex())
		var persisted any
		// 知识点: 写路径不能假设"启动时 ping 过 = 现在还能写"。写失败本身也是
		// 一次探测结果 —— 立刻把状态翻成不可用, 下一个请求就会重新判断,
		// 而不是连着几十个请求都撞在同一个坏依赖上。
		if redisAlive() {
			key := "orders:total"
			n, err := redisClient.Incr(context.Background(), key).Result()
			if err == nil {
				persisted = n
				_ = redisClient.Set(context.Background(), "orders:last", orderID, 0).Err()
				_ = redisClient.Set(context.Background(), fmt.Sprintf("orders:item:%d", in.ItemID), in.Quantity, 0).Err()
			} else if redisOK.Swap(false) {
				lastRedisPing.Store(0) // 强制下一个请求立刻重新探测
				log.Printf("[redis] write failed: %v (degrading: counters disabled)", err)
			}
		}
		jsonOut(w, http.StatusCreated, map[string]any{
			"code":     201,
			"order_id": orderID,
			"item":     in.ItemID,
			"qty":      in.Quantity,
			"status":   "PAID_AND_QUEUED",
			"redis":    persisted,
			"trace":    st,
		})
	})

	port := envOr("PORT", "8080")
	log.Printf("shop-service listening on 0.0.0.0:%s (dc=%s)", port, envOr("DC_NAME", "shop-dc-1"))
	if err := http.ListenAndServe("0.0.0.0:"+port, mux); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
}

func redisAddr() string {
	a := os.Getenv("REDIS_ADDR")
	if a == "" {
		a = "redis:6379"
	}
	return a
}

// readOrderTotal 返回订单计数; -1 表示"依赖不可用"(降级), 0 表示"确实还没有订单"。
// 把两者区分开很重要: 前端若把 -1 当 0 显示, 就把"故障"伪装成了"生意冷清"。
func readOrderTotal() int64 {
	if !redisAlive() {
		return -1
	}
	n, err := redisClient.Get(context.Background(), "orders:total").Int64()
	if err != nil {
		if errors.Is(err, redis.Nil) {
			return 0
		}
		return -1
	}
	return n
}

func randHex() uint32 {
	var x uint32
	for i := 0; i < 4; i++ {
		x = x*31 + uint32(time.Now().UnixNano()) >> (i * 7)
	}
	return x & 0xffff
}
