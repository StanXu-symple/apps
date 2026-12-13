#!/bin/bash
# Nacos 3 应用部署配置冒烟测试：验证 Nacos 3 轻量版/标准版安装、自定义控制台与 gRPC(API+1000) 端口、鉴权 Token 规范、多域名钩子、旧版平滑更新及卸载闭环
set -euo pipefail

app_conf="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/nacos.conf"

# 1. 静态语法与 kejilion.sh 应用市场规范校验
bash -n "$app_conf"
test "$(grep -c 'app_text=' "$app_conf")" -eq 1
app_text_line="$(grep 'app_text=' "$app_conf")"
test "$(printf '%s' "$app_text_line" | tr -cd '=' | wc -c | tr -d ' ')" -eq 1
grep -Fx 'docker_app_plus' "$app_conf" >/dev/null

# 2. 构造隔离沙盒环境
sandbox_dir="$(mktemp -d)"
cleanup_and_report() {
    local rc=$?
    if [ "$rc" -ne 0 ] && [ -f "${sandbox_dir}/out.txt" ]; then
        echo "--- LAST CAPTURED OUTPUT ---" >&2
        cat "${sandbox_dir}/out.txt" >&2
    fi
    rm -rf -- "$sandbox_dir"
    exit "$rc"
}
trap cleanup_and_report EXIT

docker_root="${sandbox_dir}/home_docker"
mkdir -p "$docker_root"
log_file="${sandbox_dir}/calls.log"
: > "$log_file"

patched_conf="${sandbox_dir}/nacos.patched.conf"
sed \
    -e "s|/home/docker|${docker_root}|g" \
    -e 's|^docker_app_plus$|# docker_app_plus_stubbed|' \
    "$app_conf" > "$patched_conf"

run_in_app_scope() {
    local callback="$1"
    shift
    "$callback" "$@"
}

ip_address() {
    ipv4_address="10.0.0.88"
    ipv6_address=""
}

check_docker_app_ip() {
    printf 'checked_ip:%s\n' "${docker_port}"
}

kpanel_app_port_in_use() {
    [ "${1:-}" = "8880" ] && [ "${mock_8880_busy:-0}" = "1" ]
}

mock_8880_busy=0
docker() {
    printf 'docker:%s\n' "$*" >> "$log_file"
    if [ "$1" = "compose" ]; then
        local action="" arg=""
        for arg in "$@"; do
            case "$arg" in
                config|pull|up|down) action="$arg"; break ;;
            esac
        done
        case "$action" in
            config)
                [ -f "${docker_root}/nacos/docker-compose.yml" ] && [ -f "${docker_root}/nacos/.env" ]
                return $?
                ;;
            pull|up|down)
                return 0
                ;;
        esac
    elif [ "$1" = "inspect" ]; then
        return 1
    fi
    return 0
}

sleep() { :; }

validate_yaml_file() {
    local yaml_path="$1"
    if command -v ruby >/dev/null 2>&1; then
        ruby -ryaml -e 'YAML.safe_load(File.read(ARGV[0]), aliases: true)' "$yaml_path"
    fi
}

