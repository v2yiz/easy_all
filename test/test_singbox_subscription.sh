#!/usr/bin/env bash
# sing-box 完整 JSON 订阅：八产物渲染、节点与策略组映射、排除提示、候选校验。
# 用户视角：只通过模式渲染入口与产物断言；真实核心存在时（CI 设置 SINGBOX_BIN）额外跑核心校验。
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd)"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/easy-all-singbox-sub.XXXXXX")
trap 'rm -rf -- "${TMP_DIR}"' EXIT

fail() {
    printf 'not ok - %s\n' "$*" >&2
    exit 1
}
assert_equal() {
    local label=$1 expected=$2 actual=$3
    [[ "${expected}" == "${actual}" ]] \
        || fail "${label}: expected <${expected}> but got <${actual}>"
}
assert_contains() {
    local label=$1 text=$2 expected=$3
    [[ "${text}" == *"${expected}"* ]] || fail "${label}: missing <${expected}>"
}
assert_not_contains() {
    local label=$1 text=$2 unexpected=$3
    [[ "${text}" != *"${unexpected}"* ]] || fail "${label}: unexpected <${unexpected}>"
}
assert_file_mode() {
    local label=$1 expected=$2 file=$3 actual
    actual=$(ls -ld -- "${file}" | awk '{print $1}' | sed 's/[^drwx-]//g')
    [[ "${actual}" == "${expected}" ]] \
        || fail "${label}: expected mode ${expected} but got ${actual}"
}

for syntax_file in lib/singbox-subscription.sh lib/singbox-runtime.sh \
    lib/runtime-core.sh lib/caddy-runtime.sh; do
    bash -n "${ROOT_DIR}/${syntax_file}" || fail "语法校验失败：${syntax_file}"
done

VLESS_UUID="11111111-2222-4111-8111-111111111111"
VLESS_PATH="/vless-abcdef123456"
REALITY_UUID="22222222-3333-4444-8555-666666666666"
REALITY_PBK="q1w2e3r4t5y6u7i8o9p0asdfghjklzxcvbnm1234567"
# 模式 3 服务端私钥：固定 32 字节示例值，只用于断言它绝不进入客户端订阅。
REALITY_PRIV="$(printf 'A%.0s' {1..32} | base64 | tr '+/' '-_' | tr -d '=\n')"
REALITY_SID="ab12cd34"
ORIGIN_SECRET="origin-secret-do-not-leak"
# 聚合节点：1 个可用 Reality，其余分别为关闭 MLKEM 的 Reality、xhttp 与 mieru。
AGGREGATION_NODES_FIXTURE=$(jq -cn --arg uuid "${REALITY_UUID}" --arg pbk "${REALITY_PBK}" '[
    {type: "vless", name: "R-可用", host: "reality.example.com", port: 8443,
     security: "reality", network: "tcp", uuid: $uuid, sni: "reality.example.com",
     pbk: $pbk, sid: "ab12cd34", fp: "chrome", supportX25519Mlkem768: true,
     udp: true, optional: true},
    {type: "vless", name: "R-仅TCP", host: "tcp-only.example.com", port: 443,
     security: "reality", network: "tcp", uuid: $uuid, sni: "tcp-only.example.com",
     pbk: $pbk, sid: "ab12cd34", fp: "chrome", supportX25519Mlkem768: true,
     udp: false, optional: false},
    # Reality 路径会过滤 X25519MLKEM768，这个节点验证 supportX25519Mlkem768=false 不被排除。
    {type: "vless", name: "R-无MLKEM", host: "old-reality.example.com", port: 443,
     security: "reality", network: "tcp", uuid: $uuid, sni: "old-reality.example.com",
     pbk: $pbk, sid: "ab12cd34", fp: "chrome", supportX25519Mlkem768: false,
     udp: true, optional: false},
    {type: "vless", name: "X-xhttp", host: "xhttp.example.com", port: 443,
     security: "tls", network: "xhttp", uuid: $uuid, sni: "xhttp.example.com",
     path: "/xhttp", mode: "stream-up", fp: "chrome",
     xhttpUplinkHttpMethod: "POST", xhttpNoGrpcHeader: false, udp: true, optional: false},
    {type: "mieru", name: "M-mieru", host: "mieru.example.com", port: 8964,
     username: "easyall", password: "mieru-pass-1234", transport: "TCP",
     multiplexing: "MULTIPLEXING_LOW", mtu: 1400, udp: true, optional: false},
    {type: "vless", name: "R-怪指纹", host: "odd.example.com", port: 443,
     security: "reality", network: "tcp", uuid: $uuid, sni: "odd.example.com",
     pbk: $pbk, sid: "ab12cd34", fp: "chromium", supportX25519Mlkem768: true,
     udp: true, optional: false}
]')

# 订阅配置校验/派生：Profile 常量是 readonly，每次在独立 bash 里加载。
normalize_config() { # $1=订阅配置 JSON -> stdout 规范化结果（stderr 原样透出）
    bash -c '
        set -Eeuo pipefail
        source "$1/profiles/reality-cloudfront.sh"
        normalize_subscription_config "$2" "[]"
    ' _ "${ROOT_DIR}" "$1"
}
derive_edge_address() { # $1=订阅配置 JSON -> stdout CF_EDGE_ADDRESS
    bash -c '
        set -Eeuo pipefail
        source "$1/profiles/reality-cloudfront.sh"
        apply_local_aggregation_config "$2" "[]" || exit 1
        printf "%s" "${CF_EDGE_ADDRESS}"
    ' _ "${ROOT_DIR}" "$1"
}
reject_config() { # $1=订阅配置 JSON -> stdout 为错误输出；非法时返回非零
    normalize_config "$1" 2>&1
}

