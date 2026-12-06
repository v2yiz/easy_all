#!/usr/bin/env bash
# 中断安装自愈的单元测试：端口守卫分类、残留识别与安装进度标记。
set -Eeuo pipefail

# A31 阶段一：断言计数器，防止整个文件静默空跑（fixture 出错时最容易全绿）。
TESTS_ASSERTED=0

# A32：skip 必须同时可见（stdout）并计入文件尾「未验证项」汇总——只写 stderr 的 skip
# 在 CI 日志里会被吞掉，读者会以为覆盖完整。
SKIPPED_ITEMS=()
skip_case() { # $1=用例名 $2=原因
    SKIPPED_ITEMS+=("$1：$2")
    printf 'skip - %s：%s\n' "$1" "$2"
}

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd)
# macOS 的 mktemp 忽略 TMPDIR，受限环境里用户临时目录可能不可写；退回显式模板。
TMP_DIR=$(mktemp -d 2>/dev/null || true)
if [[ -z "${TMP_DIR}" ]]; then
    TMP_DIR=$(mktemp -d "${TMP_ROOT_FALLBACK:-/tmp}/easy_all_test.XXXXXX")
fi
trap 'rm -rf -- "${TMP_DIR}"' EXIT

fail() {
    printf 'not ok - %s\n' "$*" >&2
    exit 1
}

assert_contains() {
    TESTS_ASSERTED=$((TESTS_ASSERTED + 1))
    local label=$1 text=$2 expected=$3
    [[ "${text}" == *"${expected}"* ]] || fail "${label}: missing <${expected}> in <${text}>"
}

assert_not_contains() {
    TESTS_ASSERTED=$((TESTS_ASSERTED + 1))
    local label=$1 text=$2 unexpected=$3
    [[ "${text}" != *"${unexpected}"* ]] || fail "${label}: unexpected <${unexpected}> in <${text}>"
}

assert_equal() {
    TESTS_ASSERTED=$((TESTS_ASSERTED + 1))
    local label=$1 expected=$2 actual=$3
    [[ "${expected}" == "${actual}" ]] || fail "${label}: expected <${expected}> but got <${actual}>"
}

# 隔离全部外部依赖：路径走临时目录，ss 用可编程的假命令。
export RUNTIME_TMP="${TMP_DIR}/runtime"
mkdir -p "${RUNTIME_TMP}"
export EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${TMP_DIR}/progress/install-progress.env"
export EASY_ALL_GUARD_STATE_DIR="${TMP_DIR}/state"
export EASY_ALL_GUARD_STATE_FILE="${TMP_DIR}/state/state.env"
export EASY_ALL_GUARD_SERVICE_FILE="${TMP_DIR}/systemd/easy_all-singbox.service"
export EASY_ALL_GUARD_CADDY_CONFIG="${TMP_DIR}/caddy/Caddyfile"
export EASY_ALL_SS_CMD_OVERRIDE="${TMP_DIR}/fake-ss"
export FAKE_SS_BUSY_PORTS="${TMP_DIR}/fake-ss-busy"
export FAKE_SS_OWNER=nginx

printf '#!/usr/bin/env bash\n' >"${EASY_ALL_SS_CMD_OVERRIDE}"
printf 'set -Eeuo pipefail\n' >>"${EASY_ALL_SS_CMD_OVERRIDE}"
cat >>"${EASY_ALL_SS_CMD_OVERRIDE}" <<'FAKE_SS'
port=${!#}
port=${port##*:}
[[ -f "${FAKE_SS_BUSY_PORTS}" ]] || exit 0
grep -qx -- "${port}" "${FAKE_SS_BUSY_PORTS}" || exit 0
if [[ " $* " == *" -ltnp "* ]]; then
    # FAKE_SS_OWNER=@none 模拟普通用户看不到进程归属（ss 无 users 字段）
    if [[ "${FAKE_SS_OWNER:-nginx}" == "@none" ]]; then
        printf 'LISTEN 0 511 0.0.0.0:%s 0.0.0.0:*\n' "${port}"
    else
        printf 'LISTEN 0 511 0.0.0.0:%s 0.0.0.0:* users:(("%s",pid=4242,fd=6))\n' \
            "${port}" "${FAKE_SS_OWNER:-nginx}"
    fi
else
    printf 'LISTEN 0 511 0.0.0.0:%s 0.0.0.0:*\n' "${port}"
fi
FAKE_SS
chmod +x "${EASY_ALL_SS_CMD_OVERRIDE}"

# shellcheck source=/dev/null
source "${ROOT_DIR}/lib/log.sh"
EASY_ALL_RUNTIME_LIB_DIR="${ROOT_DIR}/lib"
RUNTIME_LIB_DIR="${ROOT_DIR}/lib"
# 状态 schema 常量与字段集是单一来源：profile-common 的进度/身份写入直接使用它们。
# shellcheck source=lib/state.sh
source "${ROOT_DIR}/lib/state.sh"
# shellcheck source=/dev/null
source "${ROOT_DIR}/lib/profile-common.sh"

# die 只退出当前子 shell：capture() 用 $( ) 包起来即可拿到消息与状态。
die() { printf '%s\n' "$*" >&2; exit 1; }
warn() { printf '%s\n' "$*" >&2; }

busy() { printf '%s\n' "$@" >"${FAKE_SS_BUSY_PORTS}"; }
idle() { rm -f -- "${FAKE_SS_BUSY_PORTS}"; }
reset_artifacts() {
    rm -rf -- "${TMP_DIR}/state" "${TMP_DIR}/systemd" "${TMP_DIR}/caddy" \
        "${TMP_DIR}/progress"
}
capture() {
    local output status=0
    output=$("$@" 2>&1) || status=$?
    printf '%s' "${output}"
    return "${status}"
}

# 1. 端口空闲时不报错
idle
reset_artifacts
assert_equal "idle port passes" "0" "$(assert_install_ports_free 80 443 >/dev/null 2>&1 && echo 0 || echo 1)"

# 1b. 调用方会把多端口字符串作为一个参数传入（模式 3 旧装兼容期的 "443 8443"）：
#     整串交给 ss 会拼出非法表达式并被 2>/dev/null 吞掉，端口占用检查会静默失效。
busy 8443
FAKE_SS_OWNER=nginx
export FAKE_SS_OWNER
output=$(capture assert_install_ports_free "443 8443" || true)
assert_contains "多端口字符串必须逐端口检查" "${output}" "TCP 8443 已被占用"
idle

# 1c. 回环绑定的监听同样必须被检出：ss 过滤表达式不得带地址前缀，否则只绑 127.0.0.1
#     的伪装站端口会被漏检，安装就会与已在运行的 Caddy 抢同一个端口。
camo_port=$(bash -c 'source "$1/lib/log.sh"; source "$1/lib/caddy-runtime.sh"; caddy_reality_camouflage_port' _ "${ROOT_DIR}")
loopback_ss="${TMP_DIR}/fake-ss-loopback"
cat >"${loopback_ss}" <<'FAKE_SS_LOOPBACK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAKE_SS_LOOPBACK_LOG}"
expression=${!#}
# 只接受与地址无关的 sport 过滤：真实 ss 用它会命中任何本地地址上的同端口监听。
[[ "${expression}" == "sport = :${FAKE_SS_LOOPBACK_PORT}" ]] || exit 0
printf 'LISTEN 0 511 %s:%s 0.0.0.0:*\n' "${FAKE_SS_LOOPBACK_BIND}" "${FAKE_SS_LOOPBACK_PORT}"
FAKE_SS_LOOPBACK
chmod +x "${loopback_ss}"
for bind_address in 0.0.0.0 127.0.0.1; do
    : >"${TMP_DIR}/fake-ss-loopback.log"
    output=$(EASY_ALL_SS_CMD_OVERRIDE="${loopback_ss}" \
        FAKE_SS_LOOPBACK_LOG="${TMP_DIR}/fake-ss-loopback.log" \
        FAKE_SS_LOOPBACK_PORT="${camo_port}" FAKE_SS_LOOPBACK_BIND="${bind_address}" \
        capture assert_install_ports_free "${camo_port}" || true)
    assert_contains "${bind_address} 上的回环伪装站端口必须被检出" "${output}" \
        "TCP ${camo_port} 已被占用"
    assert_not_contains "${bind_address}: ss 过滤表达式不得带地址前缀" \
        "$(<"${TMP_DIR}/fake-ss-loopback.log")" "127.0.0.1:${camo_port}"
    assert_not_contains "${bind_address}: ss 过滤表达式不得带通配地址" \
        "$(<"${TMP_DIR}/fake-ss-loopback.log")" "0.0.0.0:${camo_port}"
done
idle

# 2. 第三方占用保持原文案，并点名占用进程
busy 80
FAKE_SS_OWNER=sshd
export FAKE_SS_OWNER
output=$(capture assert_install_ports_free 80 || true)
assert_contains "third-party owner is reported" "${output}" "sshd"
assert_contains "third-party keeps original hint" "${output}" "easy_all 仅支持专用 VPS"
assert_not_contains "third-party is not called residue" "${output}" "cleanup-partial"

# 3. 自身残留占用：给出去残留指引而不是「仅支持专用 VPS」
install_progress_begin reality-cloudfront
install_progress_stage packages
busy 80
FAKE_SS_OWNER=nginx
export FAKE_SS_OWNER
output=$(capture assert_install_ports_free 80 || true)
assert_contains "residue guidance is offered" "${output}" "cleanup-partial"
assert_contains "residue reports the stage" "${output}" "packages"
assert_not_contains "residue is not blamed on a dedicated VPS" "${output}" "仅支持专用 VPS"

# 4. 已安装状态（存在状态文件）永不判为残留
mkdir -p "${EASY_ALL_GUARD_STATE_DIR}"
: >"${EASY_ALL_GUARD_STATE_FILE}"
mkdir -p "$(dirname "${EASY_ALL_GUARD_CADDY_CONFIG}")"
: >"${EASY_ALL_GUARD_CADDY_CONFIG}"
assert_equal "installed state is never residue" "1" \
    "$(install_residue_reason >/dev/null 2>&1 && echo 0 || echo 1)"
output=$(capture assert_install_ports_free 80 || true)
assert_contains "installed-but-busy port still warns" "${output}" "easy_all 仅支持专用 VPS"

# 5. 残留识别：状态目录、服务单元、Caddy 配置、进度标记
reset_artifacts
mkdir -p "${EASY_ALL_GUARD_STATE_DIR}"
assert_equal "empty state dir alone is not residue" "1" \
    "$(install_residue_reason >/dev/null 2>&1 && echo 0 || echo 1)"
: >"${EASY_ALL_GUARD_STATE_DIR}/runtime-write.lock"
assert_equal "state dir with only the write lock is not residue" "1" \
    "$(install_residue_reason >/dev/null 2>&1 && echo 0 || echo 1)"
mkdir -p "${EASY_ALL_GUARD_STATE_DIR}/xray"
output=$(capture install_residue_reason || true)
assert_contains "state dir with content is residue" "${output}" "未完成的状态目录"

rm -rf -- "${EASY_ALL_GUARD_STATE_DIR}"
mkdir -p "$(dirname "${EASY_ALL_GUARD_SERVICE_FILE}")"
: >"${EASY_ALL_GUARD_SERVICE_FILE}"
output=$(capture install_residue_reason || true)
assert_contains "leftover unit file is residue" "${output}" "残留服务单元"

rm -f -- "${EASY_ALL_GUARD_SERVICE_FILE}"
mkdir -p "$(dirname "${EASY_ALL_GUARD_CADDY_CONFIG}")"
: >"${EASY_ALL_GUARD_CADDY_CONFIG}"
output=$(capture install_residue_reason || true)
assert_contains "leftover caddy config is residue" "${output}" "残留 Caddy 配置"

rm -f -- "${EASY_ALL_GUARD_CADDY_CONFIG}"
assert_equal "clean host has no residue" "1" \
    "$(install_residue_reason >/dev/null 2>&1 && echo 0 || echo 1)"

# 5c. 模式 5：easy_all-xray.service 与 sing-box 单元一样属于安装残留判定对象。
xray_residue_dir="${TMP_DIR}/xray-residue-units"
mkdir -p "${xray_residue_dir}"
(
    EASY_ALL_GUARD_STATE_DIR="${TMP_DIR}/xray-residue-state" \
    EASY_ALL_GUARD_STATE_FILE="${TMP_DIR}/xray-residue-state/state.env" \
    EASY_ALL_GUARD_SERVICE_FILE="${xray_residue_dir}/easy_all-singbox.service" \
    EASY_ALL_GUARD_XRAY_SERVICE_FILE="${xray_residue_dir}/easy_all-xray.service" \
    EASY_ALL_GUARD_CADDY_CONFIG="${TMP_DIR}/xray-residue-caddy/Caddyfile" \
    EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${TMP_DIR}/xray-residue-progress.env" \
        bash -c '
            source "$1/lib/log.sh"
            source "$1/lib/profile-common.sh"
            : >"${EASY_ALL_GUARD_XRAY_SERVICE_FILE}"
            install_residue_reason
        ' _ "${ROOT_DIR}" 2>&1
) >"${TMP_DIR}/xray-residue.out" || true
assert_contains "easy_all-xray 单元属于安装残留" "$(<"${TMP_DIR}/xray-residue.out")" \
    "残留服务单元"
assert_contains "残留点名 easy_all-xray.service" "$(<"${TMP_DIR}/xray-residue.out")" \
    "easy_all-xray.service"

# 5d. 续装与残留清理都必须停用 easy_all-xray.service（模式 5 的服务单元）。
profile_common_body=$(<"${ROOT_DIR}/lib/profile-common.sh")
resume_body=$(awk '/^resume_partial_install\(\) \{/,/^}/' "${ROOT_DIR}/lib/profile-common.sh")
assert_contains "续装停用 easy_all-xray.service" "${resume_body}" 'easy_all-xray.service'
cleanup_local_body=$(awk '/^cleanup_partial_install_local\(\) \{/,/^}/' \
    "${ROOT_DIR}/lib/profile-common.sh")
assert_contains "残留清理停用 easy_all-xray.service" "${cleanup_local_body}" \
    'easy_all-xray.service'

# 5b. 旧 FQ helper 把开机快照放在了业务 STATE_DIR/backups/qdisc：卸载后只剩这条
#     严格空链时不能把机器当成“未完成安装”（否则永远无法重新安装）。
residue_present() {
    install_residue_reason >/dev/null 2>&1 && printf '0' || printf '1'
}
fq_chain_case() { # $1=变体，准备一个含严格空链或变体的状态目录
    reset_artifacts
    install -d -m 0700 "${EASY_ALL_GUARD_STATE_DIR}/backups/qdisc"
    : >"${EASY_ALL_GUARD_STATE_DIR}/runtime-write.lock"
    case "$1" in
    qdisc-json) printf '[]\n' >"${EASY_ALL_GUARD_STATE_DIR}/backups/qdisc/eth0.json" ;;
    qdisc-apply) printf '[]\n' >"${EASY_ALL_GUARD_STATE_DIR}/backups/qdisc/eth0.json.apply" ;;
    qdisc-hidden) : >"${EASY_ALL_GUARD_STATE_DIR}/backups/qdisc/.keep" ;;
    qdisc-lf-name) : >"${EASY_ALL_GUARD_STATE_DIR}/backups/qdisc/"$'\n' ;;
    qdisc-lf-symlink)
        : >"${TMP_DIR}/fq-lf-target"
        ln -s "${TMP_DIR}/fq-lf-target" "${EASY_ALL_GUARD_STATE_DIR}/backups/qdisc/"$'\n'
        ;;
    state-lf-extra) : >"${EASY_ALL_GUARD_STATE_DIR}/"$'\n' ;;
    pre-install) : >"${EASY_ALL_GUARD_STATE_DIR}/backups/pre-install-complete" ;;
    backups-extra-dir) install -d -m 0700 "${EASY_ALL_GUARD_STATE_DIR}/backups/certs" ;;
    state-extra) : >"${EASY_ALL_GUARD_STATE_DIR}/install-identity.json" ;;
    state-hidden) : >"${EASY_ALL_GUARD_STATE_DIR}/.hidden" ;;
    qdisc-symlink)
        install -d -m 0700 "${TMP_DIR}/fq-elsewhere/qdisc"
        rm -rf -- "${EASY_ALL_GUARD_STATE_DIR}/backups/qdisc"
        ln -s "${TMP_DIR}/fq-elsewhere/qdisc" "${EASY_ALL_GUARD_STATE_DIR}/backups/qdisc"
        ;;
    backups-symlink)
        install -d -m 0700 "${TMP_DIR}/fq-elsewhere-backups/qdisc"
        rm -rf -- "${EASY_ALL_GUARD_STATE_DIR}/backups"
        ln -s "${TMP_DIR}/fq-elsewhere-backups" "${EASY_ALL_GUARD_STATE_DIR}/backups"
        ;;
    esac
}
fq_chain_case empty
assert_equal "严格空链不算安装残留" "1" "$(residue_present)"
for variant in qdisc-json qdisc-apply qdisc-hidden pre-install backups-extra-dir \
    state-extra state-hidden qdisc-symlink backups-symlink qdisc-lf-name qdisc-lf-symlink \
    state-lf-extra; do
    fq_chain_case "${variant}"
    assert_equal "空链豁免不覆盖 ${variant}" "0" "$(residue_present)"
done
# marker 与服务判定不受空链豁免影响
fq_chain_case empty
install_progress_begin cloudfront
output=$(capture install_residue_reason || true)
assert_contains "空链下的进度标记仍算残留" "${output}" "安装进度标记"
assert_not_contains "空链下的进度标记不再点名状态目录" "${output}" "未完成的状态目录"
install_progress_clear
fq_chain_case empty
install -d -m 0755 "$(dirname -- "${EASY_ALL_GUARD_SERVICE_FILE}")"
: >"${EASY_ALL_GUARD_SERVICE_FILE}"
output=$(capture install_residue_reason || true)
assert_contains "空链下的残留服务单元仍算残留" "${output}" "残留服务单元"
reset_artifacts
rm -rf -- "${TMP_DIR}/fq-elsewhere" "${TMP_DIR}/fq-elsewhere-backups"

# 6. 进度标记生命周期：写入、更新保留其他字段、清理删除目录
install_progress_begin reality-cloudfront
assert_equal "marker records profile" "reality-cloudfront" "$(install_progress_field PROFILE)"
install_progress_begin cloudfront cloudfront
assert_equal "marker records CloudFront chain" "cloudfront" "$(install_progress_field CHAIN)"
assert_equal "marker records CloudFront profile" "cloudfront" "$(install_progress_field PROFILE)"
install_progress_begin reality-cloudfront
assert_equal "marker starts at start" "start" "$(install_progress_field STAGE)"
install_progress_stage services
assert_equal "marker stage advances" "services" "$(install_progress_field STAGE)"
assert_equal "marker keeps profile on stage update" "reality-cloudfront" \
    "$(install_progress_field PROFILE)"
[[ -n "$(install_progress_field STARTED_AT)" ]] || fail "marker keeps started time"
# 覆盖 begin：上一次中断留下的标记不应保留旧阶段
install_progress_begin reality-cloudflare
assert_equal "rebegin resets stage" "start" "$(install_progress_field STAGE)"
assert_equal "rebegin replaces profile" "reality-cloudflare" "$(install_progress_field PROFILE)"
install_progress_clear
[[ ! -f "${EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE}" ]] \
    || fail "clearing the marker removes the file"
[[ ! -d "$(dirname "${EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE}")" ]] \
    || fail "clearing the marker removes the empty directory"

# 6b. 标记链路身份：四种模式各自接受同链路标记，其他链路一律拒绝。
# 模式 3 与模式 2 共用 cloudfront 链（计量/启动门禁与持久阻断都按链判定）；
# 模式 4 与模式 1 共用 cloudflare 链（橙云回源与 Origin Rule）。
while read -r marker_profile marker_chain; do
    install_progress_begin "${marker_profile}" "${marker_chain}"
    install_marker_chain_matches "${marker_profile}" \
        || fail "标记链路 ${marker_chain} 必须匹配模式 ${marker_profile}"
done <<'MARKER_CASES'
reality-cloudfront cloudfront
reality-cloudflare cloudflare
cloudfront cloudfront
cloudflare cloudflare
MARKER_CASES
install_progress_begin reality-cloudfront cloudfront
for wrong_profile in cloudflare reality-cloudflare; do
    if install_marker_chain_matches "${wrong_profile}"; then
        fail "标记链路 cloudfront 不得匹配模式 ${wrong_profile}"
    fi
done
install_progress_clear

# 6c. 安装身份带 Origin Rule ID：中断后能定位已创建的云端规则
install -d -m 0700 "$(install_state_dir_path)"
PROTOCOL=reality-cloudflare
CDN_PROFILE_KEY=reality-cloudflare
CLOUDFLARE_ORIGIN_RULESET_ID=rs-identity
CLOUDFLARE_ORIGIN_RULE_ID=rule-identity
persist_install_identity || fail "安装身份写入失败"
identity_file=$(install_identity_file)
assert_equal "安装身份保存 Origin Rule ID" \
    "rs-identity/rule-identity" \
    "$(jq -r '.cloudflare_origin_ruleset_id + "/" + .cloudflare_origin_rule_id' "${identity_file}")"
CLOUDFLARE_ORIGIN_RULESET_ID=""
CLOUDFLARE_ORIGIN_RULE_ID=""
load_install_identity || fail "安装身份读取失败；无法安全续装"
assert_equal "续装恢复 Origin Rule ID" "rs-identity/rule-identity" \
    "${CLOUDFLARE_ORIGIN_RULESET_ID}/${CLOUDFLARE_ORIGIN_RULE_ID}"
rm -f -- "${identity_file}"
unset PROTOCOL CDN_PROFILE_KEY

# 6d. 订阅模式是安装身份的一部分：link 安装续装时必须恢复 link，
#     否则会拿默认 deploy 覆盖已下发的订阅契约。
install -d -m 0700 "$(install_state_dir_path)"
PROTOCOL=reality-cloudflare
CDN_PROFILE_KEY=reality-cloudflare
SUBSCRIPTION_MODE=link
persist_install_identity || fail "安装身份写入失败"
assert_equal "安装身份保存订阅模式" "link" \
    "$(jq -r '.subscription_mode // ""' "$(install_identity_file)")"
SUBSCRIPTION_MODE=deploy
load_install_identity || fail "安装身份读取失败；无法安全续装"
assert_equal "续装恢复订阅模式" "link" "${SUBSCRIPTION_MODE}"
rm -f -- "$(install_identity_file)"
unset PROTOCOL CDN_PROFILE_KEY SUBSCRIPTION_MODE

# 6e. CDN 优选地址随订阅配置进安装身份：续装读到原地址才能沿用同一优选域名不重抽。
install -d -m 0700 "$(install_state_dir_path)"
PROTOCOL=reality-cloudflare
CDN_PROFILE_KEY=reality-cloudflare
SUBSCRIPTION_CONFIG='{"allowedTokens":{"owner":"token-abcdefgh"},"nodes":[],"cdnEdgeAddress":"k2v8nq4zt6.cloudfront.182682.xyz"}'
persist_install_identity || fail "安装身份写入失败"
assert_equal "安装身份保存 CDN 优选地址" \
    '"k2v8nq4zt6.cloudfront.182682.xyz"' \
    "$(jq -c '.subscription_config | fromjson | .cdnEdgeAddress' "$(install_identity_file)")"
SUBSCRIPTION_CONFIG='{"allowedTokens":{"owner":"token-abcdefgh"},"nodes":[]}'
load_install_identity || fail "安装身份读取失败；无法安全续装"
assert_equal "续装恢复 CDN 优选地址" \
    '{"allowedTokens":{"owner":"token-abcdefgh"},"nodes":[],"cdnEdgeAddress":"k2v8nq4zt6.cloudfront.182682.xyz"}' \
    "${SUBSCRIPTION_CONFIG}"
rm -f -- "$(install_identity_file)"
unset PROTOCOL CDN_PROFILE_KEY SUBSCRIPTION_CONFIG

# 7. 未知端口归属（无 users 信息）时仍能给出可执行结论
busy 443
FAKE_SS_OWNER="@none"
export FAKE_SS_OWNER
output=$(capture assert_install_ports_free 443 || true)
assert_contains "unowned busy port still errors" "${output}" "TCP 443 已被占用"

# 8. nginx 占用端口时只报专用 VPS 结论，不再给出旧版本残留的猜测
reset_artifacts
busy 80
FAKE_SS_OWNER=nginx
export FAKE_SS_OWNER
output=$(capture assert_install_ports_free 80 || true)
assert_contains "nginx-owned port keeps dedicated-vps verdict" "${output}" "仅支持专用 VPS"
assert_not_contains "nginx-owned port does not guess a leftover" "${output}" "systemctl disable --now nginx"

# 10. root crontab 清理：只删 easy_all 的定时重启行，过滤失败时绝不提交空内容
# shellcheck source=/dev/null
source "${ROOT_DIR}/lib/scheduled-maintenance.sh"
mkdir -p "${TMP_DIR}/bin"
cat >"${TMP_DIR}/bin/crontab" <<'FAKE_CRONTAB'
#!/usr/bin/env bash
state=${FAKE_CRONTAB_FILE:?}
case "${1:-}" in
-l)
    [[ -f "${state}" ]] || { printf 'no crontab for root\n' >&2; exit 1; }
    cat "${state}"
    ;;
-r) rm -f -- "${state}" ;;
*) cat >"${state}" ;;
esac
FAKE_CRONTAB
chmod +x "${TMP_DIR}/bin/crontab"
export FAKE_CRONTAB_FILE="${TMP_DIR}/root-crontab"
export CRON_REBOOT_MARKER="# easy_all-managed-reboot"
# 定时重启的 cron 行需要 flock 抢运行时写锁，并写入锁路径；CI/沙箱不一定有 util-linux flock。
flock() { :; }
export RUNTIME_WRITE_LOCK_FILE="${TMP_DIR}/runtime-write.lock"
# 受管行只调用内部入口，命令路径取自 runtime-core 的 COMMAND_PATH（即安装后的
# /usr/local/bin/easy_all）；本文件直接 source scheduled-maintenance 时不会带上它。
COMMAND_PATH="/usr/local/bin/easy_all"

printf '0 3 * * * /usr/local/bin/user-backup\n0 4 * * * true # easy_all-managed-reboot\n' \
    >"${FAKE_CRONTAB_FILE}"
PATH="${TMP_DIR}/bin:${PATH}" remove_daily_reboot_schedule
assert_contains "user cron entry survives" "$(cat "${FAKE_CRONTAB_FILE}")" "user-backup"
assert_not_contains "managed reboot entry removed" "$(cat "${FAKE_CRONTAB_FILE}")" \
    "easy_all-managed-reboot"

# 没有 marker 的 Profile 调用时必须是纯 no-op
printf '0 3 * * * /usr/local/bin/user-backup\n' >"${FAKE_CRONTAB_FILE}"
before=$(cat "${FAKE_CRONTAB_FILE}")
( unset CRON_REBOOT_MARKER
  PATH="${TMP_DIR}/bin:${PATH}" remove_daily_reboot_schedule ) \
    || fail "missing marker must not error"
assert_equal "missing marker leaves crontab untouched" "${before}" \
    "$(cat "${FAKE_CRONTAB_FILE}")"

# 过滤失败时必须放弃写入，不能清空整份 crontab
filter_managed_reboot_cron() { return 1; }
PATH="${TMP_DIR}/bin:${PATH}" remove_daily_reboot_schedule \
    && fail "filter failure should be reported"
assert_equal "filter failure keeps crontab" "${before}" "$(cat "${FAKE_CRONTAB_FILE}")"
# shellcheck source=/dev/null
source "${ROOT_DIR}/lib/scheduled-maintenance.sh"

# configure_daily_reboot 遇到空 marker 时必须失败退出：空标记会让 awk 过滤输出全空，抹除管理员全部定时任务
( CRON_REBOOT_MARKER=""
  REBOOT_SCHEDULE_MODE=custom REBOOT_HOUR=5 \
      PATH="${TMP_DIR}/bin:${PATH}" configure_daily_reboot ) >/dev/null 2>&1 \
    && fail "configure_daily_reboot must refuse to run with an empty CRON_REBOOT_MARKER"
assert_equal "empty marker keeps crontab on configure_daily_reboot" "${before}" \
    "$(cat "${FAKE_CRONTAB_FILE}")"

# 有 marker 时写入受管任务并保留管理员条目
REBOOT_SCHEDULE_MODE=custom REBOOT_HOUR=5 CRON_REBOOT_MARKER="${CRON_REBOOT_MARKER}" \
    PATH="${TMP_DIR}/bin:${PATH}" configure_daily_reboot
assert_contains "managed reboot job written" "$(cat "${FAKE_CRONTAB_FILE}")" "0 5 * * *"
assert_contains "user cron survives reboot schedule" "$(cat "${FAKE_CRONTAB_FILE}")" "user-backup"

# 过滤失败时 configure_daily_reboot 也不得提交截断的 crontab
before_configure=$(cat "${FAKE_CRONTAB_FILE}")
filter_managed_reboot_cron() { return 1; }
( REBOOT_SCHEDULE_MODE=custom REBOOT_HOUR=6 CRON_REBOOT_MARKER="${CRON_REBOOT_MARKER}" \
      PATH="${TMP_DIR}/bin:${PATH}" configure_daily_reboot ) >/dev/null 2>&1 \
    && fail "configure_daily_reboot must report filter failure"
assert_equal "filter failure keeps crontab on configure_daily_reboot" "${before_configure}" \
    "$(cat "${FAKE_CRONTAB_FILE}")"

# 定时重启的 cron 行只调用内部入口：vixie-cron/cronie 安装时单行命令超 1000 字节
# 直接报 "command too long" 拒装（见 crontab MAX_COMMAND）。用真实 source 链
# （runtime-core → cloudfront-mode）生成受管行并断言字节长度（cron 按字节计，
# 不用 awk length/${#var}，它们在 UTF-8 locale 下按字符计会低估中文 logger 消息的占用），
# 防止模式 2/5 的预命令与 jq 复核再被拼回行内。
printf '0 3 * * * /usr/local/bin/user-backup\n' >"${FAKE_CRONTAB_FILE}"
reboot_line=$(
    (
        export EASY_ALL_RUNTIME_LIB_DIR="${ROOT_DIR}/lib"
        export EASY_ALL_STATE_DIR_OVERRIDE="${TMP_DIR}/cron-state"
        source "${ROOT_DIR}/lib/runtime-core.sh"
        source "${ROOT_DIR}/lib/cloudfront-mode.sh"
        PATH="${TMP_DIR}/bin:${PATH}" REBOOT_SCHEDULE_MODE=custom REBOOT_HOUR=5 \
            configure_daily_reboot
        awk 'index($0, "easy_all-managed-reboot") != 0 { print; exit }' \
            "${FAKE_CRONTAB_FILE}"
    ) 2>/dev/null
)
[[ -n "${reboot_line}" ]] || fail "cloudfront reboot cron line missing"
reboot_line_bytes=$(printf '%s' "${reboot_line}" | wc -c | tr -d ' ')
[[ "${reboot_line_bytes}" =~ ^[0-9]+$ ]] \
    || fail "reboot cron line byte count unreadable: ${reboot_line_bytes}"
