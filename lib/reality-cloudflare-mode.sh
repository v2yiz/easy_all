#!/usr/bin/env bash

# 模式 4：VLESS Reality 直连入口（TCP 443，非 Reality 握手回落到回环 9443 伪装站）
#         + 橙云节点域名（Caddy 8443 回源，同时提供 VLESS HTTPUpgrade 与订阅）。
#
# Profile 契约（由 profiles/reality-cloudflare.sh 提供）：
#   CDN_PROFILE_KEY / CDN_EXPECTED_PROTOCOL / CDN_MODE_LABEL / CDN_ENTRY_SUMMARY /
#   CDN_INSTALL_PORTS / CDN_RECORD_COMMENT
# 与 CloudFront 模式相同的命令契约（install/apply/apply-cloud/edit-sub/renew-cert/
# show/status/uninstall/cleanup-partial），但没有任何 AWS 资源与 985GB 熔断。
#
# 固定 deploy：CF_NODE_DOMAIN 同时是回环 VLESS HTTPUpgrade 的站点、订阅域名与证书名，
# 直连与橙云两个节点都进入订阅。

# 公网验收重试次数/间隔；测试可经 *_OVERRIDE 缩短，生产默认不变。
readonly CDN_PUBLIC_ACCEPT_ATTEMPTS="${CDN_PUBLIC_ACCEPT_ATTEMPTS_OVERRIDE:-6}"
readonly CDN_PUBLIC_ACCEPT_SECONDS="${CDN_PUBLIC_ACCEPT_SECONDS_OVERRIDE:-10}"

# --- 状态派生与订阅 -----------------------------------------------------------

cdn_derive_runtime_fields() {
    [[ -n "${DIRECT_DOMAIN:-}" ]] || return 1
    # BACKEND 由 Profile 声明（模式 2/3/4 为 sing-box，模式 1/5 为 xray）：这里不硬编码覆写。
    BACKEND=${BACKEND:-sing-box}
    # 橙云节点域名同时是 transport Host、订阅域名与证书名；固定 deploy。
    [[ -n "${CF_NODE_DOMAIN:-}" ]] || return 1
    SUBSCRIPTION_MODE=deploy
    SUBSCRIPTION_DOMAIN=${CF_NODE_DOMAIN}
}

# 凭据只允许存在于内存：runtime-core 的 EXIT 钩子按该函数名回收 API 请求头。
# 与 cloudflare-mode.sh 同义：状态回滚失败保留 RUNTIME_TMP 时，Bearer Token 不留在目录里。
clear_profile_credentials() {
    unset CLOUDFLARE_API_TOKEN 2>/dev/null || true
    rm -f -- "${RUNTIME_TMP}/cloudflare-api-headers" "${RUNTIME_TMP}/cloudflare-api-payload" \
        2>/dev/null || true
}

# 订阅 Token 与聚合节点用于节点输出，不需要 Caddy 就绪。
cdn_config_ready() {
    cdn_validate_local_node_names || return 1
    cdn_sync_config_tokens || return 1
    cdn_apply_subscription_config "${SUBSCRIPTION_CONFIG:-}" >/dev/null 2>&1
}

# --- 安装输入 -----------------------------------------------------------------

collect_direct_install_inputs() {
    CF_ZONE=$(normalize_domain "$(prompt_value 'Cloudflare 根 Zone（如 example.com）' "${CF_ZONE:-}")")
    validate_domain "${CF_ZONE}" || die "Cloudflare Zone 无效：${CF_ZONE}"
    # 先把所有域名问完（模式 4 多一个 CDN 节点域名），再把两个节点名排在一起。
    collect_direct_domain
    collect_direct_cdn_domain
    collect_direct_node_name
    collect_direct_cdn_node_name
    VLESS_PATH=$(normalize_vless_path "${VLESS_PATH:-}")
    validate_vless_path "${VLESS_PATH}" || die "VLESS 路径无效：${VLESS_PATH}"
    VLESS_UUID=${VLESS_UUID:-$(cat /proc/sys/kernel/random/uuid 2>/dev/null || (
        # 没有 /proc 时也必须产出 RFC 4122 v4 UUID（validate_uuid 要求版本 4、变体 8/9/a/b）。
        u=$(openssl rand -hex 16 2>/dev/null) || exit 1
        printf '%s-%s-4%s-8%s-%s\n' "${u:0:8}" "${u:8:4}" "${u:13:3}" "${u:17:3}" "${u:20:12}"
    ))}
    validate_uuid "${VLESS_UUID}" || die "VLESS_UUID 无效"
    SUB_DOWNLOAD_NAME=$(normalize_sub_download_name \
        "$(prompt_value 'Mihomo 下载文件名（不含 .yaml）' "${SUB_DOWNLOAD_NAME:-${DEFAULT_SUB_DOWNLOAD_NAME}}")")
    cdn_derive_runtime_fields || die "运行时字段派生失败：缺少直连域名或 CDN 节点域名"
    # Token 收集/校验/持久化是各模式共用的（lib/cf-dns.sh）：下一进程可直接复用已存值。
    if runtime_uses_xray; then
        # 模式 5 的橙云链路靠 Request Header Transform Rule 注入源站守卫头，
        # XHTTP 回源还依赖 Zone 级 gRPC（本工具只读校验，不代改全区设置）。
        cloudflare_collect_api_token 'Cloudflare API Token（Zone 只读 + DNS 编辑 + Zone Settings 只读 + Transform Rules 编辑）'
        info "请确认已在 Cloudflare 面板开启 Network -> gRPC（XHTTP 回源依赖）；本工具不会自动修改该设置"
    else
        cloudflare_collect_api_token 'Cloudflare API Token（Zone 只读 + DNS 编辑 + Zone Settings 只读 + Origin Rules 编辑）'
    fi
    # Reality short_id 在输入阶段确定；keypair 依赖已安装的核心，留到 core 阶段生成。
    # 身份由 install_all 紧接着落盘。
    REALITY_SHORT_ID=${REALITY_SHORT_ID:-$(openssl rand -hex 8)}
    [[ "${REALITY_SHORT_ID}" =~ ^([0-9a-fA-F]{2}){1,8}$ ]] \
        || die "Reality short_id 无效：${REALITY_SHORT_ID}"
    # 模式 5 的源站守卫密钥先于云端写入落盘：续装直接沿用，不产生孤儿 Transform Rule。
    if runtime_uses_xray; then
        ORIGIN_HEADER_SECRET=${ORIGIN_HEADER_SECRET:-$(openssl rand -hex 24)}
        [[ "${ORIGIN_HEADER_SECRET}" =~ ^[A-Za-z0-9._~-]{16,128}$ ]] \
            || die "源站头密钥无效：ORIGIN_HEADER_SECRET"
    fi
    # 模式 4（直连 + 橙云）先问优选前缀，再问订阅配置。
    collect_cdn_edge_address
    SUBSCRIPTION_CONFIG=$(choose_subscription_config "${SUBSCRIPTION_CONFIG:-}") \
        || die "订阅配置无效：需包含 allowedTokens 与 nodes"
    apply_cdn_edge_prefix
    cdn_apply_subscription_config "${SUBSCRIPTION_CONFIG}" \
        || die "订阅配置无效：节点仅支持 vless reality/tcp、vless tls/xhttp 与 mieru"
    cdn_validate_install_owner_token
    if [[ -z "${VPS_PUBLIC_IPV4:-}" ]]; then
        VPS_PUBLIC_IPV4=$(detect_public_ipv4) || die "无法自动探测本机公网 IPv4"
    fi
}

