#!/bin/bash
# MuseAnyConnect 应用配置生命周期、交互式数据卷选择、免提示更新与外部卷保护冒烟测试
set -euo pipefail

app_conf="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/museAnyConnect.conf"

# 1. 语法与基础结构静态校验
bash -n "$app_conf"
test "$(grep -c 'app_text=' "$app_conf")" -eq 1
app_text_line="$(grep 'app_text=' "$app_conf")"
# kejilion.sh 使用 cut -d'=' -f2 解析 app_text，确保描述文本中不含额外等号
test "$(printf '%s' "$app_text_line" | tr -cd '=' | wc -c | tr -d ' ')" -eq 1
grep -Fx 'docker_app_plus' "$app_conf" >/dev/null

# 2. 构造隔离沙盒模拟 /home/docker 与用户主目录运行时环境
sandbox_dir="$(mktemp -d)"
trap 'rm -rf -- "$sandbox_dir"' EXIT

docker_root="${sandbox_dir}/home_docker"
fake_home="${sandbox_dir}/fake_root"
mkdir -p "$docker_root" "${fake_home}/mseAnyConnect/data/init" "${fake_home}/mseAnyConnect/data/sqlite"
printf 'username=admin\npassword=existing_secret_do_not_touch\n' > "${fake_home}/mseAnyConnect/data/init/credentials.properties"
printf 'master_key_bytes_do_not_touch\n' > "${fake_home}/mseAnyConnect/data/init/master.key"
printf 'sqlite_db_bytes\n' > "${fake_home}/mseAnyConnect/data/sqlite/muse-connect.db"

log_file="${sandbox_dir}/calls.log"
: > "$log_file"

# 构造重写 /home/docker 路径并屏蔽末尾 docker_app_plus 自动执行的受测副本
patched_conf="${sandbox_dir}/museAnyConnect.patched.conf"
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
            # 故意使用旧版不带 IMAGE_REF/HOST_PORT 的 docker-compose.yml 验证自动兼容逻辑
            cat > "${dest}/docker-compose.yml" <<'EOF'
