#!/bin/bash
# Auto-X-Java 应用部署插件冒烟测试：验证主应用 / xhs-worker / 全部三种选择、外部 Nacos 与 PG 录入、CN 镜像回退、更新与卸载闭环
set -euo pipefail

app_conf="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/auto-x-java.conf"

# 1. 静态语法与 kejilion.sh 应用市场规范校验
bash -n "$app_conf"
test "$(grep -c 'app_text=' "$app_conf")" -eq 1
app_text_line="$(grep 'app_text=' "$app_conf")"
test "$(printf '%s' "$app_text_line" | tr -cd '=' | wc -c | tr -d ' ')" -eq 1
grep -Fx 'docker_app_plus' "$app_conf" >/dev/null

# 2. 构造隔离沙盒环境（重写 /home/docker 并屏蔽末尾 docker_app_plus 交互循环）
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

patched_conf="${sandbox_dir}/auto-x-java.patched.conf"
sed \
    -e "s|/home/docker|${docker_root}|g" \
    -e 's|^docker_app_plus$|# docker_app_plus_stubbed|' \
    "$app_conf" > "$patched_conf"

run_in_app_scope() {
    local callback="$1"
    shift
    "$callback" "$@"
}

check_docker_app_ip() {
    printf 'checked_ip:%s\n' "${docker_port}"
}

kpanel_app_port_in_use() {
    [ "${1:-}" = "8200" ] && [ "${mock_8200_busy:-0}" = "1" ]
}

pull_fail_mirror=0
mock_8200_busy=0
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
                [ -f "${docker_root}/auto-x-java/docker-compose.yml" ] && [ -f "${docker_root}/auto-x-java/.env" ]
                return $?
                ;;
            pull)
                if [ "$pull_fail_mirror" -eq 1 ] && grep -q 'ghcr.nju.edu.cn' "${docker_root}/auto-x-java/.env"; then
                    return 1
                fi
                return 0
                ;;
            up|down)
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

