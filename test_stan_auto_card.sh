#!/bin/bash
# StanAutoCard 应用配置生命周期（1 安装 / 2 更新 / 3 卸载）、双端口物理隔离、多域名接口钩子与外部卷保护冒烟测试
set -euo pipefail

app_conf="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/stanAutoCard.conf"

# 1. 语法与基础结构静态校验
bash -n "$app_conf"
test "$(grep -c 'app_text=' "$app_conf")" -eq 1
app_text_line="$(grep 'app_text=' "$app_conf")"
# kejilion.sh 使用 cut -d'=' -f2 解析 app_text，确保描述文本中不含额外等号
test "$(printf '%s' "$app_text_line" | tr -cd '=' | wc -c | tr -d ' ')" -eq 1
grep -Fx 'docker_app_plus' "$app_conf" >/dev/null

# 2. 构造隔离沙盒模拟 /home/docker 与 /root/stanAutoCard 运行时环境
sandbox_dir="$(mktemp -d)"
trap 'rm -rf -- "$sandbox_dir"' EXIT

docker_root="${sandbox_dir}/home_docker"
fake_home="${sandbox_dir}/fake_root"
mkdir -p "$docker_root" "${fake_home}/stanAutoCard"
log_file="${sandbox_dir}/calls.log"
: > "$log_file"