# 模式 4 承载 HTTPUpgrade、模式 5 承载 XHTTP：节点域名同时作为订阅域名，必须是 Zone 一级子域名（默认边缘证书覆盖范围）。
# 域名与节点名分两步：域名先问（紧跟直连域名），节点名与直连节点名排在一起。
collect_direct_cdn_domain() {
    local prompt='CDN 节点域名（橙云代理，同时提供 HTTPUpgrade 节点与订阅）'
    runtime_uses_xray && prompt='CDN 节点域名（橙云代理，同时提供 XHTTP 节点与订阅）'
    CF_NODE_DOMAIN=$(normalize_domain "$(prompt_value \
        "${prompt}" "${CF_NODE_DOMAIN:-cf.${CF_ZONE}}")")
    validate_domain "${CF_NODE_DOMAIN}" || die "节点域名无效：${CF_NODE_DOMAIN}"
    [[ "${CF_NODE_DOMAIN}" == *".${CF_ZONE}" ]] \
        || die "节点域名必须属于 ${CF_ZONE}：${CF_NODE_DOMAIN}"
    [[ "${CF_NODE_DOMAIN%.${CF_ZONE}}" != *.* ]] \
        || die "节点域名必须是 ${CF_ZONE} 的一级子域名（如 cf.${CF_ZONE}）：${CF_NODE_DOMAIN}"
    [[ "${CF_NODE_DOMAIN}" != "${DIRECT_DOMAIN}" ]] \
        || die "节点域名必须与直连域名不同（直连是灰云 A，节点与订阅是橙云 A）"
}

collect_direct_cdn_node_name() {
    CF_NODE_PREFIX=$(prompt_value 'CDN 节点名（兼默认均载组名）' "${CF_NODE_PREFIX:-🇺🇸CF}")
    validate_node_name "${CF_NODE_PREFIX}" || die "节点名无效（1-64 字符，不能含控制字符）"
    # 最后一个判定正常时返回 1（未占用保留组名）：显式 return，避免调用方 errexit 中断。
    cdn_node_name_reserved "${CF_NODE_PREFIX}" && die "节点名不能使用保留组名：${CF_NODE_PREFIX}"
    return 0
}

# --- Cloudflare 资源 ----------------------------------------------------------

direct_ensure_zone_id() {
    cloudflare_collect_api_token
    if [[ -z "${CLOUDFLARE_ZONE_ID:-}" ]]; then
        CLOUDFLARE_ZONE_ID=$(cloudflare_lookup_parent_zone "${CF_ZONE}") \
            || die "Cloudflare 中没有 active Zone：${CF_ZONE}"
    fi
}

# 直连域名始终是灰云 A；订阅/节点域名（deploy）是橙云 A，回源走 Origin Rule。
direct_ensure_dns() {
    direct_ensure_zone_id
    info "配置直连解析（灰云 A）：${DIRECT_DOMAIN} -> ${VPS_PUBLIC_IPV4}"
    dns_ensure_record "${DIRECT_DOMAIN}" A "${VPS_PUBLIC_IPV4}" false
    if subscription_enabled; then
        info "配置节点/订阅解析（橙云 A）：${SUBSCRIPTION_DOMAIN} -> ${VPS_PUBLIC_IPV4}"
        dns_ensure_record "${SUBSCRIPTION_DOMAIN}" A "${VPS_PUBLIC_IPV4}" true
    fi
}

# 只对精确 http.host 生效的回源端口覆盖；ruleset/rule ID 落 state 供删改复用。
direct_ensure_origin_rule() {
    local ids ruleset_id rule_id
    subscription_enabled || return 0
    direct_ensure_zone_id
    ids=$(cloudflare_ensure_origin_rule "${CLOUDFLARE_ZONE_ID}" "${SUBSCRIPTION_DOMAIN}" 8443) \
        || die "创建/更新 Cloudflare Origin Rule 失败；未建立订阅回源"
    ruleset_id=$(printf '%s\n' "${ids}" | sed -n '1p')
    rule_id=$(printf '%s\n' "${ids}" | sed -n '2p')
    [[ -n "${ruleset_id}" && -n "${rule_id}" ]] \
        || die "Cloudflare 未返回 Origin Rule 的 ruleset/rule ID"
    CLOUDFLARE_ORIGIN_RULESET_ID=${ruleset_id}
    CLOUDFLARE_ORIGIN_RULE_ID=${rule_id}
}

direct_remove_origin_rule() {
    [[ -n "${CLOUDFLARE_ORIGIN_RULESET_ID:-}" && -n "${CLOUDFLARE_ORIGIN_RULE_ID:-}" ]] \
        || return 0
    local zone_id=${CLOUDFLARE_ZONE_ID:-}
    [[ -n "${zone_id}" ]] \
        || zone_id=$(cloudflare_lookup_parent_zone "${CF_ZONE}" || true)
    [[ -n "${zone_id}" ]] || { warn "缺少 Zone ID；跳过 Origin Rule 清理"; return 1; }
    cloudflare_remove_origin_rule "${zone_id}" "${CLOUDFLARE_ORIGIN_RULESET_ID}" \
        "${CLOUDFLARE_ORIGIN_RULE_ID}"
}

# 模式 5：橙云边缘给精确 http.host 注入 X-Easy-All-Origin-Key（取代 8443 回源端口覆盖）。
# 公网 443 与橙云回源共用同一端口，回源流量靠这条头与伪装流量区分。
direct_ensure_transform_rule() {
    local ids ruleset_id rule_id
    subscription_enabled || return 0
    direct_ensure_zone_id
    ids=$(cloudflare_ensure_transform_rule "${CLOUDFLARE_ZONE_ID}" "${SUBSCRIPTION_DOMAIN}" \
        "${ORIGIN_HEADER_SECRET}") \
        || die "创建/更新 Cloudflare Request Header Transform Rule 失败；未建立订阅回源"
    ruleset_id=$(printf '%s\n' "${ids}" | sed -n '1p')
    rule_id=$(printf '%s\n' "${ids}" | sed -n '2p')
    [[ -n "${ruleset_id}" && -n "${rule_id}" ]] \
        || die "Cloudflare 未返回 Transform Rule 的 ruleset/rule ID"
    CLOUDFLARE_TRANSFORM_RULESET_ID=${ruleset_id}
    CLOUDFLARE_TRANSFORM_RULE_ID=${rule_id}
}