(( ${reboot_line_bytes} <= 1000 )) \
    || fail "cloudfront reboot cron line too long (${reboot_line_bytes} > 1000): ${reboot_line}"
assert_contains "cloudfront reboot line calls the internal entry" "${reboot_line}" \
    "internal-scheduled-reboot"
assert_contains "cloudfront reboot line keeps the managed marker" "${reboot_line}" \
    "# easy_all-managed-reboot"
# 锁定复核（以及模式 1 的“空复核”）已由内部入口承担，行内不再出现 jq 内容
assert_not_contains "cloudfront reboot line no longer inlines the jq check" "${reboot_line}" \
    "protection_offline"

# 内部入口 internal_scheduled_reboot：旧 cron 行
# `( pre ) && if exec 8>lock && flock -n 8; then { check; } && reboot || logger …; else logger …; fi`
# 的顺序与条件必须逐条保持。走真实 source 链（runtime-core，即 cron 触发 easy_all 时那条），
# 外部命令按仓库惯例用 override/stub：reboot 指向 TMP 假命令，flock 与 logger 用函数 stub，
# 假 reboot 与 logger 各写一份日志供断言。
cat >"${TMP_DIR}/bin/fake-reboot" <<'FAKE_REBOOT'
#!/usr/bin/env bash
printf 'reboot\n' >>"${FAKE_REBOOT_LOG:?}"
FAKE_REBOOT
chmod +x "${TMP_DIR}/bin/fake-reboot"

# reboot 自身失败（磁盘只读、systemd 拒绝等）：仍要证明入口走到了 /usr/sbin/reboot 这一步。
cat >"${TMP_DIR}/bin/fake-reboot-fail" <<'FAKE_REBOOT_FAIL'
#!/usr/bin/env bash
printf 'reboot\n' >>"${FAKE_REBOOT_LOG:?}"
exit 7
FAKE_REBOOT_FAIL
chmod +x "${TMP_DIR}/bin/fake-reboot-fail"

internal_reboot_run() {
    local case_name=$1 flock_status=${2:-0}
    local lock_path=${3:-${TMP_DIR}/internal-reboot.lock}
    (
        export EASY_ALL_RUNTIME_LIB_DIR="${ROOT_DIR}/lib"
        export EASY_ALL_STATE_DIR_OVERRIDE="${TMP_DIR}/cron-state"
        # 运行时写锁走 override：断言 TMP 锁文件真的被打开，而不是去碰 /var/lib/easy_all
        export RUNTIME_WRITE_LOCK_FILE_OVERRIDE="${lock_path}"
        export FAKE_HOOK_SCENARIO="${FAKE_HOOK_SCENARIO:-none}"
        # 场景 e 需要一个非零退出的假 reboot，其余场景用成功的那个。
        if [[ "${FAKE_HOOK_SCENARIO}" == "reboot-fail" ]]; then
            export EASY_ALL_REBOOT_BIN_OVERRIDE="${TMP_DIR}/bin/fake-reboot-fail"
        else
            export EASY_ALL_REBOOT_BIN_OVERRIDE="${TMP_DIR}/bin/fake-reboot"
        fi
        export FAKE_REBOOT_LOG="${TMP_DIR}/${case_name}.reboot"
        export FAKE_LOGGER_LOG="${TMP_DIR}/${case_name}.logger"
        # shellcheck source=/dev/null
        source "${ROOT_DIR}/lib/runtime-core.sh"
        # 沙箱/CI 不一定有 util-linux 的 flock，按场景返回成功或失败。
        flock() { return "${flock_status}"; }
        logger() { printf '%s\n' "$*" >>"${FAKE_LOGGER_LOG}"; }
        case "${FAKE_HOOK_SCENARIO}" in
        none) ;;
        # 无钩子，只是假 reboot 换成非零退出的那个（见用例 e）。
        reboot-fail) ;;
        # 预命令失败：旧行里 `( pre ) &&` 直接短路，整行退出码就是 pre 的退出码，
        # 所以这里用显式非零状态 43，断言入口原样传播它。
        # 用 sh 内建的 exit 43 而不是 /bin/false：macOS 没有 /bin/true。
        pre-fail) scheduled_reboot_profile_pre_command() { printf 'exit 43'; } ;;
        # 预命令成功，但取锁后的只读复核失败。
        check-fail)
            scheduled_reboot_profile_pre_command() { printf 'true'; }
            scheduled_reboot_profile_locked_check_command() { printf 'exit 1'; }
            ;;
        esac
        internal_scheduled_reboot
    ) >/dev/null 2>"${TMP_DIR}/${case_name}.stderr"
}

# a. 无钩子（模式 1 没有预命令与复核钩子）+ 取锁成功 → 执行重启，不记 logger，锁走 override
export FAKE_HOOK_SCENARIO=none
internal_reboot_run no-hook 0 \
    || fail "internal_scheduled_reboot should succeed when the write lock is free"
[[ -f "${TMP_DIR}/internal-reboot.lock" ]] \
    || fail "internal_scheduled_reboot ignored RUNTIME_WRITE_LOCK_FILE_OVERRIDE"
assert_contains "internal_scheduled_reboot runs reboot on the free lock" \
    "$(cat "${TMP_DIR}/no-hook.reboot")" "reboot"
[[ ! -e "${TMP_DIR}/no-hook.logger" ]] \
    || fail "internal_scheduled_reboot logged a skip although it rebooted"

# b. 取锁失败 → 只记「运行时写锁不可用」并跳过重启
internal_reboot_run lock-busy 1 \
    || fail "internal_scheduled_reboot should not fail when the write lock is busy"
[[ ! -e "${TMP_DIR}/lock-busy.reboot" ]] \
    || fail "internal_scheduled_reboot must not reboot without the write lock"
assert_contains "busy lock logs the write-lock skip message" \
    "$(cat "${TMP_DIR}/lock-busy.logger")" \
    "-t easy_all easy_all 定时重启已跳过：运行时写锁不可用或正被占用"
assert_not_contains "busy lock does not log the traffic-guard message" \
    "$(cat "${TMP_DIR}/lock-busy.logger")" "CDN 流量保护"

# c. 预命令失败 → 静默跳过（旧行里 pre 失败短路，不记 logger），
# 但退出码必须原样传播 pre 的状态（旧行 `( pre ) && …` 的失败码就是 pre 的码）。
# 显式比较状态：不能写成 `|| fail`，那会把非零当成预期成功而吞掉。
export FAKE_HOOK_SCENARIO=pre-fail
pre_fail_status=0
internal_reboot_run pre-fail 0 || pre_fail_status=$?
assert_equal "failing pre command propagates the pre exit code" 43 "${pre_fail_status}"
[[ ! -e "${TMP_DIR}/pre-fail.reboot" ]] \
    || fail "failing pre command must not reboot"
[[ ! -e "${TMP_DIR}/pre-fail.logger" ]] \
    || fail "failing pre command must stay silent (no logger call)"

# d. 预命令成功但取锁后的复核失败 → 只记「CDN 流量保护」并跳过重启
export FAKE_HOOK_SCENARIO=check-fail
internal_reboot_run check-fail 0 || fail "failing locked check must not fail the entry"
[[ ! -e "${TMP_DIR}/check-fail.reboot" ]] \
    || fail "failing locked check must not reboot"
assert_contains "failing locked check logs the traffic-guard message" \
    "$(cat "${TMP_DIR}/check-fail.logger")" \
    "easy_all 定时重启已跳过：CDN 流量保护处于停机/pending 或统计不可读"
assert_not_contains "failing locked check does not log the write-lock message" \
    "$(cat "${TMP_DIR}/check-fail.logger")" "运行时写锁不可用"

# e. reboot 本身失败 → 入口仍返回 0，且只记「CDN 流量保护」那一条消息。
# 这是刻意保持的旧内联语义：`{ check; } && reboot || logger` 里 reboot 失败与复核
# 失败共用同一条审计消息，链尾 logger 成功就把整行的退出码变成 0。
export FAKE_HOOK_SCENARIO=reboot-fail
reboot_fail_status=0
internal_reboot_run reboot-fail 0 || reboot_fail_status=$?
assert_equal "failing reboot keeps the entry exit code at 0 (old inline semantics)" \
    0 "${reboot_fail_status}"
[[ -f "${TMP_DIR}/reboot-fail.reboot" ]] \
    || fail "failing reboot case never reached the reboot binary"
assert_contains "failing reboot really invoked the reboot binary" \
    "$(cat "${TMP_DIR}/reboot-fail.reboot")" "reboot"
# A25：reboot 执行失败与「保护状态不允许重启」必须是两条不同消息，不能合并成一条。
assert_contains "failing reboot logs its own failure message" \
    "$(cat "${TMP_DIR}/reboot-fail.logger")" "easy_all 定时重启执行失败："
assert_not_contains "failing reboot does not log the traffic-guard skip message" \
    "$(cat "${TMP_DIR}/reboot-fail.logger")" \
    "easy_all 定时重启已跳过：CDN 流量保护处于停机/pending 或统计不可读"
assert_not_contains "failing reboot does not log the write-lock message" \
    "$(cat "${TMP_DIR}/reboot-fail.logger")" "运行时写锁不可用"
unset FAKE_HOOK_SCENARIO

# f. 锁文件打不开（状态目录缺失/不可写）：与「抢不到锁」共用同一条 skip 审计消息，
# 入口返回 0，且不重启。审计结论：旧 cron 行 `if exec 8>lock && flock -n 8; then …`
# 在 dash（cron 的 /bin/sh）下打开失败会静默以非零退出、既不留痕也不重启；新入口
# 改为 skip 日志 + exit 0，同样不重启，但排障时能在 syslog 里看到原因。
# 附带断言 stderr 被静默：否则 cron 每触发一次就发一封 "No such file or directory" 邮件。
export FAKE_HOOK_SCENARIO=none
lock_open_fail_dir="${TMP_DIR}/no-such-dir"
rm -rf -- "${lock_open_fail_dir}"
lock_open_fail_status=0
internal_reboot_run lock-open-fail 0 "${lock_open_fail_dir}/reboot.lock" \
    || lock_open_fail_status=$?
assert_equal "unopenable write lock keeps the entry exit code at 0 (old inline semantics)" \
    0 "${lock_open_fail_status}"
[[ ! -e "${lock_open_fail_dir}" ]] \
    || fail "lock-open-fail case must not create the missing state directory"
[[ ! -e "${TMP_DIR}/lock-open-fail.reboot" ]] \
    || fail "unopenable write lock must not reboot"
[[ -f "${TMP_DIR}/lock-open-fail.logger" ]] \
    || fail "unopenable write lock must log the write-lock skip message (not stay silent)"
assert_contains "unopenable write lock logs the write-lock skip message" \
    "$(cat "${TMP_DIR}/lock-open-fail.logger")" \
    "-t easy_all easy_all 定时重启已跳过：运行时写锁不可用或正被占用"
assert_not_contains "unopenable write lock does not log the traffic-guard message" \
    "$(cat "${TMP_DIR}/lock-open-fail.logger")" "CDN 流量保护"
assert_not_contains "unopenable write lock stays quiet on stderr (no cron mail)" \
    "$(cat "${TMP_DIR}/lock-open-fail.stderr" 2>/dev/null)" "No such file or directory"

# 11. 只有完整快照才允许逐项恢复（部分快照不得推断“安装前不存在”）
systemctl() { :; }
stop_maintenance_services() { :; }
stop_services() { :; }
remove_globalping_refresh_timer() { :; }
remove_daily_reboot_schedule() { :; }
restore_install_snapshot() { printf 'RESTORED\n'; }
snapshot_dir="${EASY_ALL_GUARD_STATE_DIR}/backups"
mkdir -p "${snapshot_dir}"
: >"${snapshot_dir}/pre-install-ufw.active"
output=$(capture cleanup_partial_install_local || true)
assert_not_contains "partial snapshot must not restore" "${output}" "RESTORED"
assert_contains "partial snapshot is reported" "${output}" "未找到完整安装前快照"
: >"${snapshot_dir}/pre-install-complete"
output=$(capture cleanup_partial_install_local || true)
assert_contains "complete snapshot restores" "${output}" "RESTORED"
rm -rf -- "${EASY_ALL_GUARD_STATE_DIR}"

# 13. 跨模式清理：profile 映射齐全，未知模式拒绝猜测
assert_equal "removed anytls mode is rejected" "1" \
    "$(profile_script_for anytls >/dev/null 2>&1 && echo 0 || echo 1)"
assert_equal "removed combined-cloudfront mode is rejected" "1" \
    "$(profile_script_for combined-cloudfront >/dev/null 2>&1 && echo 0 || echo 1)"
assert_equal "removed combined-cloudflare mode is rejected" "1" \
    "$(profile_script_for combined-cloudflare >/dev/null 2>&1 && echo 0 || echo 1)"
assert_equal "reality-cloudfront maps to its profile" "reality-cloudfront.sh" "$(profile_script_for reality-cloudfront)"
assert_equal "reality-cloudflare maps to its profile" "reality-cloudflare.sh" \
    "$(profile_script_for reality-cloudflare)"
assert_equal "cloudfront maps to its profile" "cloudfront.sh" "$(profile_script_for cloudfront)"
assert_equal "cloudflare maps to its profile" "cloudflare.sh" "$(profile_script_for cloudflare)"
assert_equal "unknown mode is rejected" "1" \
    "$(profile_script_for nope >/dev/null 2>&1 && echo 0 || echo 1)"
assert_equal "reality-cloudfront 清理脚本存在" "1" \
    "$([[ -f "${ROOT_DIR}/profiles/$(profile_script_for reality-cloudfront)" ]] && echo 1 || echo 0)"
assert_equal "reality-cloudflare 清理脚本存在" "1" \
    "$([[ -f "${ROOT_DIR}/profiles/$(profile_script_for reality-cloudflare)" ]] && echo 1 || echo 0)"
output=$(capture run_recorded_profile_cleanup nope || true)
assert_contains "unknown recorded mode is explained" "${output}" "无法识别上次安装的模式"

# 14. 残留文件清理：只删传入路径，并清掉进度标记
mkdir -p "${TMP_DIR}/cleanup/conf.d" "${TMP_DIR}/cleanup/state/xray" \
    "${TMP_DIR}/cleanup/web" "${TMP_DIR}/cleanup/bin"
: >"${TMP_DIR}/cleanup/conf.d/easy_all.conf"
: >"${TMP_DIR}/cleanup/state/xray/config.json"
: >"${TMP_DIR}/cleanup/bin/easy_all"
install_progress_begin reality-cloudfront
cleanup_partial_install_files \
    "${TMP_DIR}/cleanup/conf.d/easy_all.conf" \
    "${TMP_DIR}/cleanup/state" \
    "${TMP_DIR}/cleanup/bin/easy_all"
[[ ! -e "${TMP_DIR}/cleanup/conf.d/easy_all.conf" ]] || fail "listed config should be removed"
[[ ! -e "${TMP_DIR}/cleanup/state" ]] || fail "listed state dir should be removed"
[[ ! -e "${TMP_DIR}/cleanup/bin/easy_all" ]] || fail "listed command should be removed"
[[ -d "${TMP_DIR}/cleanup/web" ]] || fail "unlisted paths must be kept"
[[ ! -f "${EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE}" ]] || fail "marker should be cleared"

# 15. 静态回归网：首次安装回滚必须清掉进度标记，并还原安装前 IPv6 配置
body=$(awk '/^rollback_fresh_install\(\) \{/,/^\}/' "${ROOT_DIR}/lib/reality-cloudflare-mode.sh")
[[ "${body}" == *cleanup_partial_install* ]] \
    || fail "rollback_fresh_install in reality-cloudflare-mode.sh must run the partial cleanup (clears the marker)"
[[ "${body}" == *cdn_print_cloud_inventory* ]] \
    || fail "rollback_fresh_install in reality-cloudflare-mode.sh must report retained cloud resources"
cleanup_common_body=$(awk '/^cdn_local_uninstall_common\(\) \{/,/^\}/' "${ROOT_DIR}/lib/reality-cloudflare-mode.sh")
# 回滚清理会删掉 STATE_DIR（含 IPv6 快照）：还原必须发生在其中。
[[ "${cleanup_common_body}" == *restore_preinstall_ipv6* ]] \
    || fail "模式 4 本地卸载 must restore pre-install IPv6 before deleting the state dir"

# 16. 残留提示文案：有标记时给 cleanup-partial，无标记时只能人工核对
install_progress_begin reality-cloudflare
hint=$(residue_recovery_hint)
assert_contains "hint with marker offers cleanup-partial" "${hint}" "sudo easy_all cleanup-partial"
install_progress_clear
hint=$(residue_recovery_hint)
assert_contains "hint without marker asks for manual review" "${hint}" "请人工核对后清理"
assert_not_contains "hint without marker does not promise cleanup-partial" \
    "${hint}" "sudo easy_all cleanup-partial"

# 17. launcher 标记快照：模式与身份必须来自同一次读取
mk_marker() {
    install -d -m 0700 "$(dirname "$1")"
    printf 'SCHEMA=1\nPROFILE=%s\nCHAIN=cloudfront\nSTAGE=packages\nSTARTED_AT=%s\n' "$2" "$3" >"$1"
}
marker_file="${TMP_DIR}/identity/install-progress.env"
absent=$(bash -c 'source "$1"; launcher_marker_snapshot "$2"' _ "${ROOT_DIR}/easy_all" "${marker_file}")
assert_equal "identity is absent without marker" "absent" "${absent}"
mk_marker "${marker_file}" reality-cloudfront "T1"
present=$(bash -c 'source "$1"; launcher_marker_snapshot "$2"' _ "${ROOT_DIR}/easy_all" "${marker_file}")
assert_equal "snapshot encodes mode, chain, stage, start time and schema" \
    "present|reality-cloudfront|packages|T1|cloudfront|1" "${present}"
mk_marker "${marker_file}" cloudfront "T2"
replaced=$(bash -c 'source "$1"; launcher_marker_snapshot "$2"' _ "${ROOT_DIR}/easy_all" "${marker_file}")
[[ "${replaced}" != "${present}" ]] || fail "replaced marker must change identity"
[[ "${absent}" != "${present}" ]] || fail "appearing marker must change identity"
rm -f -- "${marker_file}"

# 18. 删除失败必须保留 marker 并返回非零
install_progress_begin reality-cloudfront
rm() { return 1; }
cleanup_partial_install_files "${TMP_DIR}/whatever" \
    && fail "delete failure must be reported"
[[ -f "${EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE}" ]] \
    || fail "delete failure must keep the marker for retry"
unset -f rm
install_progress_clear

# 19. 跨模式清理必须用独立进程
body=$(awk '/^run_recorded_profile_cleanup\(\) \{/,/^\}/' "${ROOT_DIR}/lib/profile-common.sh")
[[ "${body}" == *"bash -c"* ]] || fail "cross-mode cleanup must run in a separate process"

# 25. 无 progress marker 的残留：不再猜测模式，直接要求人工核对
reset_artifacts
mkdir -p "${EASY_ALL_GUARD_STATE_DIR}/xray"
EASY_ALL_SELECTED_MODE=reality-cloudfront
output=$(capture prepare_fresh_install 80 </dev/null || true)
assert_contains "markerless residue points at the marker file" "${output}" \
    "安装进度标记缺少模式信息"
# 该状态的标记没有模式信息，cleanup-partial 同样无法接管，提示不得把它当成出路
assert_not_contains "markerless residue does not loop back to cleanup-partial" \
    "${output}" "请先执行 sudo easy_all cleanup-partial"
rm -rf -- "${EASY_ALL_GUARD_STATE_DIR}"

# 标记存在但缺 PROFILE 时：同样给出可执行的人工核对指引，不推给 cleanup-partial
mkdir -p "${EASY_ALL_GUARD_STATE_DIR}/xray" "$(dirname -- "$(install_progress_file)")"
printf 'STAGE=services\nSTARTED_AT=1\n' >"$(install_progress_file)"
output=$(capture prepare_fresh_install 80 </dev/null || true)
assert_contains "marker without profile reports the missing mode" "${output}" \
    "安装进度标记缺少模式信息"
assert_not_contains "marker without profile does not loop back to cleanup-partial" \
    "${output}" "请先执行 sudo easy_all cleanup-partial"
rm -rf -- "${EASY_ALL_GUARD_STATE_DIR}"
rm -f -- "$(install_progress_file)"

# 26. 端口守卫不把 nginx 占用说成 easy_all 残留
reset_artifacts
busy 80
FAKE_SS_OWNER=sshd
export FAKE_SS_OWNER
output=$(capture prepare_fresh_install 80 </dev/null || true)
assert_contains "non-nginx owner falls through to the port guard" "${output}" "sshd"

FAKE_SS_OWNER="@none"
export FAKE_SS_OWNER
output=$(capture prepare_fresh_install 80 </dev/null || true)
assert_contains "unknown owner falls through to the port guard" "${output}" "TCP 80 已被占用"
assert_contains "unknown owner keeps the dedicated-vps verdict" "${output}" "仅支持专用 VPS"
reset_artifacts
idle

# 26d. 安装入口必须真正调用端口预检与进度初始化。
# 写成 `cdn_prepare_install_ports()`（带括号）在 bash 里是「嵌套函数定义」：不调用，
# 还会把真函数重定义成紧随其后的 if 块，而顶层单测仍会绿。
run_install_all_case() {
    local case_dir="${TMP_DIR}/install-all"
    rm -rf -- "${case_dir}"
    mkdir -p "${case_dir}"
    EASY_ALL_STATE_DIR_OVERRIDE="${case_dir}/state" \
    EASY_ALL_CERT_DIR_OVERRIDE="${case_dir}/certs" \
    EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${case_dir}/subscriptions" \
    EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${case_dir}/progress/install-progress.env" \
    RUNTIME_TMP="${case_dir}/runtime" \
        bash -c '
            set -Eeuo pipefail
            # shellcheck source=/dev/null
            source "$1/profiles/reality-cloudflare.sh"
            # 宿主与云端一律替身：本用例只校验 install_all 的调用与控制流。
            require_root() { :; }
            acquire_runtime_write_lock() { :; }
            require_systemd() { :; }
            check_platform() { :; }
            report_host_init_state() { :; }
            ensure_swap() { :; }
            install_failure_begin() { printf "FAILURE-BEGIN: %s\n" "$1"; }
            install_progress_begin() { printf "PROGRESS-BEGIN: %s %s\n" "$1" "$2"; }
            install_progress_stage() { :; }
            prepare_fresh_install() { printf "PREPARE-PORTS: %s\n" "$*"; }
            snapshot_fresh_install() { :; }
            install_packages() { :; }
            install_certbot_deploy_hook() { :; }
            choose_tcp_acceleration() { :; }
            configure_tcp_acceleration() { :; }
            configure_daily_reboot() { :; }
            configure_ipv4_only() { :; }
            # 安装在这里结束（输入阶段之后就是云端资源，不在本用例范围），并就地记录
            # cdn_prepare_install_ports 是否被 install_all 重定义成含 install_progress_begin 的假函数。
            collect_direct_install_inputs() {
                printf "INPUTS-STAGE\n"
                declare -f cdn_prepare_install_ports | grep -q "install_progress_begin" \
                    && printf "CDN-PREPARE-OVERWRITTEN: yes\n" \
                    || printf "CDN-PREPARE-OVERWRITTEN: no\n"
                exit 0
            }
            # 测试没有 tty：只把 install_all 首行的交互终端门禁换成 no-op，其余函数体原样执行。
            install_all_definition=$(declare -f install_all | grep -v "^    \[\[ -t 0 \]\]")
            eval "${install_all_definition}"
            install_all
        ' _ "${ROOT_DIR}" 2>&1
}
assert_contains "安装保留交互终端门禁" "$(<"${ROOT_DIR}/lib/reality-cloudflare-mode.sh")" \
    '[[ -t 0 ]] || die "安装必须在交互终端中执行"'
install_all_output=$(run_install_all_case)
assert_contains "安装真正执行首轮端口预检" "${install_all_output}" "PREPARE-PORTS: 443 8443"
assert_contains "端口预检包含回环 CDN 入站端口" "${install_all_output}" "10086"
assert_contains "安装真正写安装进度标记" "${install_all_output}" \
    "PROGRESS-BEGIN: reality-cloudflare cloudflare"
assert_contains "安装进入输入阶段（用例确实驱动了 install_all 函数体）" \
    "${install_all_output}" "INPUTS-STAGE"
assert_contains "cdn_prepare_install_ports 保持原定义未被 install_all 覆盖" \
    "${install_all_output}" "CDN-PREPARE-OVERWRITTEN: no"
assert_not_contains "install_all 不得把端口预检调用写成嵌套函数定义" \
    "${install_all_output}" "CDN-PREPARE-OVERWRITTEN: yes"
# 26d-2. 模式 5：首轮端口预检只覆盖 443 + 回环 10086 + 伪装回环 9443（无 8443），
#        进度标记按 reality-cloudflare-xhttp + cloudflare 链写入。
run_install_all_case_xhttp() {
    local case_dir="${TMP_DIR}/install-all-xhttp"
    rm -rf -- "${case_dir}"
    mkdir -p "${case_dir}"
    EASY_ALL_STATE_DIR_OVERRIDE="${case_dir}/state" \
    EASY_ALL_CERT_DIR_OVERRIDE="${case_dir}/certs" \
    EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${case_dir}/subscriptions" \
    EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${case_dir}/progress/install-progress.env" \
    RUNTIME_TMP="${case_dir}/runtime" \
        bash -c '
            set -Eeuo pipefail
            # shellcheck source=/dev/null
            source "$1/profiles/reality-cloudflare-xhttp.sh"
            require_root() { :; }
            acquire_runtime_write_lock() { :; }
            require_systemd() { :; }
            check_platform() { :; }
            report_host_init_state() { :; }
            ensure_swap() { :; }
            install_failure_begin() { :; }
            install_progress_begin() { printf "PROGRESS-BEGIN: %s %s\n" "$1" "$2"; }
            install_progress_stage() { :; }
            prepare_fresh_install() { printf "PREPARE-PORTS: %s\n" "$*"; }
            snapshot_fresh_install() { :; }
            install_packages() { :; }
            install_certbot_deploy_hook() { :; }
            choose_tcp_acceleration() { :; }
            configure_tcp_acceleration() { :; }
            configure_daily_reboot() { :; }
            configure_ipv4_only() { :; }
            collect_direct_install_inputs() { printf "INPUTS-STAGE\n"; exit 0; }
            install_all_definition=$(declare -f install_all | grep -v "^    \[\[ -t 0 \]\]")
            eval "${install_all_definition}"
            install_all
        ' _ "${ROOT_DIR}" 2>&1
}
install_all_xhttp_output=$(run_install_all_case_xhttp)
assert_contains "模式 5 安装执行首轮端口预检" "${install_all_xhttp_output}" \
    "PREPARE-PORTS: 443"
assert_contains "模式 5 端口预检包含回环 10086" "${install_all_xhttp_output}" "10086"
assert_contains "模式 5 端口预检包含伪装回环 9443" "${install_all_xhttp_output}" "9443"
assert_not_contains "模式 5 端口预检不包含 8443" "${install_all_xhttp_output}" "8443"
assert_contains "模式 5 安装写安装进度标记" "${install_all_xhttp_output}" \
    "PROGRESS-BEGIN: reality-cloudflare-xhttp cloudflare"
assert_contains "模式 5 安装进入输入阶段" "${install_all_xhttp_output}" "INPUTS-STAGE"

# 26d-3. validate_protocol_runtime 必须按后端检查服务单元：模式 5 检查 easy_all-xray.service。
validate_script="${TMP_DIR}/validate-protocol-xhttp.sh"
cat >"${validate_script}" <<'VALIDATE'
set -Eeuo pipefail
source "$1/profiles/reality-cloudflare-xhttp.sh"
systemctl() {
    case "$1" in
    is-active) [[ "$3" == "easy_all-xray.service" ]] && return 0 || return 3 ;;
    esac
    return 0
}
runtime_ports_listening() { return 0; }
runtime_caddy_probe_ok() { return 0; }
sleep() { :; }
validate_protocol_runtime
printf "VALIDATE-OK\n"
VALIDATE
validate_xhttp_out=$(bash "${validate_script}" "${ROOT_DIR}" 2>&1) || true
assert_contains "模式 5 运行时验收检查 easy_all-xray.service" "${validate_xhttp_out}" "VALIDATE-OK"

validate_script_fail="${TMP_DIR}/validate-protocol-xhttp-fail.sh"
cat >"${validate_script_fail}" <<'VALIDATE'
set -Eeuo pipefail
source "$1/profiles/reality-cloudflare-xhttp.sh"
systemctl() {
    case "$1" in
    is-active) [[ "$3" == "easy_all-xray.service" ]] && return 3 || return 0 ;;
    esac
    return 0
}
runtime_ports_listening() { return 0; }
runtime_caddy_probe_ok() { return 0; }
sleep() { :; }
validate_protocol_runtime
VALIDATE
validate_xhttp_fail=$(bash "${validate_script_fail}" "${ROOT_DIR}" 2>&1) || true
assert_contains "模式 5 服务不活跃时验收失败" "${validate_xhttp_fail}" "本机运行时验收失败"
assert_contains "模式 5 失败文案点名 xray" "${validate_xhttp_fail}" "xray 必需监听端口"


# 17) 安装失败诊断：在独立脚本里复现生产路径（set -e + ERR/EXIT 陷阱）
# 不放在 $( ) 里直接 set -e：bash 默认在命令替换中清除 errexit，ERR 陷阱语义会随版本漂移。
run_failure_scenario() { # $1=EXIT 陷阱体
    local script="${TMP_DIR}/failure-scenario.sh"
    {
        printf 'set -Eeuo pipefail\n'
        printf 'source %q\n' "${ROOT_DIR}/lib/log.sh"
        printf 'RUNTIME_LIB_DIR=%q\n' "${ROOT_DIR}/lib"
        printf 'source %q\n' "${ROOT_DIR}/lib/state.sh"
        printf 'source %q\n' "${ROOT_DIR}/lib/profile-common.sh"
        printf 'install_failure_begin reality-cloudfront\n'
        printf 'install_progress_begin reality-cloudfront\n'
        printf 'install_progress_stage services\n'
        printf 'EASY_ALL_LAST_ERROR=%q\n' 'Cloudflare API 请求失败：GET /zones'
        printf 'trap %q EXIT\n' "$1"
        printf 'false\n'
    } >"${script}"
    bash "${script}" 2>&1
}

