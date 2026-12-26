#!/usr/bin/env bash
# ClickHouse Exporter 测试脚本
# 对应文档: docs/en/configuration/collector/exporters.mdx「ClickHouse Exporter」
#
# 说明：该节只介绍组件（写入 traces、logs、metrics，类型名 clickhouse）并链接上游文档，没有代码块，
# 因此不加 {name=} 标注。本脚本以真实数据验证该能力：
#   ClickHouse（默认在本集群安装）← Collector（clickhouse exporter，create_schema）← telemetrygen
#   三种信号各发固定条数，再用 SQL 核对自动建表和按 ServiceName 统计的条数。
#
# 前提：已安装 OTel Operator（run-otel-all.sh Case 5 先跑 install-opentelemetry）。
#
# 环境变量：
#   OTEL_CLICKHOUSE_ENDPOINT        使用已有 ClickHouse 时设置（exporter 的 endpoint，如 tcp://host:9000），
#                                   不设时安装 clickhouse-operator（未安装时）和单副本 ClickHouse
#   OTEL_CLICKHOUSE_HTTP_URL        已有 ClickHouse 的 HTTP 接口（如 http://host:8123），供 SQL 核对；
#                                   endpoint 本身是 http(s) 时可省略
#   OTEL_CLICKHOUSE_USERNAME / OTEL_CLICKHOUSE_PASSWORD  已有 ClickHouse 的账号（用户默认 default）
#   OTEL_CLICKHOUSE_STORAGE_CLASS   安装 ClickHouse 时的存储类；不设时数据放 emptyDir
#   USE_MESH_V2_TEST_SUITE_PLUGIN=true  telemetrygen / curl 镜像从插件清单取，否则用上游镜像

set -e

: "${FRAMEWORK_ROOT:?该脚本需经 docs-runme-tests/run.sh 运行}"

source "$FRAMEWORK_ROOT/framework/common.sh"
source "$FRAMEWORK_ROOT/framework/verify.sh"
# shellcheck disable=SC1091
source "$FRAMEWORK_ROOT/framework/clickhouse.sh"
# shellcheck disable=SC1091
source "$DOC_REPO_ROOT/docs/en/installing/_otel-operator-common.sh"
# shellcheck disable=SC1091
source "$DOC_REPO_ROOT/docs/en/configuration/instrumentation/_java-otel-demo-common.sh"

CK_TEST_NS="otel-clickhouse-exporter"
CK_NS_LABEL_KEY="runme-test/created-by"
CK_NS_LABEL_VAL="clickhouse-exporter"
# 命名空间注解：clickhouse-operator 由本测试安装，cleanup 时卸载
CK_OPERATOR_ANNOTATION="runme-test/clickhouse-operator-installed"
# 本测试安装的 ClickHouse（Service clickhouse-otel）与账号
CK_CHI_NAME="otel"
CK_CHI_USER="otel"
CK_SECRET="clickhouse-auth"
CK_CLIENT="clickhouse-client"
CK_COLLECTOR="clickhouse"
CK_DATABASE="otel_exporter_test"
# telemetrygen 的 service.name 与每种信号的条数
CK_SERVICE="otel-clickhouse-exporter-test"
CK_COUNT=10

_ck_external() {
    [ -n "${OTEL_CLICKHOUSE_ENDPOINT:-}" ]
}

# 输出插件清单中 <key> 的镜像，未启用插件时输出上游镜像
_ck_image() {
    if _use_test_suite_plugin; then
        java_otel_demo_plugin_image "$1"
    else
        printf '%s' "$2"
    fi
}

# 在 clickhouse-client Pod 中经 HTTP 接口执行 SQL（stdin 传入，账号取自 Secret 环境变量）
_ck_sql() {
    printf '%s' "$1" | kubectl -n "$CK_TEST_NS" exec -i "deploy/${CK_CLIENT}" -- \
        sh -c 'curl -sS --fail-with-body -u "$CK_USER:$CK_PASSWORD" --data-binary @- "$CK_HTTP_URL/"'
}

