#!/usr/bin/env bash
# 自动注入 agent 升级文档测试脚本
# 对应文档: docs/en/upgrading/upgrading-auto-instrumentation.mdx
#
# 前提（run-otel-all.sh Case 4 编排）：
#   1. upgrading-opentelemetry（OTEL_UPGRADE_PREPARE_ONLY=true）准备 v2.1 环境与 Collector
#   2. java-instrumentation（JAVA_OTEL_DEMO_FOR_UPGRADE=true）--no-cleanup 以旧版 Java agent 部署插件示例，
#      导出到 opentelemetry-collector/otel
#   3. upgrading-opentelemetry 升级 Operator
# 本脚本把示例的 Java agent 升级到新版。示例由 java-instrumentation --cleanup-only 清理，本脚本无 cleanup。
#
# 环境变量：
#   USE_MESH_V2_TEST_SUITE_PLUGIN=true  必需，否则跳过
#   OTEL_JAVA_AGENT_TO_IMAGE            新版 agent 完整镜像地址；不设时取插件清单的 autoinstrumentation-java

set -e

: "${FRAMEWORK_ROOT:?该脚本需经 docs-runme-tests/run.sh 运行}"

source "$FRAMEWORK_ROOT/framework/common.sh"
source "$FRAMEWORK_ROOT/framework/verify.sh"
# shellcheck disable=SC1091
source "$DOC_REPO_ROOT/docs/en/configuration/instrumentation/_java-otel-demo-common.sh"

# 文档示例中的新版镜像占位地址
DOC_JAVA_AGENT_IMAGE="<registry>/opentelemetry-operator/autoinstrumentation-java:2.34.0-1"

# 示例 Pod 的 init container 镜像中仍含旧版 agent 的 Pod 数
_old_agent_pods() {
    kubectl -n "$JAVA_OTEL_DEMO_NS" get pods -o json | jq --arg img "$1" \
        '[.items[] | select(any(.spec.initContainers[]?; .image == $img))] | length'
}

test_upgrading_auto_instrumentation() {
    log_info "=========================================="
    log_info "开始自动注入 agent 升级测试"
    log_info "=========================================="

    if ! _use_test_suite_plugin; then
        skip_test_env "未设置 USE_MESH_V2_TEST_SUITE_PLUGIN=true，跳过 Java agent 升级测试"
        return 0
    fi
    if ! kubectl -n "$JAVA_OTEL_DEMO_NS" get instrumentation "$JAVA_OTEL_DEMO_INSTRUMENTATION" >/dev/null 2>&1; then
        skip_test_env "未找到 ${JAVA_OTEL_DEMO_NS}/${JAVA_OTEL_DEMO_INSTRUMENTATION}（需先运行 java-instrumentation --no-cleanup）"
        return 0
    fi

    local new_image old_image output expected cmd
    new_image="${OTEL_JAVA_AGENT_TO_IMAGE:-}"
    if [ -z "$new_image" ]; then
        new_image=$(java_otel_demo_plugin_image "$JAVA_OTEL_DEMO_AGENT_KEY") || return 1
    fi
    old_image=$(kubectl -n "$JAVA_OTEL_DEMO_NS" get instrumentation "$JAVA_OTEL_DEMO_INSTRUMENTATION" \
        -o jsonpath='{.spec.java.image}')
    if [ "$old_image" = "$new_image" ]; then
        log_error "Instrumentation 已是新版镜像 ${new_image}，无法测试升级（java-instrumentation 需以旧版 agent 部署）"
        return 1
    fi
    log_info "Java agent 升级: $old_image → $new_image"

    # ---- Updating the Instrumentation Resource ----
    # Operator 升级不改用户自备的镜像，这里仍应是旧版
    log_info "步骤 1: 列出 Instrumentation 及其 Java agent 镜像"
    output=$(runme run upgrade-instr:list-instrumentations 2>&1)
    if ! __cmp_lines "$output" "+ JAVA_IMAGE
+ $JAVA_OTEL_DEMO_NS
+ $JAVA_OTEL_DEMO_INSTRUMENTATION
+ $old_image"; then
        log_error "Instrumentation 列表验证失败"
        log_error "实际输出: $output"
        return 1
    fi

    log_info "步骤 2: 设置环境变量（新版镜像替换文档占位地址）"
    cmd=$(runme print upgrade-instr:set-vars)
    cmd="${cmd//"$DOC_JAVA_AGENT_IMAGE"/$new_image}"
    eval "$cmd" || { log_error "设置环境变量失败"; return 1; }

    log_info "步骤 3: 更新 Instrumentation 镜像"
    runme run upgrade-instr:patch-image || { log_error "更新镜像失败"; return 1; }

    # ---- Restarting the Instrumented Workloads ----
    log_info "步骤 4: 列出注入 Java agent 的工作负载"
    # runme run 经 PTY 输出，行尾带 \r，逐行比较前去掉
    output=$(runme run upgrade-instr:list-workloads 2>&1 | tr -d '\r')
    expected=$(runme print upgrade-instr:list-workloads-output)
    if [ "$(sort <<< "$output")" != "$(sort <<< "$expected")" ]; then
        log_error "工作负载列表不符"
        log_error "期待输出: $expected"
        log_error "实际输出: $output"
        return 1
    fi

    log_info "步骤 5: 重启工作负载"
    runme run upgrade-instr:restart-workloads || { log_error "重启工作负载失败"; return 1; }
    # rollout status 返回时旧 Pod 可能仍在终止，等它们退出再验证
    local _
    for _ in $(seq 1 30); do
        [ "$(_old_agent_pods "$old_image")" = "0" ] && break
        sleep 5
    done

    # ---- Verification ----
    log_info "步骤 6: 验证 init container 使用新版镜像"
    output=$(runme run upgrade-instr:verify-agent-image 2>&1)
    if ! __cmp_lines "$output" "+ otel-demo-consumer-for-test-
+ otel-demo-provider-for-test-
+ $new_image
- $old_image"; then
        log_error "agent 镜像验证失败"
        log_error "实际输出: $output"
        return 1
    fi
    log_success "init container 已使用新版镜像"

    log_info "步骤 7: 验证 agent 已加载"
    output=$(runme run upgrade-instr:verify-javaagent 2>&1)
    if ! __cmp_lines "$output" "$(runme print upgrade-instr:verify-javaagent-output | sed 's/^ */+ /')"; then
        log_error "javaagent 验证失败"
        log_error "实际输出: $output"
        return 1
    fi
    log_success "javaagent 已加载"

    # curl-client 约每 18s 发一轮请求，agent 批量导出，重试等 span 到达
    log_info "步骤 8: 验证 trace 到达 Collector"
    for _ in $(seq 1 18); do
        output=$(runme run upgrade-instr:verify-traces 2>&1) || true
        __cmp_lines "$output" '+ "otelcol.signal": "traces"
+ "spans":' && break
        sleep 10
    done
    if ! __cmp_lines "$output" '+ "otelcol.signal": "traces"
+ "spans":'; then
        log_error "Collector 日志中没有 trace"
        log_error "实际输出: $output"
        return 1
    fi
    log_success "trace 已到达 Collector"

    log_success "=========================================="
    log_success "自动注入 agent 升级测试完成，所有验证通过！"
    log_success "=========================================="
    return 0
}
