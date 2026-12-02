#!/bin/bash
# Telegram Store Bot 应用配置生命周期、交互式数据卷选择、免提示更新与外部卷保护冒烟测试
set -euo pipefail

app_conf="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/telegramStoreBot.conf"

# 1. 语法与基础结构静态校验
bash -n "$app_conf"
test "$(grep -c 'app_text=' "$app_conf")" -eq 1
app_text_line="$(grep 'app_text=' "$app_conf")"
# kejilion.sh 使用 cut -d'=' -f2 解析 app_text，确保描述文本中不含额外等号
test "$(printf '%s' "$app_text_line" | tr -cd '=' | wc -c | tr -d ' ')" -eq 1
grep -Fx 'docker_app_plus' "$app_conf" >/dev/null

# 2. 构造隔离沙盒模拟 /home/docker 与 /root/telegramStoreBot 运行时环境
sandbox_dir="$(mktemp -d)"
trap 'rm -rf -- "$sandbox_dir"' EXIT

docker_root="${sandbox_dir}/home_docker"
fake_home="${sandbox_dir}/fake_root"
mkdir -p "$docker_root" "${fake_home}/telegramStoreBot"
log_file="${sandbox_dir}/calls.log"
: > "$log_file"

# 构造重写 /home/docker 路径并屏蔽末尾 docker_app_plus 自动执行的受测副本
patched_conf="${sandbox_dir}/telegramStoreBot.patched.conf"
sed \
    -e "s|/home/docker|${docker_root}|g" \
    -e 's|^docker_app_plus$|# docker_app_plus_stubbed|' \
    "$app_conf" > "$patched_conf"

run_in_app_scope() {
    local callback="$1"
    shift
    "$callback" "$@"
}

# 模拟外部依赖命令
install() {
    printf 'install:%s\n' "$*" >> "$log_file"
    return 0
}

check_docker_app_ip() {
    printf 'checked_ip:%s\n' "${docker_port}"
}

git() {
    printf 'git:%s\n' "$*" >> "$log_file"
    case "$1" in
        clone)
            local dest="${@: -1}"
            mkdir -p "${dest}/.git"
            cat > "${dest}/docker-compose.yml" <<'EOF'
services:
  telegram-store-bot:
    image: ${IMAGE_REF:-ghcr.io/stanxu-symple/telegramstorebot:latest}
    container_name: telegram-store-bot
    volumes:
      - ./data:/app/data
EOF
            ;;
        -C)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

pull_fail_mirror=0
container_state_file="${sandbox_dir}/container_state"
printf '0' > "$container_state_file"
legacy_mount_source=""
docker() {
    printf 'docker:%s\n' "$*" >> "$log_file"
    if [ "$1" = "compose" ]; then
        case "$2" in
            config)
                [ -f docker-compose.yml ] && [ -f .env ]
                return $?
                ;;
            pull)
                if [ "$pull_fail_mirror" -eq 1 ] && grep -q 'ghcr.nju.edu.cn' .env; then
                    return 1
                fi
                return 0
                ;;
            up)
                printf '1' > "$container_state_file"
                return 0
                ;;
            down)
                printf '0' > "$container_state_file"
                return 0
                ;;
            build)
                return 0
                ;;
        esac
    elif [ "$1" = "inspect" ]; then
        if [ "$(cat "$container_state_file")" != "1" ]; then
            return 1
        fi
        if [ "${3:-}" = "--format" ] && [ -n "$legacy_mount_source" ]; then
            printf '%s' "$legacy_mount_source"
        fi
        return 0
    elif [ "$1" = "stop" ] || [ "$1" = "rm" ]; then
        if [ "$1" = "rm" ]; then
            printf '0' > "$container_state_file"
        fi
        return 0
    fi
    return 0
}

sleep() { :; }