_ck_dump_diagnostics() {
    log_warn "--- ${CK_TEST_NS} 资源 ---"
    kubectl -n "$CK_TEST_NS" get pod,job,chi 2>&1 || true
    log_warn "--- Collector 日志（最后 50 行）---"
    kubectl -n "$CK_TEST_NS" logs "deploy/${CK_COLLECTOR}-collector" --tail=50 2>&1 || true
}

# 准备 ClickHouse 并写入连接 Secret（endpoint / http-url / username / password）
_ck_prepare_clickhouse() {
    local endpoint http_url user password
    if _ck_external; then
        endpoint="$OTEL_CLICKHOUSE_ENDPOINT"
        user="${OTEL_CLICKHOUSE_USERNAME:-default}"
        password="${OTEL_CLICKHOUSE_PASSWORD:-}"
        http_url="${OTEL_CLICKHOUSE_HTTP_URL:-}"
        if [ -z "$http_url" ]; then
            case "$endpoint" in
                http://* | https://*) http_url="${endpoint%%\?*}" ;;
                *)
                    log_error "OTEL_CLICKHOUSE_ENDPOINT 不是 HTTP 地址，需设置 OTEL_CLICKHOUSE_HTTP_URL 供 SQL 核对"
                    return 1
                    ;;
            esac
        fi
        log_info "使用已有 ClickHouse: ${endpoint}"
    else
        if ck_operator_installed; then
            log_info "clickhouse-operator 已安装，复用"
        else
            # 先记下再安装，安装中途失败时 cleanup 也会卸载
            kubectl annotate namespace "$CK_TEST_NS" "${CK_OPERATOR_ANNOTATION}=true" --overwrite >/dev/null
            ck_operator_install || return 1
        fi
        user="$CK_CHI_USER"
        password=$(openssl rand -hex 16)
        ck_deploy "" "$CK_TEST_NS" "$CK_CHI_NAME" "$user" "$password" "${OTEL_CLICKHOUSE_STORAGE_CLASS:-}" || return 1
        endpoint="tcp://clickhouse-${CK_CHI_NAME}.${CK_TEST_NS}.svc.cluster.local:9000"
        http_url="http://clickhouse-${CK_CHI_NAME}.${CK_TEST_NS}.svc.cluster.local:8123"
    fi
    kubectl -n "$CK_TEST_NS" create secret generic "$CK_SECRET" \
        --from-literal=endpoint="$endpoint" --from-literal=http-url="$http_url" \
        --from-literal=username="$user" --from-literal=password="$password" \
        --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

# 执行 SQL 的客户端 Pod（curl 镜像，常驻）
_ck_deploy_client() {
    local image
    image=$(_ck_image curl "curlimages/curl:8.16.0") || return 1
    kubectl apply -f - <<EOF || return 1
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${CK_CLIENT}
  namespace: ${CK_TEST_NS}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${CK_CLIENT}
  template:
    metadata:
      labels:
        app: ${CK_CLIENT}
    spec:
      containers:
        - name: curl
          image: ${image}
          command: ["sh", "-c", "while true; do sleep 3600; done"]
          env:
            - name: CK_HTTP_URL
              valueFrom: {secretKeyRef: {name: ${CK_SECRET}, key: http-url}}
            - name: CK_USER
              valueFrom: {secretKeyRef: {name: ${CK_SECRET}, key: username}}
            - name: CK_PASSWORD
              valueFrom: {secretKeyRef: {name: ${CK_SECRET}, key: password}}
EOF
    kubectl -n "$CK_TEST_NS" rollout status "deploy/${CK_CLIENT}" --timeout=180s
}