test_all_scenarios() {
    local HOME="${sandbox_dir}/home"
    mkdir -p "$HOME"
    local canshu="CN"
    local gh_proxy="https://gh.kejilion.pro/"
    local KJ_AUTO_X_JAVA_PULL_RETRIES=2
    local KJ_AUTO_X_JAVA_FORCE_PROMPT=1
    local KJ_AUTO_X_JAVA_SKIP_CONNECTIVITY_CHECK=1
    local docker_port="8088"
    local out_file="${sandbox_dir}/out.txt"

    # shellcheck source=/dev/null
    . "$patched_conf"

    test "$app_id" = "auto-x-java"
    test "$docker_name" = "autox-java"

    # ==================== 场景 A：仅部署主应用（frontend + backend） ====================
    mock_8200_busy=1
    pull_fail_mirror=1
    # 钩子 1：选择 1（主应用）
    docker_app_prepare_install <<< "1" > "$out_file" 2>&1
    test "$AUTO_X_JAVA_CHOSEN_APPS" = "main"
    # 钩子 2：主应用需要前端 Web 端口
    docker_app_install_requires_port
    # 钩子 3：因 8200 模拟被占，应默认推荐 8201，输入 8210
    docker_app_after_choose_port <<< "8210" > "$out_file" 2>&1
    test "$AUTO_X_JAVA_CHOSEN_BACKEND_PORT" = "8210"
    mock_8200_busy=0

    # 执行安装：填写外部 Nacos（含 http:// 与末尾 /）+ 外部 PG（含 $ 密码）+ 注册 IP + 管理员/密钥 + 跳过建表
    install_main_input="$(printf '%s\n' \
        'http://10.10.0.10:8848/' \
        'prod-ns' \
        'X_SENTINEL' \
        'nacos_admin' \
        'Nacos$Pass#2026' \
        '10.10.0.20' \
        '5433' \
        'xsentinel_prod' \
        'pg_user' \
        'Pg$Secret#2026' \
        '10.10.0.30' \
        '' \
        '' \
        '' \
        'n')"
    docker_app_install <<< "$install_main_input" > "$out_file" 2>&1
    install_out="$(cat "$out_file")"

    local env_file="${docker_root}/auto-x-java/.env"
    local compose_file="${docker_root}/auto-x-java/docker-compose.yml"
    test -f "$env_file"
    test -f "$compose_file"
    test -d "${docker_root}/auto-x-java/data/storage"
    validate_yaml_file "$compose_file"

    # 校验绝对不包含 postgres 与 nacos 服务，也不包含未选的 xhs-worker
    ! grep -q '^  postgres:' "$compose_file"
    ! grep -q '^  nacos:' "$compose_file"
    ! grep -q '^  xhs-worker:' "$compose_file"
    ! grep -q '^  xhs-worker-browser:' "$compose_file"
    grep -q '^  backend:' "$compose_file"
    grep -q '^  frontend:' "$compose_file"
    grep -q 'SPRING_CLOUD_NACOS_DISCOVERY_PORT' "$compose_file"

    # 校验 Nacos 与 PostgreSQL 参数及 CN 镜像源回退官方 ghcr.io
    test "$(autox_java_get_env NACOS_SERVER_ADDR "$env_file")" = "10.10.0.10:8848"
    test "$(autox_java_get_env NACOS_NAMESPACE "$env_file")" = "prod-ns"
    test "$(autox_java_get_env NACOS_USERNAME "$env_file")" = "nacos_admin"
    test "$(autox_java_get_env NACOS_PASSWORD "$env_file")" = 'Nacos$Pass#2026'
    test "$(autox_java_get_env POSTGRES_HOST "$env_file")" = "10.10.0.20"
    test "$(autox_java_get_env POSTGRES_PORT "$env_file")" = "5433"
    test "$(autox_java_get_env POSTGRES_DB "$env_file")" = "xsentinel_prod"
    test "$(autox_java_get_env POSTGRES_USER "$env_file")" = "pg_user"
    test "$(autox_java_get_env POSTGRES_PASSWORD "$env_file")" = 'Pg$Secret#2026'
    test "$(autox_java_get_env NACOS_ADVERTISE_IP "$env_file")" = "10.10.0.30"
    test "$(autox_java_get_env APP_PORT "$env_file")" = "8088"
    test "$(autox_java_get_env BACKEND_HOST_PORT "$env_file")" = "8210"
    test "$(autox_java_get_env BACKEND_IMAGE "$env_file")" = "ghcr.io/stanxu-symple/auto-x-java-backend"
    test "$(autox_java_get_env FRONTEND_IMAGE "$env_file")" = "ghcr.io/stanxu-symple/auto-x-java-frontend"
    [[ "$install_out" == *"Auto-X-Java 安装完成"* ]]
    [[ "$install_out" == *"checked_ip:8088"* ]]

    local saved_enc_key saved_internal_tok
    saved_enc_key="$(autox_java_get_env X_TOKEN_ENCRYPTION_KEY "$env_file")"
    saved_internal_tok="$(autox_java_get_env INTERNAL_SERVICE_TOKEN "$env_file")"
    test "${#saved_enc_key}" -ge 32
    test "${#saved_internal_tok}" -ge 32

    # 场景 A-2：菜单 2 更新主应用，验证免重填密码且完整保留所有外部依赖与密钥
    pull_fail_mirror=0
    printf '%s\n' "8088" > "${docker_root}/${docker_name}_port.conf"
    AUTO_X_JAVA_CHOSEN_APPS=""
    docker_app_update < /dev/null > "$out_file" 2>&1
    test "$(autox_java_get_env NACOS_PASSWORD "$env_file")" = 'Nacos$Pass#2026'
    test "$(autox_java_get_env POSTGRES_PASSWORD "$env_file")" = 'Pg$Secret#2026'
    test "$(autox_java_get_env X_TOKEN_ENCRYPTION_KEY "$env_file")" = "$saved_enc_key"
    test "$(autox_java_get_env INTERNAL_SERVICE_TOKEN "$env_file")" = "$saved_internal_tok"
    test "$(autox_java_get_env BACKEND_HOST_PORT "$env_file")" = "8210"

    # 卸载主应用
    docker_app_uninstall > "$out_file" 2>&1
    test ! -e "${docker_root}/auto-x-java"

    # ==================== 场景 B：仅部署独立 xhs-worker 节点 ====================
    canshu="default"
    docker_port="8080"
    docker_app_prepare_install <<< "2" > "$out_file" 2>&1
    test "$AUTO_X_JAVA_CHOSEN_APPS" = "xhs-worker"
    # 独立 xhs-worker 不应询问前端 Web 端口
    if docker_app_install_requires_port; then
        echo "expected xhs-worker-only install to skip frontend port prompt" >&2
        return 1
    fi

    # 测试 127.0.0.1 / localhost 自动映射为 host.docker.internal，且必填共享加密密钥与内部令牌
    install_xhs_input="$(printf '%s\n' \
        '127.0.0.1:8848' \
        '' \
        '' \
        '' \
        'NacosLocalPass!' \
        'localhost' \
        '' \
        '' \
        '' \
        'PgLocalPass!' \
        '10.10.0.99' \
        "$saved_enc_key" \
        "$saved_internal_tok" \
        '8016')"
    docker_app_install <<< "$install_xhs_input" > "$out_file" 2>&1
    install_out="$(cat "$out_file")"

    validate_yaml_file "$compose_file"
    ! grep -q '^  postgres:' "$compose_file"
    ! grep -q '^  nacos:' "$compose_file"
    ! grep -q '^  backend:' "$compose_file"
    ! grep -q '^  frontend:' "$compose_file"
    grep -q '^  xhs-worker:' "$compose_file"
    grep -q '^  xhs-worker-browser:' "$compose_file"
    grep -q 'autox-java-xhs-worker-browser' "$compose_file"
    grep -q 'shm_size: "${XHS_BROWSER_SHM_SIZE:-512mb}"' "$compose_file"
    grep -q 'memory: ${XHS_BROWSER_MEMORY_LIMIT:-1g}' "$compose_file"
    grep -q 'XHS_BROWSER_CDP_URL' "$compose_file"
    grep -q 'http://xhs-worker-browser:9222' "$compose_file"
    grep -q 'condition: service_healthy' "$compose_file"
    test -d "${docker_root}/auto-x-java/data/xhs-profiles"
    test -d "${docker_root}/auto-x-java/data/xhs-artifacts"
    test -d "${docker_root}/auto-x-java/data/xhs-browser-profile"
    test "$(autox_java_get_env NACOS_SERVER_ADDR "$env_file")" = "host.docker.internal:8848"
    test "$(autox_java_get_env POSTGRES_HOST "$env_file")" = "host.docker.internal"
    test "$(autox_java_get_env XHS_NACOS_ADVERTISE_IP "$env_file")" = "10.10.0.99"
    test "$(autox_java_get_env X_TOKEN_ENCRYPTION_KEY "$env_file")" = "$saved_enc_key"
    test "$(autox_java_get_env INTERNAL_SERVICE_TOKEN "$env_file")" = "$saved_internal_tok"
    test "$(autox_java_get_env XHS_WORKER_HOST_PORT "$env_file")" = "8016"
    test "$(autox_java_get_env XHS_BROWSER_IMAGE "$env_file")" = "${autox_java_image_registry}/stanxu-symple/auto-x-java-xhs-worker-browser"
    test "$(autox_java_get_env XHS_BROWSER_CDP_URL "$env_file")" = "http://xhs-worker-browser:9222"
    test "$(autox_java_get_env XHS_BROWSER_MEMORY_LIMIT "$env_file")" = "1g"
    test "$(autox_java_get_env XHS_BROWSER_SHM_SIZE "$env_file")" = "512mb"
    test "${AUTO_X_JAVA_COMPOSE_SERVICES[*]}" = "xhs-worker-browser xhs-worker"
    test "$docker_port" = "8016"
    [[ "$install_out" != *"checked_ip:"* ]]

    docker_app_uninstall >/dev/null
    test ! -e "${docker_root}/auto-x-java"

    # ==================== 场景 C：非交互模式全部部署（主应用 + xhs-worker） ====================
    local KJ_APP_NONINTERACTIVE=1
    local KJ_AUTO_X_JAVA_FORCE_PROMPT=0
    local KJ_AUTO_X_JAVA_APPS="3"
    local KJ_AUTO_X_JAVA_NACOS_ADDR="10.20.0.1:8848"
    local KJ_AUTO_X_JAVA_NACOS_PASSWORD="NiNacosPassword!"
    local KJ_AUTO_X_JAVA_PG_HOST="10.20.0.2"
    local KJ_AUTO_X_JAVA_PG_PASSWORD="NiPgPassword!"
    local KJ_AUTO_X_JAVA_BACKEND_ADVERTISE_IP="10.20.0.3"
    local KJ_AUTO_X_JAVA_XHS_ADVERTISE_IP="10.20.0.3"
    docker_port="8090"
    AUTO_X_JAVA_CHOSEN_APPS="3"
    docker_app_install < /dev/null > "$out_file" 2>&1

    validate_yaml_file "$compose_file"
    ! grep -q '^  postgres:' "$compose_file"
    ! grep -q '^  nacos:' "$compose_file"
    grep -q '^  backend:' "$compose_file"
    grep -q '^  frontend:' "$compose_file"
    grep -q '^  xhs-worker:' "$compose_file"
    grep -q '^  xhs-worker-browser:' "$compose_file"
    test "${AUTO_X_JAVA_COMPOSE_SERVICES[*]}" = "backend frontend xhs-worker-browser xhs-worker"
    test "$(cat "${docker_root}/auto-x-java/.auto-x-java-apps")" = "main,xhs-worker"

    docker_app_uninstall >/dev/null
    test ! -e "${docker_root}/auto-x-java"
}

run_in_app_scope test_all_scenarios
echo "auto_x_java_conf_smoke=pass"