# 构造重写 /home/docker 路径并屏蔽末尾 docker_app_plus 自动执行的受测副本
patched_conf="${sandbox_dir}/stanAutoCard.patched.conf"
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
  stan-auto-card:
    image: ${IMAGE_REF:-ghcr.io/stanxu-symple/stanautocard:latest}
    container_name: stan-auto-card
    ports:
      - "${HOST_PORT:-18083}:8080"
      - "${ADMIN_HOST_PORT:-18084}:8081"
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
        [ "$(cat "$container_state_file")" = "1" ]
        return $?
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
    local KJ_STANAUTOCARD_PULL_RETRIES=2
    local KJ_STANAUTOCARD_FORCE_PROMPT=1
    local docker_port="18883"

    # shellcheck source=/dev/null
    . "$patched_conf"

    test "$app_id" = "stanAutoCard"
    test "$docker_name" = "stan-auto-card"

    # 校验双端口选择后置钩子：先测试与主端口冲突自动拦截，再测试交互输入不同管理后台端口
    if KJ_STANAUTOCARD_ADMIN_PORT="18883" docker_app_after_choose_port >/dev/null 2>&1; then
        echo "expected conflicting KJ_STANAUTOCARD_ADMIN_PORT=18883 to fail" >&2
        return 1
    fi
    admin_port_input="$(printf '18883\n18890\n')"
    docker_app_after_choose_port <<< "$admin_port_input" >/dev/null
    test "$AUTOCARD_CHOSEN_ADMIN_PORT" = "18890"

    # 场景 A: 菜单 1 首次交互式安装，验证相对路径拦截、/root 拦截、~/stanAutoCard 展开、弱密码拦截、CN 镜像源失败自动回退官方 GHCR
    pull_fail_mirror=1
    out_file="${sandbox_dir}/step_out.txt"
    install_input="$(printf 'rel/path\n/root\n~/stanAutoCard/\n\nadmin12345678\nshort123\n\n')"
    docker_app_install <<< "$install_input" > "$out_file" 2>&1
    install_out="$(cat "$out_file")"
    test "$(cat "$container_state_file")" = "1"

    test -d "${fake_home}/stanAutoCard/sqlite"
    test -d "${fake_home}/stanAutoCard/logs"
    test -f "${docker_root}/stanAutoCard/.env"

    env_file="${docker_root}/stanAutoCard/.env"
    compose_file="${docker_root}/stanAutoCard/docker-compose.yml"
    grep -q 'STANAUTOCARD_HOST_DATA_DIR' "$compose_file"
    test "$(autocard_get_env HOST_PORT "$env_file")" = "18883"
    test "$(autocard_get_env ADMIN_HOST_PORT "$env_file")" = "18890"
    test "$(autocard_get_env STANAUTOCARD_HOST_DATA_DIR "$env_file")" = "${fake_home}/stanAutoCard"
    test "$(autocard_get_env ADMIN_USERNAME "$env_file")" = "admin"
    test "$(autocard_get_env IMAGE_REF "$env_file")" = "ghcr.io/stanxu-symple/stanautocard:latest"
    generated_pwd="$(autocard_get_env ADMIN_PASSWORD "$env_file")"
    test "${#generated_pwd}" -eq 24
    secret_key="$(autocard_get_env SECRET_ENCRYPTION_KEY "$env_file")"
    test "${#secret_key}" -ge 40
    [[ "$install_out" != *"$secret_key"* ]]
    [[ "$install_out" == *"StanAutoCard 安装完成"* ]]
    [[ "$install_out" == *"18890/admin"* ]]
    [[ "$install_out" == *"9. 关联多域名访问"* ]]
    [[ "$install_out" == *"checked_ip:18883"* ]]

    # 验证多域名接口钩子：绑定两个端点域名并持久化记录至 .env
    docker_app_on_domain_bound portal "gmn.example.com" "18883"
    docker_app_on_domain_bound admin "admin-gmn.example.com" "18890"
    test "$(autocard_get_env PORTAL_DOMAIN "$env_file")" = "gmn.example.com"
    test "$(autocard_get_env ADMIN_DOMAIN "$env_file")" = "admin-gmn.example.com"

    endpoints_out="$(docker_app_domain_endpoints)"
    test "$(printf '%s\n' "$endpoints_out" | wc -l | tr -d ' ')" -eq 2
    [[ "$endpoints_out" == *"portal|公共门户与自助代充|18883|"* ]]
    [[ "$endpoints_out" == *"admin|管理后台与异步回调|18890|"* ]]

    # 模拟持久化 SQLite 数据库文件、端口文件与包含特殊字符的密码
    printf 'sqlite_wal_data\n' > "${fake_home}/stanAutoCard/sqlite/stan_autocard.db"
    printf '%s\n' "19993" > "${docker_root}/${docker_name}_port.conf"
    autocard_set_env ADMIN_PASSWORD 'k33p$My#Strong_Pwd12' "$env_file" single

    # 场景 B: 菜单 2 更新阶段，不重复询问路径或密码，完整保留双端口、域名、数据卷与 SECRET_ENCRYPTION_KEY
    canshu="default"
    docker_port="18083"
    pull_fail_mirror=0
    docker_app_update < /dev/null > "$out_file" 2>&1
    update_out="$(cat "$out_file")"
    test "$(autocard_get_env HOST_PORT "$env_file")" = "19993"
    test "$(autocard_get_env ADMIN_HOST_PORT "$env_file")" = "18890"
    test "$(autocard_get_env PORTAL_DOMAIN "$env_file")" = "gmn.example.com"
    test "$(autocard_get_env ADMIN_DOMAIN "$env_file")" = "admin-gmn.example.com"
    test "$(autocard_get_env STANAUTOCARD_HOST_DATA_DIR "$env_file")" = "${fake_home}/stanAutoCard"
    test "$(autocard_get_env ADMIN_PASSWORD "$env_file")" = 'k33p$My#Strong_Pwd12'
    test "$(autocard_get_env SECRET_ENCRYPTION_KEY "$env_file")" = "$secret_key"
    [[ "$update_out" == *"StanAutoCard 更新完成"* ]]
    [[ "$update_out" == *"checked_ip:19993"* ]]

    # 场景 C: 卸载外部数据卷实例，验证编排目录清理但外部 SQLite 数据完好保留
    docker_app_uninstall > "$out_file" 2>&1
    uninstall_out="$(cat "$out_file")"
    [[ "$uninstall_out" == *"为保护数据安全已保留该目录"* ]]
    [[ "$uninstall_out" == *"卸载完成"* ]]
    test ! -e "${docker_root}/stanAutoCard"
    test -f "${fake_home}/stanAutoCard/sqlite/stan_autocard.db"

    # 场景 D: 非交互默认双端口（18083 + 18084）安装与卸载闭环
    local KJ_APP_NONINTERACTIVE=1
    KJ_STANAUTOCARD_FORCE_PROMPT=0
    docker_port="18083"
    rm -f "${docker_root}/${docker_name}_port.conf"
    docker_app_after_choose_port
    docker_app_install < /dev/null > "$out_file" 2>&1
    test -d "${docker_root}/stanAutoCard/data/sqlite"
    test "$(autocard_get_env HOST_PORT "$env_file")" = "18083"
    test "$(autocard_get_env ADMIN_HOST_PORT "$env_file")" = "18084"
    docker_app_uninstall >/dev/null
    test ! -e "${docker_root}/stanAutoCard"
}

run_in_app_scope test_lifecycle
echo "stan_auto_card_conf_smoke=pass"