reset_artifacts
failure_report=$(run_failure_scenario 'install_failure_report') || true
assert_contains "failure-report: mode" "${failure_report}" "模式：reality-cloudfront"
assert_contains "failure-report: stage" "${failure_report}" \
    "失败阶段：services（服务、证书与防火墙）"
assert_contains "failure-report: location" "${failure_report}" "失败位置："
assert_contains "failure-report: source file" "${failure_report}" "failure-scenario.sh:"
assert_contains "failure-report: command" "${failure_report}" "失败命令：false"
assert_contains "failure-report: message" "${failure_report}" \
    "错误信息：Cloudflare API 请求失败：GET /zones"

# 18) 失败报告只打印一次（退出清理与后续调用不应重复刷屏）
reset_artifacts
once=$(run_failure_scenario 'install_failure_report; install_failure_report') || true
assert_equal "failure-report: printed once" "1" "$(grep -c '安装失败' <<<"${once}")"

# 18b) 展示阶段的失败不再算“安装失败”（避免成功安装尾部命令报错时误导）
reset_artifacts
disarmed=$(bash -c '
    set -Eeuo pipefail
    source "$1/lib/log.sh"
    RUNTIME_LIB_DIR="$1/lib"
    source "$1/lib/profile-common.sh"
    install_failure_begin reality-cloudfront
    INSTALL_FAILURE_ARMED=0
    trap "install_failure_report" EXIT
    false
' _ "${ROOT_DIR}" 2>&1) || true
assert_not_contains "failure-report: disarmed after commit" "${disarmed}" "安装失败"

confirm_out=$(printf 'n\n' | (
    read_confirmation '确认？' answer 2>/dev/null
    printf '%s' "${answer}"
))
assert_equal "confirmation: reads answer" "n" "${confirm_out}"

# 27. 状态必需字段单一来源：launcher 分类与核心结构校验使用同一清单
launcher_fields_reality=$(bash -c 'source "$1/lib/state.sh"; state_required_fields reality-cloudfront' \
    _ "${ROOT_DIR}")
launcher_fields_plain=$(bash -c 'source "$1/lib/state.sh"; state_required_fields cloudfront' \
    _ "${ROOT_DIR}")
for field in VPS_PUBLIC_IPV4 CF_NODE_PREFIX OWNER_TOKEN DIRECT_DOMAIN DIRECT_NODE_NAME \
    REALITY_PRIVATE_KEY REALITY_PUBLIC_KEY REALITY_SHORT_ID; do
    assert_contains "reality-cloudfront 模式必需字段包含 ${field}" "${launcher_fields_reality}" "${field}"
done
assert_not_contains "模式 2 必需字段不含直连字段" "${launcher_fields_plain}" "DIRECT_DOMAIN"
assert_contains "两模式共同必需字段含 VPS_PUBLIC_IPV4" "${launcher_fields_plain}" "VPS_PUBLIC_IPV4"
assert_not_contains "字段清单不再保留已删除的 AnyTLS 字段" "${launcher_fields_reality}" "ANYTLS_"
launcher_body=$(<"${ROOT_DIR}/easy_all")
assert_contains "launcher 复用共享字段清单" "${launcher_body}" "state_missing_fields"
assert_not_contains "launcher 不再自带重复的必需字段函数" "${launcher_body}" \
    "cloudfront_state_required_fields"
assert_not_contains "launcher 不再引用已删除的旧状态库" "${launcher_body}" \
    "cloudflare_state_required_fields"
core_body=$(<"${ROOT_DIR}/lib/runtime-core.sh")
assert_contains "核心结构校验复用共享字段清单" \
    "$(awk '/^cdn_validate_state_structure\(\)/,/^}/' <<<"${core_body}")" \
    'state_required_fields "${protocol}"'
assert_contains "核心结构校验复用“值可为空”规则" \
    "$(awk '/^cdn_validate_state_structure\(\)/,/^}/' <<<"${core_body}")" \
    "state_field_allows_empty"

# launcher 分类：逐字段删除后必须判为不完整，完整状态仍判为完整。
write_state_fixture() { # $1=文件 $2=协议 $3=订阅模式
    local file=$1 protocol=$2 subscription_mode=${3:-deploy} field
    {
        printf 'STATE_VERSION="1"\n'
        printf 'PROTOCOL="%s"\n' "${protocol}"
        printf 'SUBSCRIPTION_MODE="%s"\n' "${subscription_mode}"
        while IFS= read -r field; do
            case "${field}" in
            PROTOCOL | SUBSCRIPTION_MODE) continue ;;
            CDN_TRAFFIC_PROTECTION_GB) printf '%s="985"\n' "${field}" ;;
            SCHEDULED_REBOOT_ENABLED) printf '%s="0"\n' "${field}" ;;
            SCHEDULED_REBOOT_HOUR) printf '%s="4"\n' "${field}" ;;
            *) printf '%s="值"\n' "${field}" ;;
            esac
        done < <(state_required_fields "${protocol}" "${subscription_mode}")
    } >"${file}"
}
launcher_state_complete() {
    bash -c 'source "$1"; launcher_state_complete "$2"' \
        _ "${ROOT_DIR}/easy_all" "$1"
}
fixture_dir="${TMP_DIR}/field-fixtures"
install -d -m 0700 "${fixture_dir}"
for protocol in cloudflare cloudfront reality-cloudfront reality-cloudflare; do
    fixture="${fixture_dir}/${protocol}.env"
    write_state_fixture "${fixture}" "${protocol}"
    launcher_state_complete "${fixture}" || fail "完整 ${protocol} 状态必须判为完整"
    fields=$(bash -c 'source "$1/lib/state.sh"; state_required_fields "$2"' _ "${ROOT_DIR}" "${protocol}")
    while IFS= read -r field; do
        [[ -n "${field}" ]] || continue
        partial="${fixture_dir}/${protocol}.${field}.env"
        grep -v "^${field}=" "${fixture}" >"${partial}"
        launcher_state_complete "${partial}" \
            && fail "缺少 ${protocol}.${field} 不得判为完整状态"
    done <<<"${fields}"
done
for field in VPS_PUBLIC_IPV4 CF_NODE_PREFIX OWNER_TOKEN DIRECT_DOMAIN; do
    assert_equal "示例字段 ${field} 已纳入字段清单" "1" \
        "$(grep -Ec "^${field}$" <<<"${launcher_fields_reality}")"
done

# 27b. 「字段存在」与「值非空」必须区分：合法空值仍算完整，真正缺字段只剩卸载通道。
empty_reboot_fixture="${fixture_dir}/empty-reboot.env"
sed 's/^SCHEDULED_REBOOT_HOUR=.*/SCHEDULED_REBOOT_HOUR=""/' \
    "${fixture_dir}/reality-cloudfront.env" >"${empty_reboot_fixture}"
launcher_state_complete "${empty_reboot_fixture}" \
    || fail "关闭定时重启时 HOUR 可为空，仍应判为完整"
sed 's/^SCHEDULED_REBOOT_ENABLED=.*/SCHEDULED_REBOOT_ENABLED="1"/' \
    "${empty_reboot_fixture}" >"${fixture_dir}/enabled-empty-hour.env"
launcher_state_complete "${fixture_dir}/enabled-empty-hour.env" \
    && fail "启用定时重启时空 HOUR 必须判为不完整"

deploy_without_snapshot="${fixture_dir}/cloudfront-empty-snapshot.env"
sed 's/^MIHOMO_TEMPLATE_SNAPSHOT=.*/MIHOMO_TEMPLATE_SNAPSHOT=""/' \
    "${fixture_dir}/cloudfront.env" >"${deploy_without_snapshot}"
launcher_state_complete "${deploy_without_snapshot}" \
    && fail "有订阅站点的模式不得接受空模板快照"

# 28. 不完整状态的卸载路由：两种不完整协议都只走本机通道，完整状态走严格路径
route_output=$(bash -c '
    source "$1"
    source "$(profile_file incomplete-cloudfront)"
    register_easy_all_command() { :; }
    uninstall_incomplete() { printf "LOCAL-ONLY\n"; }
    uninstall_all() { printf "STRICT\n"; }
    dispatch_profile_command incomplete-cloudfront uninstall
    dispatch_profile_command incomplete-reality-cloudfront uninstall
    dispatch_profile_command cloudfront uninstall
    dispatch_profile_command reality-cloudfront uninstall
' _ "${ROOT_DIR}/easy_all" 2>&1)
assert_equal "不完整走本机通道、完整走严格路径" \
    $'LOCAL-ONLY\nLOCAL-ONLY\nSTRICT\nSTRICT' "${route_output}"

# 真实卸载函数：只要本机清理，不调用 AWS/CF、不调用严格 load_state，并退出成功
incomplete_uninstall_output=""
incomplete_uninstall_status=0
run_incomplete_uninstall() { # 零参数入口
    local status=0
    local case_dir="${TMP_DIR}/incomplete-uninstall"
    mkdir -p "${case_dir}/state" "${case_dir}/subscriptions/data" \
        "${case_dir}/bin" "${case_dir}/singbox" "${case_dir}/xray" "${case_dir}/caddy" \
        "${case_dir}/units"
    : >"${case_dir}/state/state.env"
    : >"${case_dir}/xray/xray"
    : >"${case_dir}/units/easy_all-xray.service"
    EASY_ALL_STATE_DIR_OVERRIDE="${case_dir}/state" \
    EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${case_dir}/subscriptions/data" \
    COMMAND_INSTALL_DIR="${case_dir}/bin" \
    COMMAND_PATH="${case_dir}/bin/easy_all" \
    SINGBOX_BIN="${case_dir}/singbox/sing-box" \
    XRAY_BIN="${case_dir}/xray/xray" \
    CADDY_BIN="${case_dir}/caddy/caddy" \
    SINGBOX_SERVICE_FILE="${case_dir}/units/easy_all-singbox.service" \
    XRAY_SERVICE_FILE="${case_dir}/units/easy_all-xray.service" \
    CADDY_SERVICE_FILE="${case_dir}/units/easy_all-caddy.service" \
    bash -c '
        set -Eeuo pipefail
        source "$1/profiles/cloudfront.sh"
        require_root() { :; }
        acquire_runtime_write_lock() { :; }
        stop_maintenance_services() { :; }
        stop_services() { :; }
        systemctl() { :; }
        # 内核边界替身：本测试不触碰宿主 iptables；生产路径失败关闭由 metering 门禁覆盖。
        remove_cdn_traffic_protection_timer() { :; }
        cdn_traffic_counters_remove() { :; }
        # 探测日志同样属于内核/systemd 边界：生产路径的保守失败与重试口径由
        # test_probe_log.sh 的清理保守性用例覆盖。
        remove_probe_log() { :; }
        remove_certbot_deploy_hook() { :; }
        certificate_remove_lineage() { :; }
        restore_platform_security_state() { :; }
        restore_preinstall_firewall() { :; }
        restore_preinstall_ipv6() { :; }
        remove_daily_reboot_schedule() { :; }
        aws_cli() { printf "AWS-CALLED\n"; return 1; }
        cloudflare_api_request() { printf "CF-CALLED\n"; return 1; }
        load_state() { printf "STRICT-LOAD\n"; return 1; }
        FORCE=1
        arg_status=0
        arg_message=$(uninstall_incomplete --purge-cloud 2>&1) || arg_status=$?
        printf "ARG-STATUS=%s ARG-MESSAGE=%s\n" "${arg_status}" "${arg_message}"
        uninstall_incomplete
    ' _ "${ROOT_DIR}" 2>&1 || status=$?
    printf '%s\n' "${status}"
}
incomplete_uninstall_output=$(run_incomplete_uninstall)
incomplete_uninstall_status=${incomplete_uninstall_output##*$'\n'}
assert_equal "incomplete uninstall 退出 0" "0" "${incomplete_uninstall_status}"
assert_contains "incomplete uninstall 保留云端资源" \
    "${incomplete_uninstall_output}" "云端资源无法自动清理，需人工核对"
assert_contains "incomplete uninstall 拒绝旧参数" \
    "${incomplete_uninstall_output}" "ARG-STATUS=1"
assert_contains "incomplete uninstall 旧参数提示新用法" \
    "${incomplete_uninstall_output}" "uninstall 不支持参数"
assert_not_contains "incomplete uninstall 不调用 AWS" \
    "${incomplete_uninstall_output}" "AWS-CALLED"
assert_not_contains "incomplete uninstall 不调用 Cloudflare" \
    "${incomplete_uninstall_output}" "CF-CALLED"
assert_not_contains "incomplete uninstall 不走严格 load_state" \
    "${incomplete_uninstall_output}" "STRICT-LOAD"
assert_not_contains "incomplete uninstall 不再声称云端资源已保留" \
    "${incomplete_uninstall_output}" "云端资源已保留"

# 29. 回滚失败：保留安装进度标记与安装前快照，且 cleanup-partial 可重试
rollback_fail_output=$(EASY_ALL_GUARD_STATE_DIR="${TMP_DIR}/rb-state" \
    EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${TMP_DIR}/rb-progress/install-progress.env" \
    bash -c '
        set -Eeuo pipefail
        source "$1/profiles/cloudfront.sh"
        install -d -m 0700 "${EASY_ALL_GUARD_STATE_DIR}/backups"
        : >"${EASY_ALL_GUARD_STATE_DIR}/backups/pre-install-complete"
        install_progress_begin reality-cloudfront cloudfront
        stop_maintenance_services() { :; }
        stop_services() { :; }
        restore_install_snapshot() { return 1; }
        remove_daily_reboot_schedule() { :; }
        cdn_print_cloud_inventory() { :; }
        status=0
        rollback_fresh_install || status=$?
        printf "STATUS=%s\n" "${status}"
        [[ -f "$(install_progress_file)" ]] && printf "MARKER=kept\n"
        [[ -f "${EASY_ALL_GUARD_STATE_DIR}/backups/pre-install-complete" ]] \
            && printf "SNAPSHOT=kept\n"
    ' _ "${ROOT_DIR}" 2>&1) || true
assert_contains "回滚失败必须非零" "${rollback_fail_output}" "STATUS=1"
assert_contains "回滚失败保留安装进度标记" "${rollback_fail_output}" "MARKER=kept"
assert_contains "回滚失败保留安装前快照" "${rollback_fail_output}" "SNAPSHOT=kept"
assert_contains "回滚失败提示重试 cleanup-partial" "${rollback_fail_output}" \
    "sudo easy_all cleanup-partial"
assert_not_contains "回滚失败不得宣称已清理" "${rollback_fail_output}" "云端资源已保留；确认不再使用"

rollback_retry_output=$(EASY_ALL_GUARD_STATE_DIR="${TMP_DIR}/rb-state2" \
    EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${TMP_DIR}/rb-progress2/install-progress.env" \
    bash -c '
        set -Eeuo pipefail
        source "$1/profiles/cloudfront.sh"
        install_progress_begin reality-cloudfront cloudfront
        stop_maintenance_services() { :; }
        stop_services() { :; }
        cleanup_partial_install_local() { :; }
        cdn_cleanup_legacy_globalping_artifacts() { :; }
        cdn_legacy_reclaim_origin_firewall_rules() { :; }
        remove_cdn_traffic_protection_timer() { :; }
        cdn_traffic_counters_remove() { :; }
        remove_certbot_deploy_hook() { :; }
        cdn_remove_origin_lineage() { :; }
        remove_daily_reboot_schedule() { :; }
        remove_probe_log() { :; }
        cleanup_partial_install_files() { install_progress_clear; }
        cdn_print_cloud_inventory() { :; }
        rollback_fresh_install
        [[ ! -f "$(install_progress_file)" ]] && printf "MARKER=cleared\n"
    ' _ "${ROOT_DIR}" 2>&1) || true
assert_contains "清理成功后才清标记" "${rollback_retry_output}" "MARKER=cleared"

# 29b. restore_state_file 失败语义：返回非零，调用方（回滚）必须继续并保留恢复材料
restore_dir="${TMP_DIR}/restore-semantics"
mkdir -p "${restore_dir}/backup"
printf 'STATE_VERSION=1\n' >"${restore_dir}/backup/state.env"
restore_state_call() { # $1=目标 $2=是否注入 mv 失败
    local target=$1 fail_mv=${2:-0}
    bash -c '
        set -Eeuo pipefail
        source "$1/lib/state.sh"
        source "$1/lib/profile-common.sh"
        die() { printf "DIE:%s\n" "$*" >&2; exit 1; }
        fail() { printf "FAIL:%s\n" "$*" >&2; return 1; }
        cleanup_files=()
        if [[ "${FAIL_MV:-0}" == "1" ]]; then mv() { return 1; }; fi
        status=0
        restore_state_file "$2" "$3" || status=$?
        printf "STATUS=%s\n" "${status}"
    ' _ "${ROOT_DIR}" "${restore_dir}/backup/state.env" "${target}" 2>&1
}
restore_temp_output=$(FAIL_MV=0 restore_state_call "${restore_dir}/missing/state.env") \
    || true
assert_contains "恢复暂存创建失败必须返回错误" "${restore_temp_output}" \
    "创建状态恢复暂存文件失败"
assert_contains "恢复暂存创建失败必须返回 1" "${restore_temp_output}" "STATUS=1"
assert_not_contains "恢复暂存创建失败不得 die 退出整个回滚" "${restore_temp_output}" "DIE:"
mkdir -p "${restore_dir}/target"
restore_mv_output=$(FAIL_MV=1 restore_state_call "${restore_dir}/target/state.env") \
    || true
assert_contains "恢复最终 mv 失败必须返回错误" "${restore_mv_output}" \
    "原子恢复状态文件失败"
assert_contains "恢复最终 mv 失败必须返回 1" "${restore_mv_output}" "STATUS=1"
assert_not_contains "恢复最终 mv 失败不得 die 退出整个回滚" "${restore_mv_output}" "DIE:"

# 状态恢复失败：其余文件继续恢复，RUNTIME_TMP（含 part.* 备份）保留，临时 API 凭据删除。
preserve_dir="${TMP_DIR}/rollback-preserve"
mkdir -p "${preserve_dir}/tmp"
preserve_output=$(
    TMPDIR="${preserve_dir}/tmp" \
    RUNTIME_TMP= \
    EASY_ALL_STATE_DIR_OVERRIDE="${preserve_dir}/state" \
    EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${preserve_dir}/subs" \
    EASY_ALL_CERT_DIR_OVERRIDE="${preserve_dir}/state/certs" \
    RUNTIME_WRITE_LOCK_FILE_OVERRIDE="${preserve_dir}/runtime-write.lock" \
        bash -c '
            set -Eeuo pipefail
            source "$1/profiles/reality-cloudflare.sh"
            printf "%s\n" "${RUNTIME_TMP}" >"$2"
            mkdir -p "${STATE_DIR}" "${CERT_DIR}" "${SUBSCRIPTION_DIR}"
            UPDATE_SUB_BACKUP_DIR=$(make_temp_dir)
            printf "old-state\n" >"${UPDATE_SUB_BACKUP_DIR}/state.env"
            printf "new-cert\n" >"${CERT_FILE}"
            printf "old-cert\n" >"${UPDATE_SUB_BACKUP_DIR}/certificate.pem"
            UPDATE_SUB_ROLLBACK_NO_RESTART=1
            mv() { return 1; }
            status=0
            rollback_subscription_update || status=$?
            printf "ROLLBACK-STATUS=%s CERT=%s PRESERVE=%s\n" "${status}" \
                "$(cat "${CERT_FILE}")" "${PRESERVE_RUNTIME_TMP:-unset}"
            printf "headers\n" >"${RUNTIME_TMP}/cloudflare-api-headers"
            printf "payload\n" >"${RUNTIME_TMP}/cloudflare-api-payload"
            printf "X-Easy-All-Origin-Key: test-origin-key\n" >"${RUNTIME_TMP}/origin-header"
            cleanup
            printf "RUNTIME-TMP-EXISTS=%s\n" \
                "$([[ -d "${RUNTIME_TMP}" ]] && echo yes || echo no)"
            printf "HEADERS-EXISTS=%s PAYLOAD-EXISTS=%s ORIGIN-EXISTS=%s\n" \
                "$([[ -e "${RUNTIME_TMP}/cloudflare-api-headers" ]] && echo yes || echo no)" \
                "$([[ -e "${RUNTIME_TMP}/cloudflare-api-payload" ]] && echo yes || echo no)" \
                "$([[ -e "${RUNTIME_TMP}/origin-header" ]] && echo yes || echo no)"
        ' _ "${ROOT_DIR}" "${preserve_dir}/runtime-path" 2>&1
) || true
assert_contains "回滚中的状态恢复失败不得中止其余恢复" "${preserve_output}" \
    "ROLLBACK-STATUS=0"
assert_contains "状态恢复失败后证书继续恢复" "${preserve_output}" "CERT=old-cert"
assert_contains "状态恢复失败后设置保留临时目录" "${preserve_output}" "PRESERVE=1"
assert_contains "状态恢复失败后打印备份路径" "${preserve_output}" \
    "状态文件回滚失败；已保留回滚备份"
assert_contains "清理后 RUNTIME_TMP 仍存在" "${preserve_output}" "RUNTIME-TMP-EXISTS=yes"
assert_contains "保留前删除 API 请求头" "${preserve_output}" "HEADERS-EXISTS=no"
assert_contains "保留前删除 API 请求体" "${preserve_output}" "PAYLOAD-EXISTS=no"
assert_contains "保留前删除含源站密钥的探活头" "${preserve_output}" "ORIGIN-EXISTS=no"
preserve_runtime=$(<"${preserve_dir}/runtime-path")
[[ -d "${preserve_runtime}" ]] || fail "状态恢复失败后 RUNTIME_TMP 必须保留"
[[ -n "$(find "${preserve_runtime}" -maxdepth 1 -name 'part.*' -print -quit)" ]] \
    || fail "保留的 RUNTIME_TMP 必须包含 part.* 回滚备份"
[[ -z "$(find "${preserve_runtime}" -maxdepth 2 \
    \( -name 'cloudflare-api-headers' -o -name 'cloudflare-api-payload' \
    -o -name 'origin-header' \) -print -quit)" ]] \
    || fail "保留的 RUNTIME_TMP 不得残留 API 凭据与源站头密钥文件"

# 29c. 橙云凭据钩子：模式 4 安装尾部不再 command not found，保留目录不残留 Bearer Token
direct_hook_body=$(bash -c 'source "$1/profiles/reality-cloudflare.sh"; declare -F clear_profile_credentials' \
    _ "${ROOT_DIR}" 2>&1) || fail "reality-cloudflare 必须定义 clear_profile_credentials（127 退出的根因）"
assert_contains "橙云凭据钩子已定义" "${direct_hook_body}" "clear_profile_credentials"
direct_hook_output=$(
    RUNTIME_TMP="${TMP_DIR}/direct-hook-runtime" \
        bash -c '
            set -Eeuo pipefail
            source "$1/profiles/reality-cloudflare.sh"
            mkdir -p "${RUNTIME_TMP}"
            printf "Bearer secret-token\n" >"${RUNTIME_TMP}/cloudflare-api-headers"
            printf "payload\n" >"${RUNTIME_TMP}/cloudflare-api-payload"
            CLOUDFLARE_API_TOKEN=secret-token
            clear_profile_credentials
            [[ ! -e "${RUNTIME_TMP}/cloudflare-api-headers" ]] || exit 4
            [[ ! -e "${RUNTIME_TMP}/cloudflare-api-payload" ]] || exit 5
            [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]] || exit 6
            printf "HOOK-OK\n"
        ' _ "${ROOT_DIR}" 2>&1
) || fail "橙云凭据钩子调用失败（模式 4 安装尾部会以 127 退出）"
assert_contains "凭据钩子删除请求头/请求体并清空 Token" "${direct_hook_output}" "HOOK-OK"

# 29d. 确认阶段收到 INT/TERM：凭据在确认入口之前已清除，130/143 退出且跳过回滚与后续清理。
# 不分配终端、不后台运行：替身直接进入确认阶段并向自身发送信号，避免依赖 pty/python3。
# 必须使用真实的 clear_profile_credentials（CloudFront 钩子覆盖 AWS 变量），只检查哨兵文件与变量。
confirm_dir="${TMP_DIR}/confirm-signal"
for confirm_signal in INT TERM; do
    confirm_case="${confirm_dir}/${confirm_signal}"
    mkdir -p "${confirm_case}/state" "${confirm_case}/subs" "${confirm_case}/runtime"
    confirm_expected=130
    if [[ "${confirm_signal}" == "TERM" ]]; then
        confirm_expected=143
    fi
    cat >"${confirm_case}/confirm.sh" <<'SCRIPT'
set -Eeuo pipefail
source "${EASY_ALL_TEST_ROOT}/profiles/cloudfront.sh"
install_cleanup_perform() { : >"${CONFIRM_PERFORM}"; }
install_cleanup_after_failure() {
    : >"${CONFIRM_READY}"
    local precheck=ok
    [[ ! -e "${RUNTIME_TMP}/cloudflare-api-headers" ]] || precheck=fail
    [[ ! -e "${RUNTIME_TMP}/cloudflare-api-payload" ]] || precheck=fail
    [[ ! -e "${RUNTIME_TMP}/origin-header" ]] || precheck=fail
    [[ ! -e "${RUNTIME_TMP}/cloudfront-distribution.json" ]] || precheck=fail
    [[ ! -e "${RUNTIME_TMP}/cloudfront-disable.json" ]] || precheck=fail
    [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]] || precheck=fail
    [[ -z "${AWS_ACCESS_KEY_ID:-}" ]] || precheck=fail
    [[ -z "${AWS_SECRET_ACCESS_KEY:-}" ]] || precheck=fail
    printf '%s\n' "${precheck}" >"${CONFIRM_PRECHECK}"
    kill -"${CONFIRM_SIGNAL}" $$
    : >"${CONFIRM_AFTER}"
}
mkdir -p "${RUNTIME_TMP}"
printf 'Authorization: Bearer sentinel-token\n' >"${RUNTIME_TMP}/cloudflare-api-headers"
printf 'payload\n' >"${RUNTIME_TMP}/cloudflare-api-payload"
printf 'origin-header\n' >"${RUNTIME_TMP}/origin-header"
printf '{"DistributionConfig":{}}\n' >"${RUNTIME_TMP}/cloudfront-distribution.json"
printf '{"DistributionConfig":{}}\n' >"${RUNTIME_TMP}/cloudfront-disable.json"
CLOUDFLARE_API_TOKEN=not-a-real-token
AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE
AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY
INSTALL_ROLLBACK_ON_EXIT=1
exit 1
SCRIPT
    confirm_status=0
    EASY_ALL_TEST_ROOT="${ROOT_DIR}" \
    CONFIRM_SIGNAL="${confirm_signal}" \
    CONFIRM_READY="${confirm_case}/ready" \
    CONFIRM_PRECHECK="${confirm_case}/precheck" \
    CONFIRM_AFTER="${confirm_case}/after" \
    CONFIRM_PERFORM="${confirm_case}/perform" \
    RUNTIME_TMP="${confirm_case}/runtime" \
    EASY_ALL_STATE_DIR_OVERRIDE="${confirm_case}/state" \
    EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${confirm_case}/subs" \
        bash "${confirm_case}/confirm.sh" >"${confirm_case}/output.log" 2>&1 \
        || confirm_status=$?
    confirm_result="STATUS=${confirm_status} READY=$([[ -e "${confirm_case}/ready" ]] \
        && echo yes || echo no) PRECHECK=$(cat "${confirm_case}/precheck" 2>/dev/null || true) \
        AFTER=$([[ -e "${confirm_case}/after" ]] && echo yes || echo no) \
        PERFORM=$([[ -e "${confirm_case}/perform" ]] && echo yes || echo no)"
    assert_contains "确认阶段 ${confirm_signal} 以 ${confirm_expected} 退出" \
        "${confirm_result}" "STATUS=${confirm_expected}"
    assert_contains "确认阶段 ${confirm_signal} 确实到达确认入口" "${confirm_result}" "READY=yes"
    assert_contains "确认阶段 ${confirm_signal} 进入确认前凭据已清除" "${confirm_result}" "PRECHECK=ok"
    assert_contains "确认阶段 ${confirm_signal} 跳过后续清理" "${confirm_result}" "AFTER=no"
    assert_contains "确认阶段 ${confirm_signal} 不执行回滚" "${confirm_result}" "PERFORM=no"
done

# 29e. verify-cores 临时目录：自建的成功/失败路径回收，外部注入的不删除。
verify_stub_repo="${TMP_DIR}/verify-cores-repo"
mkdir -p "${verify_stub_repo}"
cp -R "${ROOT_DIR}/lib" "${ROOT_DIR}/profiles" "${ROOT_DIR}/scripts" \
    "${ROOT_DIR}/templates" "${verify_stub_repo}/"
cat >"${verify_stub_repo}/lib/singbox-core.sh" <<'STUB'
EASY_ALL_SINGBOX_CORE_LOADED=1
SINGBOX_VERSION=1.14.4
singbox_version() { printf '%s\n' "${SINGBOX_VERSION}"; }
singbox_binary_version() { [[ -x "$1" ]] && printf '%s\n' "${SINGBOX_VERSION}"; }
singbox_installed_version() { singbox_binary_version "${SINGBOX_BIN}"; }
download_singbox() {
    install -d -m 0755 "$(dirname "${SINGBOX_BIN}")"
    printf '#!/bin/sh\nexit 0\n' >"${SINGBOX_BIN}"
    chmod 0755 "${SINGBOX_BIN}"
}
install_singbox_service() { :; }
STUB
cat >"${verify_stub_repo}/lib/xray-core.sh" <<'STUB'
EASY_ALL_XRAY_CORE_LOADED=1
xray_binary_version() { [[ -x "$1" ]] && printf '26.11.9\n'; }
xray_installed_version() { xray_binary_version "${XRAY_BIN}"; }
download_xray() {
    install -d -m 0755 "$(dirname "${XRAY_BIN}")"
    cat >"${XRAY_BIN}" <<'CORE'
#!/bin/sh
case "${1:-}" in
version)
    printf 'Xray 26.11.9 (Xray, Penetrates Everything.) test\n'
    ;;
x25519)
    # 真实 v26.11.9 的三行输出：第三行 Hash32 必须被解析器跳过，不得当作公钥。
    printf 'PrivateKey: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n'
    printf 'Password (PublicKey): BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB\n'
    printf 'Hash32: HHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHH\n'
    ;;
esac
exit 0
CORE
    chmod 0755 "${XRAY_BIN}"
}
install_xray_service() { :; }
STUB
cat >"${verify_stub_repo}/lib/caddy-core.sh" <<'STUB'
EASY_ALL_CADDY_CORE_LOADED=1
CADDY_VERSION=2.11.9
caddy_version() { printf '%s\n' "${CADDY_VERSION}"; }
caddy_binary_version() { [[ -x "$1" ]] && printf 'v%s\n' "${CADDY_VERSION}"; }
caddy_installed_version() { caddy_binary_version "${CADDY_BIN}"; }
download_caddy() {
    install -d -m 0755 "$(dirname "${CADDY_BIN}")"
    printf '#!/bin/sh\nexit 0\n' >"${CADDY_BIN}"
    chmod 0755 "${CADDY_BIN}"
}
install_caddy_service() { :; }
STUB
verify_success_tmp="${TMP_DIR}/verify-success-tmp"
mkdir -p "${verify_success_tmp}"
verify_success_output=$(
    TMPDIR="${verify_success_tmp}" \
    RUNTIME_TMP= \
    EASY_ALL_DOWNLOAD_CORES=1 \
    SINGBOX_BIN="${TMP_DIR}/verify-core-bin/sing-box" \
    XRAY_BIN="${TMP_DIR}/verify-core-bin/xray" \
    CADDY_BIN="${TMP_DIR}/verify-core-bin/caddy" \
        bash "${verify_stub_repo}/scripts/verify-cores.sh" 2>&1
) || fail "verify-cores 成功路径未通过：${verify_success_output}"
assert_contains "verify-cores 成功完成" "${verify_success_output}" "ok - verify-cores 完成"
[[ -z "$(find "${verify_success_tmp}" -mindepth 1 -maxdepth 1 -print -quit)" ]] \
    || fail "verify-cores 成功退出必须回收自建临时目录"