direct_remove_transform_rule() {
    [[ -n "${CLOUDFLARE_TRANSFORM_RULESET_ID:-}" && -n "${CLOUDFLARE_TRANSFORM_RULE_ID:-}" ]] \
        || return 0
    local zone_id=${CLOUDFLARE_ZONE_ID:-}
    [[ -n "${zone_id}" ]] \
        || zone_id=$(cloudflare_lookup_parent_zone "${CF_ZONE}" || true)
    [[ -n "${zone_id}" ]] || { warn "缺少 Zone ID；跳过 Transform Rule 清理"; return 1; }
    cloudflare_remove_transform_rule "${zone_id}" "${CLOUDFLARE_TRANSFORM_RULESET_ID}" \
        "${CLOUDFLARE_TRANSFORM_RULE_ID}"
}

# --- 证书 ---------------------------------------------------------------------

# 证书由 runtime-core 的 DNS-01 路径分别签发：
#   - 主证书（easy_all lineage）只覆盖 DIRECT_DOMAIN（9443 伪装站 / 443 Reality，防 SAN 泄露 CF_NODE_DOMAIN）；
#   - 回源证书（easy_all-cdn lineage）只覆盖 CF_NODE_DOMAIN（8443 橙云回源）。
cdn_issue_certificate() {
    local force=${1:-0}
    local need_direct=0 need_cdn=0 direct_force=${force} cdn_force=${force}
    install -d -m 0700 "${CERT_DIR}"
    if [[ "${force}" == "1" ]] \
        || ! certificate_covers_exact_hosts "${CERT_FILE}" "${DIRECT_DOMAIN}" \
        || ! certificate_key_matches "${CERT_FILE}" "${KEY_FILE}" \
        || ! openssl x509 -in "${CERT_FILE}" -noout -checkend 2592000 >/dev/null 2>&1; then
        need_direct=1
    fi
    if [[ "${force}" == "1" ]] \
        || ! certificate_covers_exact_hosts "${CDN_CERT_FILE}" "${CF_NODE_DOMAIN}" \
        || ! certificate_key_matches "${CDN_CERT_FILE}" "${CDN_KEY_FILE}" \
        || ! openssl x509 -in "${CDN_CERT_FILE}" -noout -checkend 2592000 >/dev/null 2>&1; then
        need_cdn=1
    fi
    if ((need_direct == 0 && need_cdn == 0)); then
        certificate_verify
        certificate_cdn_verify
        return 0
    fi
    certbot_write_cloudflare_credentials
    if ((need_direct == 1)); then
        # 旧版合并证书同时覆盖 DIRECT_DOMAIN 与 CF_NODE_DOMAIN：缩容 SAN 时即使未临近到期
        # 也必须显式 --force-renewal，防止 Certbot 跳过重签留下串域 SAN。
        if [[ -s "${CERTBOT_LIVE_DIR}/fullchain.pem" ]] \
            && ! certificate_covers_exact_hosts "${CERTBOT_LIVE_DIR}/fullchain.pem" "${DIRECT_DOMAIN}"; then
            direct_force=1
        fi
        certbot_issue_certificate "${direct_force}"
        certificate_deploy "" 0 || die "Certbot 未生成仅覆盖直连域名的有效证书"
    else
        certificate_verify
    fi
    if ((need_cdn == 1)); then
        if [[ -s "${CERTBOT_CDN_LIVE_DIR}/fullchain.pem" ]] \
            && ! certificate_covers_exact_hosts "${CERTBOT_CDN_LIVE_DIR}/fullchain.pem" "${CF_NODE_DOMAIN}"; then
            cdn_force=1
        fi
        certbot_issue_cdn_certificate "${cdn_force}"
        certificate_deploy_cdn "" 0 || die "Certbot 未生成仅覆盖橙云节点域名的有效证书"
    else
        certificate_cdn_verify
    fi
}

# --- 运行配置与订阅渲染 -------------------------------------------------------

write_runtime_config() {
    local subscription_ok=0
    if subscription_enabled \
        && [[ "${CDN_SUBSCRIPTION_CORRUPT:-0}" == "0" ]] \
        && cdn_config_ready; then
        subscription_ok=1
    fi
    runtime_write_config 0 "${subscription_ok}"
}