# 每个模式都在独立 bash 里渲染：Profile 常量是 readonly，不能在同一进程内切换。
render_mode() { # $1=profile $2=输出目录（$3=可选的 cdnEdgeAddress）
    local profile=$1 out=$2 edge=${3:-}
    mkdir -p "${out}/runtime" "${out}/subs"
    (
        export RUNTIME_TMP="${out}/runtime"
        export EASY_ALL_STATE_DIR_OVERRIDE="${out}/state"
        export EASY_ALL_CERT_DIR_OVERRIDE="${out}/certs"
        export SINGBOX_CONFIG="${out}/config.json"
        export CADDY_CONFIG="${out}/Caddyfile"
        export EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${out}/subs"
        export CAMOUFLAGE_DIR="${out}/camouflage"
        # shellcheck source=/dev/null
        source "${ROOT_DIR}/profiles/${profile}.sh"
        CF_ZONE=example.com
        VPS_PUBLIC_IPV4=203.0.113.10
        SUB_DOWNLOAD_NAME=EASY_ALL
        ALLOWED_TOKENS='{"owner":"token-abcdefgh"}'
        SUB_DOWNLOAD_NAME=EASY_ALL
        CLOUDFLARE_ZONE_ID=zoneid
        SUBSCRIPTION_MODE=deploy
        if state_protocol_has_direct_entry "${PROTOCOL}"; then
            DIRECT_DOMAIN=direct.example.com
            DIRECT_NODE_NAME="🇺🇸直连"
        fi
        if state_protocol_has_reality_entry "${PROTOCOL}"; then
            VLESS_UUID=${VLESS_UUID}
            REALITY_PRIVATE_KEY=${REALITY_PRIV}
            REALITY_PUBLIC_KEY=${REALITY_PBK}
            REALITY_SHORT_ID=${REALITY_SID}
        fi
        if state_protocol_has_cdn_entry "${PROTOCOL}"; then
            CF_NODE_DOMAIN=cf.example.com
            CF_NODE_PREFIX="🇺🇸CF"
            VLESS_UUID=${VLESS_UUID}
            VLESS_PATH=${VLESS_PATH}
        fi
        if state_protocol_uses_cloudfront "${PROTOCOL}"; then
            CF_ORIGIN_DOMAIN=origin.example.com
            SUBSCRIPTION_DOMAIN=cf.example.com
            ORIGIN_HEADER_SECRET=${ORIGIN_SECRET}
            CDN_TRAFFIC_PROTECTION_GB=985
            AWS_CLOUDFRONT_DISTRIBUTION_ID=EDFDVBD6EXAMPLE
            AWS_CLOUDFRONT_DOMAIN=d111111abcdef8.cloudfront.net
            AWS_ACM_CERTIFICATE_ARN=arn:aws:acm:us-east-1:123456789012:certificate/x
        fi
        if [[ "${PROTOCOL}" == "reality-cloudflare" ]]; then
            CLOUDFLARE_ORIGIN_RULESET_ID=rs
            CLOUDFLARE_ORIGIN_RULE_ID=rule
        fi
        cdn_derive_runtime_fields || exit 1
        local names
        names=$(cdn_local_node_names)
        SUBSCRIPTION_CONFIG=$(jq -cn --argjson tokens "${ALLOWED_TOKENS}" \
            --argjson nodes "${AGGREGATION_NODES_FIXTURE}" --arg edge "${edge}" \
            '{allowedTokens: $tokens, nodes: $nodes}
             + (if $edge != "" then {cdnEdgeAddress: $edge} else {} end)')
        apply_local_aggregation_config "${SUBSCRIPTION_CONFIG}" "${names}" || exit 1
        render_subscription_files "${out}/subs"
    )
}

# --- 模式 3：八产物与策略组 ---------------------------------------------------
out="${TMP_DIR}/reality-cloudfront-full"
render_log="${TMP_DIR}/reality-cloudfront-full.log"
render_mode reality-cloudfront "${out}" >"${render_log}" 2>&1 || {
    cat "${render_log}" >&2
    fail "模式 3 订阅渲染失败"
}
default_json="${out}/subs/singbox.json"
all_json="${out}/subs/singbox-all.json"

for artifact in base64.txt mihomo.yaml mihomo-ios.yaml singbox.json \
    base64-all.txt mihomo-all.yaml mihomo-ios-all.yaml singbox-all.json; do
    [[ -s "${out}/subs/${artifact}" ]] || fail "缺少订阅产物：${artifact}"
done
# 默认精简模板 mihomo.yaml 对齐 easy_x：全平台关闭 tcp-concurrent 与 sniffer（满足 iOS 50 MiB 红线）。
grep -q '^tcp-concurrent: false$' "${out}/subs/mihomo.yaml" \
    || fail "mihomo.yaml 未关闭 tcp-concurrent"
grep -q '^tcp-concurrent: false$' "${out}/subs/mihomo-ios.yaml" \
    || fail "mihomo-ios.yaml 未关闭 tcp-concurrent"
if grep -q 'sniffer:' "${out}/subs/mihomo-ios.yaml"; then
    fail "mihomo-ios.yaml 仍保留 sniffer 段"
fi
assert_file_mode "sing-box 订阅权限" "-rw-------" "${default_json}"
assert_file_mode "sing-box all 订阅权限" "-rw-------" "${all_json}"
jq -e . "${default_json}" >/dev/null || fail "singbox.json 不是有效 JSON"

tags() { jq -c '[.outbounds[].tag]' "$1"; }
assert_equal "outbounds 顺序" \
    '["PROXY","DIRECT","🇺🇸直连","🇺🇸CF","R-可用","R-仅TCP","R-无MLKEM"]' "$(tags "${all_json}")"
assert_equal "默认订阅不含 optional 聚合节点" \
    '["PROXY","DIRECT","🇺🇸直连","🇺🇸CF","R-仅TCP","R-无MLKEM"]' "$(tags "${default_json}")"
assert_equal "PROXY 成员顺序（直连、CDN、聚合）" \
    '["🇺🇸直连","🇺🇸CF","R-可用","R-仅TCP","R-无MLKEM"]' \
    "$(jq -c '.outbounds[] | select(.tag == "PROXY") | .outbounds' "${all_json}")"
assert_equal "PROXY 默认选择直连节点" '"🇺🇸直连"' \
    "$(jq -c '.outbounds[] | select(.tag == "PROXY") | .default' "${all_json}")"
assert_not_contains "不生成 AUTO 组" "$(tags "${all_json}")" "AUTO"
assert_not_contains "不生成虚假 CDN-FALLBACK" "$(tags "${all_json}")" "CDN-FALLBACK"
assert_equal "route 默认出口" '"PROXY"' "$(jq -c '.route.final' "${default_json}")"

# 本机节点参数
assert_equal "Reality 节点字段" \
    "vless direct.example.com 443 ${VLESS_UUID} xtls-rprx-vision direct.example.com ${REALITY_PBK} ${REALITY_SID} chrome xudp" \
    "$(jq -r '.outbounds[] | select(.tag == "🇺🇸直连") |
        "\(.type) \(.server) \(.server_port) \(.uuid) \(.flow) \(.tls.server_name) \(.tls.reality.public_key) \(.tls.reality.short_id) \(.tls.utls.fingerprint) \(.packet_encoding)"' "${default_json}")"
assert_equal "VLESS WS 节点字段" \
    "vless cf.example.com 443 ${VLESS_UUID} ws ${VLESS_PATH} cf.example.com xudp" \
    "$(jq -r '.outbounds[] | select(.tag == "🇺🇸CF") |
        "\(.type) \(.server) \(.server_port) \(.uuid) \(.transport.type) \(.transport.path) \(.transport.headers.Host) \(.packet_encoding)"' "${default_json}")"
assert_equal "Reality 节点字段" \
    "vless reality.example.com 8443 ${REALITY_UUID} xtls-rprx-vision reality.example.com ${REALITY_PBK} ab12cd34 chrome xudp" \
    "$(jq -r '.outbounds[] | select(.tag == "R-可用") |
        "\(.type) \(.server) \(.server_port) \(.uuid) \(.flow) \(.tls.server_name) \(.tls.reality.public_key) \(.tls.reality.short_id) \(.tls.utls.fingerprint) \(.packet_encoding)"' "${all_json}")"

# udp=false 的节点必须限制承载：sing-box 侧用 network="tcp" 表达，且不得再带 xudp 编码。
assert_equal "udp=false 节点只承载 TCP" 'tcp null' \
    "$(jq -r '.outbounds[] | select(.tag == "R-仅TCP") | "\(.network) \(.packet_encoding // "null")"' "${default_json}")"

# 不支持的节点只排除出 JSON，并给出名称与原因。
assert_contains "排除提示包含 xhttp 节点" "$(<"${render_log}")" "X-xhttp（xhttp 传输）"
assert_contains "排除提示包含 mieru 节点" "$(<"${render_log}")" "M-mieru（mieru 协议）"
assert_contains "排除提示包含不受支持的客户端指纹" "$(<"${render_log}")" \
    "R-怪指纹（客户端指纹不受支持）"
assert_contains "排除提示给出数量" "$(<"${render_log}")" "sing-box 订阅排除 3 个聚合节点"
assert_not_contains "JSON 不含 xhttp 节点" "$(tags "${all_json}")" "X-xhttp"
assert_not_contains "JSON 不含 mieru 节点" "$(tags "${all_json}")" "M-mieru"
# Reality 客户端强制走经典 X25519（过滤 MLKEM），所以该字段不影响可用性，节点必须保留。
assert_contains "关闭 MLKEM 的 Reality 节点仍在 JSON 里" "$(tags "${all_json}")" "R-无MLKEM"
assert_equal "Reality 节点不写曲线偏好" '[]' \
    "$(jq -c '[.outbounds[] | select(.tag == "R-无MLKEM") | .tls.curve_preferences // empty]' "${default_json}")"
assert_not_contains "JSON 不含指纹不受支持的节点" "$(tags "${all_json}")" "R-怪指纹"
assert_not_contains "JSON 不含源站密钥" "$(<"${all_json}")" "${ORIGIN_SECRET}"

# DNS 与分流规则必须随订阅下发
assert_equal "route.rule_set 数量" "16" \
    "$(jq -r '.route.rule_set | length' "${default_json}")"
assert_equal "dns final" '"dns-proxy"' "$(jq -c '.dns.final' "${default_json}")"
# sing-box 1.14 拒绝把 DNS 的 detour 指向空 direct 出口（启动即 FATAL）：直连只能用默认出口表达。
assert_equal "只有境外 DoH 带 detour" '["dns-proxy","dns-proxy-2"]' \
    "$(jq -c '[.dns.servers[] | select(.detour != null) | .tag]' "${default_json}")"
assert_equal "境外 DoH detour 指向 PROXY" '["PROXY","PROXY"]' \
    "$(jq -c '[.dns.servers[] | select(.tag == "dns-proxy" or .tag == "dns-proxy-2") | .detour]' "${default_json}")"
# 对齐 Mihomo 的双源 nameserver：国内 AliDNS（IP 直连）+ DNSPod（域名），境外 1.1.1.1 + 8.8.8.8。
# 另有纯 IP DNSPod DoH（1.12.12.12）专作 default_domain_resolver，不参与双源竞速。
assert_equal "国内/境外 DoH 各有两个源" '["223.5.5.5","doh.pub","1.12.12.12","1.1.1.1","8.8.8.8"]' \
    "$(jq -c '[.dns.servers[] | select(.type == "https") | .server]' "${default_json}")"
# 先剥掉可选的 :port 再判 IP：带端口的 DoH 域名（如 doh.pub:443）不是 IP，同样必须带引导解析器。
assert_equal "域名型 DoH 带引导解析器" '[["doh.pub","dns-bootstrap"]]' \
    "$(jq -c '[.dns.servers[] | select(.server != null and (.server | sub(":[0-9]+$"; "") | test("^[0-9.]+$|:") | not)) | [.server, .domain_resolver]]' "${default_json}")"
assert_equal "规则集 HTTP 客户端不带空 direct detour" '[{"tag":"ruleset-direct"}]' \
    "$(jq -c '.http_clients' "${default_json}")"
assert_equal "dns 策略 ipv4_only" '"ipv4_only"' "$(jq -c '.dns.strategy' "${default_json}")"
# 反向映射让只带真实 IP 的连接仍能按域名分流，对应 Mihomo 模板的 force-dns-mapping / parse-pure-ip。
assert_equal "DNS 反向映射开启" 'true' "$(jq -c '.dns.reverse_mapping' "${default_json}")"
assert_equal "TUN 与 mixed 入口" '["mixed-in","tun-in"]' \
    "$(jq -c '[.inbounds[].tag]' "${default_json}")"
# DIRECT 直连必须用本地解析：route.default_domain_resolver 是节点引导解析器，
# sing-box 的传输级解析不经过 dns.rules，用引导解析器查局域网域名只会得到 NXDOMAIN。
assert_equal "DIRECT 出口使用本地解析" '"dns-local"' \
    "$(jq -c '.outbounds[] | select(.tag == "DIRECT") | .domain_resolver' "${default_json}")"
# 节点出口用腾讯云 DNSPod 纯 IP DoH 引导（自身不需要解析器）：阿里云 223.5.5.5 对部分节点域名返回 SERVFAIL，
# 蜂窝网络下明文 UDP 53 也易被拦截或返回 SERVFAIL。
assert_equal "节点出口沿用引导解析器" '"dns-dnspod"' \
    "$(jq -c '.route.default_domain_resolver' "${default_json}")"
# DNS 规则顺序（对齐 Mihomo nameserver-policy）：私有/本地 → 模式覆盖 → 代理集合 → 国内集合（含 Fake-IP 例外）→ Fake-IP。
# 国内分组（direct/cn）用双源并行竞速（race respond）；境外代理分组（global/proxy）用顺序主备：
# 主源返回 NOERROR 立即应答，不触发备源冷启动拨号（避免走代理时备源反复在 ~200ms 被 cancel），主源失败再回退备源。
# 代理集合必须早于国内集合与 Fake-IP 例外：services.googleapis.cn 命中 .cn，mtalk.google.com 命中 Fake-IP 例外，
# 两者都属于代理集合、必须用代理 DNS 解析（禁 Fake-IP 不等于改用国内 DNS）。
# 直连/全局的 DNS 覆盖排在私有与认证门户之后：局域网解析在任何模式下都不变。
assert_equal "DNS 规则 tag 顺序" \
    'private-fallback ^[^.]+$ captive-portal clash_mode=direct clash_mode=global proxy-services fakeip-exceptions A' \
    "$(jq -r '[.dns.rules[] | select(.action != "respond" and ((.tag // "-a") | endswith("-a"))) | (if .clash_mode then "clash_mode=\(.clash_mode)" elif .rule_set then .rule_set[0] elif .domain_regex then .domain_regex[0] else .query_type[0] end)] | join(" ")' "${default_json}")"
assert_equal "模式覆盖的 DNS 服务器" \
    '[["direct","dns-cn"],["direct","dns-cn-2"],["global","dns-proxy"],["global","dns-proxy-2"]]' \
    "$(jq -c '[.dns.rules[] | select(.clash_mode != null) | [.clash_mode, .server]]' "${default_json}")"
assert_equal "国内集合合并为一组并含全部国内/例外集合" \
    '["fakeip-exceptions","wechat-services","steam-download","apple-cn-fallback","geosite-apple-cn","direct-services","geosite-cn","geosite-geolocation-cn"]' \
    "$(jq -c '[.dns.rules[] | select(.tag == "cn-a") | .rule_set] | .[0]' "${default_json}")"
# 每个 evaluate 标签都有「NOERROR 应答 + 任意应答兜底」两条 respond，且国内组带 race、代理组不带 race。
assert_equal "DNS 双源分组的应答规则完整" 'true' \
    "$(jq -r '. as $c | [$c.dns.rules[] | select(.action == "evaluate") | .tag] as $tags
        | all($tags[]; . as $t
            | (if ($t | startswith("direct-") or startswith("cn-")) then true else null end) as $expect_race
            | ([$c.dns.rules[] | select(.action == "respond" and .match_response == $t
                and .race == $expect_race and .response_rcode == "NOERROR")] | length) == 1
            and ([$c.dns.rules[] | select(.action == "respond" and .match_response == $t
                and .race == null and .response_rcode == null)] | length) == 1)
        and all($c.dns.rules[] | select(.action == "respond") | .match_response;
                . as $t | $tags | index($t) != null)' "${default_json}")"
# 双源不能退化成同源：每组两条 evaluate 分别指向两个不同的服务器。
assert_equal "双源分组各自指向两个源" \
    '[["direct-a","dns-cn"],["direct-b","dns-cn-2"],["global-a","dns-proxy"],["global-b","dns-proxy-2"],["proxy-a","dns-proxy"],["proxy-b","dns-proxy-2"],["cn-a","dns-cn"],["cn-b","dns-cn-2"]]' \
    "$(jq -c '[.dns.rules[] | select(.action == "evaluate") | [.tag, .server]]' "${default_json}")"
# NOERROR 应答必须排在兜底应答之前，且代理组主源的 NOERROR 应答必须排在备源 evaluate 之前（确保顺序主备）。
assert_equal "每组 NOERROR 应答先于兜底应答且代理组为顺序主备" 'true' \
    "$(jq -r '
        [.dns.rules | to_entries[]] as $r
        | all($r[] | select(.value.action == "evaluate" and .value.tag != null) | .value.tag;
              . as $tag
              | ([$r[] | select(.value.match_response == $tag and .value.response_rcode == "NOERROR") | .key] | first) as $ok
              | ([$r[] | select(.value.match_response == $tag and .value.response_rcode == null) | .key] | first) as $fallback
              | $ok != null and $fallback != null and $ok < $fallback)
        and all(["global", "proxy"][];
              . as $p
              | ([$r[] | select(.value.match_response == ($p + "-a") and .value.response_rcode == "NOERROR") | .key] | first) as $a_ok
              | ([$r[] | select(.value.action == "evaluate" and .value.tag == ($p + "-b")) | .key] | first) as $b_eval
              | $a_ok != null and $b_eval != null and $a_ok < $b_eval)
    ' "${default_json}")"
assert_equal "全部 evaluate 规则均带超时封顶（国内与代理主源 3s、代理备源 2s）" \
    '[["direct-a","3s"],["direct-b","3s"],["global-a","3s"],["global-b","2s"],["proxy-a","3s"],["proxy-b","2s"],["cn-a","3s"],["cn-b","3s"]]' \
    "$(jq -c '[.dns.rules[] | select(.action == "evaluate") | [.tag, .timeout]]' "${default_json}")"
assert_contains "geosite-private 进入直连规则" \
    '["private-fallback","geosite-private"]' \
    "$(jq -c '[.route.rules[] | select(.rule_set != null and .outbound == "DIRECT") | .rule_set][0]' "${default_json}")"
assert_equal "TUN 地址、MTU、栈与自动路由" "198.19.0.1/30 1500 system true hijack" \
    "$(jq -r '.inbounds[] | select(.tag == "tun-in") | "\(.address[0]) \(.mtu) \(.stack) \(.auto_route) \(.dns_mode)"' "${default_json}")"
# 对齐 Mihomo：私网、CGNAT（Tailscale/ZeroTier）、链路本地与组播不进 TUN，漏进来的私网/CGNAT/链路本地也直连。
# ip_is_private 不含 100.64/10 与 169.254/16，所以两者靠 ip_cidr 规则补上。
assert_equal "TUN 不接管私网、CGNAT、链路本地与组播" \
    '["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","169.254.0.0/16","100.64.0.0/10","224.0.0.0/4"]' \
    "$(jq -c '.inbounds[] | select(.tag == "tun-in") | .route_exclude_address' "${default_json}")"
assert_equal "fakeip-exceptions 覆盖推送、内网穿透与异地组网后缀" 'true' \
    "$(jq -r '
        [.route.rule_set[] | select(.tag == "fakeip-exceptions") | .rules[].domain_suffix[]] as $s
        | ["push.apple.com","oray.com","orayimg.com","tailscale.com","tailscale.io"]
        | all(. as $k | ($s | index($k)) != null)
    ' "${default_json}")"
assert_equal "CGNAT 与链路本地直连规则排在 ip_is_private 之后" \
    '["ip_is_private","100.64.0.0/10","169.254.0.0/16"]' \
    "$(jq -c '[.route.rules[] | if .ip_is_private == true then "ip_is_private" elif (.ip_cidr // [] | index("100.64.0.0/10")) != null then .ip_cidr[] else empty end]' "${default_json}")"
assert_equal "CGNAT 与链路本地规则出口" '["DIRECT"]' \
    "$(jq -c '[.route.rules[] | select(.ip_cidr != null and (.ip_cidr | index("100.64.0.0/10")) != null) | .outbound]' "${default_json}")"
# 对齐官方客户端示例：只嗅探 TUN 的 TCP 的 HTTP/TLS，不嗅探 QUIC（嗅探要解析握手，只会给 UDP 首包白加等待与内存开销）。
# 不包含 mixed 入站：本地 127.0.0.1:1080 的域名已由 SOCKS5/HTTP CONNECT 给出，再嗅探只会给非 Web 协议白加 300ms。
# 端口不设上限：核心只内置跳过邮件端口（25/465/587/143/993/110/995），其余服务端先发协议仍要等满 300ms。
assert_equal "嗅探只作用于 TUN 且不限端口" \
    '{"inbound":["tun-in"],"network":["tcp"],"action":"sniff","sniffer":["http","tls"],"timeout":"300ms"}' \
    "$(jq -c '.route.rules[] | select(.action == "sniff")' "${default_json}")"
# 仅针对走 PROXY 的流量拒绝 UDP/443（QUIC），强迫回退 HTTP/2 over TCP，
# 避免代理 TCP 隧道内 QUIC-over-TCP 拥塞冲突；所有 DIRECT 流量完整放行 UDP/443。
assert_equal "route.rules 含前置代理集合与尾部兜底两条 UDP/443 拒绝规则" \
    '[{"network":["udp"],"port":[443],"rule_set":["geosite-google","proxy-services"],"action":"reject"},{"network":["udp"],"port":[443],"action":"reject"}]' \
    "$(jq -c '[.route.rules[] | select(.action == "reject" and ((.port // []) | index(443)) != null)]' "${default_json}")"
assert_equal "前置代理 UDP/443 拒绝排在 captive-portal 之后且早于 proxy-services" 'true' \
    "$(jq -r '
        (.route.rules | map((.rule_set // []) | index("captive-portal") != null) | index(true)) as $cap
        | (.route.rules | map(.action == "reject" and ((.port // []) | index(443)) != null and (.rule_set != null)) | index(true)) as $quic
        | (.route.rules | map(((.rule_set // []) | index("proxy-services") != null) and .outbound == "PROXY") | index(true)) as $proxy
        | $cap != null and $quic != null and $proxy != null and $cap < $quic and $quic < $proxy
    ' "${default_json}")"
assert_equal "不再保留冗余的 google-quic-fallback 集合" '0' \
    "$(jq -r '[.route.rule_set[] | select(.tag == "google-quic-fallback")] | length' "${default_json}")"
assert_equal "尾部兜底 UDP/443 拒绝紧跟 geoip-cn(DIRECT) 之后" \
    '[["geoip-cn"],{"network":["udp"],"port":[443],"action":"reject"}]' \
    "$(jq -c '[.route.rules[-2].rule_set, .route.rules[-1]]' "${default_json}")"
# Clash API 只放行内置直连的两个面板域名（仅 https：明文 http 面板在局域网里可被中间人注入脚本，
# 而这两个面板域名走直连，注入的脚本又能借 CORS 调本机 API）。
assert_equal "Clash API 限定来源" \
    '["https://clash.razord.top","https://yacd.haishan.me"]' \
    "$(jq -c '.experimental.clash_api.access_control_allow_origin' "${default_json}")"
# 仅靠来源白名单不够：面板要能从公网页面调到本机 API，就必须开启私网访问许可，这一条是安全契约的一部分。
assert_equal "Clash API 开启私网访问许可" 'true' \
    "$(jq -c '.experimental.clash_api.access_control_allow_private_network' "${default_json}")"
assert_equal "Clash API 仅本地监听且不设 secret" \
    '127.0.0.1:9090 null' \
    "$(jq -r '.experimental.clash_api | "\(.external_controller) \(.secret)"' "${default_json}")"
assert_equal "Fake-IP 网段为隔离后的 RFC 2544 子网" '"198.19.128.0/17"' \
    "$(jq -c '.dns.servers[] | select(.type == "fakeip") | .inet4_range' "${default_json}")"
# 跨模板 CIDR 重叠校验：确保 sing-box Fake-IP 与自身 TUN 地址及全部 Mihomo 模板 fake-ip-range 互不重叠。
assert_equal "sing-box Fake-IP 与 TUN 及全部 Mihomo fake-ip-range 无 CIDR 重叠" 'ok' \
    "$(python3 - "${default_json}" "${ROOT_DIR}"/templates/mihomo*.yaml <<'PY'
import ipaddress, json, re, sys

sb = json.load(open(sys.argv[1], encoding='utf-8'))
fakeip_cidr = next(s['inet4_range'] for s in sb['dns']['servers'] if s.get('type') == 'fakeip')
tun_cidrs = next(i['address'] for i in sb['inbounds'] if i.get('tag') == 'tun-in')
fakeip_net = ipaddress.ip_network(fakeip_cidr, strict=False)
for addr in tun_cidrs:
    if fakeip_net.overlaps(ipaddress.ip_network(addr, strict=False)):
        raise SystemExit(f'fakeip {fakeip_cidr} overlaps tun {addr}')
for path in sys.argv[2:]:
    text = open(path, encoding='utf-8').read()
    m = re.search(r'^\s*fake-ip-range:\s*([^\s#]+)', text, re.M)
    if not m:
        raise SystemExit(f'missing fake-ip-range in {path}')
    mihomo_net = ipaddress.ip_network(m.group(1), strict=False)
    if fakeip_net.overlaps(mihomo_net):
        raise SystemExit(f'fakeip {fakeip_cidr} overlaps {path} {m.group(1)}')
print('ok')
PY
)"
assert_equal "规则集下载走显式 HTTP 客户端" '"ruleset-direct"' \
    "$(jq -c '.route.default_http_client' "${default_json}")"
# 内联后缀不写前导点：锁定核心按「裸域 + 各级子域」匹配（等价 Mihomo `+.`），带点只匹配子域。
assert_equal "内联后缀不写前导点" '0' \
    "$(jq -r '[.route.rule_set[] | select(.type == "inline") | .rules[] | .domain_suffix[]? | select(startswith("."))] | length' "${default_json}")"
assert_equal "wechat-services 覆盖裸域 wechat.com" 'true' \
    "$(jq -r 'any(.route.rule_set[] | select(.tag == "wechat-services") | .rules[].domain_suffix[]; . == "wechat.com")' "${default_json}")"
assert_equal "steam-download 覆盖裸域 steamcontent.com" 'true' \
    "$(jq -r 'any(.route.rule_set[] | select(.tag == "steam-download") | .rules[].domain_suffix[]; . == "steamcontent.com")' "${default_json}")"
# 裸域、子域与相似域名的匹配结果取自锁定核心本身，不由模板形状推断。
if [[ -x "${SINGBOX_BIN:-}" ]]; then
    jq '{version: 3, rules: [.route.rule_set[]
            | select(.tag == "wechat-services" or .tag == "steam-download") | .rules[]]}' \
        "${default_json}" >"${TMP_DIR}/inline-rule-set.json"
    while IFS='|' read -r probe expected; do
        matched=no
        # 匹配与不匹配都退出 0（仅在 stdout 打印命中规则），非零退出说明核心报错。
        probe_out=$("${SINGBOX_BIN}" rule-set match "${TMP_DIR}/inline-rule-set.json" "${probe}" 2>&1) \
            || fail "锁定核心匹配 ${probe} 执行失败：${probe_out}"
        [[ -z "${probe_out}" ]] || matched=yes
        assert_equal "锁定核心匹配 ${probe}" "${expected}" "${matched}"
    done <<'PROBES'
wechat.com|yes
mp.weixin.qq.com|yes
notwechat.com|no
steamcontent.com|yes
cdn.steamcontent.com|yes
notsteamcontent.com|no
PROBES
fi

# --- 模式 1–6：没有 AUTO 组，PROXY 默认选首个本机节点 ------------------------
# 模式 1/2 没有直连入口，成员里不得出现直连节点；模式 3/4 的首成员是直连节点。
while IFS='|' read -r profile expected_default has_direct; do
    mode_out="${TMP_DIR}/${profile}"
    render_mode "${profile}" "${mode_out}" >"${mode_out}.log" 2>&1 || {
        cat "${mode_out}.log" >&2
        fail "${profile} 订阅渲染失败"
    }
    mode_json="${mode_out}/subs/singbox.json"
    assert_not_contains "${profile} 不生成 AUTO" "$(tags "${mode_json}")" "AUTO"
    assert_equal "${profile} PROXY 默认选择首个本机节点" "\"${expected_default}\"" \
        "$(jq -c '.outbounds[] | select(.tag == "PROXY") | .default' "${mode_json}")"
    if [[ "${has_direct}" == "no" ]]; then
        assert_equal "${profile} PROXY 成员不含直连节点" "false" \
            "$(jq -r '.outbounds[] | select(.tag == "PROXY") | .outbounds | index("🇺🇸直连") != null' "${mode_json}")"
        assert_equal "${profile} outbounds 不含直连节点" "false" \
            "$(jq -r '([.outbounds[].tag] | index("🇺🇸直连")) != null' "${mode_json}")"
    else
        assert_equal "${profile} PROXY 首成员是直连节点" '"🇺🇸直连"' \
            "$(jq -c '.outbounds[] | select(.tag == "PROXY") | .outbounds[0]' "${mode_json}")"
    fi
    assert_not_contains "${profile} 默认订阅不含 optional 节点" "$(tags "${mode_json}")" "R-可用"
    assert_contains "${profile} all 订阅包含 optional 节点" "$(tags "${mode_out}/subs/singbox-all.json")" "R-可用"
    # CDN 传输按 CDN 家族分流：模式 4（橙云）6 个固定大厂域 httpupgrade + urltest 组，CloudFront 保持单节点 ws。
    case "${profile}" in
    reality-cloudflare) mode_transport=httpupgrade ;;
    *) mode_transport=ws ;;
    esac
    if [[ "${mode_transport}" == "httpupgrade" ]]; then
        assert_equal "${profile} 固定大厂域节点传输" "httpupgrade cf.example.com" \
            "$(jq -r '.outbounds[] | select(.tag == "🇺🇸CF-Shopify") |
                "\(.transport.type) \(.transport.host)"' "${mode_json}")"
        assert_equal "${profile} 固定大厂域节点锁 ALPN http/1.1" '["http/1.1"]' \
            "$(jq -c '.outbounds[] | select(.tag == "🇺🇸CF-Shopify") | .tls.alpn' "${mode_json}")"
        assert_equal "${profile} 橙云 urltest 组包含 6 个固定大厂域" '6' \
            "$(jq -r '.outbounds[] | select(.tag == "🇺🇸CF" and .type == "urltest") | .outbounds | length' "${mode_json}")"
        assert_equal "${profile} 橙云 urltest 组周期与容差" '5m 150' \
            "$(jq -r '.outbounds[] | select(.tag == "🇺🇸CF" and .type == "urltest") | "\(.interval) \(.tolerance)"' "${mode_json}")"
        assert_contains "${profile} Mihomo 开启 v2ray-http-upgrade" \
            "$(<"${mode_out}/subs/mihomo.yaml")" "v2ray-http-upgrade: true"
    else
        assert_equal "${profile} 本机 CDN 节点不限 ALPN" "null" \
            "$(jq -r '.outbounds[] | select(.tag == "🇺🇸CF") | .tls.alpn // null' "${mode_json}")"
        assert_not_contains "${profile} Mihomo 不写 v2ray-http-upgrade" \
            "$(<"${mode_out}/subs/mihomo.yaml")" "v2ray-http-upgrade"
    fi
    assert_contains "${profile} Base64 本机 CDN 传输" \
        "$(openssl base64 -d -A <<<"$(<"${mode_out}/subs/base64.txt")")" "type=${mode_transport}"
done <<'PROFILES'
reality-cloudfront|🇺🇸直连|yes
reality-cloudflare|🇺🇸直连|yes
cloudfront|🇺🇸CF|no
PROFILES

# --- 模式 3：Reality + CloudFront 双本地节点进入 JSON 订阅 -------------------
reality_out="${TMP_DIR}/reality-cloudfront"
render_mode reality-cloudfront "${reality_out}" >"${reality_out}.log" 2>&1 || {
    cat "${reality_out}.log" >&2
    fail "模式 3 订阅渲染失败"
}
reality_json="${reality_out}/subs/singbox.json"
assert_equal "模式 3 本机 Reality 节点字段" \
    "vless direct.example.com 443 ${VLESS_UUID} xtls-rprx-vision direct.example.com ${REALITY_PBK} ab12cd34 chrome xudp" \
    "$(jq -r '.outbounds[] | select(.tag == "🇺🇸直连") |
        "\(.type) \(.server) \(.server_port) \(.uuid) \(.flow) \(.tls.server_name) \(.tls.reality.public_key) \(.tls.reality.short_id) \(.tls.utls.fingerprint) \(.packet_encoding)"' "${reality_json}")"
assert_equal "模式 3 本机 CloudFront 节点字段" \
    "vless cf.example.com 443 ${VLESS_UUID} ws cf.example.com ${VLESS_PATH} xudp" \
    "$(jq -r '.outbounds[] | select(.tag == "🇺🇸CF") |
        "\(.type) \(.server) \(.server_port) \(.uuid) \(.transport.type) \(.tls.server_name) \(.transport.path) \(.packet_encoding)"' "${reality_json}")"
assert_equal "模式 3 两个本机节点按 Reality → CloudFront 顺序" \
    '["🇺🇸直连","🇺🇸CF"]' \
    "$(jq -c '[.outbounds[] | select(.tag == "🇺🇸直连" or .tag == "🇺🇸CF") | .tag]' "${reality_json}")"
assert_equal "模式 3 不写 PQ 开关" 'null' \
    "$(jq -c '.outbounds[] | select(.tag == "🇺🇸直连") | .tls.reality.support_x25519mlkem768 // null' "${reality_json}")"
assert_not_contains "模式 3 订阅不泄私钥" "$(<"${reality_json}")" "${REALITY_PRIV}"
assert_not_contains "模式 3 订阅不泄源站密钥" "$(<"${reality_json}")" "${ORIGIN_SECRET}"
assert_equal "模式 3 不生成 AnyTLS 节点" "0" \
    "$(jq -r '[.outbounds[] | select(.type == "anytls")] | length' "${reality_json}")"
assert_equal "模式 3 PROXY 默认选择 Reality 节点" '"🇺🇸直连"' \
    "$(jq -c '.outbounds[] | select(.tag == "PROXY") | .default' "${reality_json}")"

# --- 模式 4：Reality + CloudFlare 双本地节点进入 JSON 订阅 -------------------
reality_cf_out="${TMP_DIR}/reality-cloudflare"
render_mode reality-cloudflare "${reality_cf_out}" >"${reality_cf_out}.log" 2>&1 || {
    cat "${reality_cf_out}.log" >&2
    fail "模式 4 订阅渲染失败"
}
reality_cf_json="${reality_cf_out}/subs/singbox.json"
assert_equal "模式 4 本机 Reality 节点字段" \
    "vless direct.example.com 443 ${VLESS_UUID} xtls-rprx-vision direct.example.com ${REALITY_PBK} ${REALITY_SID} chrome xudp" \
    "$(jq -r '.outbounds[] | select(.tag == "🇺🇸直连") |
        "\(.type) \(.server) \(.server_port) \(.uuid) \(.flow) \(.tls.server_name) \(.tls.reality.public_key) \(.tls.reality.short_id) \(.tls.utls.fingerprint) \(.packet_encoding)"' "${reality_cf_json}")"
assert_equal "模式 4 固定大厂域 Shopify 节点字段" \
    "vless shops.myshopify.com 443 ${VLESS_UUID} httpupgrade cf.example.com ${VLESS_PATH} cf.example.com [\"http/1.1\"] xudp" \
    "$(jq -r '.outbounds[] | select(.tag == "🇺🇸CF-Shopify") |
        "\(.type) \(.server) \(.server_port) \(.uuid) \(.transport.type) \(.tls.server_name) \(.transport.path) \(.transport.host) \(.tls.alpn) \(.packet_encoding)"' "${reality_cf_json}")"
assert_equal "模式 4 PROXY 前两位为 Reality 与橙云 urltest 组" \
    '["🇺🇸直连","🇺🇸CF"]' \
    "$(jq -c '.outbounds[] | select(.tag == "PROXY") | .outbounds[0:2]' "${reality_cf_json}")"
assert_not_contains "模式 4 订阅不泄私钥" "$(<"${reality_cf_json}")" "${REALITY_PRIV}"
assert_equal "模式 4 不生成 AnyTLS 节点" "0" \
    "$(jq -r '[.outbounds[] | select(.type == "anytls")] | length' "${reality_cf_json}")"
assert_equal "模式 4 PROXY 默认选择 Reality 节点" '"🇺🇸直连"' \
    "$(jq -c '.outbounds[] | select(.tag == "PROXY") | .default' "${reality_cf_json}")"
assert_not_contains "模式 4 Mihomo 不含 anytls 节点" "$(<"${reality_cf_out}/subs/mihomo.yaml")" "type: anytls"
reality_cf_b64=$(openssl base64 -d -A <<<"$(<"${reality_cf_out}/subs/base64.txt")")
assert_contains "模式 4 Base64 同时含 Reality 与 httpupgrade" "${reality_cf_b64}" "security=reality"
assert_contains "模式 4 Base64 含橙云 httpupgrade 节点" "${reality_cf_b64}" "type=httpupgrade"
assert_contains "模式 4 Mihomo 开启 v2ray-http-upgrade" \
    "$(<"${reality_cf_out}/subs/mihomo.yaml")" "v2ray-http-upgrade: true"

# --- 候选校验拒绝错误配置 -----------------------------------------------------
validate_with_lib() {
    local file=$1
    bash -c '
        set -Eeuo pipefail
        source "$1/lib/log.sh"
        source "$1/lib/singbox-subscription.sh"
        SCRIPT_DIR="$1/lib"
        validate_singbox_subscription_config "$2"
    ' _ "${ROOT_DIR}" "${file}" 2>/dev/null
}

validate_with_lib "${default_json}" || fail "合法订阅必须通过候选校验"
jq '.route.final = "MISSING"' "${default_json}" >"${TMP_DIR}/bad-final.json"
validate_with_lib "${TMP_DIR}/bad-final.json" && fail "默认出口缺失必须校验失败"
jq '.outbounds[0].outbounds += ["NOT-EXIST"]' "${default_json}" >"${TMP_DIR}/bad-member.json"
validate_with_lib "${TMP_DIR}/bad-member.json" && fail "策略组成员缺失必须校验失败"
jq '.outbounds += [.outbounds[1]]' "${default_json}" >"${TMP_DIR}/dup-tag.json"
validate_with_lib "${TMP_DIR}/dup-tag.json" && fail "重复 outbound tag 必须校验失败"
jq 'del(.outbounds[] | select(.tag == "DIRECT"))' "${default_json}" >"${TMP_DIR}/no-direct.json"
validate_with_lib "${TMP_DIR}/no-direct.json" && fail "规则引用的出口缺失必须校验失败"
jq '.dns.rules[0].server = "missing-dns"' "${default_json}" >"${TMP_DIR}/bad-dns.json"
validate_with_lib "${TMP_DIR}/bad-dns.json" && fail "DNS 服务器引用缺失必须校验失败"
# dns.rules 引用了 route.rule_set 里不存在的 tag：结构校验就要拦下，不依赖真实核心。
jq '.route.rule_set |= map(if .tag == "fakeip-exceptions" then .tag = "renamed-rs" else . end)' \
    "${default_json}" >"${TMP_DIR}/bad-dns-ruleset.json"
validate_with_lib "${TMP_DIR}/bad-dns-ruleset.json" && fail "dns.rules 引用缺失必须校验失败"
# selector 默认出口、默认域名解析器与默认 HTTP 客户端都必须是已定义的引用。
jq '.outbounds[0].default = "NOT-EXIST"' "${default_json}" >"${TMP_DIR}/bad-selector-default.json"
validate_with_lib "${TMP_DIR}/bad-selector-default.json" && fail "selector 默认出口缺失必须校验失败"
jq '.route.default_domain_resolver = "missing-resolver"' "${default_json}" \
    >"${TMP_DIR}/bad-default-resolver.json"
validate_with_lib "${TMP_DIR}/bad-default-resolver.json" && fail "默认域名解析器缺失必须校验失败"
jq '.route.default_http_client = "missing-client"' "${default_json}" \
    >"${TMP_DIR}/bad-default-client.json"
validate_with_lib "${TMP_DIR}/bad-default-client.json" && fail "默认 HTTP 客户端缺失必须校验失败"
# 域名型（含带端口形式）DoH 缺 domain_resolver 必须校验失败：带端口的域名不能被冒号误判为 IP。
jq '.dns.servers += [{"type":"https","tag":"doh-domain","server":"doh.pub"}]' \
    "${default_json}" >"${TMP_DIR}/bad-domain-resolver.json"
validate_with_lib "${TMP_DIR}/bad-domain-resolver.json" && fail "域名型 DoH 缺引导解析器必须校验失败"
jq '.dns.servers += [{"type":"https","tag":"doh-domain-port","server":"doh.pub:443"}]' \
    "${default_json}" >"${TMP_DIR}/bad-domain-port.json"
validate_with_lib "${TMP_DIR}/bad-domain-port.json" && fail "带端口的域名型 DoH 缺引导解析器必须校验失败"
# 反向：IPv4 / IPv6 字面量（含显式端口）不需要引导解析器，不得被误杀。
jq '.dns.servers += [{"type":"https","tag":"doh-v4","server":"119.29.29.29","server_port":443}, {"type":"https","tag":"doh-v6","server":"2606:4700:4700::1111","server_port":443}]' \
    "${default_json}" >"${TMP_DIR}/ip-doh-servers.json"
validate_with_lib "${TMP_DIR}/ip-doh-servers.json" || fail "IP 型 DoH 不应要求引导解析器"
# 未被任何 respond 消费的 evaluate tag 是死配置（查询白做），结构校验要拦住。
jq '.dns.rules += [{"action":"evaluate","server":"dns-cn","tag":"orphan-evaluate"}]' \
    "${default_json}" >"${TMP_DIR}/orphan-evaluate.json"
validate_with_lib "${TMP_DIR}/orphan-evaluate.json" && fail "孤立 evaluate tag 必须校验失败"
# respond 引用未定义的 evaluate tag 同样是校验失败（现有断言的反向）。
jq '.dns.rules += [{"action":"respond","match_response":"no-such-tag"}]' \
    "${default_json}" >"${TMP_DIR}/dangling-match.json"
validate_with_lib "${TMP_DIR}/dangling-match.json" && fail "respond 引用未定义 evaluate tag 必须校验失败"

# 本机节点生成失败时整份候选发布失败，不留下 JSON。
out_missing="${TMP_DIR}/no-password"
mkdir -p "${out_missing}/subs"
if (
    export RUNTIME_TMP="${out_missing}/runtime"
    export EASY_ALL_CERT_DIR_OVERRIDE="${out_missing}/certs"
    export EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${out_missing}/subs"
    # shellcheck source=/dev/null
    source "${ROOT_DIR}/profiles/reality-cloudflare.sh"
    CF_ZONE=example.com
    SUB_DOWNLOAD_NAME=EASY_ALL
    ALLOWED_TOKENS='{"owner":"token-abcdefgh"}'
    SUBSCRIPTION_MODE=deploy
    DIRECT_DOMAIN=direct.example.com
    DIRECT_NODE_NAME="🇺🇸直连"
    CF_NODE_DOMAIN=cf.example.com
    CF_NODE_PREFIX="🇺🇸CF"
    VLESS_UUID="11111111-2222-4333-8444-555555555555"
    VLESS_PATH=/vless-0123456789ab
    REALITY_PRIVATE_KEY="${REALITY_PRIV}"
    REALITY_PUBLIC_KEY=""
    REALITY_SHORT_ID="${REALITY_SID}"
    AGGREGATION_NODES='[]'
    mkdir -p "${RUNTIME_TMP}" "${CERT_DIR}"
    render_subscription_files "${out_missing}/subs"
) >/dev/null 2>&1; then
    fail "缺少 Reality 公钥时渲染必须失败"
fi
[[ ! -e "${out_missing}/subs/singbox.json" ]] || fail "渲染失败不得留下 sing-box 订阅"

# --- cdnEdgeAddress：订阅配置顶层可选字段（design §3.1/§4.3、§11 第 4-7 项）------
cfg_base='{"allowedTokens":{"owner":"token-abcdefgh"},"nodes":[]}'
assert_equal "无字段输出逐字节不变" "${cfg_base}" "$(normalize_config "${cfg_base}")"
assert_equal "合法优选地址保留并小写化" \
    '{"allowedTokens":{"owner":"token-abcdefgh"},"nodes":[],"cdnEdgeAddress":"k2v8nq4zt6.cloudfront.182682.xyz"}' \
    "$(normalize_config '{"allowedTokens":{"owner":"token-abcdefgh"},"nodes":[],"cdnEdgeAddress":"K2V8NQ4ZT6.CloudFront.182682.XYZ"}')"
assert_equal "null 字段等价于缺失" "${cfg_base}" \
    "$(normalize_config '{"allowedTokens":{"owner":"token-abcdefgh"},"nodes":[],"cdnEdgeAddress":null}')"

# 每类非法值都必须被拒绝，且具体原因（cdnEdgeAddress）必须能从 stderr 看到。
while IFS= read -r edge_bad; do
    edge_err=$(reject_config "{\"allowedTokens\":{\"owner\":\"token-abcdefgh\"},\"nodes\":[],\"cdnEdgeAddress\":${edge_bad}}") \
        && fail "非法 cdnEdgeAddress 必须被拒绝：${edge_bad}"
    assert_contains "拒绝 ${edge_bad} 时报错含 cdnEdgeAddress" "${edge_err}" "cdnEdgeAddress"
done <<'EDGE_BAD'
"*"
"https://a.com"
"a.com:443"
"a.com/x"
""
"203.0.113.1"
"localhost"
"a..b"
EDGE_BAD
edge_label63=$(printf 'a%.0s' {1..63})
edge_label62=$(printf 'b%.0s' {1..62})
edge_too_long="${edge_label63}.${edge_label63}.${edge_label63}.${edge_label62}"
assert_equal "超长用例恰为 254 字符" "254" "${#edge_too_long}"
edge_err=$(reject_config "{\"allowedTokens\":{\"owner\":\"token-abcdefgh\"},\"nodes\":[],\"cdnEdgeAddress\":\"${edge_too_long}\"}") \
    && fail "超过 253 字符的 cdnEdgeAddress 必须被拒绝"
assert_contains "超长值报错含 cdnEdgeAddress" "${edge_err}" "cdnEdgeAddress"

edge_err=$(reject_config '{"allowedTokens":{"owner":"token-abcdefgh"},"nodes":[],"foo":1}') \
    && fail "多余顶层键必须被拒绝"
assert_contains "多余顶层键报错点明 cdnEdgeAddress 是合法键" "${edge_err}" "cdnEdgeAddress"
assert_not_contains "顶层键白名单文案不再写两个键" "${edge_err}" "两个键"

assert_equal "派生 CF_EDGE_ADDRESS 为小写值" "k2v8nq4zt6.cloudfront.182682.xyz" \
    "$(derive_edge_address '{"allowedTokens":{"owner":"token-abcdefgh"},"nodes":[],"cdnEdgeAddress":"K2V8NQ4ZT6.CloudFront.182682.XYZ"}')"
assert_equal "无字段时 CF_EDGE_ADDRESS 为空" "" "$(derive_edge_address "${cfg_base}")"

# 端到端：三种产物的连接地址换成优选域名，SNI / Host 仍是节点域名。
edge_out="${TMP_DIR}/reality-cloudfront-edge"
render_mode reality-cloudfront "${edge_out}" "k2v8nq4zt6.cloudfront.182682.xyz" >"${edge_out}.log" 2>&1 || {
    cat "${edge_out}.log" >&2
    fail "带 cdnEdgeAddress 的模式 3 订阅渲染失败"
}
for edge_artifact in singbox.json singbox-all.json; do
    assert_equal "优选地址替换 ${edge_artifact} 本机 CDN 节点" \
        "k2v8nq4zt6.cloudfront.182682.xyz cf.example.com cf.example.com" \
        "$(jq -r '.outbounds[] | select(.tag == "🇺🇸CF") |
            "\(.server) \(.tls.server_name) \(.transport.headers.Host)"' \
            "${edge_out}/subs/${edge_artifact}")"
done
for edge_artifact in mihomo.yaml mihomo-all.yaml; do
    assert_contains "优选地址替换 ${edge_artifact} 连接地址" \
        "$(<"${edge_out}/subs/${edge_artifact}")" 'server: "k2v8nq4zt6.cloudfront.182682.xyz"'
    assert_contains "优选地址不改 ${edge_artifact} servername" \
        "$(<"${edge_out}/subs/${edge_artifact}")" 'servername: "cf.example.com"'
done

# --- 非法 cdnEdgeAddress 不替换已发布订阅（验收条件 4：行为断言）-----------------
cp -R "${out}/subs" "${TMP_DIR}/published-before"
# 目标目录预置已发布产物：非法配置必须在写入前拒绝，目录内容不得变化。
cp -R "${out}/subs" "${TMP_DIR}/reject-subs"
edge_apply_err=$(
    RUNTIME_TMP="${TMP_DIR}/reject-runtime" \
    EASY_ALL_STATE_DIR_OVERRIDE="${TMP_DIR}/reject-state" \
    EASY_ALL_CERT_DIR_OVERRIDE="${TMP_DIR}/reject-certs" \
    EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${TMP_DIR}/reject-subs" \
        bash -c '
            set -Eeuo pipefail
            source "$1/profiles/reality-cloudfront.sh"
            cdn_apply_subscription_config "$2"
        ' _ "${ROOT_DIR}" \
        '{"allowedTokens":{"owner":"token-abcdefgh"},"nodes":[],"cdnEdgeAddress":"a.com:443"}' 2>&1
) && fail "非法 cdnEdgeAddress 必须被 cdn_apply_subscription_config 拒绝"
assert_contains "拒绝时 stderr 含 cdnEdgeAddress" "${edge_apply_err}" "cdnEdgeAddress"
diff -r "${TMP_DIR}/published-before" "${TMP_DIR}/reject-subs" >/dev/null \
    || fail "非法配置不得改动已发布订阅产物"

printf 'ok - sing-box 订阅测试通过（%s）\n' \
    "$([[ -x "${SINGBOX_BIN:-}" ]] && printf '含真实核心校验' || printf '仅结构校验')"