verify_fail_tmp="${TMP_DIR}/verify-fail-tmp"
mkdir -p "${verify_fail_tmp}" "${TMP_DIR}/verify-fake-bin"
printf '#!/usr/bin/env bash\nexit 6\n' >"${TMP_DIR}/verify-fake-bin/curl"
chmod 0755 "${TMP_DIR}/verify-fake-bin/curl"
verify_fail_output=$(
    TMPDIR="${verify_fail_tmp}" \
    RUNTIME_TMP= \
    EASY_ALL_DOWNLOAD_CORES=1 \
    PATH="${TMP_DIR}/verify-fake-bin:${PATH}" \
        bash "${ROOT_DIR}/scripts/verify-cores.sh" 2>&1
) || true
assert_contains "verify-cores 下载失败如实报错" "${verify_fail_output}" "下载 sing-box 归档失败"
[[ -z "$(find "${verify_fail_tmp}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]] \
    || fail "verify-cores 下载失败退出必须回收自建临时目录"

verify_external="${TMP_DIR}/verify-external-runtime"
mkdir -p "${verify_external}"
verify_external_output=$(
    TMPDIR="${verify_fail_tmp}" \
    RUNTIME_TMP="${verify_external}" \
    EASY_ALL_DOWNLOAD_CORES=1 \
    PATH="${TMP_DIR}/verify-fake-bin:${PATH}" \
        bash "${ROOT_DIR}/scripts/verify-cores.sh" 2>&1
) || true
assert_contains "verify-cores 外部注入失败仍如实报错" "${verify_external_output}" \
    "下载 sing-box 归档失败"
[[ -d "${verify_external}" ]] || fail "verify-cores 不得删除外部注入的 RUNTIME_TMP"

# 29f. bootstrap SIGTERM 回收暂存目录（e2e）。
# register-command 的 TERM 回收需要 root 且会替换 /usr/local/lib，非 root CI 无法 e2e；
# 这里只做静态核对，并在交付证据中说明限制，不写成已验证。
if command -v python3 >/dev/null 2>&1; then
    bootstrap_dir="${TMP_DIR}/bootstrap-term"
    mkdir -p "${bootstrap_dir}/tmp-root" "${bootstrap_dir}/bin"
    cat >"${bootstrap_dir}/bin/id" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then printf '0\n'; exit 0; fi
exec /usr/bin/id "$@"
STUB
    cat >"${bootstrap_dir}/bin/mktemp" <<'STUB'
#!/usr/bin/env bash
dir="${BOOTSTRAP_TMP_ROOT}/tmp.$$.${RANDOM}"
mkdir -p "${dir}" || exit 1
printf '%s\n' "${dir}"
STUB
    cat >"${bootstrap_dir}/bin/git" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$$" >"${BOOTSTRAP_GIT_PID}"
printf 'ready\n' >"${BOOTSTRAP_READY}"
sleep 30
STUB
    chmod 0755 "${bootstrap_dir}/bin/id" "${bootstrap_dir}/bin/mktemp" \
        "${bootstrap_dir}/bin/git"
    bootstrap_result=$(
        BOOTSTRAP_TMP_ROOT="${bootstrap_dir}/tmp-root" \
        BOOTSTRAP_GIT_PID="${bootstrap_dir}/git.pid" \
        BOOTSTRAP_READY="${bootstrap_dir}/ready" \
        BOOTSTRAP_LOG="${bootstrap_dir}/bootstrap.log" \
        EASY_ALL_STATE_FILE_OVERRIDE="${bootstrap_dir}/no-state" \
        EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${bootstrap_dir}/no-marker" \
        PATH="${bootstrap_dir}/bin:${PATH}" \
            python3 - "${ROOT_DIR}/bootstrap.sh" <<'PY'
import os, signal, sys, time
pid = os.fork()
if pid == 0:
    log = os.open(os.environ["BOOTSTRAP_LOG"], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.dup2(log, 1)
    os.dup2(log, 2)
    os.setsid()
    os.execvpe("bash", ["bash", sys.argv[1], "help"], os.environ)
deadline = time.time() + 10
while time.time() < deadline and not os.path.exists(os.environ["BOOTSTRAP_READY"]):
    time.sleep(0.05)
if not os.path.exists(os.environ["BOOTSTRAP_READY"]):
    os.kill(pid, signal.SIGKILL)
    print("READY-TIMEOUT")
    sys.exit(3)
os.killpg(os.getpgid(pid), signal.SIGTERM)
_, status = os.waitpid(pid, 0)
code = os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status)
print("STATUS=%d" % code)
PY
    ) || fail "bootstrap SIGTERM e2e 驱动失败"
    assert_contains "bootstrap 收到 SIGTERM 以 143 退出" "${bootstrap_result}" "STATUS=143"
    [[ -z "$(find "${bootstrap_dir}/tmp-root" -mindepth 1 -maxdepth 1 -print -quit)" ]] \
        || fail "bootstrap 收到 SIGTERM 必须回收临时目录"
else
    skip_case "bootstrap SIGTERM 回收" "缺少 python3"
fi
register_static=$(sed -n \
    '/if \[\[ "\${command}" == "register-command" \]\]/,/unified_register_easy_all_command/p' \
    "${ROOT_DIR}/easy_all")
assert_contains "register-command 保留 EXIT 清理" "${register_static}" "trap cleanup EXIT"
assert_contains "register-command 显式处理 SIGTERM" "${register_static}" "trap 'exit 143' TERM"
assert_contains "register-command 显式处理 SIGINT" "${register_static}" "trap 'exit 130' INT"

# 29g. register 暂存目录的回收只针对「陈旧」目录：register-command 不能额外取锁
# （bootstrap 已持有同一把 flock，子进程再取会死锁），所以必须用 mtime 阈值区分
# “上次中断遗留”与“另一个并发注册正在填装”，不能一刀切删除。
# easy_all 的 EASY_ALL_INSTALL_DIR 是只读固定路径，这里抽出函数原文、改环境变量驱动。
reclaim_impl="${TMP_DIR}/register-reclaim.sh"
{
    printf 'info() { printf "INFO: %%s\\n" "$*"; }\n'
    sed -n '/^reclaim_stale_register_stages() {$/,/^}$/p' "${ROOT_DIR}/easy_all"
    printf 'reclaim_stale_register_stages\n'
} >"${reclaim_impl}"
grep -q '^reclaim_stale_register_stages() {' "${reclaim_impl}" \
    || fail "无法提取 reclaim_stale_register_stages 实现（函数签名可能已改动）"
reclaim_case="${TMP_DIR}/register-reclaim"
rm -rf -- "${reclaim_case}"
mkdir -p "${reclaim_case}/lib/easy_all.stage.old/deep" \
    "${reclaim_case}/lib/easy_all.stage.fresh" \
    "${reclaim_case}/lib/easy_all.previous.4242"
# 陈旧：mtime 退到很远的过去；新鲜：保持当前时间（另一个并发注册的暂存目录）。
touch -t 202001010000 "${reclaim_case}/lib/easy_all.stage.old" \
    "${reclaim_case}/lib/easy_all.stage.old/deep"
reclaim_output=$(EASY_ALL_INSTALL_DIR="${reclaim_case}/lib/easy_all" \
    bash "${reclaim_impl}" 2>&1)
[[ ! -d "${reclaim_case}/lib/easy_all.stage.old" ]] \
    || fail "陈旧 stage 目录（中断遗留）必须被回收"
[[ -d "${reclaim_case}/lib/easy_all.stage.fresh" ]] \
    || fail "新鲜 stage 目录（并发注册正在填装）不得被回收"
[[ -d "${reclaim_case}/lib/easy_all.previous.4242" ]] \
    || fail "reclaim 不得触碰 .previous.* 目录"
assert_contains "回收陈旧 stage 目录会留一条日志" "${reclaim_output}" \
    "已回收上次注册中断遗留的暂存目录"
rm -rf -- "${reclaim_case}"

