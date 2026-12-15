#!/usr/bin/env bash
# ============================================================================
# trust-ca.sh —— 把本机 Root CA 装入 macOS 系统信任 (可选步骤, 不影响 demo)
# ----------------------------------------------------------------------------
# 先回答"需不需要 trust": **不需要**。
#   * 链路每一跳都自带信任锚: PoP 的 proxy_ssl_trusted_certificate、Gateway 的
#     ssl_client_certificate / ssl_trusted_certificate 都直接指向 ca/root-ca.crt。
#     mTLS 校验由这些配置完成, **与 macOS 钥匙串无关**。实测: 系统里一条信任
#     设置都没有时, verify-chain.sh 依然 31 项全绿。
#   * 所有脚本用 curl -k, 本来就不受系统信任影响。
# 装信任只解决一件事: 浏览器/裸 curl 打开 https://www.shop.localhost:8443 时
# 不再报"不受信任的颁发者", 让你直观看到"证书链完整, 只是根是自建 CA"。
#
# ---- 坑 1: 原脚本的报错就在这里 (-r trustAsRoot 对自签名根非法) ----
# Apple 对 -r 的语义(本 demo 实测):
#   trustRoot   : 该证书**本身就是根** -> 直接信任它           <- 自签名根用这个
#   trustAsRoot : 该证书**不是根**, 但要**当作**根来使用       <- 给中间 CA 用的
# ca/root-ca.crt 是自签名根(X509v3 Basic Constraints: critical CA:TRUE),
# 对它传 trustAsRoot 属于非法参数组合, SecTrustSettingsSetTrustSettings 直接
# 拒绝 => 就是你看到的 "One or more parameters passed to a function were not valid"。
# 顺带修一处: -p smime 是 S/MIME 邮件策略, 对纯 HTTPS demo 毫无意义, 改用 -p ssl(TLS 服务端策略)。
#
# ---- 坑 2: 用户域(不加 -d)的信任设置, 在 macOS 15 上对 TLS 无效 ----
# 实测: 不加 -d 时函数**成功返回**并写进用户域(dump-trust-settings 能看到 1 条
# 策略), 但 curl(SecureTransport)/Safari 依旧 verify=20 拒绝。未批准的用户域
# 设置不参与 TLS 判定。所以必须 -d + sudo 写**管理员域**。
#
# ---- 坑 3: 管理员域信任装好后仍是"待批准(pending)", 不点 GUI 就不生效 ----
# 实测: `sudo security add-trusted-cert -d ...` 只把信任设置**写进** System.keychain,
# `dump-trust-settings -d` 立刻看得到那条 "Shop Root CA", 但**此时 SecureTransport
# (Safari 和系统 curl 共用) 仍把这个根当不存在**: 裸 curl 报 verify=20, 浏览器仍
# "不安全"。要生效, 得在 钥匙串访问(Keychain Access) 里选 系统 keychain > 搜 "Shop
# Root CA" > 双击 > 信任(Trust) > 使用此证书 选"始终信任(Always trust)" > 关闭输密。
# 批准瞬间系统可能还会在 系统设置 > 证书 里再确认一次。判断是否真生效**只看不带
# -k 的 curl 翻没翻成 200**, 不靠 dump-trust-settings "看得到" 自我安慰 —— 看得到 ≠ 已批准。
#
# ---- 坑 4: 纯 HTTPS demo 的 policy 用 -p ssl, 不是 -p basic / -p smime ----
# smime 是 S/MIME 邮件签名策略, 对 TLS 无意义; basic 是"全策略"粗粒度。
# 服务端 TLS 走 ssl policy 最精确。
#
# 用法:
#   ./scripts/trust-ca.sh            # 安装 (sudo, 需输入一次密码)
#   ./scripts/trust-ca.sh --check    # 只看当前状态, 不改任何东西
#   ./scripts/trust-ca.sh --remove   # 撤销 (回到"浏览器告警但 demo 照常"的状态)
# ============================================================================
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root"

CRT="ca/root-ca.crt"
CN="Shop Root CA"
KCHAIN="/Library/Keychains/System.keychain"
ENTRY="https://www.shop.localhost:8443/"

[ -f "$CRT" ] || { echo "找不到 $CRT —— 先跑 ./scripts/run.sh 生成 PKI"; exit 1; }

# 知识点: curl -w 失败时自己就会打印 000, 所以兜底只能写在变量上, 别再 || echo 000
probe_entry() {  # 不带 -k: 真正的"系统信任是否生效"判据
  local out
  out="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$ENTRY" 2>/dev/null)"
  echo "${out:-000}"
}