_ck_deploy_collector() {
    kubectl apply -f - <<EOF
apiVersion: opentelemetry.io/v1beta1
kind: OpenTelemetryCollector
metadata:
  name: ${CK_COLLECTOR}
  namespace: ${CK_TEST_NS}
spec:
  mode: deployment
  env:
    - name: CLICKHOUSE_ENDPOINT
      valueFrom: {secretKeyRef: {name: ${CK_SECRET}, key: endpoint}}
    - name: CLICKHOUSE_USERNAME
      valueFrom: {secretKeyRef: {name: ${CK_SECRET}, key: username}}
    - name: CLICKHOUSE_PASSWORD
      valueFrom: {secretKeyRef: {name: ${CK_SECRET}, key: password}}
  config:
    receivers:
      otlp:
        protocols:
          grpc:
            endpoint: 0.0.0.0:4317
    processors:
      batch: {}
    exporters:
      clickhouse:
        endpoint: \${env:CLICKHOUSE_ENDPOINT}
        username: \${env:CLICKHOUSE_USERNAME}
        password: \${env:CLICKHOUSE_PASSWORD}
        database: ${CK_DATABASE}
        create_schema: true
        ttl: 24h
        timeout: 10s
        retry_on_failure:
          enabled: true
          initial_interval: 5s
          max_interval: 30s
          max_elapsed_time: 300s
    service:
      pipelines:
        traces:
          receivers: [otlp]
          processors: [batch]
          exporters: [clickhouse]
        logs:
          receivers: [otlp]
          processors: [batch]
          exporters: [clickhouse]
        metrics:
          receivers: [otlp]
          processors: [batch]
          exporters: [clickhouse]
EOF
}

# 用法: _ck_telemetrygen <signal> <参数>...
_ck_telemetrygen() {
    local signal="$1" image
    shift
    image=$(_ck_image telemetrygen \
        "ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen:v0.166.0") || return 1
    kubectl -n "$CK_TEST_NS" delete job "telemetrygen-${signal}" --ignore-not-found >/dev/null
    kubectl -n "$CK_TEST_NS" create job "telemetrygen-${signal}" --image="$image" -- \
        /telemetrygen "$signal" --otlp-endpoint "${CK_COLLECTOR}-collector:4317" --otlp-insecure \
        --service "$CK_SERVICE" "$@" >/dev/null || return 1
}

test_clickhouse_exporter() {
    log_info "=========================================="
    log_info "开始 ClickHouse Exporter 测试"
    log_info "=========================================="

    if ! _ck_external && ! ck_operator_installed &&
        ! kubectl get packagemanifest "$CK_OPERATOR_PACKAGE" >/dev/null 2>&1; then
        skip_test_env "目录中没有 ${CK_OPERATOR_PACKAGE}，且未设置 OTEL_CLICKHOUSE_ENDPOINT"
        return 0
    fi
    otel_wait_operator_ready || return 1

    log_info "步骤 1: 创建测试命名空间 ${CK_TEST_NS}"
    kubectl create namespace "$CK_TEST_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    kubectl label namespace "$CK_TEST_NS" "${CK_NS_LABEL_KEY}=${CK_NS_LABEL_VAL}" --overwrite >/dev/null

    log_info "步骤 2: 准备 ClickHouse"
    _ck_prepare_clickhouse || return 1
    _ck_deploy_client || { log_error "部署 SQL 客户端失败"; return 1; }
    # 先清掉上次残留的库，保证计数准确
    _ck_sql "DROP DATABASE IF EXISTS ${CK_DATABASE}" >/dev/null || {
        log_error "无法连接 ClickHouse"
        return 1
    }
    log_success "ClickHouse 版本: $(_ck_sql 'SELECT version()')"

    log_info "步骤 3: 部署使用 clickhouse exporter 的 Collector"
    _ck_deploy_collector || { log_error "创建 Collector 失败"; return 1; }
    if ! kubectl wait "opentelemetrycollector/${CK_COLLECTOR}" -n "$CK_TEST_NS" \
        --for=jsonpath='{.status.scale.statusReplicas}'=1/1 --timeout=300s; then
        log_error "Collector 未就绪"
        _ck_dump_diagnostics
        return 1
    fi

    log_info "步骤 4: telemetrygen 发送 traces / logs / metrics 各 ${CK_COUNT} 条"
    _ck_telemetrygen traces --traces "$CK_COUNT" --child-spans 1 || return 1
    _ck_telemetrygen logs --logs "$CK_COUNT" || return 1
    _ck_telemetrygen metrics --metrics "$CK_COUNT" --metric-type Gauge || return 1
    if ! kubectl -n "$CK_TEST_NS" wait job/telemetrygen-traces job/telemetrygen-logs job/telemetrygen-metrics \
        --for=condition=complete --timeout=300s; then
        log_error "telemetrygen 未完成"
        _ck_dump_diagnostics
        return 1
    fi

    # 每条 trace 一个父 span、一个子 span
    log_info "步骤 5: 核对 ClickHouse 中的数据（自动建表，按 ServiceName 计数）"
    local expected actual _ db="$CK_DATABASE"
    expected="otel_logs	${CK_COUNT}
otel_metrics_gauge	${CK_COUNT}
otel_traces	$((CK_COUNT * 2))	${CK_COUNT}"
    for _ in $(seq 1 18); do
        # UNION ALL 的分支可并行返回，需在外层对合并结果排序。
        actual=$(_ck_sql "SELECT * FROM (
    SELECT 'otel_logs' AS signal, count() FROM ${db}.otel_logs WHERE ServiceName = '${CK_SERVICE}'
    UNION ALL
    SELECT 'otel_metrics_gauge' AS signal, count() FROM ${db}.otel_metrics_gauge WHERE ServiceName = '${CK_SERVICE}'
) ORDER BY signal FORMAT TSV" 2>&1)
        actual="${actual}
$(_ck_sql "SELECT 'otel_traces', count(), uniqExact(TraceId) FROM ${db}.otel_traces WHERE ServiceName = '${CK_SERVICE}' FORMAT TSV" 2>&1)"
        [ "$actual" = "$expected" ] && break
        sleep 10
    done
    if [ "$actual" != "$expected" ]; then
        log_error "ClickHouse 中的数据不符"
        log_error "期待输出: $expected"
        log_error "实际输出: $actual"
        log_info "库中的表: $(_ck_sql "SELECT groupArray(name) FROM system.tables WHERE database = '${db}'" 2>&1)"
        _ck_dump_diagnostics
        return 1
    fi
    log_success "traces / logs / metrics 已写入 ClickHouse"

    log_info "步骤 6: Collector 日志中没有导出错误"
    local errors
    errors=$(kubectl -n "$CK_TEST_NS" logs "deploy/${CK_COLLECTOR}-collector" 2>&1 | grep -E $'\t(error|fatal|panic)\t' || true)
    if [ -n "$errors" ]; then
        log_error "Collector 日志中有错误:"
        printf '%s\n' "$errors" | head -20 >&2
        return 1
    fi

    log_success "=========================================="
    log_success "ClickHouse Exporter 测试完成，所有验证通过！"
    log_success "=========================================="
    return 0
}