test_lifecycle() {
    local HOME="$fake_home"
    local canshu="CN"
    local gh_proxy="https://gh.kejilion.pro/"
    local KJ_TGSTORE_PULL_RETRIES=2
    local KJ_TGSTORE_FORCE_PROMPT=1
    local docker_port="18881"

    # shellcheck source=/dev/null
    . "$patched_conf"

    test "$app_id" = "telegramStoreBot"
    test "$docker_name" = "telegram-store-bot"

    # 场景 A: 首次交互式安装，验证相对路径拦截、/root 拦截、~/telegramStoreBot 展开、弱密码拦截与随机密码/主密钥生成
    pull_fail_mirror=1
    out_file="${sandbox_dir}/step_out.txt"
    install_input="$(printf 'rel/path\n/root\n~/telegramStoreBot/\n\nchange_me_123\nshort123\n\n')"
    docker_app_install <<< "$install_input" > "$out_file" 2>&1
    install_out="$(cat "$out_file")"
    test "$(cat "$container_state_file")" = "1"

    test -d "${fake_home}/telegramStoreBot/sqlite"
    test -d "${fake_home}/telegramStoreBot/logs"
    test ! -e "${docker_root}/telegramStoreBot/data"
    test -f "${docker_root}/telegramStoreBot/.env"

    env_file="${docker_root}/telegramStoreBot/.env"
    compose_file="${docker_root}/telegramStoreBot/docker-compose.yml"
    grep -q 'TGSTORE_HOST_DATA_DIR' "$compose_file"
    test "$(tgstore_get_env HOST_PORT "$env_file")" = "18881"
    test "$(tgstore_get_env TGSTORE_HOST_DATA_DIR "$env_file")" = "${fake_home}/telegramStoreBot"
    test "$(tgstore_get_env ADMIN_USERNAME "$env_file")" = "admin"
    test "$(tgstore_get_env IMAGE_REF "$env_file")" = "ghcr.io/stanxu-symple/telegramstorebot:latest"
    generated_pwd="$(tgstore_get_env ADMIN_PASSWORD "$env_file")"
    test "${#generated_pwd}" -eq 24
    secret_key="$(tgstore_get_env SECRET_ENCRYPTION_KEY "$env_file")"
    test "${#secret_key}" -ge 40
    # 确保 SECRET_ENCRYPTION_KEY 明文不出现在控制台摘要输出中
    [[ "$install_out" != *"$secret_key"* ]]
    [[ "$install_out" == *"Telegram Store Bot 安装完成"* ]]
    [[ "$install_out" == *"checked_ip:18881"* ]]

    # 模拟持久化数据库文件、端口文件与包含特殊字符的密码
    printf 'sqlite_data\n' > "${fake_home}/telegramStoreBot/sqlite/store.db"
    printf '%s\n' "19991" > "${docker_root}/${docker_name}_port.conf"
    tgstore_set_env ADMIN_PASSWORD 'p@ss$w0rd\keep_long_12' "$env_file" single

    # 场景 B: 更新阶段（即使允许交互且 stdin 为空），绝不重复弹出路径或密码询问，原样保留数据卷与 SECRET_ENCRYPTION_KEY
    canshu="default"
    docker_port="18081"
    pull_fail_mirror=0
    docker_app_update < /dev/null > "$out_file" 2>&1
    update_out="$(cat "$out_file")"
    test "$(tgstore_get_env HOST_PORT "$env_file")" = "19991"
    test "$(tgstore_get_env TGSTORE_HOST_DATA_DIR "$env_file")" = "${fake_home}/telegramStoreBot"
    test "$(tgstore_get_env ADMIN_PASSWORD "$env_file")" = 'p@ss$w0rd\keep_long_12'
    test "$(tgstore_get_env SECRET_ENCRYPTION_KEY "$env_file")" = "$secret_key"
    [[ "$update_out" == *"Telegram Store Bot 更新完成"* ]]
    [[ "$update_out" == *"checked_ip:19991"* ]]

    # 场景 C: 访问信息与前置钩子多应用隔离性校验
    access_self="$(docker_app_show_access_info)"
    [[ "$access_self" == *"/admin"* ]]
    [[ "$access_self" == *"/api/telegram/webhook"* ]]
    [[ "$access_self" == *"${fake_home}/telegramStoreBot -> /app/data"* ]]
    app_id="CLIProxyAPI"
    access_other="$(docker_app_show_access_info)"
    [[ "$access_other" != *"/api/telegram/webhook"* ]]
    docker_app_prepare_install < /dev/null
    app_id="telegramStoreBot"

    # 场景 D: 卸载外部数据卷实例，验证编排目录清理但 /root/telegramStoreBot 外部数据完好保留
    docker_app_uninstall > "$out_file" 2>&1
    uninstall_out="$(cat "$out_file")"
    [[ "$uninstall_out" == *"为保护数据安全已保留该目录"* ]]
    [[ "$uninstall_out" == *"卸载完成"* ]]
    test ! -e "${docker_root}/telegramStoreBot"
    test "$(cat "$container_state_file")" = "0"
    test -f "${fake_home}/telegramStoreBot/sqlite/store.db"

    # 场景 E: 非交互模式默认数据卷安装与完整卸载
    local KJ_APP_NONINTERACTIVE=1
    KJ_TGSTORE_FORCE_PROMPT=0
    docker_port="18081"
    rm -f "${docker_root}/${docker_name}_port.conf"
    docker_app_install < /dev/null > "$out_file" 2>&1
    test -d "${docker_root}/telegramStoreBot/data/sqlite"
    test "$(tgstore_get_env TGSTORE_HOST_DATA_DIR "$env_file")" = "${docker_root}/telegramStoreBot/data"
    docker_app_uninstall >/dev/null
    test ! -e "${docker_root}/telegramStoreBot"
}

run_in_app_scope test_lifecycle
echo "telegram_store_bot_conf_smoke=pass"
