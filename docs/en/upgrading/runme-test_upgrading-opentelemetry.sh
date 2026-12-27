#!/usr/bin/env bash
# Alauda Container Platform Application Observability 升级文档测试脚本
# 对应文档: docs/en/upgrading/upgrading-opentelemetry.mdx（CLI 升级路径；web console 不可自动化）
#
# 流程：
#   准备 v2.1 环境（不属于本文档）：卸载现有 Operator（含 CRD）→ 按 v2.1 文档授予 RBAC
#     （ClusterRole 只含 clusterroles / clusterrolebindings）→ 以 Manual 审批装旧版 Operator
#     → 按 install-opentelemetry.mdx 部署 Collector
#   按文档升级：Preparing for the Upgrade → Upgrading the Operator（CLI）→ Verification
#
# 环境变量：
#   OTEL_UPGRADE_PREPARE_ONLY=true      只准备 v2.1 环境就返回，编排在升级前插入其他步骤
#                                       （如 java-instrumentation 以旧版 agent 部署示例）；
#                                       之后不带该变量再跑一次，已就绪的准备步骤自动跳过
#   PKG_OPENTELEMETRY_OPERATOR2_FROM_URL  旧版插件包；不设时按 OTEL_OPERATOR_FROM_VERSION
#   OTEL_OPERATOR_FROM_VERSION          旧版 CSV 版本前缀，默认 v0.157（v2.1）
# 目录中没有旧版或只有一个版本时按环境不具备跳过。

set -e

: "${FRAMEWORK_ROOT:?该脚本需经 docs-runme-tests/run.sh 运行}"

source "$FRAMEWORK_ROOT/framework/common.sh"
source "$FRAMEWORK_ROOT/framework/verify.sh"
# shellcheck disable=SC1091
source "$DOC_REPO_ROOT/docs/en/installing/_otel-operator-common.sh"

OTEL_OPERATOR=opentelemetry-operator2
# 升级前按 API 组检查残留，实际删除由文档块按 OLM 标签筛选。
OTEL_CRD_REGEX='opentelemetry\.io'
OTEL_CR_RESOURCES=opentelemetrycollectors.opentelemetry.io,instrumentations.opentelemetry.io,opampbridges.opentelemetry.io,targetallocators.opentelemetry.io
OTEL_COLLECTOR_NS=opentelemetry-collector
OTEL_COLLECTOR_NAME=otel

# 解析起止 CSV，写入 OTEL_UPGRADE_FROM_CSV / OTEL_UPGRADE_TO_CSV
# 返回: 0 成功；2 目录中没有旧版或起止相同；1 其他错误
_otel_upgrade_resolve() {
    local out rc=0
    out=$(operator_upgrade_csvs "$OTEL_OPERATOR" "${PKG_OPENTELEMETRY_OPERATOR2_FROM_URL:-}" \
        "${OTEL_OPERATOR_FROM_VERSION:-v0.157}" "${PKG_OPENTELEMETRY_OPERATOR2_URL:-}") || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    read -r OTEL_UPGRADE_FROM_CSV OTEL_UPGRADE_TO_CSV <<< "$out"
    log_info "$OTEL_OPERATOR 升级测试: $OTEL_UPGRADE_FROM_CSV → $OTEL_UPGRADE_TO_CSV"
}

# 按 v2.1 文档授予 RBAC：当前 rbac-resources.mdx 的 ClusterRole 去掉 v2.2 新增的 roles / rolebindings
_otel_grant_v21_rbac() {
    local cmd
    cmd=$(runme print rbac:create-clusterrole | sed -E '/^[[:space:]]*- (rolebindings|roles)$/d')
    eval "$cmd" || return 1
    runme run rbac:create-clusterrolebinding
}

