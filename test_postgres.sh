#!/bin/bash
# PostgreSQL 独立应用部署配置冒烟测试：验证交互安装、YAML 合法性、密码 $ 转义保护、更新保留大版本、防误删卸载及非交互闭环
set -euo pipefail

app_conf="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/postgres.conf"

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

patched_conf="${sandbox_dir}/postgres.patched.conf"
sed \
    -e "s|/home/docker|${docker_root}|g" \
    -e 's|^docker_app_plus$|# docker_app_plus_stubbed|' \
    "$app_conf" > "$patched_conf"

run_in_app_scope() {
    local callback="$1"
    shift
    "$callback" "$@"
}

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
                [ -f "${docker_root}/postgres/docker-compose.yml" ] && [ -f "${docker_root}/postgres/.env" ]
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

test_postgres_lifecycle() {
    local HOME="${sandbox_dir}/home"
    mkdir -p "$HOME"
    local KJ_POSTGRES_FORCE_PROMPT=1
    local KJ_POSTGRES_PULL_RETRIES=2
    local docker_port="5433"
    local out_file="${sandbox_dir}/out.txt"

    # shellcheck source=/dev/null
    . "$patched_conf"

    test "$app_id" = "postgres"
    test "$docker_name" = "postgres"

    # 场景 A：交互安装（PostgreSQL 17 + 0.0.0.0 + 自定义库名/账号 + 拦截过短密码 + 含 $ 强密码）
    install_input="$(printf '%s\n' \
        '1' \
        '1' \
        'xsentinel_db' \
        'pg_admin' \
        'short' \
        'Pg$Strong#2026')"
    docker_app_install <<< "$install_input" > "$out_file" 2>&1
    install_out="$(cat "$out_file")"

    local env_file="${docker_root}/postgres/.env"
    local compose_file="${docker_root}/postgres/docker-compose.yml"
    test -f "$env_file"
    test -f "$compose_file"
    test -d "${docker_root}/postgres/data"
    validate_yaml_file "$compose_file"

    test "$(pg_get_env POSTGRES_IMAGE "$env_file")" = "postgres:17-alpine"
    test "$(pg_get_env POSTGRES_BIND_IP "$env_file")" = "0.0.0.0"
    test "$(pg_get_env POSTGRES_PORT "$env_file")" = "5433"
    test "$(pg_get_env POSTGRES_DB "$env_file")" = "xsentinel_db"
    test "$(pg_get_env POSTGRES_USER "$env_file")" = "pg_admin"
    test "$(pg_get_env POSTGRES_PASSWORD "$env_file")" = 'Pg$Strong#2026'
    [[ "$install_out" == *"PostgreSQL 安装完成"* ]]

    # 验证菜单摘要展示
    access_out="$(docker_app_show_access_info)"
    [[ "$access_out" == *"0.0.0.0:5433"* ]]
    [[ "$access_out" == *"xsentinel_db"* ]]

    # 场景 B：菜单 2 更新阶段保留原有大版本镜像、端口、库名与密码
    printf '%s\n' "5433" > "${docker_root}/${docker_name}_port.conf"
    docker_app_update < /dev/null > "$out_file" 2>&1
    test "$(pg_get_env POSTGRES_IMAGE "$env_file")" = "postgres:17-alpine"
    test "$(pg_get_env POSTGRES_PORT "$env_file")" = "5433"
    test "$(pg_get_env POSTGRES_PASSWORD "$env_file")" = 'Pg$Strong#2026'

    # 场景 C：交互卸载防误删拦截（未输入 YES 应取消且目录仍在），输入 YES 后彻底清理
    if docker_app_uninstall <<< "no" > "$out_file" 2>&1; then
        echo "expected uninstall without YES confirmation to abort" >&2
        return 1
    fi
    test -d "${docker_root}/postgres/data"

    docker_app_uninstall <<< "YES" > "$out_file" 2>&1
    test ! -e "${docker_root}/postgres"

    # 场景 D：非交互默认安装（自动生成 32 位随机密码）与卸载闭环
    local KJ_APP_NONINTERACTIVE=1
    local KJ_POSTGRES_FORCE_PROMPT=0
    docker_port="5432"
    docker_app_install < /dev/null > "$out_file" 2>&1
    test -f "$env_file"
    validate_yaml_file "$compose_file"
    local auto_pwd
    auto_pwd="$(pg_get_env POSTGRES_PASSWORD "$env_file")"
    test "${#auto_pwd}" -eq 32
    test "$(pg_get_env POSTGRES_DB "$env_file")" = "xsentinel"
    test "$(pg_get_env POSTGRES_USER "$env_file")" = "xsentinel"
    docker_app_uninstall >/dev/null
    test ! -e "${docker_root}/postgres"
}

run_in_app_scope test_postgres_lifecycle
echo "postgres_conf_smoke=pass"