# 30. 旧 cdn/combined 标记：launcher 不加载已删除的 Profile，只保留新键路由
legacy_route=$(bash -c '
    source "$1"
    for mode in cdn combined combined-cloudfront combined-cloudflare reality; do
        # launcher_die 直接退出进程：每个模式必须在独立子 shell 里探测。
        if ( profile_file "${mode}" >/dev/null 2>&1 ); then
            printf "%s=loaded\n" "${mode}"
        else
            printf "%s=rejected\n" "${mode}"
        fi
    done
    printf "reality-cloudfront=%s\n" "$(basename "$(profile_file reality-cloudfront)")"
    printf "reality-cloudflare=%s\n" "$(basename "$(profile_file reality-cloudflare)")"
    printf "reality-cloudflare=%s\n" "$(basename "$(profile_file reality-cloudflare)")"
    printf "incomplete-reality-cloudflare=%s\n" \
        "$(basename "$(profile_file incomplete-reality-cloudflare)")"
' _ "${ROOT_DIR}/easy_all" 2>&1)
for legacy in cdn combined combined-cloudfront combined-cloudflare reality; do
    assert_contains "旧模式 ${legacy} 不加载 Profile" "${legacy_route}" "${legacy}=rejected"
done
assert_contains "模式 3 路由到 reality-cloudfront.sh" "${legacy_route}" "reality-cloudfront=reality-cloudfront.sh"
assert_contains "模式 4 路由到 reality-cloudflare.sh" "${legacy_route}" \
    "reality-cloudflare=reality-cloudflare.sh"
assert_contains "模式 4 不完整状态路由到 reality-cloudflare.sh" "${legacy_route}" \
    "incomplete-reality-cloudflare=reality-cloudflare.sh"
[[ ! -e "${ROOT_DIR}/profiles/cdn.sh" ]] || fail "旧 profiles/cdn.sh 必须已删除"
[[ ! -e "${ROOT_DIR}/profiles/combined.sh" ]] || fail "旧 profiles/combined.sh 必须已删除"
[[ ! -e "${ROOT_DIR}/profiles/combined-cloudflare.sh" ]] || fail "旧 profiles/combined-cloudflare.sh 必须已删除"

# 新链路清理删除自有 certbot lineage，且不调用云端 API
core_cleanup_body=$(awk '/^cleanup_partial_install\(\)/,/^}/' "${ROOT_DIR}/lib/cloudfront-mode.sh")
assert_contains "新链路清理删除自有 certbot lineage" "${core_cleanup_body}" \
    "certificate_remove_lineage"
assert_not_contains "本机清理不调用 AWS" "${core_cleanup_body}" "aws_cli"
assert_not_contains "本机清理不调用 Cloudflare API" "${core_cleanup_body}" \
    "cloudflare_api_request"
lineage_body=$(awk '/^certificate_remove_lineage\(\)/,/^}/' "${ROOT_DIR}/lib/runtime-core.sh")
assert_contains "lineage 删除只用固定自有名称" "${lineage_body}" "CERTBOT_LINEAGE_NAME"

# 31. uninstall_all 入口级用例：无参数默认清理云端与本机（design §8）。
# 宿主边界（systemctl/ufw/iptables/crontab/sshd/curl/aws/flock/install）用 PATH 替身记录；
# 删除边界用 rm 替身：只真删 ${case_dir} 内的路径，其余路径写 refusals 日志后跳过。
# COMMAND_PATH/COMMAND_INSTALL_DIR/UFW_DEFAULT_CONFIG/CDN_TRAFFIC_GUARD_*.{service,timer}
# 是生产库里的固定字面量，测试不改写它们，只按白名单断言没有触达别的宿主路径。
ENTRY_BIN="${TMP_DIR}/uninstall-entry/bin"
ENTRY_REAL_RM=$(command -v rm)
ENTRY_REAL_INSTALL=$(command -v install)
mkdir -p "${ENTRY_BIN}"

cat >"${ENTRY_BIN}/rm" <<'STUB'
#!/usr/bin/env bash
flags=()
paths=()
for arg in "$@"; do
    case "$arg" in
    --) ;;
    -*) flags+=("$arg") ;;
    *)
        case "$arg" in
        "${ENTRY_TMP_ROOT}" | "${ENTRY_TMP_ROOT}"/*) paths+=("$arg") ;;
        *) printf '%s\n' "$arg" >>"${ENTRY_RM_LOG}" ;;
        esac
        ;;
    esac
done
((${#paths[@]})) || exit 0
exec "${ENTRY_REAL_RM}" "${flags[@]}" "${paths[@]}"
STUB

cat >"${ENTRY_BIN}/iptables" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "iptables $*" >>"${ENTRY_CMD_LOG}"
[[ "${ENTRY_IPTABLES_FAIL:-0}" == "1" ]] && exit 1
exit 0
STUB

cat >"${ENTRY_BIN}/install" <<'STUB'
#!/usr/bin/env bash
args=()
while (($#)); do
    case "$1" in
    -o | --owner | -g | --group) shift 2 ;;
    *) args+=("$1"); shift ;;
    esac
done
exec "${ENTRY_REAL_INSTALL}" "${args[@]}"
STUB

for entry_stub in systemctl ufw crontab sshd; do
    cat >"${ENTRY_BIN}/${entry_stub}" <<STUB
#!/usr/bin/env bash
printf '%s\n' "${entry_stub} \$*" >>"\${ENTRY_CMD_LOG}"
exit 0
STUB
done

cat >"${ENTRY_BIN}/flock" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "flock $*" >>"${ENTRY_CMD_LOG}"
exit 0
STUB

cat >"${ENTRY_BIN}/curl" <<'STUB'
#!/usr/bin/env bash
method=GET
url=""
while (($#)); do
    case "$1" in
    -X) method=$2; shift 2 ;;
    -H | --data-binary | -w | --retry | --connect-timeout | --max-time) shift 2 ;;
    -sS | -s | -S | -fsSL) shift ;;
    *) url=$1; shift ;;
    esac
done
printf '%s %s\n' "${method}" "${url}" >>"${ENTRY_CURL_LOG}"
if [[ "${ENTRY_CLOUD_FAIL:-0}" == "1" ]]; then
    printf 'cloud api unavailable\n500'
    exit 0
fi
case "${method}" in
GET)
    case "${url}" in
    *"/dns_records?"*)
        type=""
        host=""
        query=${url#*\?}
        old_ifs=${IFS}
        IFS='&'
        for part in ${query}; do
            case "${part}" in
            type=*) type=${part#type=} ;;
            name=*) host=${part#name=} ;;
            esac
        done
        IFS=${old_ifs}
        content=${ENTRY_A_CONTENT}
        proxied=false
        if [[ "${type}" != "A" ]]; then
            content=${ENTRY_CNAME_CONTENT}
        fi
        if [[ "${host}" == "${ENTRY_PROXIED_HOST}" ]]; then
            proxied=true
        fi
        printf '{"success":true,"result":[{"id":"rec-%s-%s","name":"%s","type":"%s","content":"%s","comment":"%s","proxied":%s}]}\n200' \
            "${host}" "${type}" "${host}" "${type}" "${content}" "${ENTRY_RECORD_COMMENT}" "${proxied}"
        ;;
    *"/rulesets/"*)
        digest=$(printf '%s' "${ENTRY_SUB_HOST}" | openssl dgst -sha256 | awk '{print $NF}' | tr 'A-F' 'a-f')
        expression="http.host eq \\\"${ENTRY_SUB_HOST}\\\""
        printf '{"success":true,"result":{"rules":[{"id":"%s","ref":"easy_all-%s","action":"route","expression":"%s"}]}}\n200' \
            "${ENTRY_RULE_ID}" "${digest:0:16}" "${expression}"
        ;;
    *) printf '{"success":true,"result":null}\n200' ;;
    esac
    ;;
*)
    printf '{"success":true,"result":null}\n200'
    ;;
esac
STUB

cat >"${ENTRY_BIN}/aws" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${ENTRY_AWS_LOG}"
[[ "${ENTRY_AWS_FAIL:-0}" == "1" ]] && exit 254
# 传播竞态：同一查询需要先返回旧值再返回新值，按行弹出的序列文件模拟。
next_response() { # $1=序列文件 $2=默认响应
    local file=$1 default=$2 line
    if [[ -n "${file}" && -s "${file}" ]]; then
        line=$(head -n 1 "${file}")
        tail -n +2 "${file}" >"${file}.next"
        mv "${file}.next" "${file}"
        printf '%s\n' "${line}"
    else
        printf '%s\n' "${default}"
    fi
}
joined=" $* "
case "${joined}" in
*" cloudfront get-distribution-config "*) printf '%s\n' "${ENTRY_DIST_CONFIG_JSON}" ;;
*" cloudfront get-distribution "*)
    response=$(next_response "${ENTRY_DIST_SEQUENCE_FILE:-}" "${ENTRY_DIST_STATUS_JSON}")
    # 回放真实服务约束：delete-distribution 要求分发已禁用（最后一次观察 Enabled=false）。
    # Enabled 是布尔值，`// empty` 会把 false 当空值吞掉，必须显式 tostring。
    jq -r '.Distribution.DistributionConfig.Enabled | tostring' <<<"${response}" \
        >>"${ENTRY_AWS_LOG}.dist-enabled" 2>/dev/null || true
    # 真实 CLI 按 --query/--output 渲染响应：旧实现只问 Status（text），新实现取整份 JSON。
    if [[ "${joined}" == *" --query "* ]]; then
        printf 'Deployed\n'
    else
        printf '%s\n' "${response}"
    fi
    ;;
*" cloudfront update-distribution "*) printf '{}\n' ;;
*" cloudfront delete-distribution "*)
    last_enabled=$(tail -n 1 "${ENTRY_AWS_LOG}.dist-enabled" 2>/dev/null || true)
    if [[ "${last_enabled}" != "false" ]]; then
        printf 'DistributionNotDisabled\n' >&2
        exit 254
    fi
    printf '{}\n'
    ;;
*" acm describe-certificate "*) next_response "${ENTRY_ACM_SEQUENCE_FILE:-}" "${ENTRY_ACM_DESCRIPTION_JSON}" ;;
*" acm list-tags-for-certificate "*) printf '%s\n' "${ENTRY_ACM_TAGS_JSON}" ;;
*" acm delete-certificate "*) printf '{}\n' ;;
*) printf '{}\n' ;;
esac
exit 0
STUB
chmod 0755 "${ENTRY_BIN}/rm" "${ENTRY_BIN}/iptables" "${ENTRY_BIN}/install" \
    "${ENTRY_BIN}/systemctl" "${ENTRY_BIN}/ufw" "${ENTRY_BIN}/crontab" \
    "${ENTRY_BIN}/sshd" "${ENTRY_BIN}/flock" "${ENTRY_BIN}/curl" "${ENTRY_BIN}/aws"

write_uninstall_entry_state() { # $1=状态文件 $2=协议
    local file=$1 protocol=$2
    {
        # PROTOCOL 是 save_state 必写的公共字段：缺了它这份状态不是产品能产出的形态，
        # 也过不了 load_state 的键名白名单（白名单要从 PROTOCOL 派生字段集）。
        printf '%s\n' \
            "STATE_VERSION=1" \
            "PROTOCOL=${protocol}" \
            'TCP_ACCELERATION=off' \
            'VPS_PUBLIC_IPV4=203.0.113.10' \
            'CF_ZONE=example.com' \
            'CLOUDFLARE_ZONE_ID=zone123' \
            'SUBSCRIPTION_MODE=deploy' \
            'SUB_DOWNLOAD_NAME=EASY_ALL' \
            'OWNER_TOKEN=ownertoken-zmtpjzfs' \
            'ALLOWED_TOKENS=\{\"owner\":\"token-abcdefgh\"\}' \
            'SUBSCRIPTION_CONFIG=\{\"allowedTokens\":\{\"owner\":\"token-abcdefgh\"\}\,\"nodes\":\[\]\}' \
            'MIHOMO_TEMPLATE_SNAPSHOT=1' \
            'SCHEDULED_REBOOT_ENABLED=0' \
            'SCHEDULED_REBOOT_HOUR=4'
        case "${protocol}" in
        cloudflare)
            printf '%s\n' \
                'CF_NODE_DOMAIN=cf.example.com' \
                'CF_NODE_PREFIX=CF' \
                'VLESS_UUID=11111111-2222-4333-8444-555555555555' \
                'VLESS_PATH=/vless-0123456789ab' \
                'CLOUDFLARE_ORIGIN_CERT_ID=cert1' \
                'CLOUDFLARE_ORIGIN_CERT_EXPIRES_ON=2030-01-01'
            ;;
        cloudfront)
            printf '%s\n' \
                'CF_NODE_DOMAIN=cf.example.com' \
                'CF_NODE_PREFIX=CF' \
                'VLESS_UUID=11111111-2222-4333-8444-555555555555' \
                'VLESS_PATH=/vless-0123456789ab' \
                'SUBSCRIPTION_DOMAIN=sub.example.com' \
                'CF_ORIGIN_DOMAIN=origin.example.com' \
                'ORIGIN_HEADER_SECRET=0123456789abcdef0123456789abcdef' \
                'AWS_CLOUDFRONT_DISTRIBUTION_ID=EDFDVBD6EXAMPLE' \
                'AWS_CLOUDFRONT_DOMAIN=d111111abcdef8.cloudfront.net' \
                'AWS_ACM_CERTIFICATE_ARN=arn:aws:acm:us-east-1:123456789012:certificate/x' \
                'CDN_TRAFFIC_PROTECTION_GB=985'
            ;;
        reality-cloudflare)
            printf '%s\n' \
                'DIRECT_DOMAIN=direct.example.com' \
                'DIRECT_NODE_NAME=direct' \
                'REALITY_PRIVATE_KEY=QUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUE' \
                'REALITY_PUBLIC_KEY=QkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkI' \
                'REALITY_SHORT_ID=0123456789abcdef' \
                'CF_NODE_DOMAIN=cf.example.com' \
                'CF_NODE_PREFIX=CF' \
                'VLESS_UUID=11111111-2222-4333-8444-555555555555' \
                'VLESS_PATH=/vless-0123456789ab' \
                'CLOUDFLARE_ORIGIN_RULESET_ID=rs1' \
                'CLOUDFLARE_ORIGIN_RULE_ID=rule1'
            ;;
        reality-cloudfront)
            printf '%s\n' \
                'DIRECT_DOMAIN=direct.example.com' \
                'DIRECT_NODE_NAME=direct' \
                'REALITY_PRIVATE_KEY=QUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUE' \
                'REALITY_PUBLIC_KEY=QkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkI' \
                'REALITY_SHORT_ID=0123456789abcdef' \
                'CF_NODE_DOMAIN=cf.example.com' \
                'CF_NODE_PREFIX=CF' \
                'VLESS_UUID=11111111-2222-4333-8444-555555555555' \
                'VLESS_PATH=/vless-0123456789ab' \
                'SUBSCRIPTION_DOMAIN=sub.example.com' \
                'CF_ORIGIN_DOMAIN=origin.example.com' \
                'ORIGIN_HEADER_SECRET=0123456789abcdef0123456789abcdef' \
                'AWS_CLOUDFRONT_DISTRIBUTION_ID=EDFDVBD6EXAMPLE' \
                'AWS_CLOUDFRONT_DOMAIN=d111111abcdef8.cloudfront.net' \
                'AWS_ACM_CERTIFICATE_ARN=arn:aws:acm:us-east-1:123456789012:certificate/x' \
                'CDN_TRAFFIC_PROTECTION_GB=985'
            ;;
        esac
    } >"${file}"
}

run_uninstall_entry() { # $1=label $2=profile $3=protocol $4=归注释 $5=cloud_fail $6=aws_fail
    local label=$1 profile=$2 protocol=$3 comment=$4 cloud_fail=$5 aws_fail=$6
    local case_dir="${TMP_DIR}/uninstall-entry/${label}"
    local output status=0 proxied_host="cf.example.com"
    rm -rf -- "${case_dir}"
    mkdir -p "${case_dir}/state" "${case_dir}/websub/subscriptions" \
        "${case_dir}/singbox" "${case_dir}/caddy" "${case_dir}/units" \
        "${case_dir}/runtime" "${case_dir}/counter"
    write_uninstall_entry_state "${case_dir}/state/state.env" "${protocol}"
    printf 'abcdefghijklmnopqrstuvwxyz012345\n' >"${case_dir}/state/cloudflare.token"
    : >"${case_dir}/websub/subscriptions/base64.txt"
    : >"${case_dir}/singbox/sing-box"
    : >"${case_dir}/caddy/caddy"
    : >"${case_dir}/units/easy_all-singbox.service"
    : >"${case_dir}/units/easy_all-caddy.service"
    case "${profile}" in
    cloudflare | reality-cloudflare | reality-cloudflare-xhttp)
        mkdir -p "${case_dir}/xray"
        : >"${case_dir}/xray/xray"
        : >"${case_dir}/units/easy_all-xray.service"
        ;;
    esac
    : >"${case_dir}/refusals.log"
    : >"${case_dir}/curl.log"
    : >"${case_dir}/aws.log"
    : >"${case_dir}/commands.log"
    output=$(
        PATH="${ENTRY_BIN}:${PATH}" \
        ENTRY_TMP_ROOT="${case_dir}" \
        ENTRY_REAL_RM="${ENTRY_REAL_RM}" \
        ENTRY_REAL_INSTALL="${ENTRY_REAL_INSTALL}" \
        ENTRY_RM_LOG="${case_dir}/refusals.log" \
        ENTRY_CURL_LOG="${case_dir}/curl.log" \
        ENTRY_AWS_LOG="${case_dir}/aws.log" \
        CAMOUFLAGE_DIR="${case_dir}/camouflage" \
        ENTRY_CMD_LOG="${case_dir}/commands.log" \
        ENTRY_CLOUD_FAIL="${cloud_fail}" \
        ENTRY_AWS_FAIL="${aws_fail}" \
        ENTRY_IPTABLES_FAIL="${ENTRY_IPTABLES_FAIL:-0}" \
        ENTRY_A_CONTENT="203.0.113.10" \
        ENTRY_CNAME_CONTENT="d111111abcdef8.cloudfront.net" \
        ENTRY_PROXIED_HOST="${proxied_host}" \
        ENTRY_RECORD_COMMENT="${comment}" \
        ENTRY_SUB_HOST="sub.example.com" \
        ENTRY_RULE_ID="rule1" \
        ENTRY_DIST_CONFIG_JSON='{"ETag":"ETAG1","DistributionConfig":{"Comment":"easy_all-cloudfront-cf.example.com","Aliases":{"Items":["cf.example.com","sub.example.com"]},"Origins":{"Items":[{"DomainName":"origin.example.com"}]},"Enabled":true}}' \
        ENTRY_DIST_STATUS_JSON='{"Distribution":{"Status":"Deployed","DistributionConfig":{"Enabled":false}}}' \
        ENTRY_DIST_SEQUENCE_FILE="${ENTRY_DIST_SEQUENCE_FILE:-}" \
        ENTRY_ACM_SEQUENCE_FILE="${ENTRY_ACM_SEQUENCE_FILE:-}" \
        ENTRY_ACM_DESCRIPTION_JSON='{"Certificate":{"DomainName":"cf.example.com","SubjectAlternativeNames":["sub.example.com"],"InUseBy":[]}}' \
        ENTRY_ACM_TAGS_JSON='{"Tags":[{"Key":"easy_all","Value":"managed"},{"Key":"easy_all-node","Value":"cf.example.com"}]}' \
        AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE \
        AWS_SECRET_ACCESS_KEY=test-secret-key-0123456789 \
        RUNTIME_TMP="${case_dir}/runtime" \
        RUNTIME_WRITE_LOCK_FILE_OVERRIDE="${case_dir}/runtime-write.lock" \
        CDN_TRAFFIC_COUNTER_DIR_OVERRIDE="${case_dir}/counter" \
        EASY_ALL_STATE_DIR_OVERRIDE="${case_dir}/state" \
        EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${case_dir}/websub/subscriptions" \
        EASY_ALL_CERT_DIR_OVERRIDE="${case_dir}/state/certs" \
        SINGBOX_BIN="${case_dir}/singbox/sing-box" \
        CADDY_BIN="${case_dir}/caddy/caddy" \
        XRAY_BIN="${case_dir}/xray/xray" \
        SINGBOX_SERVICE_FILE="${case_dir}/units/easy_all-singbox.service" \
        XRAY_SERVICE_FILE="${case_dir}/units/easy_all-xray.service" \
        CADDY_SERVICE_FILE="${case_dir}/units/easy_all-caddy.service" \
            bash -c '
                set -Eeuo pipefail
                source "$1/profiles/$2.sh"
                require_root() { :; }
                # 宿主边界：SSH/UFW/crontab/certbot/平台安全状态一律无副作用。
                restore_preinstall_firewall() { :; }
                restore_preinstall_ipv6() { :; }
                restore_platform_security_state() { :; }
                remove_daily_reboot_schedule() { :; }
                remove_certbot_deploy_hook() { :; }
                certificate_remove_lineage() { :; }
                # 生产轮询节奏由固定常量决定；这里只压缩 sleep，不改变判定条件。
                sleep() { :; }
                FORCE=1
                gate_status=0
                gate_message=$(uninstall_all --purge-cloud 2>&1) || gate_status=$?
                printf "GATE-STATUS=%s\n" "${gate_status}"
                printf "GATE-MESSAGE=%s\n" "${gate_message}"
                status=0
                uninstall_all || status=$?
                printf "UNINSTALL-STATUS=%s\n" "${status}"
            ' _ "${ROOT_DIR}" "${profile}" 2>&1
    ) || status=$?
    printf '%s\n' "${output}"
    return "${status}"
}

uninstall_entry_value() { # $1=输出 $2=字段
    printf '%s\n' "$1" | sed -n "s/^$2=//p" | tail -n 1
}

assert_uninstall_entry_cleanup() {
    TESTS_ASSERTED=$((TESTS_ASSERTED + 1)) # $1=label $2=case_dir
    local label=$1 case_dir=$2 path
    for path in state websub singbox caddy xray; do
        [[ ! -e "${case_dir}/${path}" ]] || fail "${label}: 本机路径未被删除：${path}"
    done
    [[ ! -e "${case_dir}/units/easy_all-singbox.service" ]] \
        || fail "${label}: sing-box 单元文件未删除"
    [[ ! -e "${case_dir}/units/easy_all-xray.service" ]] \
        || fail "${label}: Xray 单元文件未删除"
    [[ ! -e "${case_dir}/units/easy_all-caddy.service" ]] \
        || fail "${label}: Caddy 单元文件未删除"
}

assert_refusals_within() {
    TESTS_ASSERTED=$((TESTS_ASSERTED + 1)) # $1=label $2=日志 $3..=白名单
    local label=$1 log=$2 path candidate allowed
    shift 2
    while IFS= read -r path; do
        [[ -n "${path}" ]] || continue
        allowed=0
        for candidate in "$@"; do
            [[ "${path}" == "${candidate}" ]] && allowed=1
        done
        ((allowed == 1)) || fail "${label}: 触及白名单外的宿主路径：${path}"
    done <"${log}"
}

entry_combined_cf_dir="${TMP_DIR}/uninstall-entry/reality-cloudflare"
entry_combined_cf_output=$(run_uninstall_entry reality-cloudflare reality-cloudflare \
    reality-cloudflare "easy_all reality-cloudflare" 0 0)
assert_equal "模式 4 无参数卸载退出 0" "0" \
    "$(uninstall_entry_value "${entry_combined_cf_output}" UNINSTALL-STATUS)"
assert_contains "模式 4 默认删除直连 A 记录" "$(<"${entry_combined_cf_dir}/curl.log")" \
    "DELETE https://api.cloudflare.com/client/v4/zones/zone123/dns_records/rec-direct.example.com-A"
assert_contains "模式 4 默认删除节点/订阅 A 记录" "$(<"${entry_combined_cf_dir}/curl.log")" \
    "DELETE https://api.cloudflare.com/client/v4/zones/zone123/dns_records/rec-cf.example.com-A"
assert_contains "模式 4 默认删除 Origin Rule" "$(<"${entry_combined_cf_dir}/curl.log")" \
    "DELETE https://api.cloudflare.com/client/v4/zones/zone123/rulesets/rs1/rules/rule1"
assert_contains "模式 4 清单点名节点/订阅 A 记录" "${entry_combined_cf_output}" \
    "节点/订阅 A 记录（橙云）: cf.example.com -> 203.0.113.10"
assert_uninstall_entry_cleanup "模式 4" "${entry_combined_cf_dir}"
assert_contains "模式 4 拒绝删除宿主命令路径" \
    "$(<"${entry_combined_cf_dir}/refusals.log")" "/usr/local/bin/easy_all"
# XRAY_BIN / XRAY_SERVICE_FILE 已隔离到 case_dir：模式 4 卸载不得触及宿主或 CI 的 Xray 目录。
assert_refusals_within "模式 4" "${entry_combined_cf_dir}/refusals.log" \
    "/usr/local/bin/easy_all" "/usr/local/lib/easy_all" \
    "/var/www/easy_all/camouflage/index.html"

entry_cloudflare_dir="${TMP_DIR}/uninstall-entry/cloudflare"
entry_cloudflare_output=$(run_uninstall_entry cloudflare cloudflare cloudflare "easy_all cloudflare" 0 0)
assert_equal "模式 1 无参数卸载退出 0" "0" \
    "$(uninstall_entry_value "${entry_cloudflare_output}" UNINSTALL-STATUS)"
assert_contains "模式 1 默认删除橙云 A 记录" "$(<"${entry_cloudflare_dir}/curl.log")" \
    "DELETE https://api.cloudflare.com/client/v4/zones/zone123/dns_records/rec-cf.example.com-A"
assert_contains "模式 1 默认吊销 Origin CA" "$(<"${entry_cloudflare_dir}/curl.log")" \
    "DELETE https://api.cloudflare.com/client/v4/certificates/cert1"
assert_uninstall_entry_cleanup "模式 1" "${entry_cloudflare_dir}"
assert_contains "模式 1 拒绝删除宿主命令路径" "$(<"${entry_cloudflare_dir}/refusals.log")" \
    "/usr/local/bin/easy_all"
assert_contains "模式 1 拒绝删除宿主安装目录" "$(<"${entry_cloudflare_dir}/refusals.log")" \
    "/usr/local/lib/easy_all"
assert_refusals_within "模式 1" "${entry_cloudflare_dir}/refusals.log" \
    "/usr/local/bin/easy_all" "/usr/local/lib/easy_all"

entry_mode2_dir="${TMP_DIR}/uninstall-entry/cloudfront"
entry_mode2_output=$(run_uninstall_entry cloudfront cloudfront cloudfront "easy_all cloudfront" 0 0)
assert_equal "模式 2 无参数卸载退出 0" "0" \
    "$(uninstall_entry_value "${entry_mode2_output}" UNINSTALL-STATUS)"
assert_contains "模式 2 默认删除 CloudFront 分发" "$(<"${entry_mode2_dir}/aws.log")" \
    "delete-distribution"
assert_contains "模式 2 删除前完成部署等待" "$(<"${entry_mode2_dir}/aws.log")" \
    "cloudfront get-distribution --id EDFDVBD6EXAMPLE"
assert_contains "模式 2 默认删除源站 A 记录" "$(<"${entry_mode2_dir}/curl.log")" \
    "DELETE https://api.cloudflare.com/client/v4/zones/zone123/dns_records/rec-origin.example.com-A"
assert_not_contains "模式 2 不出现直连 A 记录" "${entry_mode2_output}" "直连 A 记录:"
assert_uninstall_entry_cleanup "模式 2" "${entry_mode2_dir}"
assert_refusals_within "模式 2" "${entry_mode2_dir}/refusals.log" \
    "/usr/local/bin/easy_all" "/usr/local/lib/easy_all" \
    "/etc/systemd/system/easy_all-cdn-traffic-guard.timer" \
    "/etc/systemd/system/easy_all-cdn-traffic-guard.service"

entry_cf_dir="${TMP_DIR}/uninstall-entry/reality-cloudfront"
entry_cf_output=$(run_uninstall_entry reality-cloudfront reality-cloudfront reality-cloudfront \
    "easy_all cloudfront" 0 0)
assert_equal "模式 3 无参数卸载退出 0" "0" \
    "$(uninstall_entry_value "${entry_cf_output}" UNINSTALL-STATUS)"
assert_contains "模式 3 默认删除 CloudFront 分发" "$(<"${entry_cf_dir}/aws.log")" \
    "delete-distribution"
assert_contains "模式 3 默认删除 ACM 证书" "$(<"${entry_cf_dir}/aws.log")" "acm delete-certificate"
assert_contains "模式 3 默认删除源站 A 记录" "$(<"${entry_cf_dir}/curl.log")" \
    "DELETE https://api.cloudflare.com/client/v4/zones/zone123/dns_records/rec-origin.example.com-A"
assert_contains "模式 3 默认删除节点 CNAME" "$(<"${entry_cf_dir}/curl.log")" \
    "DELETE https://api.cloudflare.com/client/v4/zones/zone123/dns_records/rec-cf.example.com-CNAME"
assert_contains "模式 3 默认删除直连 A 记录" "$(<"${entry_cf_dir}/curl.log")" \
    "DELETE https://api.cloudflare.com/client/v4/zones/zone123/dns_records/rec-direct.example.com-A"
assert_contains "模式 3 清单列出独立直连 A 记录" "${entry_cf_output}" \
    "直连 A 记录: direct.example.com -> 203.0.113.10"
assert_contains "模式 3 收尾披露 ACM validation CNAME 保留条件" "${entry_cf_output}" \
    "若有 ACM validation CNAME 因被其他证书复用或归属保护而保留，需核实无其他证书使用后人工删除"
assert_contains "模式 3 资源清单说明验证记录的清理条件" "${entry_cf_output}" \
    "ACM validation CNAME: 仅在 ACM 证书成功删除、无同账号其他证书复用且通过归属校验时一并清理"
assert_contains "模式 3 本机卸载先停服务与计量保护" "${entry_cf_output}" \
    "正在停止本机服务与流量计量保护"
assert_contains "模式 3 本机卸载清理证书与 hook" "${entry_cf_output}" \
    "正在清理本机证书与 Certbot hook"
assert_contains "模式 3 本机卸载恢复平台防护" "${entry_cf_output}" \
    "正在恢复 SSH、UFW 防火墙、IPv6 与探测日志规则"
assert_contains "模式 3 本机卸载移除程序与状态目录" "${entry_cf_output}" \
    "正在移除本机程序与状态目录"
assert_uninstall_entry_cleanup "模式 3" "${entry_cf_dir}"
assert_contains "模式 3 拒绝删除宿主命令路径" "$(<"${entry_cf_dir}/refusals.log")" \
    "/usr/local/bin/easy_all"
assert_contains "模式 3 拒绝删除宿主安装目录" "$(<"${entry_cf_dir}/refusals.log")" \
    "/usr/local/lib/easy_all"
assert_contains "模式 3 拒绝删除宿主计量单元" "$(<"${entry_cf_dir}/refusals.log")" \
    "/etc/systemd/system/easy_all-cdn-traffic-guard.timer"
assert_refusals_within "模式 3" "${entry_cf_dir}/refusals.log" \
    "/usr/local/bin/easy_all" "/usr/local/lib/easy_all" \
    "/etc/systemd/system/easy_all-cdn-traffic-guard.timer" \
    "/etc/systemd/system/easy_all-cdn-traffic-guard.service" \
    "/var/www/easy_all/camouflage/index.html"

entry_fail_dir="${TMP_DIR}/uninstall-entry/cloud-fail"
entry_fail_output=$(run_uninstall_entry cloud-fail reality-cloudflare reality-cloudflare "easy_all reality-cloudflare" 1 0)
assert_equal "云端失败时本机卸载照常完成但退出非零" "1" \
    "$(uninstall_entry_value "${entry_fail_output}" UNINSTALL-STATUS)"
assert_contains "云端失败时输出总体告警" "${entry_fail_output}" \
    "云端资源清理未完成；本机卸载继续"
assert_contains "云端失败时仍报告本机卸载完成" "${entry_fail_output}" \
    "easy_all 本机内容已卸载；云端清理结果见上方输出"
assert_uninstall_entry_cleanup "云端失败" "${entry_fail_dir}"
# 失败场景也按白名单上限核对：允许未执行到的删除不出现在日志，但不允许白名单外的宿主路径。
assert_refusals_within "云端失败" "${entry_fail_dir}/refusals.log" \
    "/usr/local/bin/easy_all" "/usr/local/lib/easy_all" \
    "/var/www/easy_all/camouflage/index.html" \
    "/etc/systemd/system/easy_all-xray.service" "/etc/easy_all/xray"

entry_both_dir="${TMP_DIR}/uninstall-entry/both-fail"
entry_both_output=$(ENTRY_IPTABLES_FAIL=1 run_uninstall_entry both-fail reality-cloudfront reality-cloudfront \
    "easy_all cloudfront" 1 1)
assert_equal "云端与本机同时失败时退出非零" "1" \
    "$(uninstall_entry_value "${entry_both_output}" UNINSTALL-STATUS)"
assert_contains "云端与本机同时失败时仍报告云端告警" "${entry_both_output}" \
    "云端资源清理未完成；本机卸载继续"
assert_contains "本机清理失败时保留现场" "${entry_both_output}" \
    "已保留本机状态与命令"
[[ -f "${entry_both_dir}/state/state.env" ]] \
    || fail "本机清理失败时不得删除状态文件"
[[ -d "${entry_both_dir}/websub/subscriptions" ]] \
    || fail "本机清理失败时不得删除订阅目录"
assert_refusals_within "云端与本机同时失败" "${entry_both_dir}/refusals.log" \
    "/usr/local/bin/easy_all" "/usr/local/lib/easy_all" \
    "/etc/systemd/system/easy_all-cdn-traffic-guard.timer" \
    "/etc/systemd/system/easy_all-cdn-traffic-guard.service"

# 32. 卸载传播竞态 a：禁用后的等待必须同时看到 Status=Deployed 与 Enabled=false。
# 传播期 get-distribution 仍返回旧配置（Deployed + Enabled=true）时，只按 Status 判定
# 会拿过期 ETag 去 delete-distribution 被服务端拒；序列先旧后新，删除必须成功。
ENTRY_DIST_SEQUENCE_FILE="${TMP_DIR}/dist-propagation-sequence.json"
printf '%s\n' \
    '{"Distribution":{"Status":"Deployed","DistributionConfig":{"Enabled":true}}}' \
    '{"Distribution":{"Status":"Deployed","DistributionConfig":{"Enabled":false}}}' \
    >"${ENTRY_DIST_SEQUENCE_FILE}"
entry_propagation_dir="${TMP_DIR}/uninstall-entry/propagation"
entry_propagation_output=$(run_uninstall_entry propagation cloudfront cloudfront \
    "easy_all cloudfront" 0 0)
unset ENTRY_DIST_SEQUENCE_FILE
assert_equal "旧 Deployed 后再见到禁用配置，卸载退出 0" "0" \
    "$(uninstall_entry_value "${entry_propagation_output}" UNINSTALL-STATUS)"
assert_contains "传播收敛后删除分发成功" "$(<"${entry_propagation_dir}/aws.log")" \
    "cloudfront delete-distribution"
assert_equal "传播期共查两次分发状态" "2" \
    "$(grep -c 'cloudfront get-distribution --id' "${entry_propagation_dir}/aws.log" || true)"

# 32b. 幂等重跑：分发已禁用（Enabled=false）时，等待首次返回即满足，不误报失败。
ENTRY_DIST_SEQUENCE_FILE="${TMP_DIR}/dist-already-disabled.json"
printf '%s\n' \
    '{"Distribution":{"Status":"Deployed","DistributionConfig":{"Enabled":false}}}' \
    >"${ENTRY_DIST_SEQUENCE_FILE}"
entry_disabled_dir="${TMP_DIR}/uninstall-entry/already-disabled"
entry_disabled_output=$(run_uninstall_entry already-disabled cloudfront cloudfront \
    "easy_all cloudfront" 0 0)
unset ENTRY_DIST_SEQUENCE_FILE
assert_equal "已禁用的分发卸载退出 0" "0" \
    "$(uninstall_entry_value "${entry_disabled_output}" UNINSTALL-STATUS)"
assert_equal "已禁用的分发只查一次状态" "1" \
    "$(grep -c 'cloudfront get-distribution --id' "${entry_disabled_dir}/aws.log" || true)"

# 33. 卸载传播竞态 b：删分发后 ACM 的 InUseBy 尚未收敛时，不能立即判为不归属。
# 首查带 InUseBy、第二次为空 → 有界重试后删除证书，退出码 0。
ENTRY_ACM_SEQUENCE_FILE="${TMP_DIR}/acm-settled-sequence.json"
printf '%s\n' \
    '{"Certificate":{"DomainName":"cf.example.com","SubjectAlternativeNames":["sub.example.com"],"InUseBy":["EDFDVBD6EXAMPLE"]}}' \
    '{"Certificate":{"DomainName":"cf.example.com","SubjectAlternativeNames":["sub.example.com"],"InUseBy":[]}}' \
    >"${ENTRY_ACM_SEQUENCE_FILE}"
entry_acm_settle_dir="${TMP_DIR}/uninstall-entry/acm-settle"
entry_acm_settle_output=$(run_uninstall_entry acm-settle reality-cloudfront reality-cloudfront \
    "easy_all cloudfront" 0 0)
unset ENTRY_ACM_SEQUENCE_FILE
assert_equal "ACM InUseBy 收敛后卸载退出 0" "0" \
    "$(uninstall_entry_value "${entry_acm_settle_output}" UNINSTALL-STATUS)"
assert_contains "InUseBy 收敛后删除 ACM 证书" "$(<"${entry_acm_settle_dir}/aws.log")" \
    "acm delete-certificate"
assert_equal "InUseBy 未收敛时重试 describe" "2" \
    "$(grep -c 'acm describe-certificate' "${entry_acm_settle_dir}/aws.log" || true)"

# 34. ACM 终态证书的重申请无法自愈（幂等 Token 只取回同一张证书）：必须快速失败、
# 点名 ARN 与删除指引，而不是在 validation CNAME 上空转到超时。
ACM_BIN="${TMP_DIR}/acm/bin"
mkdir -p "${ACM_BIN}"
cat >"${ACM_BIN}/aws" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${ACM_AWS_LOG}"
joined=" $* "
case "${joined}" in
*" acm describe-certificate "*) printf '%s\n' "${ACM_DESCRIBE_JSON}" ;;
*" acm list-tags-for-certificate "*)
    [[ "${ACM_TAGS_FAIL:-0}" != "1" ]] || exit 1
    printf '%s\n' "${ACM_TAGS_JSON}"
    ;;
*" acm request-certificate "*) printf '%s\n' "${ACM_REQUEST_ARN}" ;;
*) printf '{}\n' ;;
esac
exit 0
STUB
chmod 0755 "${ACM_BIN}/aws"

run_acm_terminal_case() { # $1=存量证书状态 $2=tags JSON $3=list-tags 查询失败
    local status_name=$1 tags_json=${2:-'{"Tags":[{"Key":"easy_all","Value":"managed"},{"Key":"easy_all-node","Value":"cf.example.com"}]}'}
    local tags_fail=${3:-0} case_dir="${TMP_DIR}/acm/${1}" describe_json status=0 output
    rm -rf -- "${case_dir}"
    mkdir -p "${case_dir}/state"
    describe_json=$(jq -cn --arg status "${status_name}" '{
        Certificate:{
            CertificateArn:"arn:aws:acm:us-east-1:123456789012:certificate/x",
            DomainName:"cf.example.com",
            Status:$status,
            SubjectAlternativeNames:["sub.example.com"],
            InUseBy:[],
            DomainValidationOptions:[{ResourceRecord:{
                Name:"_x.cf.example.com.",Type:"CNAME",Value:"_y.acm-validations.aws."}}]
        }}')
    output=$(PATH="${ACM_BIN}:${PATH}" \
        ACM_AWS_LOG="${case_dir}/aws.log" \
        ACM_DESCRIBE_JSON="${describe_json}" \
        ACM_TAGS_JSON="${tags_json}" \
        ACM_TAGS_FAIL="${tags_fail}" \
        ACM_REQUEST_ARN="arn:aws:acm:us-east-1:123456789012:certificate/x" \
        RUNTIME_TMP="${case_dir}/runtime" \
        EASY_ALL_STATE_DIR_OVERRIDE="${case_dir}/state" \
        EASY_ALL_CERT_DIR_OVERRIDE="${case_dir}/state/certs" \
        EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${case_dir}/state/subscriptions" \
        EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${case_dir}/progress/install-progress.env" \
        AWS_ACM_CERTIFICATE_ARN="arn:aws:acm:us-east-1:123456789012:certificate/x" \
        bash -c '
            source "$1/profiles/cloudfront.sh"
            CF_ZONE=example.com
            CF_NODE_DOMAIN=cf.example.com
            SUBSCRIPTION_DOMAIN=sub.example.com
            CF_ORIGIN_DOMAIN=origin.example.com
            # 生产等待节奏由固定常量决定；这里只压缩 sleep，不改变判定条件。
            sleep() { :; }
            dns_ensure_record() { printf "DNS %s\n" "$1"; }
            find_or_request_acm_certificate
        ' _ "${ROOT_DIR}" 2>&1) || status=$?
    printf 'STATUS=%s\n' "${status}"
    printf '%s\n' "${output}"
}

acm_terminal_output=$(run_acm_terminal_case VALIDATION_TIMED_OUT)
assert_equal "终态 ACM 证书立即失败" "1" \
    "$(printf '%s\n' "${acm_terminal_output}" | sed -n 's/^STATUS=//p')"
assert_contains "终态 ACM 证书点名 ARN" "${acm_terminal_output}" \
    "arn:aws:acm:us-east-1:123456789012:certificate/x"
assert_contains "终态 ACM 证书指向 AWS 控制台删除后重试" "${acm_terminal_output}" \
    "AWS 控制台"
assert_not_contains "终态 ACM 证书不再建议 purge-cloud" "${acm_terminal_output}" \
    "purge-cloud"
assert_not_contains "终态 ACM 证书不再把 validation CNAME 当作排查点" \
    "${acm_terminal_output}" "检查 Cloudflare validation CNAME"
assert_not_contains "终态 ACM 证书不再重新申请" \
    "$(<"${TMP_DIR}/acm/VALIDATION_TIMED_OUT/aws.log")" "request-certificate"

acm_pending_output=$(run_acm_terminal_case PENDING_VALIDATION)
assert_equal "非终态 ACM 证书仍走到签发等待超时" "1" \
    "$(printf '%s\n' "${acm_pending_output}" | sed -n 's/^STATUS=//p')"
assert_contains "非终态 ACM 证书仍重新申请" \
    "$(<"${TMP_DIR}/acm/PENDING_VALIDATION/aws.log")" "request-certificate"
assert_contains "非终态 ACM 证书超时仍提示检查 validation CNAME" \
    "${acm_pending_output}" "检查 Cloudflare validation CNAME"
assert_not_contains "非终态 ACM 证书不误报终态" "${acm_pending_output}" "已进入终态"

# 34b. 终态证书但归属无法确认（如 list-tags 查询失败）：同样必须立即失败——幂等 Token
# 重申请只会空转到超时；但文案不得声称是本工具创建的证书。
acm_unconfirmed_output=$(run_acm_terminal_case FAILED '{"Tags":[]}' 1)
assert_equal "无法确认归属的终态 ACM 证书仍立即失败" "1" \
    "$(printf '%s\n' "${acm_unconfirmed_output}" | sed -n 's/^STATUS=//p')"
assert_contains "无法确认归属时点名 ARN" "${acm_unconfirmed_output}" \
    "arn:aws:acm:us-east-1:123456789012:certificate/x"
assert_contains "无法确认归属时明说无法确认" "${acm_unconfirmed_output}" \
    "无法自动确认归属"
assert_contains "无法确认归属时指向 AWS 控制台核对" "${acm_unconfirmed_output}" \
    "请到 AWS 控制台核对该证书"
assert_not_contains "无法确认归属时不声称是本工具证书" "${acm_unconfirmed_output}" \
    "带本节点管理标记"
assert_not_contains "无法确认归属时仍不建 purge-cloud" "${acm_unconfirmed_output}" \
    "purge-cloud"
assert_not_contains "无法确认归属时不把 validation CNAME 当作排查点" \
    "${acm_unconfirmed_output}" "检查 Cloudflare validation CNAME"
assert_not_contains "无法确认归属时不再重新申请" \
    "$(<"${TMP_DIR}/acm/FAILED/aws.log")" "request-certificate"

# 运行时清单完整性：漏登的文件不会随 install/self-update 安装，已安装机器上直接缺模块。
missing_from_manifest=""
for runtime_file in "${ROOT_DIR}"/lib/*.sh "${ROOT_DIR}"/profiles/*.sh "${ROOT_DIR}"/templates/*; do
    runtime_relative=${runtime_file#"${ROOT_DIR}/"}
    grep -qxF -- "${runtime_relative}" "${ROOT_DIR}/runtime.manifest" \
        || missing_from_manifest+=" ${runtime_relative}"
done
assert_equal "runtime.manifest 覆盖全部运行时文件" "" "${missing_from_manifest}"
assert_contains "manifest 包含橙云模式库" "$(<"${ROOT_DIR}/runtime.manifest")" \
    "lib/reality-cloudflare-mode.sh"

# --- A5：产品仅支持 IPv4（fail2ban 只留日志；sshd 关掉 IPv6） ---------------------
# 1) helper 的 IPv6 分支：不得对 ufw 发起任何调用，且必须成功退出（否则 fail2ban action 报错）。
a5_dir="${TMP_DIR}/a5-ipv6"
rm -rf "${a5_dir}"
mkdir -p "${a5_dir}"
cat >"${a5_dir}/ufw" <<'FAKE_UFW'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${A5_UFW_LOG}"
exit 0
FAKE_UFW
chmod +x "${a5_dir}/ufw"
: >"${a5_dir}/ufw.log"
A5_UFW_LOG="${a5_dir}/ufw.log" EASY_ALL_FAIL2BAN_UFW_BIN="${a5_dir}/ufw" \
    UFW_RULES_FILE="${a5_dir}/rules.txt" \
    bash -c 'source "$1/lib/log.sh"; source "$1/lib/platform.sh"
        write_fail2ban_cidr_ufw_helper "$2/helper.sh"' _ "${ROOT_DIR}" "${a5_dir}" \
    || fail "A5: 生成 fail2ban helper 失败"
a5_status=0
A5_UFW_LOG="${a5_dir}/ufw.log" EASY_ALL_FAIL2BAN_UFW_BIN="${a5_dir}/ufw" \
    UFW_RULES_FILE="${a5_dir}/rules.txt" \
    bash "${a5_dir}/helper.sh" ban "2001:db8::1" "${a5_dir}/state" || a5_status=$?
assert_equal "A5: IPv6 封禁请求必须成功退出" "0" "${a5_status}"
assert_equal "A5: IPv6 封禁不得调用 ufw" "0" "$(grep -c . "${a5_dir}/ufw.log" || true)"
[[ ! -e "${a5_dir}/state" ]] || [[ -z "$(find "${a5_dir}/state" -name '*.count' -print -quit)" ]] \
    || fail "A5: IPv6 封禁不得落下计数文件"

# 2) debian-init 的加固项（静态断言：整脚本需要 root + Debian，跑不了）。
debian_init_content=$(<"${ROOT_DIR}/scripts/debian-init.sh")
assert_contains "A5: 加固写入块包含 AddressFamily inet" "${debian_init_content}" \
    'echo "AddressFamily inet"'
assert_contains "A5: sshd -T 断言列表包含 addressfamily inet（小写键名）" \
    "${debian_init_content}" '"addressfamily inet"'
assert_contains "A5: 加固仍在输出「已关闭 IPv6 SSH」" "${debian_init_content}" \
    "已关闭 IPv6 SSH（产品仅支持 IPv4）"
# 只允许 reload：restart 会掐断在线的 SSH 会话。
assert_contains "A5: 加固生效走 reload" "${debian_init_content}" 'systemctl reload'
if grep -Eq 'systemctl[[:space:]]+restart[[:space:]]+"\$unit"' <<<"${debian_init_content}"; then
    fail "A5: 加固生效不得改成 restart"
fi

printf 'ok - install guard\n'

# --- A18：ss 查不了时 fail-open 但必须可见（tcp_port_listening 返回 2） --------------
a18_dir="${TMP_DIR}/a18"
rm -rf "${a18_dir}"
mkdir -p "${a18_dir}"
printf '#!/usr/bin/env bash\nexit 4\n' >"${a18_dir}/ss-fail"
printf '#!/usr/bin/env bash\nexit 0\n' >"${a18_dir}/ss-empty"
chmod +x "${a18_dir}/ss-fail" "${a18_dir}/ss-empty"

# 1) ss 执行失败（exit 4）：不得 die，但必须 warn。
a18_output=$(EASY_ALL_SS_CMD_OVERRIDE="${a18_dir}/ss-fail" \
    bash -c 'source "$1/lib/log.sh"; source "$1/lib/profile-common.sh"
        set +e
        assert_install_ports_free 8443
        printf "FREE_STATUS=%s\n" "$?"' _ "${ROOT_DIR}" 2>&1) || true
assert_contains "A18: ss 执行失败必须告警可见" "${a18_output}" "无法检查端口 8443（ss 不可用）"
assert_contains "A18: ss 执行失败不阻断安装" "${a18_output}" "FREE_STATUS=0"

# 2) ss 命令不存在：同一分支（command -v 失败 → 返回 2）。
a18_missing=$(EASY_ALL_SS_CMD_OVERRIDE="${a18_dir}/no-such-ss" \
    bash -c 'source "$1/lib/log.sh"; source "$1/lib/profile-common.sh"
        set +e
        assert_install_ports_free 8443
        printf "FREE_STATUS=%s\n" "$?"' _ "${ROOT_DIR}" 2>&1) || true
assert_contains "A18: ss 不存在同样要告警" "${a18_missing}" "无法检查端口 8443（ss 不可用）"
assert_contains "A18: ss 不存在同样不阻断" "${a18_missing}" "FREE_STATUS=0"

# 3) 返回码语义：2=无法检查、1=确定无监听（0=有监听由既有 BUSY_PORTS 用例覆盖）。
rc_unavailable=$(EASY_ALL_SS_CMD_OVERRIDE="${a18_dir}/ss-fail" bash -c \
    'source "$1/lib/profile-common.sh"; set +e; tcp_port_listening 1; printf "%s" "$?"' _ "${ROOT_DIR}")
assert_equal "A18: ss 失败返回 2" "2" "${rc_unavailable}"
rc_idle=$(EASY_ALL_SS_CMD_OVERRIDE="${a18_dir}/ss-empty" bash -c \
    'source "$1/lib/profile-common.sh"; set +e; tcp_port_listening 1; printf "%s" "$?"' _ "${ROOT_DIR}")
assert_equal "A18: 无监听返回 1" "1" "${rc_idle}"

# --- B2：回源端口的「预存全局放行」预检（Anywhere / Any / 0.0.0.0/0 + inactive from-形态）---
b2_dir="${TMP_DIR}/b2-ufw"
rm -rf "${b2_dir}"
mkdir -p "${b2_dir}"
cat >"${b2_dir}/ufw" <<'FAKE_UFW'
#!/usr/bin/env bash
set -Eeuo pipefail
case "${1:-}" in
status)
    printf 'Status: %s\n\n' "${B2_STATE:-active}"
    if [[ "${B2_STATE:-active}" == "active" ]]; then
        printf 'To                         Action      From\n'
        printf -- '--                         ------      ----\n'
        [[ ! -f "${B2_RULES}" ]] || cat "${B2_RULES}"
    fi
    ;;
show)
    [[ -f "${B2_ADDED}" ]] && cat "${B2_ADDED}"
    ;;
esac
exit 0
FAKE_UFW
chmod +x "${b2_dir}/ufw"

b2_probe() { # $1=case 名（读同名文件作为 ufw 输出）$2=active|inactive $3=本工具的规则注释
    PATH="${b2_dir}:${PATH}" B2_RULES="${b2_dir}/$1.rules" B2_ADDED="${b2_dir}/$1.added" \
        B2_STATE="${2:-active}" UFW_RULE_COMMENT="${3:-easy_all-cf-origin-8443}" \
        bash -c 'source "$1/lib/firewall.sh"; set +e
            ufw_tcp_port_has_unmanaged_anywhere_allow 8443; printf "%s" "$?"' _ "${ROOT_DIR}"
}
# 三种等价来源形态都必须命中（返回 0）。
printf '[ 1] 8443/tcp                   ALLOW IN    Anywhere\n' >"${b2_dir}/anywhere.rules"
assert_equal "B2: Anywhere 来源的全局放行命中" "0" "$(b2_probe anywhere)"
printf '[ 1] 8443/tcp                   ALLOW IN    0.0.0.0/0\n' >"${b2_dir}/cidr.rules"
assert_equal "B2: 0.0.0.0/0 来源的全局放行命中" "0" "$(b2_probe cidr)"
printf '[ 1] 8443/tcp                   ALLOW IN    Any\n' >"${b2_dir}/any.rules"
assert_equal "B2: Any 来源的全局放行命中" "0" "$(b2_probe any)"
# 无预存（只有 easy_all 自己的注释规则/无关端口）不得命中。
printf '[ 1] 22/tcp                     ALLOW IN    Anywhere\n' >"${b2_dir}/none.rules"
assert_equal "B2: 无预存不得命中" "1" "$(b2_probe none)"
printf '[ 1] 8443/tcp                   ALLOW IN    Anywhere    # easy_all-cf-origin-8443\n' \
    >"${b2_dir}/managed.rules"
assert_equal "B2: easy_all 自己的 CF 段规则不算第三方放行" "1" "$(b2_probe managed)"
# UFW inactive：`ufw show added` 的 from-形态（第 2 轮补的解析）也必须命中。
printf 'ufw allow from 0.0.0.0/0 to any port 8443\n' >"${b2_dir}/inactive.added"
: >"${b2_dir}/inactive.rules"
assert_equal "B2: inactive 分支的 from-形态命中" "0" "$(b2_probe inactive inactive)"
# die 文案必须带自助步骤（ufw status）。
assert_contains "B2: 阻断文案给出 ufw status 自助步骤" "$(<"${ROOT_DIR}/lib/runtime-core.sh")" \
    "请先 ufw status 查明并移除该规则后重试"

# --- SSH 端口迁移：安装收尾 / apply 窗口期 / 卸载兜底 ---------------------
# 全部外部依赖用假二进制隔离：sshd / ss / ufw / systemctl / fail2ban-client / dpkg-query。
ssh_mig_root="${TMP_DIR}/ssh-mig"
mkdir -p "${ssh_mig_root}/bin"
cat >"${ssh_mig_root}/bin/sshd" <<'FAKE_SSHD'
#!/usr/bin/env bash
set -Eeuo pipefail
# 权限分离目录缺失：真实 sshd 会在 -t/-T 时直接拒绕，替身复现同一报错。
# FAKE_SSHD_PRIVSEP_REPORT 可让报错点名另一个路径（用于覆盖「按报错路径补目录再重试」）。
if [[ "${FAKE_SSHD_PRIVSEP_REQUIRED:-0}" == "1" ]]; then
    privsep_needed="${FAKE_SSHD_PRIVSEP_REPORT:-${EASY_ALL_SSHD_PRIVSEP_DIR:-/run/sshd}}"
    if [[ ! -d "${privsep_needed}" ]]; then
        printf 'Missing privilege separation directory: %s\n' "${privsep_needed}" >&2
        exit 1
    fi
fi
dump_field() { # $1=关键字段（小写）：按真实 sshd -T 口径汇总所有生效片段
    local file
    for file in "${EASY_ALL_SSHD_CONFIG}" "${EASY_ALL_SSHD_CONFIG_DIR}"/*.conf; do
        [[ -f "${file}" ]] || continue
        awk -v key="$1" '
            /^[[:space:]]*#/ {next}
            tolower($1) == key {print $2}
        ' "${file}"
    done
}
case "${1:-}" in
-t) exit "${FAKE_SSHD_T_STATUS:-0}" ;;
-T)
    [[ "${FAKE_SSHD_T_STATUS:-0}" == "0" ]] || exit 1
    ports=$(dump_field port | sort -u)
    addrs=$(dump_field listenaddress | awk '/:[0-9]+$/ {print}' | sort -u)
    [[ -n "${ports}" ]] || ports=22
    for port in ${ports}; do printf 'port %s\n' "${port}"; done
    if [[ -n "${addrs}" ]]; then
        for addr in ${addrs}; do printf 'listenaddress %s\n' "${addr}"; done
    else
        for port in ${ports}; do printf 'listenaddress 0.0.0.0:%s\n' "${port}"; done
    fi
    ;;
esac
FAKE_SSHD
cat >"${ssh_mig_root}/bin/ss" <<'FAKE_SS'
#!/usr/bin/env bash
set -Eeuo pipefail
# 监听归属可切换：ssh.socket 激活态下由 systemd 持有套接字。
printf 'LISTEN 0 128 0.0.0.0:%s 0.0.0.0:* users:(("%s",pid=%s,fd=3))\n' \
    "${FAKE_SSH_LISTEN_PORT:-22}" "${FAKE_SSH_LISTEN_OWNER:-sshd}" "${FAKE_SS_PID:-42}"
FAKE_SS
cat >"${ssh_mig_root}/bin/ufw" <<'FAKE_UFW'
#!/usr/bin/env bash
set -Eeuo pipefail
rules=${FAKE_UFW_RULES}
: >>"${rules}"
args=("$@")
while [[ "${args[0]:-}" == --* ]]; do args=("${args[@]:1}"); done
cmd=${args[0]:-}
display() {
    local i=0 line
    printf 'Status: active\n'
    while IFS= read -r line; do
        i=$((i + 1))
        if [[ "${1:-}" == numbered ]]; then
            printf '[%2d] %s\n' "${i}" "${line}"
        else
            printf '%s\n' "${line}"
        fi
    done <"${rules}"
}
add_rule() {
    local line=$1
    grep -Fxq -- "${line}" "${rules}" && return 0
    if [[ "${2:-append}" == prepend ]]; then
        { printf '%s\n' "${line}"; cat "${rules}"; } >"${rules}.new"
        mv -f -- "${rules}.new" "${rules}"
    else
        printf '%s\n' "${line}" >>"${rules}"
    fi
}
upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }
case "${cmd}" in
status) display "${args[1]:-}" ;;
show) cat "${rules}" ;;
enable | reload | default) : ;;
allow | deny)
    [[ "${FAKE_UFW_FAIL:-}" != "${cmd}" ]] || exit 1
    endpoint=${args[1]:-}
    comment=""
    [[ "${args[2]:-}" != comment ]] || comment=${args[3]:-}
    add_rule "${endpoint} $(upper "${cmd}") IN Anywhere${comment:+ # ${comment}}" append
    ;;
insert)
    action=$(upper "${args[2]:-}")
    endpoint=${args[3]:-}
    comment=""
    [[ "${args[4]:-}" != comment ]] || comment=${args[5]:-}
    add_rule "${endpoint} ${action} IN Anywhere${comment:+ # ${comment}}" prepend
    ;;
delete)
    action=$(upper "${args[1]:-}")
    endpoint=${args[2]:-}
    comment=""
    [[ "${args[3]:-}" != comment ]] || comment=${args[4]:-}
    line="${endpoint} ${action} IN Anywhere${comment:+ # ${comment}}"
    grep -Fxq -- "${line}" "${rules}" || exit 1
    awk -v drop="${line}" '$0 != drop' "${rules}" >"${rules}.new"
    mv -f -- "${rules}.new" "${rules}"
    ;;
*) exit 0 ;;
esac
FAKE_UFW
cat >"${ssh_mig_root}/bin/systemctl" <<'FAKE_SYSTEMCTL'
#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "$*" >>"${FAKE_SYSTEMCTL_LOG}"
case "${1:-}" in
cat) [[ "${2:-}" == ssh.service ]] ;;
is-enabled | is-active)
    if [[ "${3:-}" != ssh.socket ]]; then
        exit 0
    fi
    [[ "${FAKE_SSH_SOCKET:-disabled}" != "disabled" ]]
    ;;
show)
    if [[ " $* " == *' ssh.socket '* && "${FAKE_SSH_SOCKET:-disabled}" == "ok" ]]; then
        socket_port=$(awk '$1 == "Port" {print $2; exit}' "${EASY_ALL_SSH_PORT_CONFIG}" 2>/dev/null || true)
        printf 'Listen=[::]:%s (Stream)\n' "${socket_port:-22}"
    elif [[ " $* " == *' ssh.socket '* ]]; then
        printf 'Listen=[::]:22 (Stream)\n'
    fi
    ;;
*) exit 0 ;;
esac
FAKE_SYSTEMCTL
cat >"${ssh_mig_root}/bin/fail2ban-client" <<'FAKE_F2B'
#!/usr/bin/env bash
# 让迁移尾段的 Fail2ban 校验失败，用来覆盖「先撤销本次 deny 再回滚 sshd」路径。
[[ "${FAKE_FAIL2BAN_FAIL:-0}" != "1" ]] || exit 1
exit 0
FAKE_F2B
cat >"${ssh_mig_root}/bin/dpkg-query" <<'FAKE_DPKG'
#!/usr/bin/env bash
printf 'ii '
FAKE_DPKG
cat >"${ssh_mig_root}/bin/apt-get" <<'FAKE_APT'
#!/usr/bin/env bash
exit 1
FAKE_APT
chmod +x "${ssh_mig_root}/bin/"*

SSH_MIG_PRELUDE='set -Eeuo pipefail
source "$1/lib/log.sh"
source "$1/lib/platform.sh"
source "$1/lib/firewall.sh"
'
ssh_mig_case() {
    local dir="${ssh_mig_root}/$1"
    local main_config=${2:-'Include /etc/ssh/sshd_config.d/*.conf\nPort 22\nPasswordAuthentication no\n'}
    rm -rf -- "${dir}"
    mkdir -p "${dir}/backups" "${dir}/ssh/sshd_config.d" "${dir}/runtime" "${dir}/state"
    printf '%b' "${main_config}" >"${dir}/ssh/sshd_config"
    printf 'PasswordAuthentication no\n' >"${dir}/ssh/sshd_config.d/50-cloud-init.conf"
    : >"${dir}/ufw.rules"
    : >"${dir}/systemctl.log"
}
ssh_mig_run() { # $1=目录 $2=snippet [额外 VAR=值 ...]
    local dir=$1 snippet=$2
    shift 2
    env PATH="${ssh_mig_root}/bin:${PATH}" \
    BACKUP_DIR="${dir}/backups" \
    RUNTIME_TMP="${dir}/runtime" \
    EASY_ALL_STATE_DIR_OVERRIDE="${dir}/state" \
    EASY_ALL_SSH_PORT_CONFIG="${dir}/ssh/sshd_config.d/00-easy-all-ports.conf" \
    EASY_ALL_SSHD_CONFIG="${dir}/ssh/sshd_config" \
    EASY_ALL_SSHD_CONFIG_DIR="${dir}/ssh/sshd_config.d" \
    EASY_ALL_TARGET_SSH_PORT=22222 \
    EASY_ALL_FAIL2BAN_CONFIG="${dir}/fail2ban/99-easy-all-sshd.local" \
    EASY_ALL_FAIL2BAN_ACTION_CONFIG="${dir}/fail2ban/easy-all-ufw-cidr.conf" \
    EASY_ALL_FAIL2BAN_CIDR_HELPER="${dir}/bin/fail2ban-ufw-cidr.sh" \
    EASY_ALL_FAIL2BAN_CIDR_STATE_DIR="${dir}/fail2ban-state" \
    FAKE_UFW_RULES="${dir}/ufw.rules" \
    FAKE_SYSTEMCTL_LOG="${dir}/systemctl.log" \
    FAKE_SSH_LISTEN_PORT="${FAKE_SSH_LISTEN_PORT:-22}" \
    FAKE_SSH_LISTEN_OWNER="${FAKE_SSH_LISTEN_OWNER:-sshd}" \
    FAKE_SSHD_T_STATUS="${FAKE_SSHD_T_STATUS:-0}" \
    FAKE_UFW_FAIL="${FAKE_UFW_FAIL:-}" \
    FAKE_SSH_SOCKET="${FAKE_SSH_SOCKET:-disabled}" \
    UFW_DEFAULT_CONFIG="${dir}/ufw-default" \
    "$@" \
    bash -c "${SSH_MIG_PRELUDE}${snippet}" _ "${ROOT_DIR}" 2>&1
}
mig_status=0
mig_out() { # 与 ssh_mig_run 同参；结果写入 mig_value / mig_status
    local dir=$1 snippet=$2
    shift 2
    mig_status=0
    mig_value=$(ssh_mig_run "${dir}" "${snippet}" "$@") || mig_status=$?
}

# 1. 迁移成功：写片段、注释旧 Port、UFW 放行新端口并 insert 1 deny 22、Fail2ban 跟随
case1="${ssh_mig_root}/migration"
ssh_mig_case migration
printf '22/tcp ALLOW IN Anywhere # easy_all-managed\n' >"${case1}/ufw.rules"
mig_out "${case1}" 'configure_post_install_ssh_port'
assert_equal "迁移成功退出 0" "0" "${mig_status}"
assert_contains "写入受管片段" "$(<"${case1}/ssh/sshd_config.d/00-easy-all-ports.conf")" "# Managed by easy_all"
assert_contains "受管片段写 Port 22222" "$(<"${case1}/ssh/sshd_config.d/00-easy-all-ports.conf")" "Port 22222"
assert_contains "原 Port 行被注释" "$(<"${case1}/ssh/sshd_config")" "# easy_all-disabled-port: Port 22"
assert_equal "sshd_config 不再有生效的 Port 22" "0" \
    "$(grep -cx 'Port 22' "${case1}/ssh/sshd_config" || true)"
assert_equal "主配置已备份" "1" \
    "$(test -f "${case1}/backups/sshd-port-backup/main-sshd_config" && printf 1 || printf 0)"
assert_equal "首条 UFW 规则是受管 deny 22/tcp" "22/tcp DENY IN Anywhere # easy_all-managed" \
    "$(head -n 1 "${case1}/ufw.rules")"
assert_contains "保留原有 allow 22/tcp" "$(<"${case1}/ufw.rules")" "22/tcp ALLOW IN Anywhere # easy_all-managed"
assert_contains "放行 22222/tcp" "$(<"${case1}/ufw.rules")" "22222/tcp ALLOW IN Anywhere # easy_all-managed"
assert_contains "Fail2ban jail 端口更新为 22222" "$(<"${case1}/fail2ban/99-easy-all-sshd.local")" "port = 22222"
assert_not_contains "不重启 ssh.service" "$(<"${case1}/systemctl.log")" "restart ssh.service"
assert_not_contains "不 reload ssh.service" "$(<"${case1}/systemctl.log")" "reload ssh.service"

# 2. UFW 失败：子 shell 捕获后回滚 sshd 配置与受管片段
case2="${ssh_mig_root}/rollback-ufw"
ssh_mig_case rollback-ufw
printf '22/tcp ALLOW IN Anywhere # easy_all-managed\n' >"${case2}/ufw.rules"
case2_status=0
case2_out=$(FAKE_UFW_FAIL=allow ssh_mig_run "${case2}" 'configure_post_install_ssh_port') || case2_status=$?
assert_equal "UFW 失败时非零退出" "1" "${case2_status}"
assert_contains "回滚提示点名已恢复" "${case2_out}" "已恢复原 SSH 配置"
assert_equal "回滚还原生效的 Port 22" "1" \
    "$(grep -cx 'Port 22' "${case2}/ssh/sshd_config" || true)"
assert_not_contains "回滚去掉注释标记" "$(<"${case2}/ssh/sshd_config")" "easy_all-disabled-port"
assert_equal "回滚删除受管片段" "0" \
    "$(test -e "${case2}/ssh/sshd_config.d/00-easy-all-ports.conf" && printf 1 || printf 0)"
assert_not_contains "UFW 失败时不插入 deny" "$(<"${case2}/ufw.rules")" "DENY IN"

# 3. sshd -t 失败：同样完整回滚
case3="${ssh_mig_root}/rollback-sshd"
ssh_mig_case rollback-sshd
case3_status=0
case3_out=$(FAKE_SSHD_T_STATUS=1 ssh_mig_run "${case3}" 'configure_post_install_ssh_port') || case3_status=$?
assert_equal "sshd -t 失败时非零退出" "1" "${case3_status}"
assert_contains "sshd -t 失败提示" "${case3_out}" "sshd 配置校验失败"
assert_equal "sshd -t 失败时删除受管片段" "0" \
    "$(test -e "${case3}/ssh/sshd_config.d/00-easy-all-ports.conf" && printf 1 || printf 0)"
assert_not_contains "sshd -t 失败时恢复原 Port 行" "$(<"${case3}/ssh/sshd_config")" "easy_all-disabled-port"

# 4. ensure_ssh_boot_service 不再删除受管片段（apply 路径不得撤销迁移）
case4="${ssh_mig_root}/boot-service"
ssh_mig_case boot-service
printf '# Managed by easy_all\nPort 22222\n' >"${case4}/ssh/sshd_config.d/00-easy-all-ports.conf"
mig_out "${case4}" 'ensure_ssh_boot_service'
assert_equal "ensure_ssh_boot_service 退出 0" "0" "${mig_status}"
assert_equal "ensure_ssh_boot_service 保留受管片段" "1" \
    "$(test -f "${case4}/ssh/sshd_config.d/00-easy-all-ports.conf" && printf 1 || printf 0)"

# 5. 已迁移未重启（配置 22222、实际仍监听 22）：apply 路径不得被受管 deny 挡死
case5="${ssh_mig_root}/apply-window"
ssh_mig_case apply-window
printf '# Managed by easy_all\nPort 22222\n' >"${case5}/ssh/sshd_config.d/00-easy-all-ports.conf"
printf 'Include /etc/ssh/sshd_config.d/*.conf\n# easy_all-disabled-port: Port 22\n' \
    >"${case5}/ssh/sshd_config"
printf '22/tcp DENY IN Anywhere # easy_all-managed\n22/tcp ALLOW IN Anywhere # easy_all-managed\n' \
    >"${case5}/ufw.rules"
mig_out "${case5}" '
source "$1/lib/runtime-core.sh"
snapshot_ufw_state() { :; }
ensure_ssh_boot_service() { :; }
configure_ufw_ip_family() { :; }
runtime_public_tcp_ports() { printf 443; }
runtime_cloudflare_only_port() { printf ""; }
ensure_ssh_fail2ban() { :; }
configure_runtime_ufw
'
assert_equal "窗口期 apply 正常通过" "0" "${mig_status}"
assert_contains "窗口期放行 22222/tcp" "$(<"${case5}/ufw.rules")" "22222/tcp ALLOW IN Anywhere # easy_all-managed"

# 6. 卸载兜底：删受管 deny 后必须把恢复后的 22 端口重新放行
case6="${ssh_mig_root}/uninstall"
ssh_mig_case uninstall
printf '22/tcp DENY IN Anywhere # easy_all-managed\n22222/tcp ALLOW IN Anywhere # easy_all-managed\n' \
    >"${case6}/ufw.rules"
printf 'Include /etc/ssh/sshd_config.d/*.conf\nPort 22\n' >"${case6}/ssh/sshd_config"
mig_out "${case6}" 'source "$1/lib/runtime-core.sh"; restore_preinstall_firewall'
assert_equal "卸载恢复防火墙退出 0" "0" "${mig_status}"
assert_not_contains "卸载移除受管 deny 22/tcp" "$(<"${case6}/ufw.rules")" "22/tcp DENY IN"
assert_contains "卸载兑底补回 22/tcp 放行" "$(<"${case6}/ufw.rules")" "22/tcp ALLOW IN Anywhere # easy_all-managed"

# 7. ssh.socket 已启用：generator 生成新端口则通过，未生成则回滚（防重启后无人监听）
case9="${ssh_mig_root}/socket-ok"
ssh_mig_case socket-ok
mig_status=0
mig_value=$(FAKE_SSH_SOCKET=ok ssh_mig_run "${case9}" 'configure_post_install_ssh_port') || mig_status=$?
assert_equal "ssh.socket 生成新端口时迁移通过" "0" "${mig_status}"
assert_contains "ssh.socket 路径写入 Port 22222" \
    "$(<"${case9}/ssh/sshd_config.d/00-easy-all-ports.conf")" "Port 22222"
case10="${ssh_mig_root}/socket-stale"
ssh_mig_case socket-stale
case10_status=0
case10_out=$(FAKE_SSH_SOCKET=stale ssh_mig_run "${case10}" 'configure_post_install_ssh_port') \
    || case10_status=$?
assert_equal "ssh.socket 未跟随时中止" "1" "${case10_status}"
assert_contains "ssh.socket 未跟随时提示原因" "${case10_out}" \
    "ssh.socket 未按 22222 生成监听端口"
assert_equal "ssh.socket 未跟随时删除受管片段" "0" \
    "$(test -e "${case10}/ssh/sshd_config.d/00-easy-all-ports.conf" && printf 1 || printf 0)"
assert_not_contains "ssh.socket 未跟随时恢复原 Port 行" \
    "$(<"${case10}/ssh/sshd_config")" "easy_all-disabled-port"

# 11. /run/sshd 缺失：sshd 报 Missing privilege separation directory → 自动创建后重试通过
case11="${ssh_mig_root}/privsep"
ssh_mig_case privsep
mkdir -p "${case11}/run"
privsep_dir="${case11}/run/sshd"
mig_out "${case11}" 'detect_ssh_ports strict; printf "PORTS=%s\n" "${SSH_PORTS}"' \
    FAKE_SSHD_PRIVSEP_REQUIRED=1 EASY_ALL_SSHD_PRIVSEP_DIR="${privsep_dir}"
assert_equal "privsep 目录缺失时 strict 检测自愈并退出 0" "0" "${mig_status}"
assert_equal "privsep 目录被自动创建" "1" \
    "$([[ -d "${privsep_dir}" ]] && printf 1 || printf 0)"
assert_contains "privsep 自愈后仍采到 22" "${mig_value}" "PORTS=22"
mig_out "${case11}" 'configure_post_install_ssh_port' \
    FAKE_SSHD_PRIVSEP_REQUIRED=1 EASY_ALL_SSHD_PRIVSEP_DIR="${privsep_dir}"
assert_equal "privsep 自愈后端口迁移通过" "0" "${mig_status}"
# 目录预建只能盖住「默认目录缺失」：报错点名另一个路径时必须按报错补目录再重试。
ssh_mig_case privsep-retry
mkdir -p "${ssh_mig_root}/privsep-retry/run"
mig_out "${ssh_mig_root}/privsep-retry" \
    'detect_ssh_ports strict; printf "PORTS=%s\n" "${SSH_PORTS}"' \
    FAKE_SSHD_PRIVSEP_REQUIRED=1 \
    EASY_ALL_SSHD_PRIVSEP_DIR="${ssh_mig_root}/privsep-retry/unused" \
    FAKE_SSHD_PRIVSEP_REPORT="${ssh_mig_root}/privsep-retry/run/sshd"
assert_equal "报错路径缺失时重试成功" "0" "${mig_status}"
assert_equal "按 sshd 报错路径创建 privsep 目录" "1" \
    "$([[ -d "${ssh_mig_root}/privsep-retry/run/sshd" ]] && printf 1 || printf 0)"
assert_contains "重试后仍采到 22" "${mig_value}" "PORTS=22"

# 12. 非 22 初始端口 + ssh.socket（systemd 持有套接字）：登录端口与回退检测
case12="${ssh_mig_root}/port-2200"
ssh_mig_case port-2200 'Include /etc/ssh/sshd_config.d/*.conf\nPort 2200\nPasswordAuthentication no\n'
mig_out "${case12}" 'detect_ssh_ports strict; printf "PORTS=%s\n" "${SSH_PORTS}"' \
    SSH_CONNECTION='203.0.113.9 51234 203.0.113.10 2200' \
    FAKE_SSH_LISTEN_PORT=2200 FAKE_SSH_LISTEN_OWNER=systemd FAKE_SSH_SOCKET=ok
assert_equal "systemd 持有监听时 strict 检测通过" "0" "${mig_status}"
assert_contains "systemd 监听与非 22 端口被采到" "${mig_value}" "PORTS=2200"
mig_out "${case12}" 'detect_ssh_ports strict; printf "PORTS=%s\n" "${SSH_PORTS}"' \
    SSH_CONNECTION='' SSH_CLIENT='' \
    FAKE_SSH_LISTEN_PORT=2200 FAKE_SSH_LISTEN_OWNER=systemd FAKE_SSH_SOCKET=ok
assert_equal "无 SSH_CONNECTION 时 systemd 监听仍可按 effective 端口通过" "0" "${mig_status}"
assert_contains "无 SSH_CONNECTION 时仍采到 2200" "${mig_value}" "PORTS=2200"

# 13. 同一主机迁移到自定义端口 23456：UFW deny 2200 / allow 23456、Fail2ban 跟随
printf '2200/tcp ALLOW IN Anywhere # easy_all-managed\n' >"${case12}/ufw.rules"
mig_out "${case12}" 'configure_post_install_ssh_port' \
    SSH_CONNECTION='203.0.113.9 51234 203.0.113.10 2200' \
    FAKE_SSH_LISTEN_PORT=2200 FAKE_SSH_LISTEN_OWNER=systemd FAKE_SSH_SOCKET=ok \
    EASY_ALL_TARGET_SSH_PORT=23456
assert_equal "非 22 端口迁移到自定义端口退出 0" "0" "${mig_status}"
assert_contains "受管片段写 23456" \
    "$(<"${case12}/ssh/sshd_config.d/00-easy-all-ports.conf")" "Port 23456"
assert_contains "旧 2200 行被注释" "$(<"${case12}/ssh/sshd_config")" \
    "# easy_all-disabled-port: Port 2200"
assert_equal "首条 UFW 规则是受管 deny 2200/tcp" "2200/tcp DENY IN Anywhere # easy_all-managed" \
    "$(head -n 1 "${case12}/ufw.rules")"
assert_contains "放行 23456/tcp" "$(<"${case12}/ufw.rules")" \
    "23456/tcp ALLOW IN Anywhere # easy_all-managed"
assert_contains "Fail2ban 跟随 23456" \
    "$(<"${case12}/fail2ban/99-easy-all-sshd.local")" "port = 23456"

# 14. 窗口期（新进程拿不到目标端口）：从受管片段读回 23456 并照常放行
case13="${ssh_mig_root}/apply-window-23456"
ssh_mig_case apply-window-23456 'Include /etc/ssh/sshd_config.d/*.conf\n# easy_all-disabled-port: Port 2200\n'
printf '# Managed by easy_all\nPort 23456\n' >"${case13}/ssh/sshd_config.d/00-easy-all-ports.conf"
printf '2200/tcp DENY IN Anywhere # easy_all-managed\n2200/tcp ALLOW IN Anywhere # easy_all-managed\n' \
    >"${case13}/ufw.rules"
mig_out "${case13}" '
source "$1/lib/runtime-core.sh"
snapshot_ufw_state() { :; }
ensure_ssh_boot_service() { :; }
configure_ufw_ip_family() { :; }
runtime_public_tcp_ports() { printf 443; }
runtime_cloudflare_only_port() { printf ""; }
ensure_ssh_fail2ban() { :; }
configure_runtime_ufw
printf "PORTS=%s\n" "${SSH_PORTS}"
' EASY_ALL_TARGET_SSH_PORT= FAKE_SSH_LISTEN_PORT=2200
assert_equal "无环境变量时窗口期 apply 仍通过" "0" "${mig_status}"
assert_contains "窗口期从受管片段解析出 23456" "${mig_value}" "PORTS=23456"
assert_contains "窗口期放行 23456/tcp" "$(<"${case13}/ufw.rules")" \
    "23456/tcp ALLOW IN Anywhere # easy_all-managed"

# 15. 卸载恢复：受管 deny 在迁移端口上，恢复后的 2200 必须重新放行
case14="${ssh_mig_root}/uninstall-2200"
ssh_mig_case uninstall-2200 'Include /etc/ssh/sshd_config.d/*.conf\nPort 2200\n'
printf '2200/tcp DENY IN Anywhere # easy_all-managed\n23456/tcp ALLOW IN Anywhere # easy_all-managed\n2200/tcp ALLOW IN Anywhere # easy_all-managed\n' \
    >"${case14}/ufw.rules"
mig_out "${case14}" 'source "$1/lib/runtime-core.sh"; restore_preinstall_firewall' \
    FAKE_SSH_LISTEN_PORT=2200
assert_equal "非 22 端口卸载恢复退出 0" "0" "${mig_status}"
assert_not_contains "卸载移除受管 deny 2200/tcp" "$(<"${case14}/ufw.rules")" "2200/tcp DENY IN"
assert_contains "卸载保留恢复后的 2200 放行" "$(<"${case14}/ufw.rules")" \
    "2200/tcp ALLOW IN Anywhere # easy_all-managed"

# 16. Fail2ban 失败：先撤销本次插入的受管 deny，再回滚 sshd 配置
case15="${ssh_mig_root}/rollback-deny"
ssh_mig_case rollback-deny 'Include /etc/ssh/sshd_config.d/*.conf\nPort 2200\n'
printf '2200/tcp ALLOW IN Anywhere # easy_all-managed\n' >"${case15}/ufw.rules"
mig_out "${case15}" 'configure_post_install_ssh_port' \
    FAKE_SSH_LISTEN_PORT=2200 EASY_ALL_TARGET_SSH_PORT=23456 FAKE_FAIL2BAN_FAIL=1
assert_equal "Fail2ban 失败时非零退出" "1" "${mig_status}"
assert_contains "Fail2ban 失败提示已恢复" "${mig_value}" "已恢复原 SSH 配置"
assert_equal "失败时撤销本次插入的受管 deny" "0" \
    "$(grep -c 'DENY IN' "${case15}/ufw.rules" || true)"
assert_equal "失败时还原生效的 Port 2200" "1" \
    "$(grep -cx 'Port 2200' "${case15}/ssh/sshd_config" || true)"
assert_equal "失败时删除受管片段" "0" \
    "$(test -e "${case15}/ssh/sshd_config.d/00-easy-all-ports.conf" && printf 1 || printf 0)"

# 17. 显式 ListenAddress 带端口：就地换端口（保留绑定地址），不注释放宽
case16="${ssh_mig_root}/listen-address"
ssh_mig_case listen-address 'Include /etc/ssh/sshd_config.d/*.conf\nListenAddress 203.0.113.10:2200\n'
mig_out "${case16}" 'configure_post_install_ssh_port' \
    FAKE_SSH_LISTEN_PORT=2200 EASY_ALL_TARGET_SSH_PORT=23456
assert_equal "ListenAddress 带端口时迁移退出 0" "0" "${mig_status}"
assert_contains "ListenAddress 保留绑定地址并换成 23456" \
    "$(<"${case16}/ssh/sshd_config")" "ListenAddress 203.0.113.10:23456"
assert_not_contains "旧端口 2200 不再监听" "$(<"${case16}/ssh/sshd_config")" ":2200"
assert_contains "旧 2200 端口被受管 deny 覆盖" "$(<"${case16}/ufw.rules")" \
    "2200/tcp DENY IN Anywhere # easy_all-managed"
ssh_mig_case listen-address-rollback 'Include /etc/ssh/sshd_config.d/*.conf\nListenAddress 203.0.113.10:2200\n'
mig_out "${ssh_mig_root}/listen-address-rollback" 'configure_post_install_ssh_port' \
    FAKE_SSH_LISTEN_PORT=2200 EASY_ALL_TARGET_SSH_PORT=23456 FAKE_FAIL2BAN_FAIL=1
assert_equal "ListenAddress 回滚时还原原端口" "1" \
    "$(grep -cx 'ListenAddress 203.0.113.10:2200' "${ssh_mig_root}/listen-address-rollback/ssh/sshd_config" || true)"

# 18. 交互询问目标端口：三选一菜单（不变更 / 默认 22222 / 自定义 / 非法重输）
case18="${ssh_mig_root}/prompt"
ssh_mig_case prompt
prompt_snippet='ssh_port_migration_interactive() { return 0; }; configure_post_install_ssh_port; printf "CHANGED=%s\n" "${EASY_ALL_SSH_PORT_CHANGED}"'
mig_status=0
mig_value=$(printf '\n' | ssh_mig_run "${case18}" "${prompt_snippet}" EASY_ALL_TARGET_SSH_PORT=) || mig_status=$?
assert_equal "菜单直接回车采用默认 22222" "0" "${mig_status}"
assert_contains "默认路径标记端口已变更" "${mig_value}" "CHANGED=1"
assert_contains "默认端口写入受管片段" \
    "$(<"${case18}/ssh/sshd_config.d/00-easy-all-ports.conf")" "Port 22222"
# 首尾空白也按默认项处理（read_prompt 不裁剪空白，裁剪在 prompt_target_ssh_port 内）。
ssh_mig_case prompt-blank
mig_status=0
mig_value=$(printf ' 2 \n' | ssh_mig_run "${ssh_mig_root}/prompt-blank" "${prompt_snippet}" EASY_ALL_TARGET_SSH_PORT=) \
    || mig_status=$?
assert_equal "带空白的 2 也走默认项" "0" "${mig_status}"
assert_contains "带空白默认项仍迁移为 22222" \
    "$(<"${ssh_mig_root}/prompt-blank/ssh/sshd_config.d/00-easy-all-ports.conf")" "Port 22222"
# 1. 不变更：不改 sshd、不写受管片段、不插 UFW deny，并标记端口未变更。
ssh_mig_case prompt-keep 'Include /etc/ssh/sshd_config.d/*.conf\nPort 2200\nPasswordAuthentication no\n'
printf '2200/tcp ALLOW IN Anywhere # easy_all-managed\n' >"${ssh_mig_root}/prompt-keep/ufw.rules"
mig_status=0
mig_value=$(printf '1\n' | ssh_mig_run "${ssh_mig_root}/prompt-keep" "${prompt_snippet}" \
    EASY_ALL_TARGET_SSH_PORT= FAKE_SSH_LISTEN_PORT=2200) || mig_status=$?
assert_equal "不变更退出 0" "0" "${mig_status}"
assert_contains "不变更标记端口未变更" "${mig_value}" "CHANGED=0"
assert_contains "不变更提示保留原端口" "${mig_value}" "已保留当前 SSH 端口（2200）"
assert_equal "不变更不生成受管片段" "0" \
    "$(test -e "${ssh_mig_root}/prompt-keep/ssh/sshd_config.d/00-easy-all-ports.conf" && printf 1 || printf 0)"
assert_equal "不变更保持生效的 Port 2200" "1" \
    "$(grep -cx 'Port 2200' "${ssh_mig_root}/prompt-keep/ssh/sshd_config" || true)"
assert_not_contains "不变更不注释旧 Port 行" \
    "$(<"${ssh_mig_root}/prompt-keep/ssh/sshd_config")" "easy_all-disabled-port"
assert_not_contains "不变更不插入 UFW deny" \
    "$(<"${ssh_mig_root}/prompt-keep/ufw.rules")" "DENY IN"
ssh_mig_case prompt-custom
mig_status=0
mig_value=$(printf '3\n23456\n' | ssh_mig_run "${ssh_mig_root}/prompt-custom" "${prompt_snippet}" EASY_ALL_TARGET_SSH_PORT=) \
    || mig_status=$?
assert_equal "菜单 3 + 合法端口迁移通过" "0" "${mig_status}"
assert_contains "自定义端口写入受管片段" \
    "$(<"${ssh_mig_root}/prompt-custom/ssh/sshd_config.d/00-easy-all-ports.conf")" "Port 23456"
ssh_mig_case prompt-invalid
mig_status=0
mig_value=$(printf '9\n3\n0\n70000\n443\nabc\n23456\n' \
    | ssh_mig_run "${ssh_mig_root}/prompt-invalid" "${prompt_snippet}" EASY_ALL_TARGET_SSH_PORT=) \
    || mig_status=$?
assert_equal "非法菜单项与非法端口重输后迁移通过" "0" "${mig_status}"
assert_contains "非法菜单项给出提示" "${mig_value}" "无效选项：请输入 1、2 或 3"
assert_contains "越界端口给出无效提示" "${mig_value}" "端口无效"
assert_contains "业务端口给出冲突提示" "${mig_value}" "与业务入口端口 443 冲突"
assert_contains "重输后采用合法端口" \
    "$(<"${ssh_mig_root}/prompt-invalid/ssh/sshd_config.d/00-easy-all-ports.conf")" "Port 23456"
# 端口被第三方进程占用时必须提示重输（sshd/systemd 占用不算，已被上面的默认路径覆盖）。
ssh_mig_case prompt-conflict
mig_status=0
mig_value=$(printf '3\n23456\n23457\n' \
    | ssh_mig_run "${ssh_mig_root}/prompt-conflict" "${prompt_snippet}" \
        EASY_ALL_TARGET_SSH_PORT= FAKE_SSH_LISTEN_PORT=23456 FAKE_SSH_LISTEN_OWNER=nginx) \
    || mig_status=$?
assert_equal "第三方占用重输后迁移通过" "0" "${mig_status}"
assert_contains "第三方占用给出提示" "${mig_value}" "端口 23456 已被其他进程监听"
assert_contains "避开占用端口后采用下一个端口" \
    "$(<"${ssh_mig_root}/prompt-conflict/ssh/sshd_config.d/00-easy-all-ports.conf")" "Port 23457"

# 19. 登录端口检测：SSH_CONNECTION 优先，SSH_CLIENT 回退，非法值不得当端口用
assert_equal "登录端口优先取 SSH_CONNECTION" "2200" \
    "$(SSH_CONNECTION='203.0.113.9 51234 203.0.113.10 2200' SSH_CLIENT='203.0.113.9 51234 2200' \
        bash -c "source '${ROOT_DIR}/lib/platform.sh'; detect_current_ssh_login_port" 2>/dev/null)"
assert_equal "SSH_CONNECTION 缺失时用 SSH_CLIENT" "2200" \
    "$(SSH_CONNECTION= SSH_CLIENT='203.0.113.9 51234 2200' \
        bash -c "source '${ROOT_DIR}/lib/platform.sh'; detect_current_ssh_login_port" 2>/dev/null)"
assert_equal "超范围端口返回 1" "1" \
    "$(SSH_CONNECTION='203.0.113.9 51234 203.0.113.10 99999' SSH_CLIENT= \
        bash -c "source '${ROOT_DIR}/lib/platform.sh'; detect_current_ssh_login_port" >/dev/null 2>&1 && printf 0 || printf 1)"

# 8. 有效端口集合：按字段精确比较，且不得漏掉多出来的端口或 listenaddress 端口
assert_equal "有效端口集合接受单一 port 目标" "0" \
    "$(bash -c "source '${ROOT_DIR}/lib/platform.sh'; sshd_t_has_only_port 'port 22222' 22222" >/dev/null 2>&1 && printf 0 || printf 1)"
assert_equal "有效端口集合不误配 22" "1" \
    "$(bash -c "source '${ROOT_DIR}/lib/platform.sh'; sshd_t_has_only_port 'port 22222' 22" >/dev/null 2>&1 && printf 0 || printf 1)"
assert_equal "有效端口集合拒绝多出的旧端口" "1" \
    "$(bash -c "source '${ROOT_DIR}/lib/platform.sh'; sshd_t_has_only_port 'port 22222
port 22' 22222" >/dev/null 2>&1 && printf 0 || printf 1)"
assert_equal "有效端口集合拒绝 listenaddress 里的旧端口" "1" \
    "$(bash -c "source '${ROOT_DIR}/lib/platform.sh'; sshd_t_has_only_port 'port 22222
listenaddress 0.0.0.0:2200' 22222" >/dev/null 2>&1 && printf 0 || printf 1)"
assert_equal "有效端口集合忽略 IPv6 listenaddress" "0" \
    "$(bash -c "source '${ROOT_DIR}/lib/platform.sh'; sshd_t_has_only_port 'port 22222
listenaddress [::]:22222' 22222" >/dev/null 2>&1 && printf 0 || printf 1)"

# 9. 三个 install_all 入口的锚点：迁移在 INSTALL_ROLLBACK_ON_EXIT=0 之前，收尾传 ssh-port
for mode_file in reality-cloudflare-mode cloudflare-mode cloudfront-mode; do
    assert_contains "${mode_file} 安装收尾调用端口迁移" \
        "$(<"${ROOT_DIR}/lib/${mode_file}.sh")" "configure_post_install_ssh_port"
    assert_contains "${mode_file} 收尾传 ssh-port" \
        "$(<"${ROOT_DIR}/lib/${mode_file}.sh")" "prompt_kernel_reboot ssh-port"
    assert_equal "${mode_file} 迁移早于关闭回滚" "1" \
        "$(awk '/^    configure_post_install_ssh_port$/{call=NR} /^    INSTALL_ROLLBACK_ON_EXIT=0$/{off=NR} END{print (call && off && call < off) ? 1 : 0}' \
            "${ROOT_DIR}/lib/${mode_file}.sh")"
done

# 40. 模式 3：Reality + CloudFront 运行时契约（真实 Profile + 核心库，独立进程隔离）
reality_work="${TMP_DIR}/reality-runtime"
mkdir -p "${reality_work}/certs"
cat >"${reality_work}/run.sh" <<'REALITY_RUNTIME'
#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR=$1
WORK=$2
fail() { printf '%s\n' "$*" >&2; exit 1; }
export RUNTIME_TMP="${WORK}/runtime"
export EASY_ALL_STATE_DIR_OVERRIDE="${WORK}/state"
export EASY_ALL_GUARD_STATE_DIR="${WORK}/state"
export EASY_ALL_GUARD_STATE_FILE="${WORK}/state/state.env"
export EASY_ALL_CERT_DIR_OVERRIDE="${WORK}/certs"
export EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${WORK}/subs"
export EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${WORK}/progress/install-progress.env"
export CAMOUFLAGE_DIR="${WORK}/camouflage"
export SINGBOX_CONFIG="${WORK}/singbox.json"
export CADDY_CONFIG="${WORK}/Caddyfile"
export SINGBOX_BIN="${WORK}/cores/sing-box"
export FAKE_KEYPAIR_LOG="${WORK}/keypair.log"
install -d "${RUNTIME_TMP}" "${SINGBOX_BIN%/*}" "${EASY_ALL_CERT_DIR_OVERRIDE}"
cat >"${SINGBOX_BIN}" <<'FAKE_SINGBOX'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAKE_KEYPAIR_LOG}"
case "${1:-}" in
generate)
    [[ "${2:-}" == "reality-keypair" ]] || exit 1
    [[ "${FAKE_KEYPAIR_STATUS:-0}" == "0" ]] || exit 1
    printf 'PrivateKey: %s\n' "${FAKE_KEYPAIR_PRIVATE}"
    printf 'PublicKey: %s\n' "${FAKE_KEYPAIR_PUBLIC}"
    ;;
esac
FAKE_SINGBOX
chmod +x "${SINGBOX_BIN}"
: >"${FAKE_KEYPAIR_LOG}"
# shellcheck source=/dev/null
source "${ROOT_DIR}/profiles/reality-cloudfront.sh"

DIRECT_DOMAIN=direct.example.com
DIRECT_NODE_NAME=Reality
VLESS_UUID=11111111-2222-4111-8111-111111111111
# 模式 3：源站域名复用直连域名，订阅域名复用节点域名；单 443 合一回环 9443。
CF_ORIGIN_DOMAIN=direct.example.com
CF_NODE_DOMAIN=cf.example.com
CF_NODE_PREFIX="CF"
VLESS_PATH=/vless-abcdef123456
SUBSCRIPTION_DOMAIN=cf.example.com
ORIGIN_HEADER_SECRET=0123456789abcdef0123456789abcdef
CDN_TRAFFIC_PROTECTION_GB=985
AWS_CLOUDFRONT_DISTRIBUTION_ID=EDFDVBD6EXAMPLE
AWS_CLOUDFRONT_DOMAIN=d111111abcdef8.cloudfront.net
AWS_ACM_CERTIFICATE_ARN=arn:aws:acm:us-east-1:123456789012:certificate/x
CLOUDFLARE_ZONE_ID=zoneid
CF_ZONE=example.com
VPS_PUBLIC_IPV4=203.0.113.10
SUBSCRIPTION_MODE=deploy

# 全新模式 3：单 443 公网端口、外部回源 443、本机 Caddy 9443 合一回环。
[[ "$(runtime_public_tcp_ports)" == "443" ]] || fail "模式 3 全新公网端口应为 443：$(runtime_public_tcp_ports)"
! caddy_mode3_needs_legacy_8443 || fail "全新模式 3 不应进入旧 8443 过渡态"
[[ -z "$(runtime_cloudflare_only_port)" ]] || fail "模式 3 不按源段限制 Cloudflare IP"
[[ "$(runtime_cdn_loopback_port)" == "10086" ]] || fail "模式 3 回环入站端口错误"
[[ "$(caddy_reality_camouflage_port)" == "9443" ]] || fail "模式 3 伪装站端口错误"
[[ "$(caddy_site_port)" == "9443" ]] || fail "模式 3 Caddy 本机站点端口应为 9443：$(caddy_site_port)"
[[ "$(cloudfront_origin_https_port)" == "443" ]] || fail "模式 3 CloudFront 外部回源端口应为 443"
[[ "$(caddy_site_host)" == "direct.example.com" ]] || fail "模式 3 Caddy 站点应为 CF_ORIGIN_DOMAIN"
[[ "$(subscription_link_domain)" == "cf.example.com" ]] || fail "模式 3 订阅链接应使用订阅域名"
[[ "$(runtime_protocol_label)" == "Reality（direct TCP 443）+ VLESS WebSocket over AWS CloudFront" ]] \
    || fail "模式 3 协议标签未对齐模式 3：$(runtime_protocol_label)"

# v5.5.0 升级过渡态：已有 state.env 但无迁移标记时临时放行 443 8443，落盘标记后收敛为 443。
install -d -m 0700 "${STATE_DIR}"
: >"${STATE_FILE}"
caddy_mode3_needs_legacy_8443 || fail "旧版 state.env 缺迁移标记时应启用过渡 8443"
[[ "$(runtime_public_tcp_ports)" == "443 8443" ]] \
    || fail "模式 3 过渡态公网端口应为 443 8443：$(runtime_public_tcp_ports)"
: >"$(caddy_mode3_migration_marker)"
! caddy_mode3_needs_legacy_8443 || fail "写入迁移标记后应退出过渡 8443"
[[ "$(runtime_public_tcp_ports)" == "443" ]] \
    || fail "模式 3 迁移完成后公网端口应收敛为 443：$(runtime_public_tcp_ports)"
rm -f -- "${STATE_FILE}" "$(caddy_mode3_migration_marker)"

# 证书只需覆盖 {DIRECT_DOMAIN, CF_ORIGIN_DOMAIN}：同域去重后不含 ACM 侧的订阅域名。
[[ "$(certificate_required_hosts | paste -sd, -)" == "direct.example.com" ]] \
    || fail "模式 3 证书域名错误：$(certificate_required_hosts | paste -sd, -)"
SUBSCRIPTION_DOMAIN=cf.example.com
CF_ORIGIN_DOMAIN=origin2.example.com
[[ "$(certificate_required_hosts | paste -sd, -)" == "direct.example.com,origin2.example.com" ]] \
    || fail "模式 3 证书域名错误：$(certificate_required_hosts | paste -sd, -)"
CF_ORIGIN_DOMAIN=direct.example.com

# 无 link 模式：Caddy 站点与订阅站点恒启用。
runtime_caddy_site_enabled || fail "模式 3 的 Caddy 必须恒启用"
runtime_subscription_site_enabled || fail "模式 3 的订阅站点必须恒启用"
SUBSCRIPTION_MODE=link
runtime_subscription_site_enabled || fail "模式 3 没有 link 模式：订阅站点仍须启用"
SUBSCRIPTION_MODE=deploy

# 订阅标记：Reality + VLESS ws 两个本地节点。
[[ "$(runtime_base64_markers | paste -sd, -)" == "security=reality,type=ws" ]] \
    || fail "模式 3 base64 标记错误：$(runtime_base64_markers | paste -sd, -)"
[[ "$(runtime_mihomo_markers | paste -sd, -)" == "reality-opts:,network: ws" ]] \
    || fail "模式 3 Mihomo 标记错误：$(runtime_mihomo_markers | paste -sd, -)"

# 985GB 熔断：sing-box 的 ExecStartPre 必须挂内部计量入口（与模式 2/5 同一条链）。
[[ "$(runtime_singbox_exec_start_pre)" == "${COMMAND_PATH} internal-traffic-prepare" ]] \
    || fail "模式 3 必须挂 internal-traffic-prepare：$(runtime_singbox_exec_start_pre)"

# keypair：生成 → 落盘身份 → 第二次不重复生成；失败不覆盖已有身份。
REALITY_PRIVATE_KEY=""
REALITY_PUBLIC_KEY=""
REALITY_SHORT_ID=0123456789abcdef
export FAKE_KEYPAIR_PRIVATE="$(printf 'A%.0s' {1..32} | base64 | tr '+/' '-_' | tr -d '=\n')"
export FAKE_KEYPAIR_PUBLIC="$(printf 'B%.0s' {1..32} | base64 | tr '+/' '-_' | tr -d '=\n')"
reality_generate_keypair
[[ "${REALITY_PRIVATE_KEY}" == "${FAKE_KEYPAIR_PRIVATE}" ]] || fail "keypair 私钥未写入"
[[ "${REALITY_PUBLIC_KEY}" == "${FAKE_KEYPAIR_PUBLIC}" ]] || fail "keypair 公钥未写入"
identity=$(install_identity_file)
[[ -f "${identity}" ]] || fail "keypair 生成后未落盘安装身份"
jq -e --arg k "${FAKE_KEYPAIR_PRIVATE}" --arg s "0123456789abcdef" \
    '.reality_private_key == $k and .reality_short_id == $s' "${identity}" >/dev/null \
    || fail "安装身份未保存 Reality 字段"
reality_generate_keypair
[[ "$(grep -c . "${FAKE_KEYPAIR_LOG}" || true)" == "1" ]] \
    || fail "续装已有 keypair 时不得重新生成"
before=$(openssl dgst -sha256 "${identity}" | awk '{print $NF}')
REALITY_PRIVATE_KEY=""
REALITY_PUBLIC_KEY=""
if ( export FAKE_KEYPAIR_STATUS=1; reality_generate_keypair ) >/dev/null 2>&1; then
    fail "keypair 生成失败时必须中止安装"
fi
[[ "$(openssl dgst -sha256 "${identity}" | awk '{print $NF}')" == "${before}" ]] \
    || fail "keypair 失败不得改写已落盘身份"
REALITY_PRIVATE_KEY=${FAKE_KEYPAIR_PRIVATE}
REALITY_PUBLIC_KEY=${FAKE_KEYPAIR_PUBLIC}

# 伪装站多模板部署、防覆写与受管回收（WP3）：
# 0) 未指定 EASY_ALL_CAMOUFLAGE_TEMPLATE 时默认使用 studio 原型（仍保留实例级变异）。
rm -rf -- "${CAMOUFLAGE_DIR}" "$(camouflage_managed_manifest_file)"
EASY_ALL_CAMOUFLAGE_TEMPLATE="" reality_deploy_camouflage_page
grep -Fq 'page-studio' "${CAMOUFLAGE_DIR}/index.html" \
    || fail "未指定伪装原型时应默认使用 studio 原型"
# 1) 四种原型模板均无未替换占位符，且按原型生成对应文件与 0600 受管清单。
for archetype in login status docs studio; do
    rm -rf -- "${CAMOUFLAGE_DIR}" "$(camouflage_managed_manifest_file)"
    EASY_ALL_CAMOUFLAGE_TEMPLATE="${archetype}" reality_deploy_camouflage_page
    for req in index.html 404.html robots.txt favicon.svg assets/site.css; do
        [[ -s "${CAMOUFLAGE_DIR}/${req}" ]] || fail "伪装原型 ${archetype} 缺少 ${req}"
    done
    if grep -Eq '__[A-Z_]+__' "${CAMOUFLAGE_DIR}/index.html"; then
        fail "伪装原型 ${archetype} 存在未替换模板占位符"
    fi
    grep -Eq -- '--ui-[0-9a-f]{4}-accent:' "${CAMOUFLAGE_DIR}/assets/site.css" \
        || fail "伪装原型 ${archetype} 缺少随机 CSS 变量前缀"
    manifest_path=$(camouflage_managed_manifest_file)
    [[ -s "${manifest_path}" ]] || fail "伪装原型 ${archetype} 未写入受管清单"
    [[ "$(ls -ld -- "${manifest_path}" | awk '{print $1}' | sed 's/[^drwx-]//g')" == "-rw-------" ]] \
        || fail "受管清单权限应为 0600"
    if [[ "${archetype}" == "login" ]]; then
        grep -Fq 'Workspace Sign In' "${CAMOUFLAGE_DIR}/index.html" \
            || fail "login 伪装页内容不匹配"
        [[ -s "${CAMOUFLAGE_DIR}/assets/auth.js" && -s "${CAMOUFLAGE_DIR}/login/index.html" ]] \
            || fail "login 原型缺少 auth.js 或 login/index.html"
    else
        [[ ! -e "${CAMOUFLAGE_DIR}/assets/auth.js" && ! -e "${CAMOUFLAGE_DIR}/login/index.html" ]] \
            || fail "非 login 原型 ${archetype} 不应生成登录脚本或 login 目录"
    fi
done

# 2) 幂等非破坏：已有自定义 index.html 时绝不覆盖。
rm -rf -- "${CAMOUFLAGE_DIR}" "$(camouflage_managed_manifest_file)"
install -d -m 0755 "${CAMOUFLAGE_DIR}"
printf '<html><body>Custom User Homepage</body></html>\n' >"${CAMOUFLAGE_DIR}/index.html"
EASY_ALL_CAMOUFLAGE_TEMPLATE=status reality_deploy_camouflage_page
[[ "$(<"${CAMOUFLAGE_DIR}/index.html")" == "<html><body>Custom User Homepage</body></html>" ]] \
    || fail "已有自定义 index.html 时不得被伪装站部署覆盖"
[[ ! -e "${CAMOUFLAGE_DIR}/assets/site.css" ]] \
    || fail "跳过已有站点时不应写入模板样式文件"

# 3) 受管回收：只删清单内文件与空目录，保留用户额外文件与非空目录。
rm -rf -- "${CAMOUFLAGE_DIR}" "$(camouflage_managed_manifest_file)"
EASY_ALL_CAMOUFLAGE_TEMPLATE=login reality_deploy_camouflage_page
printf 'keep me\n' >"${CAMOUFLAGE_DIR}/user-note.txt"
printf '/* user */\n' >"${CAMOUFLAGE_DIR}/assets/custom.css"
reality_remove_camouflage_page
for gone in index.html 404.html robots.txt favicon.svg assets/site.css assets/auth.js login/index.html; do
    [[ ! -e "${CAMOUFLAGE_DIR}/${gone}" ]] || fail "回收后受管文件仍存在：${gone}"