# 准备 v2.1 环境：已是旧版则只补 Collector（幂等）
_otel_upgrade_prepare() {
    local installed
    installed=$(operator_installed_csv "$OTEL_OPERATOR" "$OTEL_OPERATOR_NS")
    if [ "$installed" = "$OTEL_UPGRADE_FROM_CSV" ]; then
        log_info "$OTEL_OPERATOR 已是旧版 ${OTEL_UPGRADE_FROM_CSV}，跳过 Operator 准备"
    else
        log_info "准备 1: 卸载现有 ${OTEL_OPERATOR}（${installed:-未安装}）"
        ensure_operator_uninstalled "$OTEL_OPERATOR" "$OTEL_OPERATOR_NS" \
            "$OTEL_CRD_REGEX" uninstall-otel "$OTEL_CR_RESOURCES" || return 1

        # rbac-resources.mdx：先授权再装 Operator，免去重启
        log_info "准备 2: 按 v2.1 文档授予 Operator RBAC 权限"
        _otel_grant_v21_rbac || { log_error "授予 v2.1 RBAC 失败"; return 1; }

        log_info "准备 3: 以 Manual 审批安装旧版 $OTEL_UPGRADE_FROM_CSV"
        install_operator_cli "$OTEL_OPERATOR" "$OTEL_OPERATOR_NS" stable Manual \
            "$OTEL_UPGRADE_FROM_CSV" || return 1
    fi
    otel_wait_operator_ready || return 1

    log_info "准备 4: 部署 Collector（install-opentelemetry.mdx）"
    _create_namespace_safe install-otel:create-namespace-opentelemetry-collector "$OTEL_COLLECTOR_NS" || return 1
    runme run install-otel:deploy-collector || { log_error "部署 Collector 失败"; return 1; }
    kubectl wait "opentelemetrycollector/${OTEL_COLLECTOR_NAME}" -n "$OTEL_COLLECTOR_NS" \
        --for=jsonpath='{.status.scale.statusReplicas}'=1/1 --timeout=180s || {
        log_error "等待 Collector 就绪失败"
        return 1
    }
}

# 等订阅出现指向目标 CSV 的 InstallPlan（文档批准步骤直接批准 installPlanRef，须先等它指向升级）
# 订阅 ResolutionFailed 或过半仍无升级请求时，加注解触发一次重新解析（同 approve_operator_upgrade）
_otel_wait_upgrade_installplan() {
    local retries=60 plan csvs resolution resynced=false i
    for ((i = 1; i <= retries; i++)); do
        plan=$(kubectl -n "$OTEL_OPERATOR_NS" get subscription "$OTEL_OPERATOR" \
            -o jsonpath='{.status.installPlanRef.name}' 2>/dev/null || true)
        csvs=""
        if [ -n "$plan" ]; then
            csvs=$(kubectl -n "$OTEL_OPERATOR_NS" get installplan "$plan" \
                -o jsonpath='{.spec.clusterServiceVersionNames[*]}' 2>/dev/null || true)
            if [[ " $csvs " == *" $OTEL_UPGRADE_TO_CSV "* ]]; then
                log_info "升级请求已就绪: InstallPlan $plan ($csvs)"
                return 0
            fi
        fi
        if [ "$resynced" = false ]; then
            resolution=$(kubectl -n "$OTEL_OPERATOR_NS" get subscription "$OTEL_OPERATOR" \
                -o jsonpath='{.status.conditions[?(@.type=="ResolutionFailed")].status}' 2>/dev/null || true)
            if [ "$resolution" = "True" ] || [ "$i" -ge $((retries / 2)) ]; then
                log_warn "订阅未出现升级请求（ResolutionFailed=${resolution:-<none>}），加注解触发重新解析"
                kubectl -n "$OTEL_OPERATOR_NS" annotate subscription "$OTEL_OPERATOR" \
                    "docs-runme-tests/resync=$(date +%s)" --overwrite >/dev/null || true
                resynced=true
            fi
        fi
        sleep 10
    done
    log_error "等待指向 $OTEL_UPGRADE_TO_CSV 的 InstallPlan 超时（当前 ${plan:-<none>}: ${csvs:-<none>}）"
    kubectl -n "$OTEL_OPERATOR_NS" get subscription "$OTEL_OPERATOR" -o jsonpath='{.status.conditions}' >&2 || true
    return 1
}