build_node_links() {
    local extra entry suffix domain
    if runtime_uses_xray; then
        build_xray_reality_link
        printf '\n'
        build_xray_xhttp_link
        printf '\n'
        for entry in "${CLOUDFLARE_FIXED_EDGE_ENDPOINTS[@]}"; do
            suffix=${entry%%|*}
            domain=${entry#*|*}
            build_xray_xhttp_link "${domain}" "${CF_NODE_PREFIX}-${suffix}"
            printf '\n'
        done
    else
        build_reality_link
        printf '\n'
        build_vless_ws_link
        printf '\n'
        for entry in "${CLOUDFLARE_FIXED_EDGE_ENDPOINTS[@]}"; do
            suffix=${entry%%|*}
            domain=${entry#*|*}
            build_vless_ws_link "${domain}" "${CF_NODE_PREFIX}-${suffix}"
            printf '\n'
        done
    fi
    extra=$(aggregation_node_links)
    [[ -z "${extra}" ]] || printf '%s\n' "${extra}"
    return 0
}

build_mihomo_nodes() {
    local extra entry suffix domain
    if runtime_uses_xray; then
        build_mihomo_xray_reality_node
        printf '\n'
        for entry in "${CLOUDFLARE_FIXED_EDGE_ENDPOINTS[@]}"; do
            suffix=${entry%%|*}
            domain=${entry#*|*}
            build_mihomo_xray_xhttp_node "${domain}" "${CF_NODE_PREFIX}-${suffix}"
            printf '\n'
        done
    else
        build_mihomo_reality_node
        printf '\n'
        for entry in "${CLOUDFLARE_FIXED_EDGE_ENDPOINTS[@]}"; do
            suffix=${entry%%|*}
            domain=${entry#*|*}
            build_mihomo_ws_node "${domain}" "${CF_NODE_PREFIX}-${suffix}"
            printf '\n'
        done
    fi
    extra=$(aggregation_mihomo_nodes)
    [[ -z "${extra}" ]] || printf '%s\n' "${extra}"
    return 0
}

build_mihomo_proxy_names() {
    local extra group_name
    extra=$(aggregation_node_names) || extra='[]'
    group_name=$(cloudflare_cdn_group_name)
    jq -nr --arg direct "${DIRECT_NODE_NAME}" --arg group "${group_name}" --argjson extra "${extra}" \
        '([$direct, $group] + $extra)[] | "        - \(.|@json)"'
}

build_mihomo_proxy_groups() {
    cloudflare_render_mihomo_load_balance_group
}

direct_template_snapshot_file() {
    printf '%s/mihomo-template.yaml' "${STATE_DIR}"
}

RT_TEMPLATE_SNAPSHOT_PATH=$(direct_template_snapshot_file)

direct_prepare_subscription_template() {
    local snapshot
    snapshot=$(direct_template_snapshot_file)
    if [[ -n "${MIHOMO_TEMPLATE_SOURCE:-}" ]]; then
        MIHOMO_TEMPLATE_FILE=""
        prepare_mihomo_template
        return 0
    fi
    if [[ -s "${snapshot}" ]]; then
        MIHOMO_TEMPLATE_FILE=${snapshot}
        MIHOMO_TEMPLATE_TRUSTED=1
        prepare_mihomo_template
        return 0
    fi
    [[ "${MIHOMO_TEMPLATE_SNAPSHOT:-0}" != "1" ]] \
        || warn "Mihomo 模板快照缺失；已回退内置默认模板，自定义模板未保留"
    MIHOMO_TEMPLATE_FILE=""
    prepare_mihomo_template
}

direct_persist_subscription_template() {
    local snapshot temp
    [[ -n "${MIHOMO_TEMPLATE_FILE:-}" && -s "${MIHOMO_TEMPLATE_FILE}" ]] \
        || die "缺少可持久化的 Mihomo 模板"
    install -d -m 0700 "${STATE_DIR}"
    snapshot=$(direct_template_snapshot_file)
    if [[ "${MIHOMO_TEMPLATE_FILE}" != "${snapshot}" ]]; then
        temp=$(mktemp "${snapshot}.XXXXXX") || die "创建 Mihomo 模板快照暂存文件失败"
        cleanup_files+=("${temp}")
        install -m 0600 "${MIHOMO_TEMPLATE_FILE}" "${temp}" \
            || die "复制 Mihomo 模板快照失败"
        mv -f -- "${temp}" "${snapshot}" || die "原子替换 Mihomo 模板快照失败"
    fi
    MIHOMO_TEMPLATE_FILE=${snapshot}
    MIHOMO_TEMPLATE_SNAPSHOT=1
}

direct_write_subscriptions() {
    direct_prepare_subscription_template
    write_subscriptions
    direct_persist_subscription_template
}

# 六产物就绪判定：只渲染 Mihomo/Base64，不生成 sing-box JSON（JSON 故障不进流控门禁）。
direct_render_subscription_files() {
    direct_prepare_subscription_template
    render_mihomo_base64_files "$1"
}

refresh_runtime_subscription() {
    subscription_enabled || {
        save_state
        return 0
    }
    direct_write_subscriptions
    runtime_supports_singbox_subscription && validate_singbox_subscription_runtime
    save_state
    return 0
}

direct_subscription_artifacts_ready() {
    local render_dir name ready=1
    render_dir=$(mktemp -d "${RUNTIME_TMP}/subscription-ready.XXXXXX") || return 1
    cleanup_files+=("${render_dir}")
    if ! ( direct_render_subscription_files "${render_dir}" ) >/dev/null 2>&1; then
        ready=0
    fi
    if ((ready == 1)); then
        for name in base64.txt mihomo.yaml mihomo-ios.yaml \
            base64-all.txt mihomo-all.yaml mihomo-ios-all.yaml; do
            if [[ ! -f "${SUBSCRIPTION_DIR}/${name}" ]] \
                || ! cmp -s "${render_dir}/${name}" "${SUBSCRIPTION_DIR}/${name}"; then
                ready=0
                break
            fi
        done
    fi
    rm -rf -- "${render_dir}"
    ((ready == 1))
}

direct_subscription_ready() {
    subscription_enabled || return 0
    cdn_config_ready || return 1
    direct_subscription_artifacts_ready || return 1
    ( validate_subscription_runtime ) >/dev/null 2>&1
}

# --- 公网验收 -----------------------------------------------------------------

# 订阅经橙云 → Origin Rule 8443 → Caddy：公网 200/403 是链路与 strict 的二次证据（无 /easy_all-health）。
direct_public_subscription_ok() {
    local token body decoded status marker
    token=$(jq -r 'first(.[])' <<<"${ALLOWED_TOKENS:-[]}") || return 1
    [[ -n "${token}" && "${token}" != "null" ]] || return 1
    body=$(public_dns_curl --get --data-urlencode "token=${token}" \
        "https://${SUBSCRIPTION_DOMAIN}/subscribe") || return 1
    decoded=$(printf '%s' "${body}" | openssl base64 -d -A 2>/dev/null) || return 1
    while IFS= read -r marker; do
        [[ -n "${marker}" ]] || continue
        grep -Fq -- "${marker}" <<<"${decoded}" || return 1
    done < <(runtime_base64_markers)
    body=$(public_dns_curl --get --data-urlencode "token=${token}" \
        --data-urlencode 'flag=clash' "https://${SUBSCRIPTION_DOMAIN}/subscribe") || return 1
    while IFS= read -r marker; do
        [[ -n "${marker}" ]] || continue
        grep -Fq -- "${marker}" <<<"${body}" || return 1
    done < <(runtime_mihomo_markers)
    status=$(public_dns_curl -o /dev/null -w '%{http_code}' \
        --get --data-urlencode 'token=invalid' \
        "https://${SUBSCRIPTION_DOMAIN}/subscribe") || return 1
    [[ "${status}" == "403" ]]
}

# 模式 5 公网直连 443 的源站守卫行为验收：
# 缺头/错头时，经 Xray 透传回落只能看到伪装站——代理路径与订阅入口必须是伪装站的 404
# （不是 403/503），首页 200 且与磁盘伪装站逐字节一致，且全程不出现 Server 响应头。
direct_public_origin_guard_ok() {
    local path code camo_code headers_file body_file port
    port=$(caddy_reality_camouflage_port)
    headers_file="${RUNTIME_TMP}/public-guard.headers"
    body_file="${RUNTIME_TMP}/public-guard.body"
    # 缺头：代理路径、其子路径与订阅入口都只能命中伪装站路由。
    for path in "${VLESS_PATH}" "${VLESS_PATH}/probe" /subscribe; do
        code=$(public_dns_curl -o /dev/null -w '%{http_code}' \
            --resolve "${CF_NODE_DOMAIN}:443:${VPS_PUBLIC_IPV4}" \
            "https://${CF_NODE_DOMAIN}${path}") || return 1
        camo_code=$(curl --proto '=https' --noproxy '*' -sS \
            --connect-timeout 5 --max-time 20 -o /dev/null -w '%{http_code}' \
            --resolve "${DIRECT_DOMAIN}:${port}:127.0.0.1" \
            "https://${DIRECT_DOMAIN}:${port}${path}") || return 1
        [[ "${code}" == "${camo_code}" ]] || return 1
    done
    # 错头：守卫是精确等值比较，不是「有没有这个头」。
    code=$(public_dns_curl -o /dev/null -w '%{http_code}' \
        --resolve "${CF_NODE_DOMAIN}:443:${VPS_PUBLIC_IPV4}" \
        --header 'X-Easy-All-Origin-Key: easy-all-invalid-origin-key' \
        "https://${CF_NODE_DOMAIN}${VLESS_PATH}") || return 1
    [[ "${code}" == "404" ]] || return 1
    # 首页必须与磁盘伪装站逐字节一致，且不暴露 Server 头。
    code=$(public_dns_curl -D "${headers_file}" -o "${body_file}" -w '%{http_code}' \
        --resolve "${CF_NODE_DOMAIN}:443:${VPS_PUBLIC_IPV4}" \
        "https://${CF_NODE_DOMAIN}/") || return 1
    [[ "${code}" == "200" ]] || return 1
    ! grep -Eqi '^server:' "${headers_file}" || return 1
    ! grep -Eqi '^subscription-userinfo:' "${headers_file}" || return 1
    cmp -s "${body_file}" "${CAMOUFLAGE_DIR}/index.html" || return 1
    # 订阅路径不得泄露任何订阅标记（伪装站 404 是空响应）。
    public_dns_curl --resolve "${CF_NODE_DOMAIN}:443:${VPS_PUBLIC_IPV4}" \
        "https://${CF_NODE_DOMAIN}/subscribe" >"${body_file}" || return 1
    ! grep -Fq -- 'proxies:' "${body_file}" || return 1
    ! grep -Fq -- 'vless://' "${body_file}" || return 1
    return 0
}

direct_validate_public_runtime() {
    local attempt
    subscription_enabled || return 0
    wait_for_dns_a_record "${SUBSCRIPTION_DOMAIN}" "" public \
        || die "订阅域名尚未解析：${SUBSCRIPTION_DOMAIN}；请检查橙云 A 记录后重试"
    for ((attempt = 1; attempt <= CDN_PUBLIC_ACCEPT_ATTEMPTS; attempt++)); do
        if direct_public_subscription_ok; then
            if ! runtime_uses_xray; then
                return 0
            fi
            direct_public_origin_guard_ok && return 0
        fi
        ((attempt == CDN_PUBLIC_ACCEPT_ATTEMPTS)) || sleep "${CDN_PUBLIC_ACCEPT_SECONDS}"
    done
    if runtime_uses_xray; then
        die "订阅公网验收失败（已重试 ${CDN_PUBLIC_ACCEPT_ATTEMPTS} 次）：请确认 ${SUBSCRIPTION_DOMAIN} 为橙云 A、SSL 为 Full (strict)、Network -> gRPC 已开启、Request Header Transform Rule 已注入 X-Easy-All-Origin-Key；修复后执行 sudo easy_all apply-cloud"
    fi
    die "订阅公网验收失败（已重试 ${CDN_PUBLIC_ACCEPT_ATTEMPTS} 次）：请确认 ${SUBSCRIPTION_DOMAIN} 为橙云 A、SSL 为 Full (strict)、Origin Rule 回源 8443 已生效；修复后执行 sudo easy_all apply-cloud"
}

# --- 命令 ---------------------------------------------------------------------

show_node() {
    local extra
    collect_installed_state
    [[ "${CDN_SUBSCRIPTION_CORRUPT}" == "0" ]] \
        || warn "订阅配置损坏；节点列表可能不完整，请执行 sudo easy_all edit-sub"
    printf '\n协议: %s\n' "$(runtime_protocol_label)"
    printf '节点链接:\n'
    build_node_links
    printf '\nMihomo / Clash 节点配置:\n'
    build_mihomo_nodes
    printf '\n聚合节点（订阅内联）:\n'
    extra=$(aggregation_node_links 2>/dev/null || true)
    if [[ -n "${extra}" ]]; then
        printf '%s\n' "${extra}"
    else
        printf '无\n'
    fi
    printf '\n'
}

show_status() {
    local cert_enddate="" cdn_cert_enddate=""
    require_root
    collect_installed_state
    printf '模式: %s\n' "${CDN_MODE_LABEL}"
    printf '协议: %s\n' "$(runtime_protocol_label)"
    show_tcp_acceleration_status
    if runtime_uses_xray; then
        printf '直连域名: %s（VLESS Reality，TCP 443 公网；伪装站 127.0.0.1:9443）\n' "${DIRECT_DOMAIN}"
        show_ntp_sync_warning
        printf '节点/订阅域名: %s（橙云 A，默认回源公网 443；Caddy 127.0.0.1:9443 双站点同时提供 XHTTP 节点与订阅）\n' \
            "${SUBSCRIPTION_DOMAIN}"
        printf 'Transform Rule: ruleset %s / rule %s（边缘注入 X-Easy-All-Origin-Key）\n' \
            "${CLOUDFLARE_TRANSFORM_RULESET_ID:-未知}" "${CLOUDFLARE_TRANSFORM_RULE_ID:-未知}"
    else
        printf '直连域名: %s（VLESS Reality，TCP 443 公网；伪装站 127.0.0.1:9443）\n' "${DIRECT_DOMAIN}"
        show_ntp_sync_warning
        if subscription_enabled; then
            printf '节点/订阅域名: %s（橙云 A，Caddy 8443 仅 Cloudflare 回源段，同时提供 HTTPUpgrade 节点与订阅）\n' \
                "${SUBSCRIPTION_DOMAIN}"
            printf 'Origin Rule: ruleset %s / rule %s\n' \
                "${CLOUDFLARE_ORIGIN_RULESET_ID:-未知}" "${CLOUDFLARE_ORIGIN_RULE_ID:-未知}"
        else
            printf '订阅: 未部署（link；仅输出节点）\n'
        fi
    fi
    if [[ -s "${CERT_FILE}" ]]; then
        cert_enddate=$(openssl x509 -in "${CERT_FILE}" -noout -enddate 2>/dev/null | sed -n 's/^notAfter=//p')
        printf '直连证书到期: %s（覆盖 %s）\n' "${cert_enddate:-未知}" \
            "$(certificate_required_hosts | paste -sd, -)"
    else
        printf '直连证书: 缺失；请执行 sudo easy_all renew-cert\n'
    fi
    if [[ -s "${CDN_CERT_FILE}" ]]; then
        cdn_cert_enddate=$(openssl x509 -in "${CDN_CERT_FILE}" -noout -enddate 2>/dev/null | sed -n 's/^notAfter=//p')
        printf '橙云回源证书到期: %s（覆盖 %s）\n' "${cdn_cert_enddate:-未知}" \
            "$(certificate_cdn_required_hosts | paste -sd, -)"
    elif [[ -s "${CERT_FILE}" ]]; then
        printf '橙云回源证书: 暂沿用旧版共享证书；建议执行 sudo easy_all renew-cert 完成双证书 SAN 隔离\n'
    else
        printf '橙云回源证书: 缺失；请执行 sudo easy_all renew-cert\n'
    fi
    printf '%s: ' "$(runtime_proxy_label)"
    systemctl is-active --quiet "$(runtime_proxy_service)" 2>/dev/null \
        && printf 'active\n' || printf 'inactive\n'
    printf 'Caddy: '
    if subscription_enabled; then
        systemctl is-active --quiet "${CADDY_SERVICE}" 2>/dev/null \
            && printf 'active\n' || printf 'inactive\n'
    else
        printf '未部署（link）\n'
    fi
    if [[ "${CDN_SUBSCRIPTION_CORRUPT}" != "0" ]]; then
        printf '订阅: 配置损坏，当前不可用；请执行 sudo easy_all edit-sub\n'
    fi
}

cdn_commit_local_runtime() {
    register_easy_all_command
}

apply_easy_all() {
    require_root
    acquire_runtime_write_lock
    collect_installed_state
    cdn_require_valid_subscription
    if [[ -s "${CERT_FILE}" && ! -s "${CDN_CERT_FILE}" ]]; then
        warn "检测到旧版共享证书（尚未拆分独立橙云回源证书）；本次 apply 将暂沿用现用证书，建议随后执行 sudo easy_all renew-cert 完成双证书 SAN 隔离"
    fi
    snapshot_subscription_update
    configure_tcp_acceleration
    configure_ipv4_only
    configure_runtime_ufw
    write_runtime_config
    runtime_apply_runtime_services
    validate_protocol_runtime
    if subscription_enabled; then
        direct_write_subscriptions
        validate_subscription_runtime
        runtime_supports_singbox_subscription && validate_singbox_subscription_runtime
    fi
    save_state
    cdn_commit_local_runtime
    commit_subscription_update
    # 模式 4 恒有直连 TCP 443 入口：探测日志在最后一次 UFW reload 之后同步并强制重放。
    # 失败不回滚已提交的配置，但必须让命令非零退出，绝不能接着报成功。
    probe_log_enable_and_replay || return 1
    success "本机配置与订阅已应用；未修改 Cloudflare 云端资源"
}

apply_cloud_phase() {
    cloudflare_collect_api_token
    persist_cloudflare_token
    # 只读查询 Zone ID 必须先于 strict 校验（design §9）：首装输入只有 Zone 名称。
    direct_ensure_zone_id
    if subscription_enabled; then
        cloudflare_ensure_zone_ssl_strict
        if runtime_uses_xray; then
            # 模式 5 用 XHTTP（HTTP/2）而非 WebSocket：不预检 WebSockets 开关，
            # XHTTP 回源依赖的 Zone 级 gRPC 仍只在面板由用户开启（本工具只读不写）。
            info "XHTTP 回源依赖 Cloudflare Zone 的 Network -> gRPC 已在面板开启（本工具不自动修改全区设置）"
        else
            # 模式 4 的橙云节点走 HTTPUpgrade（握手仍发 Upgrade: websocket）：Zone 关闭 WebSockets 时链路必失败。
            cloudflare_ensure_zone_websockets_on
        fi
    fi
    direct_ensure_dns
    certbot_write_cloudflare_credentials
    cdn_issue_certificate
    if runtime_uses_xray; then
        direct_ensure_transform_rule
    else
        direct_ensure_origin_rule
    fi
}

apply_cloud_resources() {
    require_root
    acquire_runtime_write_lock
    collect_installed_state
    cdn_require_valid_subscription
    snapshot_subscription_update
    configure_tcp_acceleration
    configure_ipv4_only
    configure_runtime_ufw
    apply_cloud_phase
    persist_install_identity || die "无法落盘安装身份；已保留云端资源"
    write_runtime_config
    runtime_apply_runtime_services
    validate_protocol_runtime
    if subscription_enabled; then
        direct_write_subscriptions
        validate_subscription_runtime
        runtime_supports_singbox_subscription && validate_singbox_subscription_runtime
        direct_validate_public_runtime
    fi
    save_state
    cdn_commit_local_runtime
    commit_subscription_update
    probe_log_enable_and_replay || return 1
    success "本机配置、证书与 Cloudflare 资源已同步"
}

update_subscription() {
    (($# == 0)) || die "edit-sub 不接受额外参数"
    local raw_config="" caller_config=${SUBSCRIPTION_CONFIG:-} chosen_name=""
    local chosen_direct_name="" chosen_cf_name=""
    require_root
    # 交互输入先于写锁收集：edit-sub 停在提示上时，共享同一把排他锁的运行时任务会整段时间
    # 取不到锁。输入完成后再取锁并重新 load_state，按最新状态继续。
    collect_installed_state
    if [[ -t 0 ]]; then
        chosen_direct_name=$(prompt_value '直连节点名' "${DIRECT_NODE_NAME}")
        validate_node_name "${chosen_direct_name}" || die "直连节点名无效（1-64 字符，不能含控制字符）"
        cdn_node_name_reserved "${chosen_direct_name}" && die "直连节点名不能使用保留组名：${chosen_direct_name}"
        chosen_cf_name=$(prompt_value 'CDN 节点名（兼默认均载组名）' "${CF_NODE_PREFIX}")
        validate_node_name "${chosen_cf_name}" || die "节点名无效（1-64 字符，不能含控制字符）"
        cdn_node_name_reserved "${chosen_cf_name}" && die "节点名不能使用保留组名：${chosen_cf_name}"
        [[ "${chosen_direct_name}" != "${chosen_cf_name}" ]] || die "直连节点名与 CDN 节点名不能重复"
        chosen_name=$(normalize_sub_download_name \
            "$(prompt_value 'Mihomo 下载文件名（不含 .yaml）' "${SUB_DOWNLOAD_NAME}")")
        raw_config=$(choose_subscription_config "${SUBSCRIPTION_CONFIG:-}")
    else
        raw_config=${caller_config:-${SUBSCRIPTION_CONFIG:-}}
    fi
    # 提示已在锁外完成：这里给短暂等待，避免刚填完输入就撞上守卫的持锁窗口而整段丢弃。
    acquire_runtime_write_lock 30
    collect_installed_state
    [[ -z "${chosen_direct_name}" ]] || DIRECT_NODE_NAME=${chosen_direct_name}
    [[ -z "${chosen_cf_name}" ]] || CF_NODE_PREFIX=${chosen_cf_name}
    [[ -z "${chosen_name}" ]] || SUB_DOWNLOAD_NAME=${chosen_name}
    cdn_validate_local_node_names || die "本机节点名无效或重复"
    cdn_apply_subscription_config "${raw_config}" \
        || die "订阅配置无效：需包含 allowedTokens 与 nodes；节点仅支持 vless reality/tcp、vless tls/xhttp 与 mieru"
    CDN_SUBSCRIPTION_CORRUPT=0
    snapshot_subscription_update
    if subscription_enabled; then
        direct_write_subscriptions
        write_runtime_config
        runtime_reload_caddy
        validate_subscription_runtime
        runtime_supports_singbox_subscription && validate_singbox_subscription_runtime
    fi
    save_state
    commit_subscription_update
    show_subscription
    success "订阅已刷新"
}

renew_certificate() {
    local direct_label=Reality need_direct_issue=0 need_cdn_issue=0
    require_root
    acquire_runtime_write_lock
    collect_installed_state
    cloudflare_collect_api_token
    snapshot_subscription_update
    install_certbot_deploy_hook
    certbot_write_cloudflare_credentials
    if certificate_lineage_is_newer; then
        certificate_deploy "" 0 || die "部署已签发的新直连证书失败"
    else
        need_direct_issue=1
    fi
    if certificate_cdn_lineage_is_newer; then
        certificate_deploy_cdn "" 0 || die "部署已签发的新橙云回源证书失败"
    else
        need_cdn_issue=1
    fi
    if ((need_direct_issue == 1)); then
        certbot_issue_certificate 1
        certificate_deploy "" 0 || die "Certbot 未生成仅覆盖直连域名的有效证书"
    fi
    if ((need_cdn_issue == 1)); then
        certbot_issue_cdn_certificate 1
        certificate_deploy_cdn "" 0 || die "Certbot 未生成仅覆盖橙云节点域名的有效证书"
    fi
    certificate_verify
    certificate_cdn_verify
    write_runtime_config
    runtime_apply_runtime_services 1
    validate_protocol_runtime
    runtime_served_certificate_matches_disk \
        || die "本机 TLS 尚未使用新证书；已保留新 lineage，请修复后重试 renew-cert"
    if subscription_enabled; then
        validate_subscription_runtime
    fi
    save_state
    commit_subscription_update
    success "证书已更新（${direct_label} 与橙云回源已使用独立证书 lineage，SAN 已隔离）"
}

cdn_local_uninstall_common() {
    stop_maintenance_services || true
    stop_services
    reality_remove_camouflage_page
    remove_certbot_deploy_hook || true
    certificate_remove_lineage || true
    restore_platform_security_state || {
        warn "SSH 配置恢复失败；请通过服务商 Console 检查"
        return 1
    }
    restore_preinstall_firewall
    restore_preinstall_ipv6
    remove_probe_log \
        || { warn "回收 TCP 443 探测日志规则与单元失败；已保留本机状态与命令，修正后重试 uninstall"; return 1; }
    if ! remove_daily_reboot_schedule; then
        warn "卸载未完成：移除 easy_all 定时重启任务失败，本机状态与命令已保留；修正 root crontab 后重试 uninstall"
        return 1
    fi
    rm -f -- "${SINGBOX_SERVICE_FILE}" "${XRAY_SERVICE_FILE}" "${CADDY_SERVICE_FILE}" "${COMMAND_PATH}"
    systemctl daemon-reload >/dev/null 2>&1 || true
    rm -rf -- "${STATE_DIR}" "${SUBSCRIPTION_DIR}" \
        "${COMMAND_INSTALL_DIR}" "$(dirname -- "${SINGBOX_BIN}")" \
        "$(dirname -- "${XRAY_BIN}")" "$(dirname -- "${CADDY_BIN}")"
    rmdir "$(dirname -- "${SUBSCRIPTION_DIR}")" 2>/dev/null || true
}

cdn_print_cloud_inventory() {
    printf '云端资源清单：\n' >&2
    printf '  直连 A 记录（灰云）: %s -> %s\n' "${DIRECT_DOMAIN:-未知}" "${VPS_PUBLIC_IPV4:-未知}" >&2
    if subscription_enabled; then
        printf '  节点/订阅 A 记录（橙云）: %s -> %s\n' "${SUBSCRIPTION_DOMAIN:-未知}" \
            "${VPS_PUBLIC_IPV4:-未知}" >&2
        if runtime_uses_xray; then
            printf '  Transform Rule: %s / %s\n' "${CLOUDFLARE_TRANSFORM_RULESET_ID:-未知}" \
                "${CLOUDFLARE_TRANSFORM_RULE_ID:-未知}" >&2
        else
            printf '  Origin Rule: %s / %s\n' "${CLOUDFLARE_ORIGIN_RULESET_ID:-未知}" \
                "${CLOUDFLARE_ORIGIN_RULE_ID:-未知}" >&2
        fi
    fi
}

# 只删本工具创建的记录与规则：类型、注释、目标三者同时匹配才删。
direct_purge_cloud_resources() {
    local failed=0 host proxied records count id comment current current_proxied spec
    local -a pairs=()
    direct_ensure_zone_id || { warn "无法确定 Zone ID；跳过云端清理"; return 1; }
    pairs+=("${DIRECT_DOMAIN}|false")
    if subscription_enabled; then
        pairs+=("${SUBSCRIPTION_DOMAIN}|true")
    fi
    for spec in "${pairs[@]}"; do
        host=${spec%%|*}
        proxied=${spec#*|}
        [[ -n "${host}" ]] || continue
        records=$(cloudflare_record_list "${CLOUDFLARE_ZONE_ID}" A "${host}") \
            || { warn "查询 Cloudflare 记录失败：${host}"; failed=1; continue; }
        count=$(jq 'length' <<<"${records}")
        ((count == 0)) && continue
        if ((count > 1)); then
            warn "Cloudflare 存在 ${count} 条同名 A 记录，无法判断归属：${host}"
            failed=1
            continue
        fi
        id=$(jq -r '.[0].id' <<<"${records}")
        comment=$(jq -r '.[0].comment // empty' <<<"${records}")
        current=$(jq -r '.[0].content // empty' <<<"${records}")
        current_proxied=$(jq -r '.[0] | if has("proxied") then (.proxied | tostring) else "" end' <<<"${records}")
        if [[ "${comment}" != "${CDN_RECORD_COMMENT}" || "${current}" != "${VPS_PUBLIC_IPV4}" \
            || "${current_proxied}" != "${proxied}" ]]; then
            warn "Cloudflare ${host} 的 A 记录不是本链路创建的；保留"
            continue
        fi
        # 注释已在本工具安装时被改写：只有接管日志才能证明它原本属于第三方。
        if dns_record_taken_over "${host}"; then
            warn "Cloudflare ${host} 的 A 记录来自强制接管（原注释/指向见 $(dns_takeover_log_file)）；保留，如需删除请手工处理"
            continue
        fi
        (cloudflare_api_request DELETE "/zones/${CLOUDFLARE_ZONE_ID}/dns_records/${id}" >/dev/null) \
            || { warn "删除 Cloudflare 记录失败：${host}"; failed=1; }
    done
    if subscription_enabled; then
        if runtime_uses_xray; then
            (direct_remove_transform_rule) \
                || { warn "删除 Transform Rule 未完成"; failed=1; }
        else
            (direct_remove_origin_rule) \
                || { warn "删除 Origin Rule 未完成"; failed=1; }
        fi
    fi
    return "${failed}"
}

uninstall_all() {
    local answer cloud_failed=0
    require_root
    (($# == 0)) || die "uninstall 不支持参数：$*"
    [[ -f "${STATE_FILE}" || -d "${STATE_DIR}" ]] || die "easy_all 尚未安装"
    [[ ! -f "${STATE_FILE}" ]] || load_state
    if [[ "${FORCE:-0}" != "1" ]]; then
        [[ -t 0 ]] || die "非交互卸载必须显式设置 FORCE=1"
        if subscription_enabled; then
            if runtime_uses_xray; then
                read_bilingual '删除 easy_all 本机服务、状态和证书，以及 easy_all 创建的 Cloudflare DNS 与 Transform Rule？[y/N]:' answer
            else
                read_bilingual '删除 easy_all 本机服务、状态和证书，以及 easy_all 创建的 Cloudflare DNS 与 Origin Rule？[y/N]:' answer
            fi
        else
            read_bilingual '删除 easy_all 本机服务、状态和证书，以及 easy_all 创建的直连 A 记录？[y/N]:' answer
        fi
        [[ "${answer}" =~ ^[Yy]$ ]] || die "已取消"
    fi
    stop_maintenance_services || true
    acquire_runtime_write_lock "${UNINSTALL_LOCK_WAIT_OVERRIDE:-60}"
    [[ ! -f "${STATE_FILE}" ]] || load_state
    cdn_print_cloud_inventory
    printf '正在按上方清单尝试清理本工具创建的云端资源；因归属保护而未删除的条目会在下方点名。\n' >&2
    if (direct_purge_cloud_resources); then
        :
    else
        warn "云端资源清理未完成；本机卸载继续。请保存上方资源清单并手动处置；本机状态删除后无法再按本次安装状态重试清理"
        cloud_failed=1
    fi
    cdn_local_uninstall_common || return 1
    success "easy_all 本机内容已卸载；云端清理结果见上方输出"
    ((cloud_failed == 0)) || return 1
}

cleanup_partial_install() {
    local failed=0 path
    cleanup_partial_install_local || return 1
    remove_probe_log \
        || { warn "回收 TCP 443 探测日志规则与单元失败；已保留安装进度标记与状态，修正后重试 sudo easy_all cleanup-partial"; return 1; }
    reality_remove_camouflage_page
    remove_certbot_deploy_hook || true
    certificate_remove_lineage || true
    remove_daily_reboot_schedule || true
    for path in "${SINGBOX_SERVICE_FILE}" "${XRAY_SERVICE_FILE}" "${CADDY_SERVICE_FILE}" \
        "${COMMAND_PATH}" "${SUBSCRIPTION_DIR}" "${COMMAND_INSTALL_DIR}" \
        "$(dirname -- "${SINGBOX_BIN}")" "$(dirname -- "${XRAY_BIN}")" \
        "$(dirname -- "${CADDY_BIN}")"; do
        [[ -n "${path}" ]] || continue
        rm -rf -- "${path}" 2>/dev/null || { warn "删除残留失败：${path}"; failed=1; }
    done
    rmdir "$(dirname -- "${SUBSCRIPTION_DIR}")" 2>/dev/null || true
    systemctl daemon-reload >/dev/null 2>&1 || true
    if ((failed == 1)); then
        warn "业务残留未完全删除；已保留安装进度标记与安装前快照，修正权限/挂载后重试 sudo easy_all cleanup-partial"
        return 1
    fi
    cleanup_partial_install_files "${STATE_DIR}"
}

rollback_fresh_install() {
    warn "${CDN_MODE_LABEL} 模式首次安装未完成，正在回滚本机服务、UFW 与 crontab 配置（保留前置初始化：SWAP、系统依赖与 TCP/Skyline 加速）"
    if ! cleanup_partial_install; then
        cdn_print_cloud_inventory
        warn "本机回滚未完成；已保留安装进度标记与安装前快照（${BACKUP_DIR}）。修正权限/挂载后重试 sudo easy_all cleanup-partial，云端资源仍按设计保留"
        return 1
    fi
    cdn_print_cloud_inventory
    warn "本次已创建的 Cloudflare 记录/规则按设计保留；easy_all 命令已随回滚移除，确认不再使用后可执行 bash <(curl -fsSL https://raw.githubusercontent.com/v2yiz/easy_all/main/bootstrap.sh) purge-cloud --domain <域名>，或直接在 Cloudflare 控制台清理"
    install_progress_clear
}

# 首轮端口预检：端口一律按运行时派生，不写死模式编号。
cdn_prepare_install_ports() {
    # 模式 4：443 直连、8443 橙云回源（CF-only）、回环 10086 与 9443 伪装回环；
    # 模式 5：443 直连、回环 10086 与 9443（无 8443、无 CF-only 端口，空串由预检跳过）。
    prepare_fresh_install "$(runtime_public_tcp_ports)" "$(runtime_cloudflare_only_port)" \
        "$(runtime_cdn_loopback_port)" "$(caddy_reality_camouflage_port)"
}

install_all() {
    [[ -t 0 ]] || die "安装必须在交互终端中执行"
    require_root
    acquire_runtime_write_lock
    require_systemd
    check_platform
    [[ ! -f "${STATE_FILE}" ]] || die "检测到已有 easy_all 安装；一台 VPS 只允许一种模式"
    report_host_init_state
    ensure_swap
    install_failure_begin "${CDN_PROFILE_KEY}"
    cdn_prepare_install_ports
    install_progress_begin "${CDN_PROFILE_KEY}" cloudflare
    snapshot_fresh_install

    install_progress_stage packages
    install_packages
    install_certbot_deploy_hook
    install_progress_stage tcp
    choose_tcp_acceleration
    configure_tcp_acceleration
    if [[ "${INSTALL_RESUME:-0}" == "1" && -n "${SCHEDULED_REBOOT_ENABLED:-}" ]]; then
        refresh_saved_daily_reboot_schedule
    else
        configure_daily_reboot
    fi
    configure_ipv4_only
    install_progress_stage inputs
    collect_direct_install_inputs
    # 身份在创建任何云端资源前落盘，中断后可续装。Reality 的 keypair 依赖已下载的核心
    # （模式 4 为 sing-box generate reality-keypair，模式 5 为 xray x25519），由 core 阶段的
    # cdn_prepare_direct_runtime 补齐并再次落盘；第二次落盘只补 Origin Rule（模式 4）或
    # Transform Rule（模式 5）的 ruleset/rule ID。
    persist_install_identity || die "无法落盘安装身份；在创建云端资源前停止安装"
    install_progress_stage core
    runtime_download_proxy_core
    download_caddy
    cdn_prepare_direct_runtime
    install_progress_stage services
    cloudflare_collect_api_token
    persist_cloudflare_token
    # 先只读取得 Zone ID，再校 strict；两者都在任何云资源创建之前。
    direct_ensure_zone_id
    if subscription_enabled; then
        cloudflare_ensure_zone_ssl_strict
        if runtime_uses_xray; then
            info "XHTTP 回源依赖 Cloudflare Zone 的 Network -> gRPC 已在面板开启（本工具不自动修改全区设置）"
        else
            cloudflare_ensure_zone_websockets_on
        fi
    fi
    configure_runtime_ufw
    direct_ensure_dns
    certbot_write_cloudflare_credentials
    cdn_issue_certificate
    write_runtime_config
    # 首装先注册 easy_all：sing-box 的 ExecStartPre 依赖 /usr/local/bin/easy_all。
    register_easy_all_command
    runtime_apply_runtime_services
    validate_protocol_runtime
    cdn_validate_direct_runtime
    if runtime_uses_xray; then
        direct_ensure_transform_rule
    else
        direct_ensure_origin_rule
    fi
    persist_install_identity || die "无法落盘安装身份；已保留云端资源"
    install_progress_stage subscription
    if subscription_enabled; then
        direct_write_subscriptions
        write_runtime_config
        runtime_reload_caddy
        validate_subscription_runtime
        runtime_supports_singbox_subscription && validate_singbox_subscription_runtime
        direct_validate_public_runtime
    fi
    install_progress_stage state
    save_state
    cdn_commit_local_runtime
    # 安装已成功：迁移 SSH 端口并同步 UFW/Fail2ban；仍在回滚钩子内，失败可完整回滚。
    # 安装收尾的 SSH/UFW 同步会再次 reload UFW；探测规则必须在这之后重放，否则会被清掉。
    configure_post_install_ssh_port
    probe_log_enable_and_replay || die "启用直连 TCP 443 探测日志失败；安装中止并回滚"
    INSTALL_ROLLBACK_ON_EXIT=0
    install_progress_clear
    clear_profile_credentials
    INSTALL_FAILURE_ARMED=0
    show_subscription
    success "easy_all ${CDN_MODE_LABEL} 安装完成（${CDN_ENTRY_SUMMARY}）"
    show_tcp_acceleration_status
    prompt_kernel_reboot ssh-port
}