services:
  muse-any-connect:
    image: ghcr.io/stanxu-symple/museanyconnect:latest
    container_name: muse-any-connect
    ports:
      - "${SERVER_PORT:-8080}:${SERVER_PORT:-8080}"
    volumes:
      - "${MUSE_HOST_DATA_DIR:-./data}:/data"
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
    local KJ_MUSE_PULL_RETRIES=2
    local KJ_MUSE_FORCE_PROMPT=1
    local docker_port="18080"

    # shellcheck source=/dev/null
    . "$patched_conf"

    test "$app_id" = "museAnyConnect"
    test "$docker_name" = "muse-any-connect"

    # 场景 A: 模拟旧容器无损接管（docker_app_prepare_install）
    printf '1' > "$container_state_file"
    legacy_mount_source="${fake_home}/mseAnyConnect/data"
    docker_app_prepare_install <<< "y"
    test "$(cat "$container_state_file")" = "0"
    test "$MUSE_DETECTED_LEGACY_DATA_DIR" = "${fake_home}/mseAnyConnect/data"

    # 场景 B: 首次交互式安装，依次验证相对路径拦截、高危根目录拦截、以及 ~/ 路径输入展开与既有数据保留
    pull_fail_mirror=1
    install_input="$(printf 'relative/path\n/root\n~/mseAnyConnect/data/\n')"
    out_file="${sandbox_dir}/step_out.txt"
    docker_app_install <<< "$install_input" > "$out_file" 2>&1
    install_out="$(cat "$out_file")"
    test "$(cat "$container_state_file")" = "1"
    # 验证消费后临时旧容器挂载变量已在当前会话清空
    test -z "$MUSE_DETECTED_LEGACY_DATA_DIR"

    env_file="${docker_root}/museAnyConnect/.env"
    compose_file="${docker_root}/museAnyConnect/docker-compose.yml"
    test -f "$env_file"
    grep -q 'IMAGE_REF' "$compose_file"
    grep -q 'HOST_PORT' "$compose_file"

    test "$(muse_get_env HOST_PORT "$env_file")" = "18080"
    test "$(muse_get_env SERVER_PORT "$env_file")" = "8080"
    test "$(muse_get_env MUSE_HOST_DATA_DIR "$env_file")" = "${fake_home}/mseAnyConnect/data"
    test "$(muse_get_env IMAGE_REF "$env_file")" = "ghcr.io/stanxu-symple/museanyconnect:latest"
    # 验证未误建默认目录，且既有凭据、主密钥、SQLite 完全未被篡改
    test ! -e "${docker_root}/museAnyConnect/data"
    grep -q 'existing_secret_do_not_touch' "${fake_home}/mseAnyConnect/data/init/credentials.properties"
    grep -q 'master_key_bytes_do_not_touch' "${fake_home}/mseAnyConnect/data/init/master.key"
    grep -q 'sqlite_db_bytes' "${fake_home}/mseAnyConnect/data/sqlite/muse-connect.db"
    # 验证安装输出中绝不泄漏明文密码内容
    [[ "$install_out" != *"existing_secret_do_not_touch"* ]]
    [[ "$install_out" == *"已识别既有持久化数据卷"* ]]
    [[ "$install_out" == *"MuseAnyConnect 安装完成"* ]]
    [[ "$install_out" == *"checked_ip:18080"* ]]

    # 模拟 kejilion.sh 持久化端口文件与运维手动追加的额外配置项
    printf '%s\n' "19080" > "${docker_root}/${docker_name}_port.conf"
    muse_set_env MUSE_TRUSTED_PROXIES "127.0.0.1/32,172.17.0.0/16" "$env_file" single

    # 场景 C: 更新阶段（即使在允许交互的终端下且 stdin 为空），也绝不弹出路径询问，自动复用已有数据卷与自定义配置
    canshu="default"
    docker_port="18080"
    pull_fail_mirror=0
    docker_app_update < /dev/null > "$out_file" 2>&1
    update_out="$(cat "$out_file")"
    test "$(muse_get_env HOST_PORT "$env_file")" = "19080"
    test "$(muse_get_env MUSE_HOST_DATA_DIR "$env_file")" = "${fake_home}/mseAnyConnect/data"
    test "$(muse_get_env MUSE_TRUSTED_PROXIES "$env_file")" = "127.0.0.1/32,172.17.0.0/16"
    [[ "$update_out" == *"MuseAnyConnect 更新完成"* ]]
    [[ "$update_out" == *"checked_ip:19080"* ]]

    # 场景 D: 访问信息钩子与安装前置钩子的多应用隔离性校验
    access_self="$(docker_app_show_access_info)"
    [[ "$access_self" == *"/playground"* ]]
    [[ "$access_self" == *"${fake_home}/mseAnyConnect/data -> /data"* ]]
    app_id="CLIProxyAPI"
    access_other="$(docker_app_show_access_info)"
    [[ "$access_other" != *"/playground"* ]]
    docker_app_prepare_install < /dev/null
    app_id="museAnyConnect"

    # 场景 E: 卸载挂载了外部数据卷的实例，验证容器与编排目录清理，但外部数据卷完好保留
    docker_app_uninstall > "$out_file" 2>&1
    uninstall_out="$(cat "$out_file")"
    [[ "$uninstall_out" == *"为保护数据安全已保留该目录"* ]]
    [[ "$uninstall_out" == *"MuseAnyConnect 卸载完成"* ]]
    test ! -e "${docker_root}/museAnyConnect"
    test "$(cat "$container_state_file")" = "0"
    test -f "${fake_home}/mseAnyConnect/data/init/credentials.properties"
    test -f "${fake_home}/mseAnyConnect/data/init/master.key"
    test -f "${fake_home}/mseAnyConnect/data/sqlite/muse-connect.db"

    # 场景 F: 非交互模式默认数据卷安装与完整卸载
    local KJ_APP_NONINTERACTIVE=1
    KJ_MUSE_FORCE_PROMPT=0
    docker_port="18080"
    rm -f "${docker_root}/${docker_name}_port.conf"
    docker_app_install < /dev/null > "$out_file" 2>&1
    default_install_out="$(cat "$out_file")"
    test -d "${docker_root}/museAnyConnect/data"
    test "$(muse_get_env MUSE_HOST_DATA_DIR "$env_file")" = "${docker_root}/museAnyConnect/data"
    [[ "$default_install_out" == *"MuseAnyConnect 安装完成"* ]]
    docker_app_uninstall >/dev/null
    test ! -e "${docker_root}/museAnyConnect"
}

run_in_app_scope test_lifecycle
echo "muse_any_connect_conf_smoke=pass"