test_upgrading_opentelemetry() {
    log_info "=========================================="
    log_info "开始 Alauda Container Platform Application Observability 升级测试"
    log_info "=========================================="

    local rc=0 output expected
    _otel_upgrade_resolve || rc=$?
    if [ "$rc" -eq 2 ]; then
        skip_test_env "目录中没有 $OTEL_OPERATOR 的 ${OTEL_OPERATOR_FROM_VERSION:-v0.157} 旧版和更新的版本，无法测试升级"
        return 0
    fi
    [ "$rc" -eq 0 ] || return 1

    _otel_upgrade_prepare || return 1
    if [ "${OTEL_UPGRADE_PREPARE_ONLY:-false}" = "true" ]; then
        log_success "v2.1 环境已就绪（OTEL_UPGRADE_PREPARE_ONLY=true，不执行升级）"
        return 0
    fi

    log_info "步骤 1: 设置环境变量"
    eval "$(runme print upgrade-otel:set-vars)" || { log_error "设置环境变量失败"; return 1; }

    # ---- Preparing for the Upgrade ----
    log_info "步骤 2: 检查 Operator RBAC 权限"
    output=$(runme run upgrade-otel:check-operator-rbac 2>&1)
    expected=$(runme print upgrade-otel:check-operator-rbac-output)
    if ! __cmp_contains "$output" "$expected"; then
        log_error "Operator RBAC 检查输出不符"
        log_error "期待输出: $expected"
        log_error "实际输出: $output"
        return 1
    fi
    log_success "ClusterRole 缺少 roles / rolebindings，与 v2.1 一致"

    log_info "步骤 3: 补充 roles / rolebindings 权限"
    runme run upgrade-otel:patch-operator-rbac || { log_error "补充 RBAC 权限失败"; return 1; }

    log_info "步骤 4: 检查 Collector 配置（不需要修改时没有输出）"
    output=$(runme run upgrade-otel:check-collector-config 2>&1) || {
        log_error "检查 Collector 配置失败: $output"
        return 1
    }
    if [ -n "$output" ]; then
        log_error "Collector 配置中有需要修改的项: $output"
        return 1
    fi
    log_success "Collector 配置无需修改"

    # ---- Upgrading the Operator（CLI）----
    log_info "步骤 5: 确认目标版本已在订阅的 channel 中"
    output=$(runme run upgrade-otel:check-operator-versions 2>&1)
    if ! awk -v csv="$OTEL_UPGRADE_TO_CSV" '$1 == "stable" && $2 == csv { found=1 } END { exit !found }' <<<"$output"; then
        log_error "channel 中没有目标版本 $OTEL_UPGRADE_TO_CSV"
        log_error "实际输出: $output"
        return 1
    fi

    log_info "步骤 6: 批准 InstallPlan"
    _otel_wait_upgrade_installplan || return 1
    runme run upgrade-otel:approve-installplan || { log_error "批准 InstallPlan 失败"; return 1; }
    # 等新 CSV Succeeded、旧 CSV 回收（OLM 分多跳时逐跳批准）
    approve_operator_upgrade "$OTEL_OPERATOR" "$OTEL_OPERATOR_NS" "$OTEL_UPGRADE_TO_CSV" || return 1

    log_info "步骤 7: 验证 CSV 状态"
    output=$(runme run upgrade-otel:verify-operator-csv 2>&1)
    if ! awk -v csv="$OTEL_UPGRADE_TO_CSV" '$1 == csv && $NF == "Succeeded" { found=1 } END { exit !found }' <<<"$output"; then
        log_error "CSV 状态验证失败"
        log_error "实际输出: $output"
        return 1
    fi
    log_success "Operator 已升级到 $OTEL_UPGRADE_TO_CSV"

    # ---- Verification ----
    # status.version 是管理该实例的 Operator 版本，如 opentelemetry-operator2.v0.165.0-r0 → 0.165.0
    local version="${OTEL_UPGRADE_TO_CSV#"${OTEL_OPERATOR}".v}"
    version="${version%%-*}"
    log_info "步骤 8: 等待 Collector 由新 Operator 接管（status.version=${version}）"
    kubectl wait "opentelemetrycollector/${OTEL_COLLECTOR_NAME}" -n "$OTEL_COLLECTOR_NS" \
        --for=jsonpath='{.status.version}'="$version" --timeout=300s || {
        log_error "Collector 未被新 Operator 接管"
        return 1
    }
    # 版本先变，随后 Deployment 才滚动（READY 会短暂为 1/2），重试到滚动完成
    local expected_lines="+ $OTEL_COLLECTOR_NAME
+ $version
+ 1/1
+ opentelemetry-collector:" _
    for _ in $(seq 1 30); do
        output=$(runme run upgrade-otel:verify-collector-version 2>&1)
        __cmp_lines "$output" "$expected_lines" && break
        sleep 10
    done
    if ! __cmp_lines "$output" "$expected_lines"; then
        log_error "Collector 版本验证失败"
        log_error "实际输出: $output"
        return 1
    fi
    log_success "Collector 版本验证通过"

    log_info "步骤 9: 确认 Collector 启动无错误"
    output=$(runme run upgrade-otel:verify-otel-collector 2>&1)
    if ! __cmp_lines "$output" "$(runme print upgrade-otel:verify-otel-collector-output | sed 's/^/+ /')"; then
        log_error "Collector 启动校验失败"
        log_error "实际输出: $output"
        return 1
    fi
    log_success "Collector 启动无错误"

    log_success "=========================================="
    log_success "Alauda Container Platform Application Observability 升级测试完成，所有验证通过！"
    log_success "=========================================="
    return 0
}

