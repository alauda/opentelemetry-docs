#!/usr/bin/env bash
# mesh-v2-test-suite 集群插件 Java OTel 示例的公共常量与函数（供 runme-test_*.sh source，不单独执行）
# 使用方：
#   - configuration/instrumentation/runme-test_java-instrumentation.sh
#   - upgrading/runme-test_upgrading-auto-instrumentation.sh
# 依赖：framework/common.sh 的 log_* 函数。

# shellcheck disable=SC2034
# 示例命名空间（部署 Instrumentation 与示例工作负载）
JAVA_OTEL_DEMO_NS="otelv2-java-demo"
# 示例 Instrumentation 名（插件 files/java-otel-demo/java-instrumentation.yaml）
JAVA_OTEL_DEMO_INSTRUMENTATION="acp-common-java"
# mesh-v2-test-suite 集群插件所在命名空间（demo ConfigMap 与 manifest 均在此），
# 取自 chart values.yaml 的 global.namespace；可用 MESH_V2_TEST_SUITE_NAMESPACE 覆盖。
MESH_V2_SUITE_NS="${MESH_V2_TEST_SUITE_NAMESPACE:-cpaas-system}"
# 保存 demo 部署清单与监控面板的 ConfigMap 名（mesh-v2-test-suite.name + -java-otel-demo）
JAVA_OTEL_DEMO_CM="mesh-v2-test-suite-java-otel-demo"
# 插件镜像清单 ConfigMap（data.images-by-key 每行 <key>=<完整地址>）
MESH_V2_SUITE_MANIFEST_CM="mesh-v2-test-suite-manifest"
# 插件镜像清单中新版 / 旧版 Java agent 的 key（旧版供 Operator 升级测试）
JAVA_OTEL_DEMO_AGENT_KEY="autoinstrumentation-java"
JAVA_OTEL_DEMO_PREVIOUS_AGENT_KEY="autoinstrumentation-java-previous"
# 升级测试中示例的导出端点：install-opentelemetry.mdx 部署的 Collector
JAVA_OTEL_DEMO_UPGRADE_EXPORTER_ENDPOINT="http://otel-collector.opentelemetry-collector.svc:4318"

# 是否启用 mesh-v2-test-suite 集群插件（Java demo 测试的前提）
_use_test_suite_plugin() {
    [ "${USE_MESH_V2_TEST_SUITE_PLUGIN:-false}" = "true" ]
}

# 输出插件镜像清单中 <key> 对应的完整镜像地址
# 用法: image=$(java_otel_demo_plugin_image <key>) || return 1
java_otel_demo_plugin_image() {
    local key="$1" by_key image
    by_key=$(kubectl get cm "$MESH_V2_SUITE_MANIFEST_CM" -n "$MESH_V2_SUITE_NS" \
        -o jsonpath='{.data.images-by-key}' 2>/dev/null) || by_key=""
    image=$(printf '%s\n' "$by_key" | awk -F= -v k="$key" '$1 == k { print $2; exit }')
    if [ -z "$image" ]; then
        log_error "mesh-v2-test-suite 插件清单（images-by-key）里没有 ${key}，插件版本过旧时用环境变量直接指定镜像" >&2
        return 1
    fi
    printf '%s' "$image"
}