done
[[ ! -e "$(camouflage_managed_manifest_file)" ]] || fail "回收后受管清单仍存在"
[[ ! -d "${CAMOUFLAGE_DIR}/login" ]] || fail "空的 login 子目录应被回收"
[[ -s "${CAMOUFLAGE_DIR}/user-note.txt" && -s "${CAMOUFLAGE_DIR}/assets/custom.css" ]] \
    || fail "回收时误删了用户自定义文件"
rm -f -- "${CAMOUFLAGE_DIR}/user-note.txt" "${CAMOUFLAGE_DIR}/assets/custom.css"
reality_remove_camouflage_page
[[ ! -d "${CAMOUFLAGE_DIR}" ]] || fail "清空用户文件后伪装站目录应被回收"

# 3.5) v5.5.0 遗留未改动默认页（无受管清单且 SHA256 精确匹配）在部署时自动替换为新 studio 变异站。
rm -rf -- "${CAMOUFLAGE_DIR}" "$(camouflage_managed_manifest_file)"
install -d -m 0755 "${CAMOUFLAGE_DIR}"
if git show 20261126:templates/camouflage-login.html >"${CAMOUFLAGE_DIR}/index.html" 2>/dev/null; then
    [[ "$(openssl dgst -sha256 "${CAMOUFLAGE_DIR}/index.html" | awk '{print $NF}' | tr '[:upper:]' '[:lower:]')" == "${CAMOUFLAGE_LEGACY_LOGIN_SHA256}" ]] \
        || fail "20261126 旧版 camouflage-login.html 哈希与常量不一致"
    EASY_ALL_CAMOUFLAGE_TEMPLATE="" reality_deploy_camouflage_page
    grep -Fq 'page-studio' "${CAMOUFLAGE_DIR}/index.html" \
        || fail "v5.5.0 遗留默认页应自动升级为 studio 原型"
    [[ -s "$(camouflage_managed_manifest_file)" ]] \
        || fail "自动升级旧版默认页后必须写入受管清单"