# 清理：删除 Collector、卸载 Operator（含 CRD）、删除 RBAC 授权。成败都执行，
# 不让旧版 Operator 留在集群里影响后续 case。
# 示例应用（java-instrumentation）须先清理，否则其 Instrumentation 会让 Operator 卸载被拒绝。
cleanup_upgrading_opentelemetry() {
    log_info "=========================================="
    log_info "清理 Alauda Container Platform Application Observability 升级测试资源"
    log_info "=========================================="

    local rc=0
    if kubectl -n "$OTEL_COLLECTOR_NS" get opentelemetrycollector "$OTEL_COLLECTOR_NAME" >/dev/null 2>&1; then
        local cmd
        cmd=$(runme print uninstall-otel:delete-collector | \
            sed -e "s/<name>/${OTEL_COLLECTOR_NAME}/g" -e "s/<namespace>/${OTEL_COLLECTOR_NS}/g")
        # Operator 缺 Role 权限时 finalizer 无法完成（上游 #6044），限时等待后去掉 finalizer
        if ! eval "$cmd --timeout=3m"; then
            log_error "删除 Collector 超时，移除 finalizer 后重试"
            rc=1
            kubectl -n "$OTEL_COLLECTOR_NS" patch opentelemetrycollector "$OTEL_COLLECTOR_NAME" \
                --type=merge -p '{"metadata":{"finalizers":null}}' || true
            kubectl -n "$OTEL_COLLECTOR_NS" delete opentelemetrycollector "$OTEL_COLLECTOR_NAME" \
                --ignore-not-found --timeout=1m || true
        fi
    fi
    ensure_operator_uninstalled "$OTEL_OPERATOR" "$OTEL_OPERATOR_NS" \
        "$OTEL_CRD_REGEX" uninstall-otel "$OTEL_CR_RESOURCES" || rc=1
    runme run rbac:cleanup || rc=1
    kubectl delete ns "$OTEL_COLLECTOR_NS" --ignore-not-found --timeout=3m || rc=1

    [ "$rc" -eq 0 ] && log_success "测试资源清理完成"
    return "$rc"
}