test_nacos3_lifecycle() {
    local HOME="${sandbox_dir}/home"
    mkdir -p "$HOME"
    local KJ_NACOS_FORCE_PROMPT=1
    local KJ_NACOS_PULL_RETRIES=2
    local docker_port="18848"
    local out_file="${sandbox_dir}/out.txt"

    # shellcheck source=/dev/null
    . "$patched_conf"

    test "$app_id" = "nacos"
    test "$docker_name" = "nacos"

    # ==================== 场景 A：Nacos 3 轻量版（自定义 API 端口 18848 -> gRPC 自动 19848，控制台端口 8881） ====================
    mock_8880_busy=1
    docker_app_prepare_install <<< "1" > "$out_file" 2>&1
    test "$NACOS_CHOSEN_VARIANT" = "v3-lite"

    # 8880 模拟被占，拒绝 18848 冲突，随后输入 8881
    console_input="$(printf '18848\n8881\n')"
    docker_app_after_choose_port <<< "$console_input" > "$out_file" 2>&1
    test "$NACOS_CHOSEN_GRPC_PORT" = "19848"
    test "$NACOS_CHOSEN_CONSOLE_PORT" = "8881"
    mock_8880_busy=0

    # 执行安装：选 1（0.0.0.0 跨机访问）
    docker_app_install <<< "1" > "$out_file" 2>&1
    install_out="$(cat "$out_file")"

    local env_file="${docker_root}/nacos/.env"
    local compose_file="${docker_root}/nacos/docker-compose.yml"
    test -f "$env_file"
    test -f "$compose_file"
    test -d "${docker_root}/nacos/data"
    test -d "${docker_root}/nacos/logs"
    validate_yaml_file "$compose_file"

    test "$(nacos_get_env NACOS_IMAGE "$env_file")" = "nacos/nacos-server:v3.0.3"
    test "$(nacos_get_env NACOS_VARIANT "$env_file")" = "v3-lite"
    test "$(nacos_get_env NACOS_PORT "$env_file")" = "18848"
    test "$(nacos_get_env NACOS_GRPC_PORT "$env_file")" = "19848"
    test "$(nacos_get_env NACOS_CONSOLE_PORT "$env_file")" = "8881"
    test "$(nacos_get_env NACOS_AUTH_ENABLE "$env_file")" = "true"
    test "$(nacos_get_env JVM_XMS "$env_file")" = "256m"
    test "$(nacos_get_env JVM_XMX "$env_file")" = "512m"

    # 验证 Base64 NACOS_AUTH_TOKEN 解码长度 >= 32 字节（Nacos 3 强制要求）
    local auth_token decoded_len
    auth_token="$(nacos_get_env NACOS_AUTH_TOKEN "$env_file")"
    decoded_len="$(printf '%s' "$auth_token" | base64 -d 2>/dev/null | wc -c | tr -d ' ' || printf '%s' "$auth_token" | base64 -D | wc -c | tr -d ' ')"
    test "$decoded_len" -ge 32

    grep -q 'NACOS_CONSOLE_PORT' "$compose_file"
    grep -q 'NACOS_GRPC_PORT' "$compose_file"
    grep -q '/nacos/v3/admin/core/state/readiness' "$compose_file"
    [[ "$install_out" == *"Nacos 3 控制台:  http://10.0.0.88:8881/"* ]]
    [[ "$install_out" == *"10.0.0.88:18848"* ]]

    # 验证多域名接口钩子（控制台 + API 双端点）
    docker_app_on_domain_bound console "nacos-console.example.com" "8881"
    docker_app_on_domain_bound api "nacos-api.example.com" "18848"
    endpoints_out="$(docker_app_domain_endpoints)"
    test "$(printf '%s\n' "$endpoints_out" | wc -l | tr -d ' ')" -eq 2
    [[ "$endpoints_out" == *"console|Nacos 3 Web 控制台|8881|"* ]]
    [[ "$endpoints_out" == *"api|Nacos 3 HTTP API|18848|"* ]]

    # ==================== 场景 B：菜单 2 更新保留原有鉴权密钥与自定义端口 ====================
    printf '%s\n' "18848" > "${docker_root}/${docker_name}_port.conf"
    NACOS_CHOSEN_VARIANT=""
    NACOS_CHOSEN_CONSOLE_PORT=""
    NACOS_CHOSEN_GRPC_PORT=""
    docker_app_update < /dev/null > "$out_file" 2>&1
    test "$(nacos_get_env NACOS_AUTH_TOKEN "$env_file")" = "$auth_token"
    test "$(nacos_get_env NACOS_CONSOLE_PORT "$env_file")" = "8881"
    test "$(nacos_get_env NACOS_GRPC_PORT "$env_file")" = "19848"
    test "$(nacos_get_env NACOS_IMAGE "$env_file")" = "nacos/nacos-server:v3.0.3"

    # 卸载清理
    docker_app_uninstall > "$out_file" 2>&1
    test ! -e "${docker_root}/nacos"

    # ==================== 场景 C：兼容旧版 stable 配置平滑升级至 Nacos 3（保留原 8080 控制台端口） ====================
    mkdir -p "${docker_root}/nacos"
    printf 'stable\n' > "${docker_root}/nacos/.variant"
    cat > "$env_file" <<'EOF'
NACOS_IMAGE=nacos/nacos-server:latest
NACOS_PORT=8848
NACOS_AUTH_ENABLE=true
NACOS_AUTH_TOKEN=VGhpc0lzQXV0b1hKYXZhTmFjb3NDdXN0b21TZWNyZXRLZXkyMDI2MTIzNDU2
NACOS_AUTH_IDENTITY_KEY=nacos
NACOS_AUTH_IDENTITY_VALUE=legacy-secret-123456
JVM_XMS=1g
JVM_XMX=1g
JVM_XMN=512m
EOF
    touch "$compose_file"
    docker_port="8848"
    docker_app_update < /dev/null > "$out_file" 2>&1
    validate_yaml_file "$compose_file"
    test "$(nacos_get_env NACOS_CONSOLE_PORT "$env_file")" = "8080"
    test "$(nacos_get_env NACOS_GRPC_PORT "$env_file")" = "9848"
    test "$(nacos_get_env NACOS_AUTH_TOKEN "$env_file")" = "VGhpc0lzQXV0b1hKYXZhTmFjb3NDdXN0b21TZWNyZXRLZXkyMDI2MTIzNDU2"

    docker_app_uninstall >/dev/null
    test ! -e "${docker_root}/nacos"

    # ==================== 场景 D：非交互默认安装（默认即 Nacos 3 轻量版 v3.0.3） ====================
    local KJ_APP_NONINTERACTIVE=1
    local KJ_NACOS_FORCE_PROMPT=0
    docker_port="8848"
    docker_app_install < /dev/null > "$out_file" 2>&1
    validate_yaml_file "$compose_file"
    test "$(nacos_get_env NACOS_IMAGE "$env_file")" = "nacos/nacos-server:v3.0.3"
    test "$(nacos_get_env NACOS_CONSOLE_PORT "$env_file")" = "8880"
    test "$(nacos_get_env NACOS_GRPC_PORT "$env_file")" = "9848"
    docker_app_uninstall >/dev/null
    test ! -e "${docker_root}/nacos"
}

run_in_app_scope test_nacos3_lifecycle
echo "nacos3_conf_smoke=pass"