fi

# 4) 无受管清单回退回收（旧装或 uninstall_incomplete）仍只删固定受管集合、保留用户文件。
EASY_ALL_CAMOUFLAGE_TEMPLATE=login reality_deploy_camouflage_page
rm -f -- "$(camouflage_managed_manifest_file)"
printf 'legacy keep\n' >"${CAMOUFLAGE_DIR}/user-note.txt"
camouflage_remove_managed_files
[[ ! -e "${CAMOUFLAGE_DIR}/index.html" && ! -e "${CAMOUFLAGE_DIR}/assets/auth.js" ]] \
    || fail "无清单回退回收未删除受管文件"
[[ -s "${CAMOUFLAGE_DIR}/user-note.txt" ]] || fail "无清单回退回收误删了用户文件"
rm -f -- "${CAMOUFLAGE_DIR}/user-note.txt"
camouflage_remove_managed_files
[[ ! -d "${CAMOUFLAGE_DIR}" ]] || fail "无清单回退回收后空目录未删除"

# 5) 非 Reality 模式不得触碰伪装站目录。
install -d -m 0755 "${CAMOUFLAGE_DIR}"
printf 'host site\n' >"${CAMOUFLAGE_DIR}/index.html"
( PROTOCOL=cloudfront; reality_remove_camouflage_page )
[[ -s "${CAMOUFLAGE_DIR}/index.html" ]] || fail "非 Reality 模式不得删除伪装目录文件"
rm -rf -- "${CAMOUFLAGE_DIR}"

# 状态文案：单 443 回环目标、NTP 同步告警与旧 8443 迁移提示。
systemctl() { [[ "${1:-}" != "is-active" ]] || return 3; }
timedatectl() { printf 'no\n'; }
require_root() { :; }
collect_installed_state() { :; }
show_tcp_acceleration_status() { :; }
cdn_traffic_counters_ready() { return 1; }
cdn_traffic_read_usage() { printf '%s' '{"protection_offline":false}'; }
show_cdn_traffic_protection_status() { :; }
CDN_SUBSCRIPTION_CORRUPT=0
rm -f -- "${CERT_FILE}" "${STATE_FILE}" "$(caddy_mode3_migration_marker)"
status_output=$(show_status 2>&1)
[[ "${status_output}" == *"VLESS Reality"* ]] || fail "状态未标明 Reality 直连"
[[ "${status_output}" == *"127.0.0.1:9443"* ]] || fail "状态未说明回环 9443 合一回落目标"
[[ "${status_output}" == *"CloudFront 回源 HTTPS 443，本机 Caddy 9443"* ]] \
    || fail "状态未说明模式 3 外部回源 443 与本机 Caddy 9443"
[[ "${status_output}" == *"时间同步警告"* && "${status_output}" == *"2m 时间窗校验"* ]] \
    || fail "NTP 未同步时状态未输出 2m 时间窗告警"
[[ "${status_output}" != *"单 443 迁移状态"* ]] || fail "全新模式 3 不应显示旧 8443 迁移提示"
[[ "${status_output}" != *"Caddy: 未部署"* ]] || fail "模式 3 无 link 模式，不得显示 Caddy 未部署"
[[ "${status_output}" == *"Caddy: inactive"* ]] || fail "模式 3 应报告 Caddy 真实状态"