cleanup_clickhouse_exporter() {
    log_info "=========================================="
    log_info "清理 ClickHouse Exporter 测试资源"
    log_info "=========================================="

    local label rc=0 by_test
    local ns_json
    ns_json=$(kubectl get namespace "$CK_TEST_NS" -o json 2>/dev/null) || ns_json='{}'
    label=$(jq -r --arg k "$CK_NS_LABEL_KEY" '.metadata.labels[$k] // empty' <<< "$ns_json")
    if [ "$label" != "$CK_NS_LABEL_VAL" ]; then
        log_info "命名空间 ${CK_TEST_NS} 不存在或不是本测试创建的，跳过"
        return 0
    fi
    by_test=$(jq -r --arg k "$CK_OPERATOR_ANNOTATION" '.metadata.annotations[$k] // empty' <<< "$ns_json")

    # 已有 ClickHouse 只删测试库；本测试装的整个删除
    if _ck_external; then
        _ck_sql "DROP DATABASE IF EXISTS ${CK_DATABASE}" >/dev/null || rc=1
    fi
    kubectl -n "$CK_TEST_NS" delete opentelemetrycollector "$CK_COLLECTOR" --ignore-not-found --timeout=3m || rc=1
    if kubectl -n "$CK_TEST_NS" get chi "$CK_CHI_NAME" >/dev/null 2>&1; then
        ck_delete "" "$CK_TEST_NS" "$CK_CHI_NAME" || rc=1
    fi
    if [ "$by_test" = "true" ]; then
        log_info "卸载本测试安装的 clickhouse-operator"
        ck_operator_uninstall || rc=1
    fi
    kubectl delete namespace "$CK_TEST_NS" --ignore-not-found --timeout=5m || rc=1

    if [ "$rc" -ne 0 ]; then
        log_error "清理未完成，请手工检查"
        return 1
    fi
    log_success "测试资源清理完成"
    return 0
}