show_state() {
  echo "--- 管理员域信任设置 ---"
  security dump-trust-settings -d 2>&1 || true
  echo "--- 用户域信任设置 ---"
  security dump-trust-settings 2>&1 || true
  echo "--- 不带 -k 访问 $ENTRY ---"
  local code; code="$(probe_entry)"
  if [ "$code" = "200" ]; then
    echo "  HTTP 200  => 系统信任已生效 (浏览器也不会再告警)"
  else
    echo "  HTTP $code => 系统信任未生效 (demo 不受影响, 脚本都用 -k)"
  fi
}

case "${1:-install}" in
  --check|-c)
    show_state
    ;;

  --remove|-r|remove|uninstall)
    # 知识点: security 里**没有** delete-trusted-cert 这个子命令(会报 unknown command)。
    #   撤销信任用 remove-trusted-cert(吃证书文件, -d 指定管理员域);
    #   delete-certificate 删的是**钥匙串里的证书条目**, 必须用 -c <CN> 或 -Z <hash> 定位,
    #   删 System.keychain 里的东西需要 sudo(否则 SecKeychainItemDelete: Write permissions error)。
    echo "1) 撤销用户域信任设置"
    security remove-trusted-cert "$CRT" 2>&1 || true
    echo "2) 撤销管理员域信任设置 (需要 sudo)"
    sudo security remove-trusted-cert -d "$CRT" 2>&1 || true
    echo "3) 从钥匙串移除证书条目本身 (需要 sudo; 不存在则跳过)"
    if security find-certificate -c "$CN" "$KCHAIN" >/dev/null 2>&1; then
      sudo security delete-certificate -c "$CN" -t "$KCHAIN" 2>&1 || \
        echo "  (删除失败, 可手动: 钥匙串访问.app 搜 \"$CN\")"
    else
      echo "  钥匙串里没有该证书, 跳过"
    fi
    echo "撤销后状态:"
    show_state
    echo "demo 依旧可访问: curl -k $ENTRY"
    ;;

  install|--install|"")
    echo "即将把 $CRT 装入 macOS 管理员信任 (需输入一次密码)"
    echo "证书: $(openssl x509 -in "$CRT" -noout -subject 2>/dev/null || true)"
    # -d            : 管理员 cert store(用户域对 TLS 无效, 见坑 2)
    # -r trustRoot  : 自签名根必须用 trustRoot, 用 trustAsRoot 会报参数非法(见坑 1)
    # -p ssl        : TLS 服务端策略(纯 HTTPS demo; 别用 smime/basic, 见坑 4)
    # -k            : 写入 System.keychain
    sudo security add-trusted-cert -d -r trustRoot -p ssl -k "$KCHAIN" "$CRT"

    echo "命令返回 0, 但这条信任此刻仍是'待批准(pending)' —— 系统信任还不会生效(见坑 3)。"
    echo "裸 curl 现在多半仍是 000/verify=20, 这是正常的, 下一步在 GUI 批准它:"
    echo "  钥匙串访问(Keychain Access) > 左侧'系统' keychain > 搜 \"Shop Root CA\""
    echo "  > 双击 > 展开'信任(Trust)' > '使用此证书'选[始终信任] > 关闭并输密码"
    echo "批准瞬间系统可能再在 系统设置 > 证书 里确认一次。批准后实测(不带 -k):"
    code="$(probe_entry)"
    if [ "$code" = "200" ]; then
      echo "  ✔ HTTP 200 —— 信任已生效, 现在可以直接: open $ENTRY"
    else
      echo "  HTTP $code —— 信任尚未生效。请检查是否有待批准的弹窗, 或按下面任一方式收尾:"
      echo "    a) 打开【系统设置 > 证书】, 批准/确认 \"$CN\" 后重跑: $0 --check"
      echo "    b) 不想动系统信任(推荐, 最省事): 浏览器点“高级 > 继续访问”即可,"
      echo "       命令行用 curl -k $ENTRY —— demo 与证书校验都不受影响"
      echo "    c) 只给 curl 用, 不碰钥匙串: curl --cacert $CRT $ENTRY  (实测可通)"
      echo "    d) Firefox 用自己的证书库, 系统信任对它无效: 设置 > 隐私与安全 >"
      echo "       证书 > 认证机构 > 导入 $CRT"
    fi
    ;;

  *)
    echo "用法: $0 [--check | --remove]   (不带参数 = 安装)"; exit 1
    ;;
esac