# 旧版模式 3 过渡态下状态必须提示执行 apply-cloud 完成迁移。
: >"${STATE_FILE}"
legacy_status_output=$(show_status 2>&1)
[[ "${legacy_status_output}" == *"单 443 迁移状态"* && "${legacy_status_output}" == *"apply-cloud"* ]] \
    || fail "过渡态模式 3 未提示执行 apply-cloud 迁移单 443"
rm -f -- "${STATE_FILE}"
REALITY_RUNTIME
bash "${reality_work}/run.sh" "${ROOT_DIR}" "${reality_work}" >"${reality_work}/out.log" 2>&1 || {
    cat "${reality_work}/out.log" >&2
    fail "模式 3 运行时契约未通过"
}

# 41. runtime.manifest ↔ profiles/ 双向一致（缺失项会让 verify-release 或自更新失效）
manifest_file="${ROOT_DIR}/runtime.manifest"
grep -Fxq 'profiles/reality-cloudfront.sh' "${manifest_file}" || fail "manifest 缺少模式 3 Profile"
grep -Fxq 'profiles/reality-cloudflare.sh' "${manifest_file}" || fail "manifest 缺少模式 4 Profile"
grep -Fxq 'lib/camouflage.sh' "${manifest_file}" || fail "manifest 缺少 lib/camouflage.sh"
for camo_tpl in camouflage-login.html camouflage-status.html camouflage-docs.html camouflage-studio.html; do
    grep -Fxq "templates/${camo_tpl}" "${manifest_file}" \
        || fail "manifest 缺少伪装站页面模板：templates/${camo_tpl}"
done
while IFS= read -r relative_path; do
    [[ -n "${relative_path}" && "${relative_path}" != \#* ]] || continue
    [[ -f "${ROOT_DIR}/${relative_path}" ]] || fail "manifest 列了不存在的文件：${relative_path}"
done <"${manifest_file}"
for profile_path in "${ROOT_DIR}"/profiles/*.sh; do
    relative_path="profiles/$(basename "${profile_path}")"
    grep -Fxq "${relative_path}" "${manifest_file}" \
        || fail "Profile 未纳入 manifest：${relative_path}"
done

# 42. 模式 3 从 install_all 入口走到 inputs 阶段：对齐单 443 端口预检与身份字段。
run_reality_install_all_case() {
    local case_dir="${TMP_DIR}/reality-install-all"
    rm -rf -- "${case_dir}"
    mkdir -p "${case_dir}"
    EASY_ALL_STATE_DIR_OVERRIDE="${case_dir}/state" \
    EASY_ALL_GUARD_STATE_DIR="${case_dir}/state" \
    EASY_ALL_GUARD_STATE_FILE="${case_dir}/state/state.env" \
    EASY_ALL_CERT_DIR_OVERRIDE="${case_dir}/certs" \
    EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${case_dir}/subscriptions" \
    EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${case_dir}/progress/install-progress.env" \
    CAMOUFLAGE_DIR="${case_dir}/camouflage" \
    RUNTIME_TMP="${case_dir}/runtime" \
        bash -c '
            set -Eeuo pipefail
            # shellcheck source=/dev/null
            source "$1/profiles/reality-cloudfront.sh"
            # 宿主与云端一律替身：本用例只校验 install_all 的输入阶段与身份字段。
            require_root() { :; }
            acquire_runtime_write_lock() { :; }
            require_systemd() { :; }
            check_platform() { :; }
            report_host_init_state() { :; }
            ensure_swap() { :; }
            install_failure_begin() { :; }
            install_progress_begin() { printf "PROGRESS-BEGIN: %s %s\n" "$1" "$2"; }
            prepare_fresh_install() { printf "PRECHECK:%s|%s|%s|%s\n" "$1" "${2:-}" "${3:-}" "${4:-}"; }
            snapshot_fresh_install() { :; }
            install_packages() { :; }
            install_aws_cli() { :; }
            install_certbot_deploy_hook() { :; }
            choose_tcp_acceleration() { :; }
            configure_tcp_acceleration() { :; }
            configure_daily_reboot() { :; }
            configure_ipv4_only() { :; }
            # 交互输入全部取默认值：不走真终端，也不改动任何提示文案的语义。
            prompt_value() { printf "%s\n" "$2"; }
            cloudflare_collect_api_token() { :; }
            collect_aws_credentials() { :; }
            collect_cdn_edge_address() { :; }
            apply_cdn_edge_prefix() { :; }
            configure_cdn_traffic_protection() { CDN_TRAFFIC_PROTECTION_GB=985; }
            choose_subscription_config() {
                printf %s "{\"allowedTokens\":{\"owner\":\"token-abcdefgh\"},\"nodes\":[]}"
            }
            cdn_apply_subscription_config() { :; }
            cdn_validate_install_owner_token() { :; }
            detect_public_ipv4() { printf %s "203.0.113.10"; }
            CF_ZONE=example.com
            # 输入阶段一结束就记录身份并退出：核心下载与云端资源不在本用例范围。
            install_progress_stage() {
                if [[ "$1" == "core" ]]; then
                    printf "UUID=%s\n" "${VLESS_UUID:-}"
                    printf "SHORT_ID=%s\n" "${REALITY_SHORT_ID:-}"
                    printf "PRIVATE_KEY=%s\n" "${REALITY_PRIVATE_KEY:-}"
                    printf "SUBSCRIPTION_MODE=%s\n" "${SUBSCRIPTION_MODE:-}"
                    printf "ORIGIN_EQ_DIRECT=%s\n" \
                        "$([[ "${CF_ORIGIN_DOMAIN:-}" == "${DIRECT_DOMAIN:-}" ]] && echo yes || echo no)"
                    printf "SUBDOMAIN_EQ_NODE=%s\n" \
                        "$([[ "${SUBSCRIPTION_DOMAIN:-}" == "${CF_NODE_DOMAIN:-}" ]] && echo yes || echo no)"
                    printf "ANYTLS_PASSWORD_SET=%s\n" "${ANYTLS_PASSWORD:+yes}"
                    exit 0
                fi
            }
            # 测试没有 tty：只把 install_all 首行的交互终端门禁换成 no-op，其余函数体原样执行。
            install_all_definition=$(declare -f install_all | grep -v "^    \[\[ -t 0 \]\]")
            eval "${install_all_definition}"
            install_all
        ' _ "${ROOT_DIR}" 2>&1
}
reality_install_all_output=$(run_reality_install_all_case)
assert_contains "模式 3 安装写 CloudFront 链路标记" "${reality_install_all_output}" \
    "PROGRESS-BEGIN: reality-cloudfront cloudfront"
assert_equal "模式 3 全新首轮端口预检覆盖 443/10086/9443（不占 8443）" \
    "PRECHECK:443||10086|9443" \
    "$(grep -F 'PRECHECK:' <<<"${reality_install_all_output}" || true)"
reality_install_uuid=$(uninstall_entry_value "${reality_install_all_output}" UUID)
[[ "${reality_install_uuid}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-4[0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$ ]] \
    || fail "模式 3 输入阶段必须生成 v4 VLESS_UUID：${reality_install_uuid:-空}"
reality_install_sid=$(uninstall_entry_value "${reality_install_all_output}" SHORT_ID)
[[ "${reality_install_sid}" =~ ^([0-9a-fA-F]{2}){1,8}$ ]] \
    || fail "模式 3 输入阶段必须生成 Reality short_id：${reality_install_sid:-空}"
assert_equal "模式 3 输入阶段不生成 keypair（依赖已安装核心）" "" \
    "$(uninstall_entry_value "${reality_install_all_output}" PRIVATE_KEY)"
assert_equal "模式 3 订阅恒为 deploy" "deploy" \
    "$(uninstall_entry_value "${reality_install_all_output}" SUBSCRIPTION_MODE)"
assert_equal "模式 3 源站域名复用直连域名" "yes" \
    "$(uninstall_entry_value "${reality_install_all_output}" ORIGIN_EQ_DIRECT)"
assert_equal "模式 3 订阅域名复用节点域名" "yes" \
    "$(uninstall_entry_value "${reality_install_all_output}" SUBDOMAIN_EQ_NODE)"
grep -Fxq 'ANYTLS_PASSWORD_SET=' <<<"${reality_install_all_output}" \
    || fail "模式 3 的输入阶段不得生成 AnyTLS 密码"

# 42b. 模式 4 从 install_all 入口走到 services 阶段：身份先于核心下载、
# 橙云链路标记、Reality 不生成 AnyTLS 密码（design v2 §2.9）。
run_reality_cf_install_all_case() {
    local case_dir="${TMP_DIR}/reality-cloudflare-install-all"
    rm -rf -- "${case_dir}"
    mkdir -p "${case_dir}"
    EASY_ALL_STATE_DIR_OVERRIDE="${case_dir}/state" \
    EASY_ALL_GUARD_STATE_DIR="${case_dir}/state" \
    EASY_ALL_GUARD_STATE_FILE="${case_dir}/state/state.env" \
    EASY_ALL_CERT_DIR_OVERRIDE="${case_dir}/certs" \
    EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${case_dir}/subscriptions" \
    EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${case_dir}/progress/install-progress.env" \
    CAMOUFLAGE_DIR="${case_dir}/camouflage" \
    RUNTIME_TMP="${case_dir}/runtime" \
        bash -c '
            set -Eeuo pipefail
            # shellcheck source=/dev/null
            source "$1/profiles/reality-cloudflare.sh"
            require_root() { :; }
            acquire_runtime_write_lock() { :; }
            require_systemd() { :; }
            check_platform() { :; }
            report_host_init_state() { :; }
            ensure_swap() { :; }
            install_failure_begin() { :; }
            install_progress_begin() { printf "PROGRESS-BEGIN: %s %s\n" "$1" "$2"; }
            prepare_fresh_install() { printf "PRECHECK:%s|%s|%s|%s\n" "$1" "${2:-}" "${3:-}" "${4:-}"; }
            snapshot_fresh_install() { :; }
            install_packages() { :; }
            install_certbot_deploy_hook() { :; }
            choose_tcp_acceleration() { :; }
            configure_tcp_acceleration() { :; }
            configure_daily_reboot() { :; }
            configure_ipv4_only() { :; }
            prompt_value() { printf "%s\n" "$2"; }
            cloudflare_collect_api_token() { :; }
            collect_cdn_edge_address() { :; }
            apply_cdn_edge_prefix() { :; }
            choose_subscription_config() {
                printf %s "{\"allowedTokens\":{\"owner\":\"token-abcdefgh\"},\"nodes\":[]}"
            }
            cdn_apply_subscription_config() { :; }
            cdn_validate_install_owner_token() { :; }
            detect_public_ipv4() { printf %s "203.0.113.10"; }
            persist_install_identity() {
                printf "IDENTITY-PERSIST:keypair=%s anytls=%s\n" \
                    "${REALITY_PRIVATE_KEY:+set}" "${ANYTLS_PASSWORD:+set}"
            }
            download_singbox() { printf "DOWNLOAD-SINGBOX\n"; }
            download_caddy() { printf "DOWNLOAD-CADDY\n"; }
            reality_prepare_runtime() {
                printf "PREPARE-DIRECT:identity=%s\n" \
                    "$([[ -n "${DIRECT_DOMAIN:-}" && -n "${VLESS_UUID:-}" && -n "${REALITY_SHORT_ID:-}" ]] && echo ok || echo missing)"
            }
            install_progress_stage() {
                printf "STAGE:%s\n" "$1"
                if [[ "$1" == "services" ]]; then
                    printf "UUID=%s\n" "${VLESS_UUID:-}"
                    printf "SHORT_ID=%s\n" "${REALITY_SHORT_ID:-}"
                    printf "PRIVATE_KEY=%s\n" "${REALITY_PRIVATE_KEY:-}"
                    printf "ANYTLS_PASSWORD_SET=%s\n" "${ANYTLS_PASSWORD:+yes}"
                    printf "SUBSCRIPTION_MODE=%s\n" "${SUBSCRIPTION_MODE:-}"
                    printf "SUBDOMAIN_EQ_NODE=%s\n" \
                        "$([[ "${SUBSCRIPTION_DOMAIN:-}" == "${CF_NODE_DOMAIN:-}" ]] && echo yes || echo no)"
                    exit 0
                fi
            }
            CF_ZONE=example.com
            install_all_definition=$(declare -f install_all | grep -v "^    \[\[ -t 0 \]\]")
            eval "${install_all_definition}"
            install_all
        ' _ "${ROOT_DIR}" 2>&1
}
reality_cf_install_all_output=$(run_reality_cf_install_all_case)
assert_contains "模式 4 安装写橙云链路标记" "${reality_cf_install_all_output}" \
    "PROGRESS-BEGIN: reality-cloudflare cloudflare"
assert_equal "模式 4 首轮端口预检覆盖 443/8443/10086/9443" \
    "PRECHECK:443|8443|10086|9443" \
    "$(grep -F 'PRECHECK:' <<<"${reality_cf_install_all_output}" || true)"
reality_cf_uuid=$(uninstall_entry_value "${reality_cf_install_all_output}" UUID)
[[ "${reality_cf_uuid}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-4[0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$ ]] \
    || fail "模式 4 输入阶段必须生成 v4 VLESS_UUID：${reality_cf_uuid:-空}"
reality_cf_sid=$(uninstall_entry_value "${reality_cf_install_all_output}" SHORT_ID)
[[ "${reality_cf_sid}" =~ ^([0-9a-fA-F]{2}){1,8}$ ]] \
    || fail "模式 4 输入阶段必须生成 Reality short_id：${reality_cf_sid:-空}"
assert_equal "模式 4 输入阶段不生成 keypair（依赖已下载核心）" "" \
    "$(uninstall_entry_value "${reality_cf_install_all_output}" PRIVATE_KEY)"
assert_equal "模式 4 订阅恒为 deploy" "deploy" \
    "$(uninstall_entry_value "${reality_cf_install_all_output}" SUBSCRIPTION_MODE)"
assert_equal "模式 4 订阅域名复用节点域名" "yes" \
    "$(uninstall_entry_value "${reality_cf_install_all_output}" SUBDOMAIN_EQ_NODE)"
grep -Fxq 'ANYTLS_PASSWORD_SET=' <<<"${reality_cf_install_all_output}" \
    || fail "模式 4 的输入阶段与身份落盘都不得生成 AnyTLS 密码"
# 身份落盘必须先于核心下载；keypair 在核心下载后的 cdn_prepare_direct_runtime 才生成。
reality_cf_sequence=$(grep -E '^(STAGE:|IDENTITY-PERSIST|DOWNLOAD-|PREPARE-DIRECT)' \
    <<<"${reality_cf_install_all_output}")
assert_contains "模式 4 身份先于核心下载落盘" "${reality_cf_sequence}" \
    $'STAGE:inputs\nIDENTITY-PERSIST:keypair= anytls=\nSTAGE:core\nDOWNLOAD-SINGBOX\nDOWNLOAD-CADDY\nPREPARE-DIRECT:identity=ok\nSTAGE:services'

# 42c. 模式 1 从 install_all 入口走到 services 阶段：纯 Xray 后端（不下载/不安装 sing-box）。
run_cloudflare_install_all_case() {
    local case_dir="${TMP_DIR}/cloudflare-install-all"
    rm -rf -- "${case_dir}"
    mkdir -p "${case_dir}"
    EASY_ALL_STATE_DIR_OVERRIDE="${case_dir}/state" \
    EASY_ALL_GUARD_STATE_DIR="${case_dir}/state" \
    EASY_ALL_GUARD_STATE_FILE="${case_dir}/state/state.env" \
    EASY_ALL_CERT_DIR_OVERRIDE="${case_dir}/certs" \
    EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${case_dir}/subscriptions" \
    EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${case_dir}/progress/install-progress.env" \
    XRAY_BIN="${case_dir}/xray/xray" \
    XRAY_SERVICE_FILE="${case_dir}/systemd/easy_all-xray.service" \
    SINGBOX_BIN="${case_dir}/singbox/sing-box" \
    SINGBOX_SERVICE_FILE="${case_dir}/systemd/easy_all-singbox.service" \
    RUNTIME_TMP="${case_dir}/runtime" \
        bash -c '
            set -Eeuo pipefail
            # shellcheck source=/dev/null
            source "$1/profiles/cloudflare.sh"
            require_root() { :; }
            acquire_runtime_write_lock() { :; }
            require_systemd() { :; }
            check_platform() { :; }
            report_host_init_state() { :; }
            ensure_swap() { :; }
            install_failure_begin() { :; }
            install_progress_begin() { printf "PROGRESS-BEGIN: %s %s\n" "$1" "$2"; }
            prepare_fresh_install() { printf "PRECHECK:%s|%s|%s|%s\n" "$1" "${2:-}" "${3:-}" "${4:-}"; }
            snapshot_fresh_install() { :; }
            install_packages() { :; }
            install_certbot_deploy_hook() { :; }
            choose_tcp_acceleration() { :; }
            configure_tcp_acceleration() { :; }
            configure_daily_reboot() { :; }
            configure_ipv4_only() { :; }
            prompt_value() { printf "%s\n" "$2"; }
            cloudflare_collect_api_token() { :; }
            collect_cdn_edge_address() { :; }
            apply_cdn_edge_prefix() { :; }
            choose_subscription_config() {
                printf %s "{\"allowedTokens\":{\"owner\":\"token-abcdefgh\"},\"nodes\":[]}"
            }
            cdn_apply_subscription_config() { :; }
            cdn_validate_install_owner_token() { :; }
            detect_public_ipv4() { printf %s "203.0.113.10"; }
            persist_install_identity() { printf "IDENTITY-PERSIST\n"; }
            download_xray() { printf "DOWNLOAD-XRAY\n"; }
            download_singbox() { printf "DOWNLOAD-SINGBOX\n"; }
            download_caddy() { printf "DOWNLOAD-CADDY\n"; }
            install_xray_service() { printf "INSTALL-XRAY-UNIT\n"; }
            install_singbox_service() { printf "INSTALL-SINGBOX-UNIT\n"; }
            install_progress_stage() {
                printf "STAGE:%s\n" "$1"
                if [[ "$1" == "services" ]]; then
                    printf "PROXY-SERVICE=%s\n" "$(runtime_proxy_service)"
                    printf "PROXY-LABEL=%s\n" "$(runtime_proxy_label)"
                    runtime_ensure_proxy_service
                    exit 0
                fi
            }
            CF_ZONE=example.com
            install_all_definition=$(declare -f install_all | grep -v "^    \[\[ -t 0 \]\]")
            eval "${install_all_definition}"
            install_all
        ' _ "${ROOT_DIR}" 2>&1
}
cloudflare_install_all_output=$(run_cloudflare_install_all_case)
assert_contains "模式 1 安装写橙云链路标记" "${cloudflare_install_all_output}" \
    "PROGRESS-BEGIN: cloudflare cloudflare"
assert_equal "模式 1 首轮端口预检只覆盖 443 与回环 10086" \
    "PRECHECK:443|10086||" \
    "$(grep -F 'PRECHECK:' <<<"${cloudflare_install_all_output}" || true)"
assert_contains "模式 1 下载 Xray 核心" "${cloudflare_install_all_output}" "DOWNLOAD-XRAY"
assert_contains "模式 1 下载 Caddy" "${cloudflare_install_all_output}" "DOWNLOAD-CADDY"
assert_not_contains "模式 1 不下载 sing-box" "${cloudflare_install_all_output}" "DOWNLOAD-SINGBOX"
assert_contains "模式 1 服务单元是 easy_all-xray.service" "${cloudflare_install_all_output}" \
    "PROXY-SERVICE=easy_all-xray.service"
assert_contains "模式 1 后端标签是 xray" "${cloudflare_install_all_output}" "PROXY-LABEL=xray"
assert_contains "模式 1 安装 Xray 服务单元" "${cloudflare_install_all_output}" "INSTALL-XRAY-UNIT"
assert_not_contains "模式 1 不安装 sing-box 服务单元" "${cloudflare_install_all_output}" \
    "INSTALL-SINGBOX-UNIT"
# 安装阶段不得再做 WebSockets 预检：改与模式 5 一致的 Network -> gRPC 只读提示。
cloudflare_install_body=$(sed -n '/^install_all() {/,/^}/p' "${ROOT_DIR}/lib/cloudflare-mode.sh")
assert_not_contains "模式 1 安装不再预检 WebSockets" "${cloudflare_install_body}" \
    "cloudflare_ensure_zone_websockets_on"
assert_contains "模式 1 安装按后端下载核心" "${cloudflare_install_body}" \
    "runtime_download_proxy_core"
assert_not_contains "模式 1 安装不直接下载 sing-box" "${cloudflare_install_body}" "download_singbox"

# 43. 模式 3 的 985GB 熔断启动链：只接受 cloudfront 链，且持久阻断必须拒绝启动。
boot_work="${TMP_DIR}/reality-boot"
rm -rf -- "${boot_work}"
mkdir -p "${boot_work}/runtime"
cat >"${boot_work}/boot.sh" <<'REALITY_BOOT'
#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR=$1
WORK=$2
MARKER_CHAIN=$3
BLOCK_ALLOWED=$4
export RUNTIME_TMP="${WORK}/runtime"
export EASY_ALL_GUARD_STATE_DIR="${WORK}/state"
export EASY_ALL_GUARD_STATE_FILE="${WORK}/state/state.env"
export EASY_ALL_CERT_DIR_OVERRIDE="${WORK}/certs"
export EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE="${WORK}/subs"
export EASY_ALL_INSTALL_PROGRESS_FILE_OVERRIDE="${WORK}/progress/install-progress.env"
export CAMOUFLAGE_DIR="${WORK}/camouflage"
export SINGBOX_CONFIG="${WORK}/singbox.json"
# shellcheck source=/dev/null
source "${ROOT_DIR}/profiles/reality-cloudfront.sh"
require_root() { :; }
success() { printf 'SUCCESS:%s\n' "$*"; }
# 计量实现与本用例无关：只校验链路身份与阻断门禁的分支。
cdn_traffic_prepare_counters() { :; }
cdn_traffic_require_counters() { :; }
if [[ "${BLOCK_ALLOWED}" == "1" ]]; then
    cdn_traffic_start_config_allowed() { return 1; }
else
    cdn_traffic_start_config_allowed() { :; }
fi
install_progress_begin reality-cloudfront "${MARKER_CHAIN}"
CDN_TRAFFIC_PROTECTION_GB=985
VLESS_UUID=11111111-2222-4111-8111-111111111111
REALITY_PRIVATE_KEY=$(printf 'A%.0s' {1..32} | base64 | tr '+/' '-_' | tr -d '=\n')
REALITY_PUBLIC_KEY=$(printf 'B%.0s' {1..32} | base64 | tr '+/' '-_' | tr -d '=\n')
REALITY_SHORT_ID=0123456789abcdef
persist_install_identity || exit 1
internal_traffic_prepare
REALITY_BOOT
run_reality_boot() { # $1=marker chain $2=block allowed
    local case_dir="${boot_work}/case-$1-$2"
    rm -rf -- "${case_dir}"
    mkdir -p "${case_dir}/runtime" "${case_dir}/state"
    bash "${boot_work}/boot.sh" "${ROOT_DIR}" "${case_dir}" "$1" "$2" 2>&1 || true
}
boot_ok=$(run_reality_boot cloudfront 0)
assert_contains "模式 3 按 cloudfront 链通过启动准备" "${boot_ok}" "SUCCESS:计量规则与保护状态校验通过"
boot_wrong=$(run_reality_boot cloudflare 0)
assert_contains "模式 3 拒绝非 cloudfront 链" "${boot_wrong}" \
    "安装进度标记缺少本模式要求的 CHAIN；拒绝启动 sing-box"
boot_blocked=$(run_reality_boot cloudfront 1)
assert_contains "模式 3 持久阻断必须拒绝启动" "${boot_blocked}" \
    "持久阻断/保护性停机状态与开放 CDN 入站的候选配置冲突；拒绝启动 sing-box"
assert_not_contains "拒绝启动时不得报告校验通过" "${boot_blocked}" \
    "SUCCESS:计量规则与保护状态校验通过"

# 20b. 跨进程续装：身份落盘后，新进程 load_install_identity 必须复用同一 keypair，
#      不得再调用 `sing-box generate reality-keypair`（否则已下发订阅的 pbk 会失配）。
reuse_root="${TMP_DIR}/reality-reuse"
rm -rf -- "${reuse_root}"
mkdir -p "${reuse_root}/certs" "${reuse_root}/cores"
cat >"${reuse_root}/cores/sing-box" <<'FAKE_REUSE_SINGBOX'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAKE_KEYPAIR_LOG}"
if [[ "${1:-}" == "generate" && "${2:-}" == "reality-keypair" ]]; then
    # 与已落盘身份刻意不同的值：一旦重新生成，KEY 断言必然失败。
    printf 'PrivateKey: %s\n' "$(printf 'C%.0s' {1..32} | base64 | tr '+/' '-_' | tr -d '=\n')"
    printf 'PublicKey: %s\n' "$(printf 'D%.0s' {1..32} | base64 | tr '+/' '-_' | tr -d '=\n')"
fi
FAKE_REUSE_SINGBOX
chmod +x "${reuse_root}/cores/sing-box"
reuse_env=(
    "RUNTIME_TMP=${reuse_root}/runtime"
    "EASY_ALL_GUARD_STATE_DIR=${reuse_root}/state"
    "EASY_ALL_GUARD_STATE_FILE=${reuse_root}/state/state.env"
    "EASY_ALL_CERT_DIR_OVERRIDE=${reuse_root}/certs"
    "EASY_ALL_SUBSCRIPTION_DIR_OVERRIDE=${reuse_root}/subs"
    "CAMOUFLAGE_DIR=${reuse_root}/camouflage"
    "SINGBOX_BIN=${reuse_root}/cores/sing-box"
    "FAKE_KEYPAIR_LOG=${reuse_root}/keypair.log"
)
mkdir -p "${reuse_root}/runtime"
: >"${reuse_root}/keypair.log"
reuse_phase1=$(env "${reuse_env[@]}" bash -c '
    set -Eeuo pipefail
    # shellcheck source=/dev/null
    source "$1/profiles/reality-cloudfront.sh"
    install -d -m 0700 "$(install_state_dir_path)"
    REALITY_PRIVATE_KEY=$(printf "A%.0s" {1..32} | base64 | tr "+/" "-_" | tr -d "=\\n")
    REALITY_PUBLIC_KEY=$(printf "B%.0s" {1..32} | base64 | tr "+/" "-_" | tr -d "=\\n")
    REALITY_SHORT_ID=0123456789abcdef
    persist_install_identity || exit 1
    printf "KEY=%s\n" "${REALITY_PRIVATE_KEY}"
' _ "${ROOT_DIR}" 2>&1) || fail "模式 3 身份落盘失败：${reuse_phase1}"
reuse_phase2=$(env "${reuse_env[@]}" bash -c '
    set -Eeuo pipefail
    # shellcheck source=/dev/null
    source "$1/profiles/reality-cloudfront.sh"
    REALITY_PRIVATE_KEY=""
    REALITY_PUBLIC_KEY=""
    load_install_identity || exit 1
    printf "LOADED=%s\n" "${REALITY_PRIVATE_KEY:+yes}"
    reality_generate_keypair || exit 1
    printf "KEY=%s\n" "${REALITY_PRIVATE_KEY}"
    printf "SHORT_ID=%s\n" "${REALITY_SHORT_ID:-}"
    printf "GENERATE_CALLS=%s\n" "$(grep -c . "${FAKE_KEYPAIR_LOG}" || true)"
' _ "${ROOT_DIR}" 2>&1) || fail "模式 3 续装身份恢复失败：${reuse_phase2}"
assert_equal "续装确实从磁盘恢复了 Reality 私钥" "LOADED=yes" \
    "$(grep -Fx 'LOADED=yes' <<<"${reuse_phase2}" || true)"
assert_equal "跨进程续装复用同一 Reality 私钥" \
    "$(uninstall_entry_value "${reuse_phase1}" KEY)" \
    "$(uninstall_entry_value "${reuse_phase2}" KEY)"
assert_equal "跨进程续装复用同一 Reality short_id" "0123456789abcdef" \
    "$(uninstall_entry_value "${reuse_phase2}" SHORT_ID)"
assert_equal "跨进程续装不得重新生成 keypair" "0" \
    "$(uninstall_entry_value "${reuse_phase2}" GENERATE_CALLS)"

# 44. 全仓 bootstrap.sh 远程命令形态一致性守卫：
# 必须统一为 `bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/v2yiz/easy_all/main/bootstrap.sh) ...'`，
# 不得硬编码 `sudo bash -c`（精简 root-only 镜像无 sudo），也不得使用裸 `bash <(curl`（dash/sh 报错）。
bootstrap_matches=$(grep -rnF "https://raw.githubusercontent.com/v2yiz/easy_all/main/bootstrap.sh" \
    "${ROOT_DIR}/README.md" "${ROOT_DIR}/docs" "${ROOT_DIR}/easy_all" "${ROOT_DIR}/lib" || true)
bootstrap_match_count=0
while IFS= read -r bootstrap_line; do
    [[ -n "${bootstrap_line}" ]] || continue
    bootstrap_match_count=$((bootstrap_match_count + 1))
    assert_contains "bootstrap 远程命令必须包裹在 bash -c 中 (${bootstrap_line%%:*})" \
        "${bootstrap_line}" \
        "bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/v2yiz/easy_all/main/bootstrap.sh)"
    assert_not_contains "bootstrap 远程命令不得硬编码 sudo (${bootstrap_line%%:*})" \
        "${bootstrap_line}" "sudo bash -c"
done <<<"${bootstrap_matches}"
(( bootstrap_match_count >= 8 )) \
    || fail "全仓 bootstrap.sh 远程命令命中数异常：${bootstrap_match_count}（期望至少 8 处）"
TESTS_ASSERTED=$((TESTS_ASSERTED + 1))

# A32：文件尾汇总本轮未验证的用例，避免「skip 静默消失」。
if ((${#SKIPPED_ITEMS[@]} > 0)); then
    printf '未验证项（%s 条）：\n' "${#SKIPPED_ITEMS[@]}"
    printf '  - %s\n' "${SKIPPED_ITEMS[@]}"
fi

# A31 阶段一：本文件必须真的跑过断言（不校验条数，只拦「一个都没跑」）。
(( TESTS_ASSERTED > 0 )) || fail "无断言执行：本文件一个断言都没跑，fixture/前置条件出错时会静默全绿"
printf 'ok - asserted %s\n' "${TESTS_ASSERTED}"
