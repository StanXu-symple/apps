#!/bin/bash
# Telegram Store Bot 应用配置生命周期与边界场景冒烟测试
set -euo pipefail

app_conf="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/telegramStoreBot.conf"

# 1. 语法与基础结构静态校验
bash -n "$app_conf"
test "$(grep -c 'app_text=' "$app_conf")" -eq 1
app_text_line="$(grep 'app_text=' "$app_conf")"
# kejilion.sh 使用 cut -d'=' -f2 解析 app_text，确保描述文本中不含额外等号
test "$(printf '%s' "$app_text_line" | tr -cd '=' | wc -c | tr -d ' ')" -eq 1
grep -Fx 'docker_app_plus' "$app_conf" >/dev/null

# 2. 构造隔离沙盒模拟 /home/docker 运行时环境
sandbox_dir="$(mktemp -d)"
trap 'rm -rf -- "$sandbox_dir"' EXIT

docker_root="${sandbox_dir}/home_docker"
mkdir -p "$docker_root"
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
container_exists=0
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
                container_exists=1
                return 0
                ;;
            down)
                container_exists=0
                return 0
                ;;
            build)
                return 0
                ;;
        esac
    elif [ "$1" = "inspect" ]; then
        [ "$container_exists" -eq 1 ]
        return $?
    elif [ "$1" = "rm" ]; then
        container_exists=0
        return 0
    fi
    return 0
}

sleep() { :; }

test_lifecycle() {
    local canshu="CN"
    local gh_proxy="https://gh.kejilion.pro/"
    local KJ_APP_NONINTERACTIVE=1
    local KJ_TGSTORE_PULL_RETRIES=2
    local docker_port="18881"

    # shellcheck source=/dev/null
    . "$patched_conf"

    test "$app_id" = "telegramStoreBot"
    test "$docker_name" = "telegram-store-bot"

    # 场景 A: CN 模式首次安装，模拟南大镜像源拉取失败并自动回退至 ghcr.io
    pull_fail_mirror=1
    install_out="$(docker_app_install)"
    test -d "${docker_root}/telegramStoreBot/data/sqlite"
    test -d "${docker_root}/telegramStoreBot/data/logs"
    test -f "${docker_root}/telegramStoreBot/.env"

    env_file="${docker_root}/telegramStoreBot/.env"
    test "$(tgstore_get_env HOST_PORT "$env_file")" = "18881"
    test "$(tgstore_get_env ADMIN_USERNAME "$env_file")" = "admin"
    test "$(tgstore_get_env IMAGE_REF "$env_file")" = "ghcr.io/stanxu-symple/telegramstorebot:latest"
    generated_pwd="$(tgstore_get_env ADMIN_PASSWORD "$env_file")"
    test "${#generated_pwd}" -eq 16
    [[ "$install_out" == *"Telegram Store Bot 安装完成"* ]]
    [[ "$install_out" == *"checked_ip:18881"* ]]

    # 模拟 kejilion.sh 持久化端口文件，并写入包含特殊字符（$ 与 \）的密码验证更新保留能力
    printf '%s\n' "19991" > "${docker_root}/${docker_name}_port.conf"
    tgstore_set_env ADMIN_PASSWORD 'p@ss$w0rd\keep' "$env_file" single

    # 场景 B: 非交互更新，应保留自定义端口 19991 与原有特殊字符密码
    canshu="default"
    docker_port="18081"
    pull_fail_mirror=0
    update_out="$(docker_app_update)"
    test "$(tgstore_get_env HOST_PORT "$env_file")" = "19991"
    test "$(tgstore_get_env ADMIN_PASSWORD "$env_file")" = 'p@ss$w0rd\keep'
    [[ "$update_out" == *"Telegram Store Bot 更新完成"* ]]
    [[ "$update_out" == *"checked_ip:19991"* ]]

    # 场景 C: 访问信息钩子隔离性校验
    access_self="$(docker_app_show_access_info)"
    [[ "$access_self" == *"/admin"* ]]
    [[ "$access_self" == *"/api/telegram/webhook"* ]]
    app_id="CLIProxyAPI"
    access_other="$(docker_app_show_access_info)"
    [[ "$access_other" != *"/api/telegram/webhook"* ]]
    app_id="telegramStoreBot"

    # 场景 D: 完整卸载，验证容器与持久化目录全部清理
    uninstall_out="$(docker_app_uninstall)"
    [[ "$uninstall_out" == *"卸载完成"* ]]
    test ! -e "${docker_root}/telegramStoreBot"
    test "$container_exists" -eq 0
}

run_in_app_scope test_lifecycle
echo "telegram_store_bot_conf_smoke=pass"
