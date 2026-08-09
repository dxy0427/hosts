#!/bin/sh
# shellcheck shell=bash
# Alpine 最小系统通常没有 Bash；先用 POSIX sh 安装/切换，再执行 Bash 主体。
if [ -z "${BASH_VERSION:-}" ]; then
	PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
	export PATH
	if ! command -v bash >/dev/null 2>&1; then
		if [ "$(id -u)" -eq 0 ] && command -v apk >/dev/null 2>&1; then
			apk add --no-cache bash >/dev/null 2>&1 || {
				echo "[错误] 无法安装 bash" >&2
				exit 1
			}
		elif [ "$(id -u)" -eq 0 ] && command -v apt-get >/dev/null 2>&1; then
			if ! apt-get update >/dev/null 2>&1 || ! apt-get install -y bash >/dev/null 2>&1; then
				echo "[错误] 无法安装 bash" >&2
				exit 1
			fi
		elif [ "$(id -u)" -eq 0 ] && command -v dnf >/dev/null 2>&1; then
			dnf -y install bash >/dev/null 2>&1 || {
				echo "[错误] 无法安装 bash" >&2
				exit 1
			}
		elif [ "$(id -u)" -eq 0 ] && command -v yum >/dev/null 2>&1; then
			yum -y install bash >/dev/null 2>&1 || {
				echo "[错误] 无法安装 bash" >&2
				exit 1
			}
		else
			echo "[错误] 此脚本需要 bash；请先安装 bash" >&2
			exit 1
		fi
	fi
	exec bash "$0" "$@"
fi
# 一键部署 Xray + Cloudflare Tunnel
# 支持现代 Debian/Ubuntu、RHEL 系、Fedora(systemd) 与 Alpine(OpenRC) 传统 VPS
set -u
umask 077

###############################################################################
# 可覆盖路径（方便测试；生产环境使用默认值）
###############################################################################

readonly SUOHA_TEST_MODE="${SUOHA_TEST_MODE:-0}"
if [ "$SUOHA_TEST_MODE" = 1 ]; then
	DATA_ROOT="${DATA_ROOT:-/tmp/suoha-test}"
	SUOHA_DIR="$DATA_ROOT/service"
	QUICK_DIR="$DATA_ROOT/quick"
	TOOL_DIR="$DATA_ROOT/tool"
	TOOL_SCRIPT="$TOOL_DIR/suoha.sh"
	CF_AUTH_DIR="$DATA_ROOT/.cloudflared"
	SYSTEMD_DIR="$DATA_ROOT/systemd"
	INITD_DIR="$DATA_ROOT/init.d"
	SUOHA_BIN="$DATA_ROOT/bin/suoha"
else
	DATA_ROOT=/root/suoha
	SUOHA_DIR=/root/suoha/service
	QUICK_DIR=/root/suoha/quick
	TOOL_DIR=/root/suoha/tool
	TOOL_SCRIPT=/root/suoha/tool/suoha.sh
	CF_AUTH_DIR=/root/suoha/.cloudflared
	SYSTEMD_DIR=/etc/systemd/system
	INITD_DIR=/etc/init.d
	SUOHA_BIN=/usr/bin/suoha
fi
readonly DATA_ROOT SUOHA_DIR QUICK_DIR TOOL_DIR TOOL_SCRIPT CF_AUTH_DIR SYSTEMD_DIR INITD_DIR SUOHA_BIN
if [ "$(id -u)" -eq 0 ]; then
	DEFAULT_LOCK_FILE=/run/suoha.lock
else
	DEFAULT_LOCK_FILE="/tmp/suoha-$(id -u).lock"
fi
if [ "$SUOHA_TEST_MODE" = 1 ]; then
	LOCK_FILE="$DATA_ROOT/suoha.lock"
else
	LOCK_FILE=$DEFAULT_LOCK_FILE
fi
readonly LOCK_FILE
readonly XRAY_SERVICE=suoha-xray
readonly CF_SERVICE=suoha-cloudflared
readonly XRAY_REPO=XTLS/Xray-core
readonly CF_REPO=cloudflare/cloudflared
readonly CF_IP_ANY="cloudflare.182682.xyz"

SCRIPT_PATH=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
OS_ID=""
OS_VERSION_ID=""
OS_VERSION_MAJOR=0
IS_ALPINE=false
PKG_UPDATED=false
LOCK_HELD=false
ASSUME_YES=false
QUICK_KEEP=true
INSTALL_WORK=""
INSTALL_TUNNEL_ID=""
INSTALL_CERT=""
INSTALL_COMMITTED=true
INSTALL_LOCAL_CREATED=false
INSTALL_NEW_DIR=""
PRESERVE_INSTALL_WORK=false
TEST_SERVICE_HARNESS=false
QUICK_NEW_DIR=""
UNINSTALL_REMOTE_DELETED=not-applicable
UNINSTALL_DNS_DELETED=not-applicable

###############################################################################
# 通用工具
###############################################################################

die() { echo "[错误] $*" >&2; exit 1; }
warn() { echo "[警告] $*" >&2; }

canonical_path() {
	local path=$1 current=$1 suffix="" component resolved
	while [ ! -e "$current" ] && [ ! -L "$current" ]; do
		component=${current##*/}
		suffix="/$component$suffix"
		current=${current%/*}
		[ -n "$current" ] || current=/
	done
	resolved=$(readlink -f -- "$current") || return 1
	printf '%s%s' "${resolved%/}" "$suffix"
}

validate_layout() {
	local path canonical parent
	if [ "$SUOHA_TEST_MODE" != 1 ]; then
		[ "$(id -u)" -eq 0 ] || die "生产模式需要 root 权限"
		[ "$DATA_ROOT" = /root/suoha ] || die "生产模式 DATA_ROOT 必须为 /root/suoha"
		[ "$QUICK_DIR" = /root/suoha/quick ] || die "生产模式 QUICK_DIR 路径异常"
		[ "$SUOHA_DIR" = /root/suoha/service ] || die "生产模式 SUOHA_DIR 路径异常"
		[ "$TOOL_DIR" = /root/suoha/tool ] || die "生产模式 TOOL_DIR 路径异常"
		[ "$TOOL_SCRIPT" = /root/suoha/tool/suoha.sh ] || die "生产模式 TOOL_SCRIPT 路径异常"
	else
		[[ $DATA_ROOT =~ ^/tmp/suoha-[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "测试模式 DATA_ROOT 必须匹配 /tmp/suoha-名称"
		[ "$QUICK_DIR" = "$DATA_ROOT/quick" ] || die "测试模式 QUICK_DIR 必须为 DATA_ROOT/quick"
		[ "$SUOHA_DIR" = "$DATA_ROOT/service" ] || die "测试模式 SUOHA_DIR 必须为 DATA_ROOT/service"
		[ "$TOOL_DIR" = "$DATA_ROOT/tool" ] || die "测试模式 TOOL_DIR 必须为 DATA_ROOT/tool"
		[ "$TOOL_SCRIPT" = "$DATA_ROOT/tool/suoha.sh" ] || die "测试模式 TOOL_SCRIPT 必须为 TOOL_DIR/suoha.sh"
		for path in "$CF_AUTH_DIR" "$SYSTEMD_DIR" "$INITD_DIR" "$SUOHA_BIN" "$LOCK_FILE"; do
			[[ $path = "$DATA_ROOT"/* ]] || die "测试模式路径必须位于 DATA_ROOT: $path"
		done
	fi
	for path in "$DATA_ROOT" "$QUICK_DIR" "$SUOHA_DIR" "$TOOL_DIR" "$CF_AUTH_DIR" "$SYSTEMD_DIR" "$INITD_DIR"; do
		[[ $path = /* ]] || die "路径必须为绝对路径: $path"
		[[ $path != *$'\n'* && $path != *$'\r'* && $path != *$'\t'* && $path != *' '* && $path != *\\* ]] || die "路径包含非法字符: $path"
		[[ ! $path =~ (^|/)\.{1,2}(/|$) ]] || die "路径包含非法片段: $path"
		if [ "$path" = / ] || [ "$path" = /root ] || [ "$path" = /tmp ]; then
			die "拒绝危险路径: $path"
		fi
		[ ! -L "$path" ] || die "拒绝使用符号链接目录: $path"
		canonical=$(canonical_path "$path") || die "无法规范化路径: $path"
		[ "$canonical" = "$path" ] || die "路径未规范化或祖先含符号链接: $path"
	done
	for path in "$TOOL_SCRIPT" "$SUOHA_BIN" "$LOCK_FILE"; do
		[[ $path = /* ]] || die "路径必须为绝对路径: $path"
		[[ $path != *$'\n'* && $path != *$'\r'* && $path != *$'\t'* && $path != *' '* && $path != *\\* ]] || die "路径包含非法字符: $path"
		[[ ! $path =~ (^|/)\.{1,2}(/|$) ]] || die "路径包含非法片段: $path"
		parent=$(dirname "$path")
		canonical=$(canonical_path "$parent") || die "无法规范化路径: $parent"
		[ "$canonical" = "$parent" ] || die "路径祖先含符号链接: $path"
	done
	[ ! -L "$LOCK_FILE" ] || die "拒绝使用符号链接锁文件: $LOCK_FILE"
	[ "$QUICK_DIR" != "$SUOHA_DIR" ] || die "临时和常驻目录不能相同"
}

path_owner_uid() { stat -c %u -- "$1" 2>/dev/null || stat -f %u -- "$1" 2>/dev/null; }

path_not_group_or_world_writable() {
	local permissions
	permissions=$(stat -c %A -- "$1" 2>/dev/null) || return 1
	[ "${permissions:5:1}" != w ] && [ "${permissions:8:1}" != w ]
}

ensure_data_root() {
	if [ -e "$DATA_ROOT" ]; then
		if [ ! -d "$DATA_ROOT" ] || [ -L "$DATA_ROOT" ]; then
			die "$DATA_ROOT 不是安全目录"
		fi
		[ "$(path_owner_uid "$DATA_ROOT")" = "$(id -u)" ] || die "$DATA_ROOT 所有者不正确"
	else
		mkdir -p -- "$DATA_ROOT" || die "无法创建 $DATA_ROOT"
	fi
	chmod 700 -- "$DATA_ROOT" || die "无法设置 $DATA_ROOT 权限"
}

ensure_private_dir() {
	local directory=$1
	if [ -e "$directory" ]; then
		if [ ! -d "$directory" ] || [ -L "$directory" ]; then
			die "$directory 不是安全目录"
		fi
		[ "$(path_owner_uid "$directory")" = "$(id -u)" ] || die "$directory 所有者不正确"
	else
		mkdir -p -- "$directory" || die "无法创建 $directory"
	fi
	chmod 700 -- "$directory" || die "无法设置 $directory 权限"
}

ensure_system_dir() {
	local directory=$1
	if [ -e "$directory" ]; then
		if [ ! -d "$directory" ] || [ -L "$directory" ]; then
			die "$directory 不是安全目录"
		fi
		[ "$(path_owner_uid "$directory")" = "$(id -u)" ] || die "$directory 所有者不正确"
		path_not_group_or_world_writable "$directory" || die "$directory 权限不安全"
	else
		mkdir -p -- "$directory" || die "无法创建 $directory"
		chmod 755 -- "$directory" || die "无法设置 $directory 权限"
	fi
}

ensure_auth_dir() {
	ensure_private_dir "$CF_AUTH_DIR"
	if [ ! -e "$CF_AUTH_DIR/.suoha-owned" ]; then
		write_owner_marker "$CF_AUTH_DIR/.suoha-owned" auth "$CF_AUTH_DIR" || die "写入认证目录所有权标记失败"
	else
		valid_owner_marker "$CF_AUTH_DIR/.suoha-owned" auth "$CF_AUTH_DIR" || die "认证目录所有权标记无效"
	fi
}

install_tool_command() {
	local current_target temporary="$TOOL_SCRIPT.tmp.$$"
	[ "$(id -u)" -eq 0 ] || return 0
	ensure_data_root
	ensure_private_dir "$TOOL_DIR"
	if [ ! -e "$TOOL_DIR/.suoha-owned" ]; then
		write_owner_marker "$TOOL_DIR/.suoha-owned" tool "$TOOL_DIR" || die "写入工具目录所有权标记失败"
	else
		valid_owner_marker "$TOOL_DIR/.suoha-owned" tool "$TOOL_DIR" || die "工具目录所有权标记无效"
	fi
	if [ -e "$TOOL_SCRIPT" ] || [ -L "$TOOL_SCRIPT" ]; then
		if [ ! -f "$TOOL_SCRIPT" ] || [ -L "$TOOL_SCRIPT" ]; then
			die "工具脚本路径不安全: $TOOL_SCRIPT"
		fi
		[ "$(path_owner_uid "$TOOL_SCRIPT")" = "$(id -u)" ] || die "工具脚本所有者不正确"
	fi
	if [ "$SCRIPT_PATH" != "$TOOL_SCRIPT" ]; then
		if [ -e "$temporary" ] || [ -L "$temporary" ]; then die "工具脚本临时文件已存在"; fi
		cp "$SCRIPT_PATH" "$temporary" || { rm -f "$temporary"; die "复制 suoha 管理脚本失败"; }
		chmod 700 "$temporary" || { rm -f "$temporary"; die "设置 suoha 管理脚本权限失败"; }
		mv -f "$temporary" "$TOOL_SCRIPT" || { rm -f "$temporary"; die "安装 suoha 管理脚本失败"; }
	else
		chmod 700 "$TOOL_SCRIPT" || die "设置 suoha 管理脚本权限失败"
	fi
	ensure_system_dir "$(dirname "$SUOHA_BIN")"
	if [ -e "$SUOHA_BIN" ] || [ -L "$SUOHA_BIN" ]; then
		if [ ! -L "$SUOHA_BIN" ]; then
			die "$SUOHA_BIN 已存在且不是本工具链接"
		fi
		current_target=$(readlink "$SUOHA_BIN" 2>/dev/null || true)
		case "$current_target" in
			"$TOOL_SCRIPT") ;;
			*) die "$SUOHA_BIN 已指向其他程序: $current_target" ;;
		esac
		rm -f "$SUOHA_BIN" || die "无法更新 $SUOHA_BIN"
	fi
	ln -s "$TOOL_SCRIPT" "$SUOHA_BIN" || die "创建 suoha 快捷命令失败"
}

write_owner_marker() {
	local marker=$1 kind=$2 path=$3 tunnel_id=${4:-} temporary="$1.tmp.$$"
	if [ -e "$marker" ] || [ -L "$marker" ]; then
		[ -f "$marker" ] && [ ! -L "$marker" ] || return 1
	fi
	[ ! -e "$temporary" ] && [ ! -L "$temporary" ] || return 1
	if ! cat >"$temporary" <<EOF
version=4
kind=$kind
path=$path
uid=$(id -u)
tunnel_id=$tunnel_id
EOF
	then
		rm -f -- "$temporary"
		return 1
	fi
	chmod 600 "$temporary" || { rm -f -- "$temporary"; return 1; }
	mv -f -- "$temporary" "$marker" || { rm -f -- "$temporary"; return 1; }
}

marker_value() { awk -F= -v key="$2" '$1==key{print substr($0,index($0,"=")+1); exit}' "$1" 2>/dev/null; }

valid_owner_marker() {
	local marker=$1 kind=$2 path=$3
	[ -d "$path" ] && [ ! -L "$path" ] || return 1
	[ "$(path_owner_uid "$path")" = "$(id -u)" ] || return 1
	path_not_group_or_world_writable "$path" || return 1
	[ -f "$marker" ] && [ ! -L "$marker" ] || return 1
	[ "$(path_owner_uid "$marker")" = "$(id -u)" ] || return 1
	path_not_group_or_world_writable "$marker" || return 1
	[ "$(marker_value "$marker" version)" = 4 ] || return 1
	[ "$(marker_value "$marker" kind)" = "$kind" ] || return 1
	[ "$(marker_value "$marker" path)" = "$path" ] || return 1
	[ "$(marker_value "$marker" uid)" = "$(id -u)" ] || return 1
}

directory_has_mounts() {
	local root=$1 mounts target
	[ -r /proc/self/mountinfo ] || return 2
	mounts=$(awk '{print $5}' /proc/self/mountinfo) || return 2
	while IFS= read -r target; do
		if [ "$target" = "$root" ] || [[ $target = "$root"/* ]]; then
			return 0
		fi
	done <<<"$mounts"
	return 1
}

assert_no_mounts() {
	local directory=$1 status
	if directory_has_mounts "$directory"; then
		die "目录内存在挂载点，拒绝递归删除: $directory"
	else
		status=$?
	fi
	[ "$status" -eq 1 ] || die "无法检查目录挂载状态: $directory"
}

require_service_operations() {
	if [ "$SUOHA_TEST_MODE" = 1 ] && ! $TEST_SERVICE_HARNESS; then
		die "测试模式禁止操作真实服务和 Cloudflare 常驻资源"
	fi
}

run_cloudflared_clean() {
	local binary=$1 name home_dir
	shift
	home_dir=$(dirname "$CF_AUTH_DIR")
	local -a cf_command=(env -i "HOME=$home_dir" "PATH=${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}")
	for name in HTTPS_PROXY HTTP_PROXY ALL_PROXY NO_PROXY https_proxy http_proxy all_proxy no_proxy SSL_CERT_FILE SSL_CERT_DIR; do
		[[ -v $name ]] && cf_command+=("$name=${!name}")
	done
	cf_command+=("$binary" "$@")
	"${cf_command[@]}" 9>&-
}

exec_cloudflared_clean() {
	local binary=$1 name home_dir
	shift
	home_dir=$(dirname "$CF_AUTH_DIR")
	local -a cf_command=(env -i "HOME=$home_dir" "PATH=${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}")
	for name in HTTPS_PROXY HTTP_PROXY ALL_PROXY NO_PROXY https_proxy http_proxy all_proxy no_proxy SSL_CERT_FILE SSL_CERT_DIR; do
		[[ -v $name ]] && cf_command+=("$name=${!name}")
	done
	cf_command+=("$binary" "$@")
	exec "${cf_command[@]}"
}

safe_remove_owned_dir() {
	local directory=$1 kind=$2 marker="$1/.suoha-owned"
	[ "$directory" = "$QUICK_DIR" ] || [ "$directory" = "$SUOHA_DIR" ] || die "拒绝删除非专用目录: $directory"
	[ -d "$directory" ] || return 0
	[ ! -L "$directory" ] || die "拒绝删除符号链接目录: $directory"
	[ "$(path_owner_uid "$directory")" = "$(id -u)" ] || die "目录所有者不正确: $directory"
	valid_owner_marker "$marker" "$kind" "$directory" || die "目录所有权标记无效，拒绝删除: $directory"
	assert_no_mounts "$directory"
	rm -rf -- "$directory" || die "删除失败: $directory"
}

safe_remove_quick_staging_dir() {
	local directory=$1
	[[ $directory = "$QUICK_DIR.new."[0-9]* ]] || die "拒绝删除异常 Quick staging 目录: $directory"
	valid_owner_marker "$directory/.suoha-staging-owned" quick-staging "$directory" || die "Quick staging 所有权标记无效"
	assert_no_mounts "$directory"
	rm -rf -- "$directory" || die "删除 Quick staging 目录失败"
}

confirm_action() {
	local prompt=$1 token=$2 answer
	$ASSUME_YES && return 0
	[ -t 0 ] || { warn "非交互模式必须显式添加 --yes"; return 1; }
	echo "$prompt"
	read -r -p "请输入 $token 确认（其他输入取消）: " answer || return 1
	[ "$answer" = "$token" ]
}

clear_screen() {
	if [ -t 1 ] && [ -n "${TERM:-}" ]; then
		clear
	fi
}

require_root() {
	[ "${EUID:-$(id -u)}" -eq 0 ] || die "此模式需要 root 权限"
}

os_detect() {
	local version_raw version_minor
	OS_ID=$(awk -F= '$1=="ID"{gsub(/\"/,"",$2); print tolower($2); exit}' /etc/os-release 2>/dev/null)
	OS_VERSION_ID=$(awk -F= '$1=="VERSION_ID"{gsub(/\"/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null)
	version_raw=${OS_VERSION_ID%%.*}
	[[ $version_raw =~ ^[0-9]+$ ]] && OS_VERSION_MAJOR=$version_raw || OS_VERSION_MAJOR=0
	version_minor=${OS_VERSION_ID#*.}
	version_minor=${version_minor%%.*}
	[[ $version_minor =~ ^[0-9]+$ ]] || version_minor=0
	case "$OS_ID" in
		alpine)
			IS_ALPINE=true
			if [ "$OS_VERSION_MAJOR" -lt 3 ] || { [ "$OS_VERSION_MAJOR" -eq 3 ] && [ "$version_minor" -lt 19 ]; }; then
				die "仅支持 Alpine 3.19 及以上版本"
			fi ;;
		debian)
			IS_ALPINE=false
			[ "$OS_VERSION_MAJOR" -ge 11 ] || die "仅支持 Debian 11 及以上版本" ;;
		ubuntu)
			IS_ALPINE=false
			[ "$OS_VERSION_MAJOR" -ge 20 ] || die "仅支持 Ubuntu 20.04 及以上版本" ;;
		centos)
			IS_ALPINE=false
			[ "$OS_VERSION_MAJOR" -ge 9 ] || die "仅支持 CentOS Stream 9 及以上版本" ;;
		rhel|rocky|almalinux)
			IS_ALPINE=false
			[ "$OS_VERSION_MAJOR" -ge 8 ] || die "仅支持 RHEL/Rocky/AlmaLinux 8 及以上版本" ;;
		fedora)
			IS_ALPINE=false
			[ "$OS_VERSION_MAJOR" -ge 40 ] || die "仅支持 Fedora 40 及以上版本" ;;
		*)
			die "当前系统未适配，仅支持 Debian/Ubuntu、RHEL/Rocky/Alma、CentOS Stream、Fedora 和 Alpine" ;;
	esac
	export OS_ID OS_VERSION_ID OS_VERSION_MAJOR IS_ALPINE
}

pkg_update() {
	$PKG_UPDATED && return 0
	case "$OS_ID" in
		debian|ubuntu) apt update ;;
		alpine) apk update ;;
		*) if type -P dnf >/dev/null 2>&1; then dnf -y makecache; else yum -y makecache; fi ;;
	esac
	PKG_UPDATED=true
}

pkg_install() {
	local package=$1
	case "$OS_ID" in
		debian|ubuntu) apt -y install "$package" ;;
		alpine) apk add "$package" ;;
		*) if type -P dnf >/dev/null 2>&1; then dnf -y install "$package"; else yum -y install "$package"; fi ;;
	esac
}

ensure_dep() {
	local executable=$1 package=$2
	type -P "$executable" >/dev/null 2>&1 && return 0
	[ "$SUOHA_TEST_MODE" != 1 ] || die "测试模式缺少依赖 $executable，请先安装后重试"
	require_root
	pkg_update || die "软件源更新失败"
	pkg_install "$package" || die "无法安装 $package"
	type -P "$executable" >/dev/null 2>&1 || die "$executable 安装后仍不可用"
}

ensure_download_deps() {
	ensure_dep curl curl
	ensure_dep unzip unzip
	ensure_dep base64 coreutils
	ensure_dep sha256sum coreutils
	ensure_dep jq jq
}

ensure_service_manager() {
	require_service_operations
	if $IS_ALPINE; then
		ensure_dep rc-service openrc
		ensure_dep rc-update openrc
		ensure_dep rc-status openrc
		[ -r /run/openrc/softlevel ] || die "OpenRC 未作为 init 运行；不支持普通 Docker/chroot 环境"
		rc-status >/dev/null 2>&1 || die "OpenRC 当前不可用"
	else
		ensure_dep systemctl systemd
		systemctl is-system-running >/dev/null 2>&1 || [ "$(systemctl is-system-running 2>/dev/null)" = "degraded" ] || die "systemd 当前不可用"
	fi
}

acquire_lock() {
	if $IS_ALPINE; then
		ensure_dep flock flock
	elif [[ $OS_ID = rhel || $OS_ID = rocky || $OS_ID = almalinux || $OS_ID = centos || $OS_ID = fedora ]] \
		&& [ "$OS_VERSION_MAJOR" -ge 9 ]; then
		ensure_dep flock util-linux-core
	else
		ensure_dep flock util-linux
	fi
	mkdir -p "$(dirname "$LOCK_FILE")"
	if [ -e "$LOCK_FILE" ]; then
		if [ ! -f "$LOCK_FILE" ] || [ -L "$LOCK_FILE" ]; then
			die "运行锁不是安全的普通文件"
		fi
		[ "$(path_owner_uid "$LOCK_FILE")" = "$(id -u)" ] || die "运行锁所有者不正确"
	fi
	exec 9>"$LOCK_FILE" || die "无法打开运行锁"
	chmod 600 "$LOCK_FILE" || die "无法设置运行锁权限"
	flock -n 9 || die "已有 suoha 任务正在运行"
	printf '%s\n' "$$" 1>&9
	LOCK_HELD=true
}

release_lock() {
	if $LOCK_HELD; then
		flock -u 9 2>/dev/null || true
		exec 9>&-
		LOCK_HELD=false
	fi
}

valid_domain() {
	[[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]] && [ "${#1}" -le 253 ]
}

valid_uuid() { [[ $1 =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; }

extract_uuid() {
	grep -Eo '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}' | head -1
}

url_encode() {
	local input=$1 output="" char hex i
	local LC_ALL=C
	for ((i=0; i<${#input}; i++)); do
		char=${input:i:1}
		case "$char" in
			[a-zA-Z0-9.~_-]) output+="$char" ;;
			*) printf -v hex '%%%02X' "'$char"; output+="$hex" ;;
		esac
	done
	printf '%s' "$output"
}

json_escape() {
	local value=$1
	value=${value//\\/\\\\}
	value=${value//\"/\\\"}
	value=${value//$'\n'/ }
	value=${value//$'\r'/ }
	printf '%s' "$value"
}

country_label() {
	case "${1^^}" in
		US) echo "🇺🇸美国" ;;
		HK) echo "🇭🇰香港" ;;
		TW) echo "🇹🇼台湾" ;;
		JP) echo "🇯🇵日本" ;;
		SG) echo "🇸🇬新加坡" ;;
		KR) echo "🇰🇷韩国" ;;
		GB) echo "🇬🇧英国" ;;
		DE) echo "🇩🇪德国" ;;
		FR) echo "🇫🇷法国" ;;
		NL) echo "🇳🇱荷兰" ;;
		CA) echo "🇨🇦加拿大" ;;
		AU) echo "🇦🇺澳大利亚" ;;
		RU) echo "🇷🇺俄罗斯" ;;
		IN) echo "🇮🇳印度" ;;
		CN) echo "🇨🇳中国" ;;
		*) echo "Suoha" ;;
	esac
}

get_isp() {
	local ip_version=$1 raw country
	raw=$(curl "-$ip_version" -fsS --max-time 10 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
	country=$(awk -F= '$1=="loc"{print $2; exit}' <<<"$raw")
	if [ -z "$country" ]; then
		raw=$(curl "-$ip_version" -fsS --max-time 10 https://speed.cloudflare.com/meta 2>/dev/null || true)
		country=$(printf '%s' "$raw" | awk -F'"' '
			{ for (i=1; i<=NF; i++) {
				if ($i=="country") { print $(i+2); exit }
			} }
		')
	fi
	if [ -z "$country" ]; then
		raw=$(curl "-$ip_version" -fsS --max-time 10 https://api.country.is/ 2>/dev/null || true)
		country=$(printf '%s' "$raw" | awk -F'"' '
			{ for (i=1; i<=NF; i++) {
				if ($i=="country") { print $(i+2); exit }
			} }
		')
	fi
	country_label "$country"
}

###############################################################################
# 下载、配置与链接生成
###############################################################################

detect_arch() {
	case "$(uname -m)" in
		x86_64|x64|amd64) echo "Xray-linux-64.zip cloudflared-linux-amd64" ;;
		i386|i686) echo "Xray-linux-32.zip cloudflared-linux-386" ;;
		armv8|arm64|aarch64) echo "Xray-linux-arm64-v8a.zip cloudflared-linux-arm64" ;;
		armv7l) echo "Xray-linux-arm32-v7a.zip cloudflared-linux-arm" ;;
		*) die "当前架构 $(uname -m) 没有适配" ;;
	esac
}

github_asset_metadata() {
	local repository=$1 asset=$2 json metadata url digest tag
	json=$(curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 2 \
		--connect-timeout 15 --max-time 60 -H 'Accept: application/vnd.github+json' \
		-H 'User-Agent: suoha-installer' "https://api.github.com/repos/$repository/releases/latest") || return 1
	metadata=$(printf '%s' "$json" | jq -er --arg asset "$asset" \
		'.tag_name as $tag | .assets[] | select(.name == $asset) | [$tag, .browser_download_url, (.digest // "")] | @tsv' | head -1) || return 1
	IFS=$'\t' read -r tag url digest <<<"$metadata"
	digest=${digest#sha256:}
	[ -n "$tag" ] && [ -n "$url" ] && [[ $digest =~ ^[0-9a-fA-F]{64}$ ]] || return 1
	printf '%s\t%s\t%s\n' "$tag" "$url" "${digest,,}"
}

prepare_binaries() {
	local destination=$1 assets xray_asset cf_asset xray_meta cf_meta
	local xray_tag xray_url xray_sha cf_tag cf_url cf_sha actual
	assets=$(detect_arch)
	xray_asset=${assets%% *}
	cf_asset=${assets##* }
	mkdir -p "$destination"
	chmod 700 "$destination"
	xray_meta=$(github_asset_metadata "$XRAY_REPO" "$xray_asset") || die "无法获取 Xray 最新版本元数据或官方 SHA-256"
	cf_meta=$(github_asset_metadata "$CF_REPO" "$cf_asset") || die "无法获取 cloudflared 最新版本元数据或官方 SHA-256"
	IFS=$'\t' read -r xray_tag xray_url xray_sha <<<"$xray_meta"
	IFS=$'\t' read -r cf_tag cf_url cf_sha <<<"$cf_meta"
	echo "下载 Xray $xray_tag ($xray_asset) ..."
	curl --proto '=https' --tlsv1.2 -fL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 \
		"$xray_url" -o "$destination/xray.zip" || die "下载 Xray 失败"
	actual=$(sha256sum "$destination/xray.zip" | awk '{print $1}')
	[ "$actual" = "$xray_sha" ] || die "Xray SHA-256 校验失败"
	unzip -tq "$destination/xray.zip" >/dev/null 2>&1 || die "Xray 压缩包校验失败"
	mkdir -p "$destination/xray"
	unzip -qo "$destination/xray.zip" xray -d "$destination/xray" || die "解压 Xray 失败"
	rm -f "$destination/xray.zip"
	echo "下载 cloudflared $cf_tag ($cf_asset) ..."
	curl --proto '=https' --tlsv1.2 -fL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 \
		"$cf_url" -o "$destination/cloudflared-linux" || die "下载 cloudflared 失败"
	actual=$(sha256sum "$destination/cloudflared-linux" | awk '{print $1}')
	[ "$actual" = "$cf_sha" ] || die "cloudflared SHA-256 校验失败"
	chmod 700 "$destination/cloudflared-linux" "$destination/xray/xray"
	"$destination/cloudflared-linux" --version >/dev/null 2>&1 || die "cloudflared 二进制校验失败"
	"$destination/xray/xray" -version >/dev/null 2>&1 || die "Xray 二进制校验失败"
	if ! cat >"$destination/versions" <<EOF
xray=$xray_tag
cloudflared=$cf_tag
xray_sha256=$xray_sha
cloudflared_sha256=$cf_sha
EOF
	then
		die "写入组件版本记录失败"
	fi
}

port_in_use() {
	local port=$1 hex
	hex=$(printf '%04X' "$port")
	awk -v h="$hex" 'FNR>1{split($2,a,":"); if(toupper(a[2])==h) f=1} END{exit f?0:1}' \
		/proc/net/tcp /proc/net/tcp6 2>/dev/null
}

pick_port() {
	local port
	for _ in $(seq 1 100); do
		port=$((RANDOM % 50000 + 10000))
		port_in_use "$port" || { printf '%s' "$port"; return 0; }
	done
	return 1
}

wait_for_port() {
	local port=$1 pid=$2
	for _ in $(seq 1 10); do
		kill -0 "$pid" 2>/dev/null || return 1
		port_in_use "$port" && return 0
		sleep 1
	done
	return 1
}

gen_xray_config() {
	local output=$1 port=$2 uuid=$3 path=$4 protocol=$5 ip_version=$6 outbound_settings='{}'
	[ "$ip_version" = 6 ] && outbound_settings='{"domainStrategy": "UseIPv6"}'
	case "$protocol" in
	2)
		cat >"$output" <<EOF
{
  "inbounds": [{
    "port": $port,
    "listen": "localhost",
    "protocol": "vmess",
    "settings": {"clients": [{"id": "$uuid", "alterId": 0}]},
    "streamSettings": {"network": "ws", "wsSettings": {"path": "$path"}}
  }],
  "outbounds": [{"protocol": "freedom", "settings": $outbound_settings}]
}
EOF
		;;
	3)
		cat >"$output" <<EOF
{
  "inbounds": [{
    "port": $port,
    "listen": "localhost",
    "protocol": "vless",
    "settings": {"decryption": "none", "clients": [{"id": "$uuid"}]},
    "streamSettings": {"network": "xhttp", "xhttpSettings": {"path": "$path", "mode": "packet-up"}}
  }],
  "outbounds": [{"protocol": "freedom", "settings": $outbound_settings}]
}
EOF
		;;
	*)
		cat >"$output" <<EOF
{
  "inbounds": [{
    "port": $port,
    "listen": "localhost",
    "protocol": "vless",
    "settings": {"decryption": "none", "clients": [{"id": "$uuid"}]},
    "streamSettings": {"network": "ws", "wsSettings": {"path": "$path"}}
  }],
  "outbounds": [{"protocol": "freedom", "settings": $outbound_settings}]
}
EOF
		;;
	esac
}

b64() { base64 | tr -d '\n'; }

gen_links() {
	local output=$1 host=$2 uuid=$3 path=$4 protocol=$5 isp=$6
	local label label_tls label_json label_tls_json path_encoded fragment fragment_tls json
	case "$protocol" in
		1) label="$isp-VLESS-WS" ;;
		2) label="$isp-VMESS-WS" ;;
		3) label="$isp-VLESS-XHTTP" ;;
	esac
	label_tls="$label-TLS"
	label_json=$(json_escape "$label")
	label_tls_json=$(json_escape "$label_tls")
	path_encoded=$(url_encode "$path")
	fragment=$(url_encode "$label")
	fragment_tls=$(url_encode "$label_tls")
	{
		if [ "$protocol" = 2 ]; then
			echo "vmess 链接已生成, $CF_IP_ANY 可替换为 CF 优选 IP"
			json="{\"add\":\"$CF_IP_ANY\",\"aid\":\"0\",\"host\":\"$host\",\"id\":\"$uuid\",\"net\":\"ws\",\"path\":\"$path\",\"port\":\"443\",\"ps\":\"$label_tls_json\",\"sni\":\"$host\",\"tls\":\"tls\",\"type\":\"none\",\"v\":\"2\"}"
			echo "vmess://$(printf '%s' "$json" | b64)"
			echo
			echo "端口 443 可改为 2053 2083 2087 2096 8443"
			echo
			json="{\"add\":\"$CF_IP_ANY\",\"aid\":\"0\",\"host\":\"$host\",\"id\":\"$uuid\",\"net\":\"ws\",\"path\":\"$path\",\"port\":\"80\",\"ps\":\"$label_json\",\"tls\":\"\",\"type\":\"none\",\"v\":\"2\"}"
			echo "vmess://$(printf '%s' "$json" | b64)"
		elif [ "$protocol" = 3 ]; then
			echo "vless + xhttp 链接已生成, $CF_IP_ANY 可替换为 CF 优选 IP"
			echo "vless://$uuid@$CF_IP_ANY:443?encryption=none&security=tls&sni=$host&fp=chrome&alpn=h2&type=xhttp&mode=packet-up&host=$host&path=$path_encoded#$fragment_tls"
			echo
			echo "端口 443 可改为 2053 2083 2087 2096 8443"
			echo
			echo "vless://$uuid@$CF_IP_ANY:80?encryption=none&security=none&type=xhttp&mode=packet-up&host=$host&path=$path_encoded#$fragment"
			echo
			echo "XHTTP 使用 packet-up 模式；客户端需要支持 XHTTP mode 参数"
		else
			echo "vless 链接已生成, $CF_IP_ANY 可替换为 CF 优选 IP"
			echo "vless://$uuid@$CF_IP_ANY:443?encryption=none&security=tls&sni=$host&type=ws&host=$host&path=$path_encoded#$fragment_tls"
			echo
			echo "端口 443 可改为 2053 2083 2087 2096 8443"
			echo
			echo "vless://$uuid@$CF_IP_ANY:80?encryption=none&security=none&type=ws&host=$host&path=$path_encoded#$fragment"
		fi
		echo
		echo "端口 80 可改为 8080 8880 2052 2082 2086 2095"
	} >"$output"
}

###############################################################################
# Quick Tunnel 进程管理
###############################################################################

process_start_time() { awk '{print $22}' "/proc/$1/stat" 2>/dev/null; }

write_pidfile() {
	local file=$1 pid=$2
	printf '%s %s\n' "$pid" "$(process_start_time "$pid")" >"$file" || return 1
	chmod 600 "$file" || return 1
}

stop_pidfile() {
	local file=$1 expected=$2 pid recorded_start current_start cmdline
	[ -f "$file" ] || return 0
	read -r pid recorded_start <"$file" || true
	if [[ $pid =~ ^[0-9]+$ ]] && [ -r "/proc/$pid/cmdline" ]; then
		current_start=$(process_start_time "$pid")
		if [ -z "$recorded_start" ] || [ "$current_start" != "$recorded_start" ]; then
			rm -f "$file"
			return 0
		fi
		cmdline=$(tr '\0' ' ' <"/proc/$pid/cmdline")
		if [[ $cmdline == *"$expected"* ]]; then
			kill "$pid" 2>/dev/null || true
			for _ in 1 2 3 4 5; do
				kill -0 "$pid" 2>/dev/null || break
				sleep 1
			done
			if [ -r "/proc/$pid/cmdline" ] && [ "$(process_start_time "$pid")" = "$recorded_start" ]; then
				cmdline=$(tr '\0' ' ' <"/proc/$pid/cmdline")
				if [[ $cmdline == *"$expected"* ]]; then
					kill -9 "$pid" 2>/dev/null || true
				fi
			fi
		fi
	fi
	rm -f "$file"
}

stop_quick_processes() {
	if [ -d "$QUICK_DIR" ] && ! valid_owner_marker "$QUICK_DIR/.suoha-owned" quick "$QUICK_DIR"; then
		warn "临时目录所有权标记无效，拒绝操作其中的 PID 文件"
		return 1
	fi
	stop_pidfile "$QUICK_DIR/xray.pid" "$QUICK_DIR/xray/xray run"
	stop_pidfile "$QUICK_DIR/cloudflared.pid" "$QUICK_DIR/cloudflared-linux tunnel --url"
	kill_quick_orphans
}

# 清理残留的临时隧道进程（目录被删、pid 文件丢失时仍可清理）。
kill_quick_orphans() {
	local pid exe raw_exe start
	for pid in /proc/[0-9]*; do
		pid=${pid#/proc/}
		# 绝不杀当前脚本进程（命令行里也可能出现 QUICK_DIR 字符串）。
		[ "$pid" = "$$" ] && continue
		[ "$pid" = "$PPID" ] && continue
		[ -r "/proc/$pid/stat" ] || continue
		exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
		# 兼容：正常路径匹配，以及目录已删时 /proc/pid/exe 显示 (deleted)
		raw_exe=$(readlink "/proc/$pid/exe" 2>/dev/null || true)
		# 仅清理当前固定目录下的两个实际二进制。
		if [[ $exe == "$QUICK_DIR/xray/xray" ]] \
			|| [[ $exe == "$QUICK_DIR/cloudflared-linux" ]] \
			|| [[ $raw_exe == "$QUICK_DIR/xray/xray (deleted)" ]] \
			|| [[ $raw_exe == "$QUICK_DIR/cloudflared-linux (deleted)" ]]; then
			start=$(process_start_time "$pid")
			kill "$pid" 2>/dev/null || true
			for _ in 1 2 3; do
				kill -0 "$pid" 2>/dev/null || break
				sleep 1
			done
			if kill -0 "$pid" 2>/dev/null && [ "$(process_start_time "$pid")" = "$start" ]; then
				exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
				raw_exe=$(readlink "/proc/$pid/exe" 2>/dev/null || true)
				if [[ $exe == "$QUICK_DIR/xray/xray" ]] \
					|| [[ $exe == "$QUICK_DIR/cloudflared-linux" ]] \
					|| [[ $raw_exe == "$QUICK_DIR/xray/xray (deleted)" ]] \
					|| [[ $raw_exe == "$QUICK_DIR/cloudflared-linux (deleted)" ]]; then
					kill -9 "$pid" 2>/dev/null || true
				fi
			fi
		fi
	done
}

quicktunnel() {
	local protocol=$1 ips=$2 isp=$3
	local uuid path port xray_pid cf_pid attempt second argo output new_dir
	if [ -d "$QUICK_DIR" ]; then
		valid_owner_marker "$QUICK_DIR/.suoha-owned" quick "$QUICK_DIR" || die "临时目录所有权标记无效，拒绝替换"
		confirm_action "即将停止并替换现有临时隧道 $QUICK_DIR" REPLACE \
			|| { echo "已取消替换"; return 1; }
	fi
	ensure_data_root
	new_dir="$QUICK_DIR.new.$$"
	if [ -e "$new_dir" ] || [ -L "$new_dir" ]; then die "Quick staging 目录已存在，请人工检查: $new_dir"; fi
	mkdir -p "$new_dir" || die "无法创建 Quick staging 目录"
	chmod 700 "$new_dir" || die "无法设置 Quick staging 目录权限"
	write_owner_marker "$new_dir/.suoha-staging-owned" quick-staging "$new_dir" || die "写入 Quick staging 标记失败"
	QUICK_NEW_DIR=$new_dir
	prepare_binaries "$new_dir"
	uuid=$(cat /proc/sys/kernel/random/uuid)
	path="/$(printf '%s' "$uuid" | cut -d- -f1)"
	port=$(pick_port) || die "无法分配空闲端口"
	gen_xray_config "$new_dir/config.json" "$port" "$uuid" "$path" "$protocol" "$ips"
	"$new_dir/xray/xray" run -test -c "$new_dir/config.json" >/dev/null 2>&1 || die "Xray 配置校验失败"
	write_owner_marker "$new_dir/.suoha-owned" quick "$QUICK_DIR" || die "写入临时目录所有权标记失败"
	if [ -d "$QUICK_DIR" ]; then
		stop_quick_processes || die "停止旧临时隧道失败"
		safe_remove_owned_dir "$QUICK_DIR" quick
	fi
	QUICK_KEEP=false
	mv "$new_dir" "$QUICK_DIR" || die "提交 Quick staging 目录失败"
	QUICK_NEW_DIR=""
	rm -f "$QUICK_DIR/.suoha-staging-owned" || die "清理 Quick staging 标记失败"
	( exec 9>&-; exec "$QUICK_DIR/xray/xray" run -c "$QUICK_DIR/config.json" ) >/dev/null 2>&1 &
	xray_pid=$!
	write_pidfile "$QUICK_DIR/xray.pid" "$xray_pid" || die "写入 Xray PID 文件失败"
	wait_for_port "$port" "$xray_pid" || die "Xray 启动失败"

	argo=""
	for attempt in 1 2 3; do
		rm -f "$QUICK_DIR/argo.log"
		( exec 9>&-; exec_cloudflared_clean "$QUICK_DIR/cloudflared-linux" tunnel --url "http://localhost:$port" --no-autoupdate \
			--edge-ip-version "$ips" --protocol http2 ) >"$QUICK_DIR/argo.log" 2>&1 &
		cf_pid=$!
		write_pidfile "$QUICK_DIR/cloudflared.pid" "$cf_pid" || die "写入 cloudflared PID 文件失败"
		for second in $(seq 1 20); do
			clear_screen
			echo "等待 Cloudflare Argo 地址，第 $attempt/3 轮，已等待 $second 秒"
			argo=$(grep -Eo 'https://[A-Za-z0-9.-]+\.trycloudflare\.com' "$QUICK_DIR/argo.log" 2>/dev/null | head -1 | sed 's#^https://##')
			[ -n "$argo" ] && break 2
			kill -0 "$cf_pid" 2>/dev/null || break
			sleep 1
		done
		stop_pidfile "$QUICK_DIR/cloudflared.pid" "$QUICK_DIR/cloudflared-linux tunnel --url"
	done
	[ -n "$argo" ] || die "Cloudflare Argo 地址获取失败，请检查网络后重试"
	rm -f "$QUICK_DIR/argo.log"
	output="$QUICK_DIR/v2ray.txt"
	gen_links "$output" "$argo" "$uuid" "$path" "$protocol" "$isp" || die "写入临时隧道链接失败"
	QUICK_KEEP=true
	clear_screen
	cat "$output"
	echo
	echo "信息已保存在 $output"
	echo "运行目录: $QUICK_DIR"
	echo "注意：临时隧道重启服务器后失效！"
}

clear_cache() {
	if [ -d "$QUICK_DIR" ]; then
		valid_owner_marker "$QUICK_DIR/.suoha-owned" quick "$QUICK_DIR" || die "临时目录所有权标记无效，拒绝清理"
	fi
	confirm_action "即将停止临时隧道并清理 $QUICK_DIR" CLEAR || { echo "已取消清理"; return 1; }
	stop_quick_processes
	if [ -d "$QUICK_DIR" ]; then
		safe_remove_owned_dir "$QUICK_DIR" quick
	fi
	# 目录删掉后再扫一遍，避免出现“文件已删但进程仍在”的孤儿进程。
	kill_quick_orphans
	echo "临时隧道缓存和进程已清理"
	echo "已清理: $QUICK_DIR"
}

###############################################################################
# 常驻服务安装、管理和卸载
###############################################################################

is_owned_install() { valid_owner_marker "$SUOHA_DIR/.suoha-owned" service "$SUOHA_DIR"; }

is_quick_active() {
	local pid start
	valid_owner_marker "$QUICK_DIR/.suoha-owned" quick "$QUICK_DIR" || return 1
	if [ -f "$QUICK_DIR/xray.pid" ]; then
		read -r pid start <"$QUICK_DIR/xray.pid" || true
		[[ $pid =~ ^[0-9]+$ ]] && [ "$(process_start_time "$pid")" = "$start" ] && kill -0 "$pid" 2>/dev/null && return 0
	fi
	if [ -f "$QUICK_DIR/cloudflared.pid" ]; then
		read -r pid start <"$QUICK_DIR/cloudflared.pid" || true
		[[ $pid =~ ^[0-9]+$ ]] && [ "$(process_start_time "$pid")" = "$start" ] && kill -0 "$pid" 2>/dev/null && return 0
	fi
	[ -f "$QUICK_DIR/v2ray.txt" ] && return 0
	return 1
}

quick_status() {
	local xray_state=stopped cf_state=stopped pid start
	if [ -f "$QUICK_DIR/xray.pid" ]; then
		read -r pid start <"$QUICK_DIR/xray.pid" || true
		if [[ $pid =~ ^[0-9]+$ ]] && [ "$(process_start_time "$pid")" = "$start" ] && kill -0 "$pid" 2>/dev/null; then
			xray_state=running
		fi
	fi
	if [ -f "$QUICK_DIR/cloudflared.pid" ]; then
		read -r pid start <"$QUICK_DIR/cloudflared.pid" || true
		if [[ $pid =~ ^[0-9]+$ ]] && [ "$(process_start_time "$pid")" = "$start" ] && kill -0 "$pid" 2>/dev/null; then
			cf_state=running
		fi
	fi
	echo "临时隧道 xray: $xray_state"
	echo "临时隧道 argo: $cf_state"
	[ -f "$QUICK_DIR/v2ray.txt" ] && echo "链接文件: $QUICK_DIR/v2ray.txt"
}

manage_quick() {
	local menu
	while true; do
		clear_screen
		quick_status
		echo
		echo "1.查看状态  2.查看当前链接  3.停止并清理临时隧道  0.退出"
		read -r -p "请选择菜单(默认0): " menu || menu=0
		[ -z "$menu" ] && menu=0
		case "$menu" in
			1) quick_status; read -r -p "按回车继续..." _ || true ;;
			2)
				if [ -f "$QUICK_DIR/v2ray.txt" ]; then
					cat "$QUICK_DIR/v2ray.txt"
				else
					echo "未找到临时隧道链接文件"
				fi
				read -r -p "按回车继续..." _ || true ;;
			3)
				clear_cache
				read -r -p "按回车返回主菜单..." _ || true
				return 0 ;;
			0) return 0 ;;
			*) echo "无效选项" ;;
		esac
	done
}

remove_symlink_if_owned() {
	if [ -L "$SUOHA_BIN" ]; then
		if [ "$(readlink "$SUOHA_BIN" 2>/dev/null || true)" = "$TOOL_SCRIPT" ] \
			|| [ "$(readlink -f "$SUOHA_BIN" 2>/dev/null || true)" = "$TOOL_SCRIPT" ]; then
			rm -f "$SUOHA_BIN"
		fi
	fi
}

remove_tool_command() {
	local bin_dir
	remove_symlink_if_owned
	if [ -d "$TOOL_DIR" ]; then
		[ ! -L "$TOOL_DIR" ] || die "拒绝删除符号链接工具目录"
		[ "$(path_owner_uid "$TOOL_DIR")" = "$(id -u)" ] || die "工具目录所有者不正确"
		valid_owner_marker "$TOOL_DIR/.suoha-owned" tool "$TOOL_DIR" || die "工具目录所有权标记无效"
		assert_no_mounts "$TOOL_DIR"
		if [ -e "$TOOL_SCRIPT" ]; then
			if [ ! -f "$TOOL_SCRIPT" ] || [ -L "$TOOL_SCRIPT" ]; then die "工具脚本路径不安全"; fi
			rm -f "$TOOL_SCRIPT" || die "删除工具脚本失败"
		fi
		rm -f "$TOOL_DIR/.suoha-owned" || die "删除工具目录标记失败"
		rmdir "$TOOL_DIR" 2>/dev/null || die "$TOOL_DIR 存在未知文件，拒绝删除"
	fi
	if [ "$SUOHA_TEST_MODE" = 1 ]; then
		bin_dir=$(dirname "$SUOHA_BIN")
		[ "$bin_dir" = "$DATA_ROOT/bin" ] || die "测试模式快捷命令目录异常"
		rmdir "$bin_dir" 2>/dev/null || die "$bin_dir 存在未知文件，拒绝删除"
	fi
}

validate_owned_service_units() {
	local unit
	if $IS_ALPINE; then
		for unit in "$INITD_DIR/$CF_SERVICE" "$INITD_DIR/$XRAY_SERVICE"; do
			[ -e "$unit" ] || [ -L "$unit" ] || continue
			[ -f "$unit" ] && [ ! -L "$unit" ] && grep -q '^# Managed-By: suoha$' "$unit" || return 1
		done
	else
		for unit in "$SYSTEMD_DIR/$CF_SERVICE.service" "$SYSTEMD_DIR/$XRAY_SERVICE.service"; do
			[ -e "$unit" ] || [ -L "$unit" ] || continue
			[ -f "$unit" ] && [ ! -L "$unit" ] && grep -q '^# Managed-By: suoha$' "$unit" || return 1
		done
	fi
}

stop_installed_services() {
	local unit
	require_service_operations
	validate_owned_service_units || die "发现未受本脚本管理的同名服务 unit"
	if $IS_ALPINE; then
		for unit in "$INITD_DIR/$CF_SERVICE" "$INITD_DIR/$XRAY_SERVICE"; do
			[ -e "$unit" ] || [ -L "$unit" ] || continue
			if [ ! -f "$unit" ] || [ -L "$unit" ] || ! grep -q '^# Managed-By: suoha$' "$unit"; then
				die "拒绝停止未受本脚本管理的服务: $unit"
			fi
			rc-service "$(basename "$unit")" stop >/dev/null 2>&1 || true
			if rc-service "$(basename "$unit")" status >/dev/null 2>&1; then
				die "服务停止失败: $(basename "$unit")"
			fi
		done
	else
		for unit in "$SYSTEMD_DIR/$CF_SERVICE.service" "$SYSTEMD_DIR/$XRAY_SERVICE.service"; do
			[ -e "$unit" ] || [ -L "$unit" ] || continue
			if [ ! -f "$unit" ] || [ -L "$unit" ] || ! grep -q '^# Managed-By: suoha$' "$unit"; then
				die "拒绝停止未受本脚本管理的服务: $unit"
			fi
			systemctl stop "$(basename "$unit")" >/dev/null 2>&1 || true
			if systemctl is-active --quiet "$(basename "$unit")" >/dev/null 2>&1; then
				die "服务停止失败: $(basename "$unit")"
			fi
		done
	fi
	stop_installed_binary_processes || die "仍有常驻服务进程无法停止"
}

stop_installed_binary_processes() {
	local proc pid exe raw_exe start found=false
	for proc in /proc/[0-9]*; do
		pid=${proc#/proc/}
		[ "$pid" = "$$" ] && continue
		[ -r "$proc/stat" ] || continue
		exe=$(readlink -f "$proc/exe" 2>/dev/null || true)
		raw_exe=$(readlink "$proc/exe" 2>/dev/null || true)
		if [[ $exe == "$SUOHA_DIR/xray" ]] || [[ $exe == "$SUOHA_DIR/cloudflared-linux" ]] \
			|| [[ $raw_exe == "$SUOHA_DIR/xray (deleted)" ]] || [[ $raw_exe == "$SUOHA_DIR/cloudflared-linux (deleted)" ]]; then
			start=$(process_start_time "$pid")
			kill "$pid" 2>/dev/null || true
			for _ in 1 2 3 4 5; do
				kill -0 "$pid" 2>/dev/null || break
				sleep 1
			done
			if kill -0 "$pid" 2>/dev/null && [ "$(process_start_time "$pid")" = "$start" ]; then
				kill -9 "$pid" 2>/dev/null || true
			fi
		fi
	done
	for proc in /proc/[0-9]*; do
		exe=$(readlink -f "$proc/exe" 2>/dev/null || true)
		if [[ $exe == "$SUOHA_DIR/xray" ]] || [[ $exe == "$SUOHA_DIR/cloudflared-linux" ]]; then
			found=true
			break
		fi
	done
	! $found
}

remove_owned_service_units() {
	local unit failed=false service
	require_service_operations
	validate_owned_service_units || return 1
	stop_installed_binary_processes || return 1
	if $IS_ALPINE; then
		for unit in "$INITD_DIR/$CF_SERVICE" "$INITD_DIR/$XRAY_SERVICE"; do
			[ -e "$unit" ] || [ -L "$unit" ] || continue
			if [ -L "$unit" ] || [ ! -f "$unit" ] || ! grep -q '^# Managed-By: suoha$' "$unit"; then failed=true; continue; fi
			if [ -f "$unit" ]; then
				service=$(basename "$unit")
				rc-service "$service" stop >/dev/null 2>&1 || true
				rc-service "$service" status >/dev/null 2>&1 && failed=true
				rc-update del "$service" default >/dev/null 2>&1 || true
				rm -f "$unit" || failed=true
			fi
		done
	else
		for unit in "$SYSTEMD_DIR/$CF_SERVICE.service" "$SYSTEMD_DIR/$XRAY_SERVICE.service"; do
			[ -e "$unit" ] || [ -L "$unit" ] || continue
			if [ -L "$unit" ] || [ ! -f "$unit" ] || ! grep -q '^# Managed-By: suoha$' "$unit"; then failed=true; continue; fi
			if [ -f "$unit" ]; then
				service=$(basename "$unit")
				systemctl stop "$service" >/dev/null 2>&1 || true
				systemctl is-active --quiet "$service" >/dev/null 2>&1 && failed=true
				systemctl disable "$service" >/dev/null 2>&1 || true
				rm -f "$unit" || failed=true
			fi
		done
		systemctl daemon-reload >/dev/null 2>&1 || failed=true
	fi
	stop_installed_binary_processes || failed=true
	$failed && return 1
	return 0
}

cleanup_owned_tunnel() {
	local tunnel_id marker_id credential_id cert
	require_service_operations
	valid_owner_marker "$SUOHA_DIR/.suoha-owned" service "$SUOHA_DIR" || return 1
	[ -x "$SUOHA_DIR/cloudflared-linux" ] || return 1
	[ -f "$SUOHA_DIR/config.yaml" ] || return 1
	[ -f "$SUOHA_DIR/tunnel.json" ] || return 1
	tunnel_id=$(awk -F': *' '/^tunnel:/{gsub(/[\"[:space:]]/,"",$2); print $2; exit}' "$SUOHA_DIR/config.yaml")
	valid_uuid "$tunnel_id" || return 1
	marker_id=$(marker_value "$SUOHA_DIR/.suoha-owned" tunnel_id)
	credential_id=$(extract_uuid <"$SUOHA_DIR/tunnel.json" 2>/dev/null || true)
	if [ "$marker_id" != "$tunnel_id" ] || [ "$credential_id" != "$tunnel_id" ]; then
		warn "Tunnel UUID 在标记、配置和凭据中不一致，拒绝云端删除"
		return 1
	fi
	cert="$CF_AUTH_DIR/cert.pem"
	[ -f "$cert" ] || { warn "未找到 $cert，无法自动删除云端 Tunnel $tunnel_id"; return 1; }
	echo "正在删除本安装的 Cloudflare Tunnel: $tunnel_id"
	run_cloudflared_clean "$SUOHA_DIR/cloudflared-linux" --origincert "$cert" tunnel cleanup "$tunnel_id" >/dev/null 2>&1 || true
	run_cloudflared_clean "$SUOHA_DIR/cloudflared-linux" --origincert "$cert" tunnel delete -f "$tunnel_id" >/dev/null 2>&1
}

cf_api_request() {
	local api_token=$1
	shift
	printf 'Authorization: Bearer %s\nAccept: application/json\n' "$api_token" \
		| curl --proto '=https' --tlsv1.2 -sS --connect-timeout 15 --max-time 60 --retry 2 \
			--header @- "$@"
}

delete_tunnel_dns_record() {
	local cert=$1 domain=$2 tunnel_id=$3 cert_json zone_id account_id api_token
	local zone_json zone_name domain_lower expected records_json record_id record_json delete_json verify_json
	valid_domain "$domain" || { warn "DNS 域名格式异常，拒绝自动删除: $domain"; return 1; }
	valid_uuid "$tunnel_id" || { warn "Tunnel UUID 异常，拒绝自动删除 DNS"; return 1; }
	if [ ! -f "$cert" ] || [ -L "$cert" ]; then
		warn "未找到安全的 Cloudflare 授权证书，无法自动删除 DNS"
		return 1
	fi
	[ "$(path_owner_uid "$cert")" = "$(id -u)" ] || { warn "Cloudflare 授权证书所有者异常"; return 1; }
	ensure_dep curl curl
	ensure_dep jq jq
	ensure_dep base64 coreutils
	cert_json=$(awk '
		/-----BEGIN ARGO TUNNEL TOKEN-----/ { inside=1; next }
		/-----END ARGO TUNNEL TOKEN-----/ { inside=0 }
		inside
	' "$cert" | tr -d '\r\n' | base64 -d 2>/dev/null) || { warn "无法解析 Cloudflare 授权证书"; return 1; }
	zone_id=$(jq -er '.zoneID | select(type == "string" and length > 0)' <<<"$cert_json") || return 1
	account_id=$(jq -er '.accountID | select(type == "string" and length > 0)' <<<"$cert_json") || return 1
	api_token=$(jq -er '.apiToken | select(type == "string" and length > 0)' <<<"$cert_json") || return 1
	cert_json=""
	zone_json=$(cf_api_request "$api_token" "https://api.cloudflare.com/client/v4/zones/$zone_id") \
		|| { api_token=""; warn "查询 Cloudflare Zone 失败"; return 1; }
	if ! jq -e --arg zone "$zone_id" --arg account "$account_id" '
		.success == true and .result.id == $zone and .result.account.id == $account
	' <<<"$zone_json" >/dev/null; then
		api_token=""
		warn "Cloudflare Zone 与授权账号不匹配，拒绝删除 DNS"
		return 1
	fi
	zone_name=$(jq -er '.result.name | ascii_downcase | rtrimstr(".")' <<<"$zone_json") || return 1
	domain_lower=${domain,,}
	domain_lower=${domain_lower%.}
	if [ "$domain_lower" != "$zone_name" ] && [[ $domain_lower != *".$zone_name" ]]; then
		api_token=""
		warn "域名 $domain 不属于授权 Zone $zone_name，拒绝删除 DNS"
		return 1
	fi
	expected="${tunnel_id,,}.cfargotunnel.com"
	records_json=$(cf_api_request "$api_token" --get \
		"https://api.cloudflare.com/client/v4/zones/$zone_id/dns_records" \
		--data-urlencode "type=CNAME" --data-urlencode "name=$domain" --data-urlencode "per_page=100") \
		|| { api_token=""; warn "查询 Cloudflare DNS 记录失败"; return 1; }
	if ! jq -e '.success == true' <<<"$records_json" >/dev/null; then
		api_token=""
		warn "Cloudflare DNS API 返回失败"
		return 1
	fi
	record_id=$(jq -er --arg name "$domain_lower" --arg target "$expected" '
		[.result[] | select((.name | ascii_downcase | rtrimstr(".")) == $name)] as $records |
		if ($records | length) == 0 then "absent"
		elif ($records | length) != 1 then error("hostname does not have exactly one record")
		elif $records[0].type == "CNAME"
		  and (($records[0].content | ascii_downcase | rtrimstr(".")) == $target)
		  and $records[0].proxied == true then $records[0].id
		else "mismatch"
		end
	' <<<"$records_json") || { api_token=""; warn "同名 DNS 记录数量异常，拒绝自动删除"; return 1; }
	if [ "$record_id" = absent ]; then
		api_token=""
		echo "Cloudflare DNS 记录已不存在: $domain"
		return 0
	fi
	if [ "$record_id" = mismatch ]; then
		api_token=""
		warn "DNS 记录已被修改或不指向本安装 Tunnel，拒绝删除: $domain"
		return 1
	fi
	record_json=$(cf_api_request "$api_token" \
		"https://api.cloudflare.com/client/v4/zones/$zone_id/dns_records/$record_id") \
		|| { api_token=""; warn "删除前复查 DNS 记录失败"; return 1; }
	if ! jq -e --arg id "$record_id" --arg name "$domain_lower" --arg target "$expected" '
		.success == true and .result.id == $id and .result.type == "CNAME"
		and ((.result.name | ascii_downcase | rtrimstr(".")) == $name)
		and ((.result.content | ascii_downcase | rtrimstr(".")) == $target)
		and .result.proxied == true
	' <<<"$record_json" >/dev/null; then
		api_token=""
		warn "DNS 记录在删除前发生变化，拒绝删除: $domain"
		return 1
	fi
	delete_json=$(cf_api_request "$api_token" --request DELETE \
		"https://api.cloudflare.com/client/v4/zones/$zone_id/dns_records/$record_id") \
		|| { api_token=""; warn "Cloudflare DNS 删除请求失败"; return 1; }
	if ! jq -e --arg id "$record_id" '.success == true and .result.id == $id and (.errors | length) == 0' \
		<<<"$delete_json" >/dev/null; then
		api_token=""
		warn "Cloudflare DNS 删除未确认成功"
		return 1
	fi
	verify_json=$(cf_api_request "$api_token" --get \
		"https://api.cloudflare.com/client/v4/zones/$zone_id/dns_records" \
		--data-urlencode "type=CNAME" --data-urlencode "name=$domain" --data-urlencode "per_page=100") \
		|| { api_token=""; warn "DNS 删除后复查失败"; return 1; }
	api_token=""
	if ! jq -e --arg name "$domain_lower" --arg target "$expected" '
		.success == true and ([.result[] |
		select((.name | ascii_downcase | rtrimstr(".")) == $name) |
		select((.content | ascii_downcase | rtrimstr(".")) == $target)] | length) == 0
	' <<<"$verify_json" >/dev/null; then
		warn "DNS 删除后仍检测到本 Tunnel 记录: $domain"
		return 1
	fi
	echo "Cloudflare DNS 记录已删除: $domain"
}

cleanup_owned_dns() {
	local tunnel_id marker_id credential_id domain config_domain cert
	require_service_operations
	valid_owner_marker "$SUOHA_DIR/.suoha-owned" service "$SUOHA_DIR" || return 1
	[ -f "$SUOHA_DIR/config.yaml" ] || return 1
	[ -f "$SUOHA_DIR/tunnel.json" ] || return 1
	[ -f "$SUOHA_DIR/install.meta" ] || return 1
	tunnel_id=$(awk -F': *' '/^tunnel:/{gsub(/["[:space:]]/,"",$2); print $2; exit}' "$SUOHA_DIR/config.yaml")
	marker_id=$(marker_value "$SUOHA_DIR/.suoha-owned" tunnel_id)
	credential_id=$(extract_uuid <"$SUOHA_DIR/tunnel.json" 2>/dev/null || true)
	domain=$(awk -F= '$1=="domain"{print $2; exit}' "$SUOHA_DIR/install.meta")
	config_domain=$(awk -F': *' '/^[[:space:]]*- hostname:/{gsub(/["[:space:]]/,"",$2); print $2; exit}' "$SUOHA_DIR/config.yaml")
	if ! valid_uuid "$tunnel_id" || [ "$marker_id" != "$tunnel_id" ] || [ "$credential_id" != "$tunnel_id" ]; then
		warn "Tunnel UUID 在标记、配置和凭据中不一致，拒绝 DNS 删除"
		return 1
	fi
	if ! valid_domain "$domain" || [ "$config_domain" != "$domain" ]; then
		warn "安装记录和 ingress 域名不一致，拒绝 DNS 删除"
		return 1
	fi
	cert="$CF_AUTH_DIR/cert.pem"
	delete_tunnel_dns_record "$cert" "$domain" "$tunnel_id"
}

write_systemd_units() {
	local ips=$1 tunnel_id=$2 unit
	require_service_operations
	ensure_system_dir "$SYSTEMD_DIR"
	for unit in "$SYSTEMD_DIR/$XRAY_SERVICE.service" "$SYSTEMD_DIR/$CF_SERVICE.service"; do
		if [ -e "$unit" ] || [ -L "$unit" ]; then
			die "发现同名但未受本安装管理的 systemd 单元: $unit"
		fi
	done
	cat >"$SYSTEMD_DIR/$XRAY_SERVICE.service" <<EOF
# Managed-By: suoha
[Unit]
Description=Suoha Xray
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$SUOHA_DIR
ExecStart=$SUOHA_DIR/xray run -config $SUOHA_DIR/config.json
Restart=on-failure
RestartSec=5s
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
	cat >"$SYSTEMD_DIR/$CF_SERVICE.service" <<EOF
# Managed-By: suoha
[Unit]
Description=Suoha Cloudflare Tunnel
After=network-online.target $XRAY_SERVICE.service
Wants=network-online.target
Requires=$XRAY_SERVICE.service

[Service]
Type=simple
WorkingDirectory=$SUOHA_DIR
ExecStart=$SUOHA_DIR/cloudflared-linux --edge-ip-version $ips --protocol http2 tunnel --no-autoupdate --config $SUOHA_DIR/config.yaml run $tunnel_id
Restart=on-failure
RestartSec=5s
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
	chmod 644 "$SYSTEMD_DIR/$XRAY_SERVICE.service" "$SYSTEMD_DIR/$CF_SERVICE.service" || return 1
	systemctl daemon-reload || return 1
	systemctl enable "$XRAY_SERVICE.service" "$CF_SERVICE.service" >/dev/null 2>&1 || return 1
	systemctl start "$XRAY_SERVICE.service" || return 1
	systemctl start "$CF_SERVICE.service" || return 1
	sleep 2
	systemctl is-active --quiet "$XRAY_SERVICE.service" || return 1
	systemctl is-active --quiet "$CF_SERVICE.service" || return 1
}

write_openrc_units() {
	local ips=$1 tunnel_id=$2 unit
	require_service_operations
	ensure_system_dir "$INITD_DIR"
	for unit in "$INITD_DIR/$XRAY_SERVICE" "$INITD_DIR/$CF_SERVICE"; do
		if [ -e "$unit" ] || [ -L "$unit" ]; then
			die "发现同名但未受本安装管理的 OpenRC 服务: $unit"
		fi
	done
	cat >"$INITD_DIR/$XRAY_SERVICE" <<EOF
#!/sbin/openrc-run
# Managed-By: suoha
description="Suoha Xray"
command="$SUOHA_DIR/xray"
command_args="run -config $SUOHA_DIR/config.json"
directory="$SUOHA_DIR"
supervisor=supervise-daemon
respawn_delay=5
respawn_max=0
depend() { need net; }
EOF
	cat >"$INITD_DIR/$CF_SERVICE" <<EOF
#!/sbin/openrc-run
# Managed-By: suoha
description="Suoha Cloudflare Tunnel"
command="$SUOHA_DIR/cloudflared-linux"
command_args="--edge-ip-version $ips --protocol http2 tunnel --no-autoupdate --config $SUOHA_DIR/config.yaml run $tunnel_id"
directory="$SUOHA_DIR"
supervisor=supervise-daemon
respawn_delay=5
respawn_max=0
depend() { need net $XRAY_SERVICE; }
EOF
	chmod 755 "$INITD_DIR/$XRAY_SERVICE" "$INITD_DIR/$CF_SERVICE" || return 1
	rc-update add "$XRAY_SERVICE" default >/dev/null 2>&1 || return 1
	rc-update add "$CF_SERVICE" default >/dev/null 2>&1 || return 1
	rc-service "$XRAY_SERVICE" start || return 1
	rc-service "$CF_SERVICE" start || return 1
	rc-service "$XRAY_SERVICE" status >/dev/null 2>&1 || return 1
	rc-service "$CF_SERVICE" status >/dev/null 2>&1 || return 1
}

install_abort_cleanup() {
	local delete_target="$INSTALL_TUNNEL_ID" credential_backup=""
	if $INSTALL_LOCAL_CREATED; then
		if ! remove_owned_service_units; then
			warn "失败回滚无法安全停止或移除服务，已保留本地安装: $SUOHA_DIR"
			return 1
		fi
	fi
	if [ -n "$delete_target" ] && [ -n "$INSTALL_WORK" ] && [ -x "$INSTALL_WORK/cloudflared-linux" ] && [ -f "$INSTALL_CERT" ]; then
		if ! run_cloudflared_clean "$INSTALL_WORK/cloudflared-linux" --origincert "$INSTALL_CERT" tunnel delete -f "$delete_target" >/dev/null 2>&1; then
			if [ -f "$INSTALL_WORK/tunnel.json" ]; then
				mkdir -p "$CF_AUTH_DIR" 2>/dev/null || true
				chmod 700 "$CF_AUTH_DIR" 2>/dev/null || true
				credential_backup="$CF_AUTH_DIR/suoha-orphan-$(date +%Y%m%d%H%M%S).json"
				install -m 600 "$INSTALL_WORK/tunnel.json" "$credential_backup" 2>/dev/null || credential_backup=""
			fi
			warn "自动回滚云端 Tunnel 失败，请到 Cloudflare 面板检查: $delete_target"
			[ -n "$credential_backup" ] && warn "已保留 Tunnel 凭据: $credential_backup"
			if [ -z "$credential_backup" ] && [ -f "$INSTALL_WORK/tunnel.json" ]; then
				PRESERVE_INSTALL_WORK=true
				warn "无法备份凭据，已保留临时目录: $INSTALL_WORK"
			fi
		fi
	fi
	if $INSTALL_LOCAL_CREATED; then
		is_owned_install && safe_remove_owned_dir "$SUOHA_DIR" service
	fi
	if [ -n "$INSTALL_NEW_DIR" ] && [ -d "$INSTALL_NEW_DIR" ]; then
		valid_owner_marker "$INSTALL_NEW_DIR/.suoha-staging-owned" staging "$INSTALL_NEW_DIR" \
			&& safe_remove_staging_dir "$INSTALL_NEW_DIR"
	fi
}

safe_remove_staging_dir() {
	local directory=$1
	[[ $directory = "$SUOHA_DIR.new."[0-9]* ]] || die "拒绝删除异常 staging 目录: $directory"
	valid_owner_marker "$directory/.suoha-staging-owned" staging "$directory" || die "staging 所有权标记无效"
	assert_no_mounts "$directory"
	rm -rf -- "$directory" || die "删除 staging 目录失败"
}

safe_remove_install_work() {
	local directory=$1
	[[ $directory = "$DATA_ROOT/.install."[A-Za-z0-9]* ]] || die "拒绝删除异常安装工作目录: $directory"
	valid_owner_marker "$directory/.suoha-work-owned" install-work "$directory" || die "安装工作目录所有权标记无效"
	assert_no_mounts "$directory"
	rm -rf -- "$directory" || die "删除安装工作目录失败"
}

installtunnel() {
	local protocol=$1 ips=$2 isp=$3
	local uuid path port domain tunnel_name create_output tunnel_id credential_id cert work install_dir
	require_service_operations
	require_root
	is_owned_install && die "服务已经安装，请运行 suoha 管理或先卸载"
	[ -e "$SUOHA_DIR" ] && die "$SUOHA_DIR 已存在但不是本脚本拥有，请先人工检查"
	if $IS_ALPINE; then
		if [ -e "$INITD_DIR/$XRAY_SERVICE" ] || [ -L "$INITD_DIR/$XRAY_SERVICE" ]; then die "发现同名 OpenRC 服务: $INITD_DIR/$XRAY_SERVICE"; fi
		if [ -e "$INITD_DIR/$CF_SERVICE" ] || [ -L "$INITD_DIR/$CF_SERVICE" ]; then die "发现同名 OpenRC 服务: $INITD_DIR/$CF_SERVICE"; fi
	else
		if [ -e "$SYSTEMD_DIR/$XRAY_SERVICE.service" ] || [ -L "$SYSTEMD_DIR/$XRAY_SERVICE.service" ]; then die "发现同名 systemd 单元: $SYSTEMD_DIR/$XRAY_SERVICE.service"; fi
		if [ -e "$SYSTEMD_DIR/$CF_SERVICE.service" ] || [ -L "$SYSTEMD_DIR/$CF_SERVICE.service" ]; then die "发现同名 systemd 单元: $SYSTEMD_DIR/$CF_SERVICE.service"; fi
	fi
	# 确保数据根目录存在；不清临时目录。
	ensure_data_root

	work=$(mktemp -d "$DATA_ROOT/.install.XXXXXX") || die "无法创建安装工作目录"
	chmod 700 "$work"
	write_owner_marker "$work/.suoha-work-owned" install-work "$work" || die "写入安装工作目录标记失败"
	INSTALL_WORK=$work
	INSTALL_COMMITTED=false
	prepare_binaries "$work"
	uuid=$(cat /proc/sys/kernel/random/uuid)
	path="/$(printf '%s' "$uuid" | cut -d- -f1)"
	port=$(pick_port) || die "无法分配空闲端口"
	gen_xray_config "$work/config.json" "$port" "$uuid" "$path" "$protocol" "$ips"
	"$work/xray/xray" run -test -c "$work/config.json" >/dev/null 2>&1 || die "Xray 配置校验失败"

	read -r -p "输入绑定域名的完整二级域名(如 xxx.example.com): " domain || die "未读取到域名"
	valid_domain "$domain" || die "域名格式不正确"
	ensure_auth_dir
	cert="$CF_AUTH_DIR/cert.pem"
	INSTALL_CERT=$cert
	if [ ! -f "$cert" ]; then
		echo "请复制下面的登录链接到浏览器，并授权 Cloudflare 域名"
		run_cloudflared_clean "$work/cloudflared-linux" --edge-ip-version "$ips" --protocol http2 tunnel login || die "Cloudflare 登录失败或被取消"
	fi
	[ -f "$cert" ] || die "未找到 Cloudflare 授权证书 $cert"

	tunnel_name="suoha-$(printf '%s' "$domain" | tr '[:upper:].' '[:lower:]-' | cut -c1-35)-$(printf '%04x' "$RANDOM")"
	if ! create_output=$(run_cloudflared_clean "$work/cloudflared-linux" --origincert "$cert" tunnel create -o json \
		--credentials-file "$work/tunnel.json" "$tunnel_name"); then
		credential_id=""
		[ ! -f "$work/tunnel.json" ] || credential_id=$(extract_uuid <"$work/tunnel.json" 2>/dev/null || true)
		if valid_uuid "$credential_id"; then
			INSTALL_TUNNEL_ID=$credential_id
		elif [ -f "$work/tunnel.json" ]; then
			PRESERVE_INSTALL_WORK=true
			warn "创建命令失败且无法确认 UUID，已保留凭据目录: $work"
		fi
		die "创建 Cloudflare Tunnel 失败"
	fi
	tunnel_id=$(printf '%s' "$create_output" | extract_uuid)
	[ -f "$work/tunnel.json" ] || die "Tunnel 凭据文件未生成"
	credential_id=$(extract_uuid <"$work/tunnel.json" 2>/dev/null || true)
	if ! valid_uuid "$credential_id" || { [ -n "$tunnel_id" ] && [ "$tunnel_id" != "$credential_id" ]; }; then
		PRESERVE_INSTALL_WORK=true
		die "无法安全确认新建 Tunnel UUID，已保留凭据目录: $work"
	fi
	tunnel_id=$credential_id
	INSTALL_TUNNEL_ID=$tunnel_id
	gen_links "$work/v2ray.txt" "$domain" "$uuid" "$path" "$protocol" "$isp" || die "写入常驻服务链接失败"
	cat >"$work/config.yaml" <<EOF
tunnel: "$tunnel_id"
credentials-file: "$SUOHA_DIR/tunnel.json"

ingress:
  - hostname: "$domain"
    service: "http://localhost:$port"
  - service: http_status:404
EOF
	run_cloudflared_clean "$work/cloudflared-linux" tunnel --config "$work/config.yaml" ingress validate >/dev/null 2>&1 || die "cloudflared ingress 配置校验失败"

	install_dir="$SUOHA_DIR.new.$$"
	INSTALL_NEW_DIR=$install_dir
	if [ -e "$install_dir" ] || [ -L "$install_dir" ]; then die "staging 目录已存在，请人工检查: $install_dir"; fi
	mkdir -p "$install_dir" || die "无法创建本地安装目录"
	chmod 700 "$install_dir" || die "无法设置安装目录权限"
	write_owner_marker "$install_dir/.suoha-staging-owned" staging "$install_dir" "$tunnel_id" || die "写入 staging 所有权标记失败"
	install -m 700 "$work/cloudflared-linux" "$install_dir/cloudflared-linux" || die "安装 cloudflared 失败"
	install -m 700 "$work/xray/xray" "$install_dir/xray" || die "安装 Xray 失败"
	[ ! -f "$work/xray/geoip.dat" ] || install -m 600 "$work/xray/geoip.dat" "$install_dir/geoip.dat" || die "安装 geoip.dat 失败"
	[ ! -f "$work/xray/geosite.dat" ] || install -m 600 "$work/xray/geosite.dat" "$install_dir/geosite.dat" || die "安装 geosite.dat 失败"
	install -m 600 "$work/config.json" "$install_dir/config.json" || die "安装 Xray 配置失败"
	install -m 600 "$work/config.yaml" "$install_dir/config.yaml" || die "安装 cloudflared 配置失败"
	install -m 600 "$work/tunnel.json" "$install_dir/tunnel.json" || die "安装 Tunnel 凭据失败"
	install -m 600 "$work/v2ray.txt" "$install_dir/v2ray.txt" || die "安装链接文件失败"
	write_owner_marker "$install_dir/.suoha-owned" service "$SUOHA_DIR" "$tunnel_id" || die "写入安装所有权标记失败"
	printf 'domain=%s\ntunnel_name=%s\n' "$domain" "$tunnel_name" >"$install_dir/install.meta" || die "写入安装元数据失败"
	[ -f "$work/versions" ] || die "缺少组件版本记录"
	install -m 600 "$work/versions" "$install_dir/versions" || die "安装组件版本记录失败"

	mv "$install_dir" "$SUOHA_DIR" || die "提交本地安装失败"
	INSTALL_NEW_DIR=""
	INSTALL_LOCAL_CREATED=true
	rm -f "$SUOHA_DIR/.suoha-staging-owned" || die "清理 staging 标记失败"
	if $IS_ALPINE; then
		write_openrc_units "$ips" "$tunnel_id" || die "OpenRC 服务安装或启动失败"
	else
		write_systemd_units "$ips" "$tunnel_id" || die "systemd 服务安装或启动失败"
	fi
	if ! run_cloudflared_clean "$work/cloudflared-linux" --origincert "$cert" tunnel route dns "$tunnel_id" "$domain"; then
		warn "域名可能已有 DNS 记录，默认不会覆盖"
		if confirm_action "即将覆盖 $domain 的现有 DNS 记录" OVERWRITE; then
			run_cloudflared_clean "$work/cloudflared-linux" --origincert "$cert" tunnel route dns --overwrite-dns "$tunnel_id" "$domain" \
				|| die "域名绑定失败，新建 Tunnel 将自动回滚"
		else
			die "已取消 DNS 覆盖，新建 Tunnel 将自动回滚"
		fi
	fi
	INSTALL_COMMITTED=true
	INSTALL_LOCAL_CREATED=false
	INSTALL_TUNNEL_ID=""
	safe_remove_install_work "$work"
	INSTALL_WORK=""
	cat "$SUOHA_DIR/v2ray.txt"
	echo
	echo "服务安装完成，管理服务请运行 suoha"
}

uninstall() {
	local remote_deleted=false dns_deleted=false credential_backup=""
	UNINSTALL_REMOTE_DELETED=false
	UNINSTALL_DNS_DELETED=false
	require_service_operations
	require_root
	if ! is_owned_install; then
		echo "没有可卸载的常驻服务（尚未安装，或不是本脚本安装的）"
		return 0
	fi
	confirm_action "即将卸载 $SUOHA_DIR，并删除本安装记录的 Cloudflare Tunnel" DELETE \
		|| { echo "已取消卸载"; return 1; }
	if is_owned_install; then
		stop_installed_services
		remove_owned_service_units || die "服务 unit 清理失败，本地安装已保留"
		if cleanup_owned_dns; then dns_deleted=true; fi
		if cleanup_owned_tunnel; then remote_deleted=true; fi
	fi
	if is_owned_install && ! $remote_deleted && [ -f "$SUOHA_DIR/tunnel.json" ]; then
		credential_backup="$CF_AUTH_DIR/suoha-orphan-$(date +%Y%m%d%H%M%S).json"
		ensure_auth_dir
		install -m 600 "$SUOHA_DIR/tunnel.json" "$credential_backup" || credential_backup=""
		[ -n "$credential_backup" ] || { warn "云端删除失败且凭据备份失败，拒绝删除本地安装"; return 1; }
	fi
	if is_owned_install; then safe_remove_owned_dir "$SUOHA_DIR" service; fi
	clear_screen
	echo "本地服务和本脚本拥有的文件已卸载"
	if $remote_deleted; then
		UNINSTALL_REMOTE_DELETED=true
		echo "云端 Tunnel 已删除"
	else
		warn "云端 Tunnel 未确认删除，请到 Cloudflare 面板检查"
	fi
	if $dns_deleted; then
		UNINSTALL_DNS_DELETED=true
		echo "Cloudflare DNS 已清理"
	else
		warn "Cloudflare DNS 未确认删除，请到面板检查"
	fi
	[ -n "$credential_backup" ] && warn "已保留 Tunnel 凭据: $credential_backup"
	echo "登录证书 $CF_AUTH_DIR/cert.pem 会保留，避免影响账号内其它 Tunnel"
}

remove_auth_dir_for_purge() {
	local allow_orphans=$1 entry name
	[ -d "$CF_AUTH_DIR" ] || return 0
	valid_owner_marker "$CF_AUTH_DIR/.suoha-owned" auth "$CF_AUTH_DIR" || die "认证目录所有权标记无效，拒绝完全删除"
	shopt -s dotglob nullglob
	for entry in "$CF_AUTH_DIR"/*; do
		name=${entry##*/}
		case "$name" in
			.suoha-owned|cert.pem) ;;
			suoha-orphan-*.json)
				if [ "$allow_orphans" != true ]; then
					shopt -u dotglob nullglob
					die "存在未确认删除的 Tunnel 凭据，拒绝完全清除: $entry"
				fi ;;
			*) shopt -u dotglob nullglob; die "认证目录存在未知文件，拒绝删除: $entry" ;;
		esac
	done
	shopt -u dotglob nullglob
	assert_no_mounts "$CF_AUTH_DIR"
	rm -rf -- "$CF_AUTH_DIR" || die "删除认证目录失败"
}

purge_all() {
	local had_service=false previous_assume_yes=$ASSUME_YES unit_found=false
	require_root
	confirm_action "即将完全清除本工具的 Quick、常驻服务、证书、凭据、命令链接和数据目录" PURGE \
		|| { echo "已取消完全清除"; return 1; }
	ASSUME_YES=true
	if [ -d "$QUICK_DIR" ]; then
		valid_owner_marker "$QUICK_DIR/.suoha-owned" quick "$QUICK_DIR" || die "临时目录所有权标记无效，拒绝完全清除"
		stop_quick_processes || die "停止临时隧道失败"
		safe_remove_owned_dir "$QUICK_DIR" quick
	fi
	if is_owned_install; then
		had_service=true
		ensure_service_manager
		uninstall
	fi
	if $had_service && [ "$UNINSTALL_REMOTE_DELETED" != true ]; then
		ASSUME_YES=$previous_assume_yes
		die "云端 Tunnel 未确认删除，已保留 $CF_AUTH_DIR 供后续处理"
	fi
	if $had_service && [ "$UNINSTALL_DNS_DELETED" != true ]; then
		ASSUME_YES=$previous_assume_yes
		die "Cloudflare DNS 未确认删除，已保留 $CF_AUTH_DIR 供后续处理"
	fi
	if $IS_ALPINE; then
		if [ -e "$INITD_DIR/$XRAY_SERVICE" ] || [ -L "$INITD_DIR/$XRAY_SERVICE" ]; then unit_found=true; fi
		if [ -e "$INITD_DIR/$CF_SERVICE" ] || [ -L "$INITD_DIR/$CF_SERVICE" ]; then unit_found=true; fi
	else
		if [ -e "$SYSTEMD_DIR/$XRAY_SERVICE.service" ] || [ -L "$SYSTEMD_DIR/$XRAY_SERVICE.service" ]; then unit_found=true; fi
		if [ -e "$SYSTEMD_DIR/$CF_SERVICE.service" ] || [ -L "$SYSTEMD_DIR/$CF_SERVICE.service" ]; then unit_found=true; fi
	fi
	if $unit_found; then
		ensure_service_manager
		if validate_owned_service_units; then
			remove_owned_service_units || die "清理残留服务 unit 失败"
		else
			die "发现未受本脚本管理的同名服务 unit"
		fi
	fi
	remove_tool_command
	remove_auth_dir_for_purge "$([ "$had_service" = false ] && echo true || echo false)"
	if [ -e "$LOCK_FILE" ]; then
		if [ ! -f "$LOCK_FILE" ] || [ -L "$LOCK_FILE" ] || [ "$(path_owner_uid "$LOCK_FILE")" != "$(id -u)" ]; then
			die "运行锁文件不安全，拒绝删除"
		fi
		rm -f -- "$LOCK_FILE" || die "删除运行锁失败"
	fi
	if [ -d "$DATA_ROOT" ]; then
		rmdir "$DATA_ROOT" 2>/dev/null || die "$DATA_ROOT 仍有未知文件，已拒绝删除根目录"
	fi
	ASSUME_YES=$previous_assume_yes
	echo "本工具的本地文件、进程、服务、证书和凭据已完全清除"
	echo "请最后到 https://dash.cloudflare.com/ 确认 DNS 记录没有残留"
}

service_action() {
	local action=$1 unit
	require_service_operations
	if $IS_ALPINE; then
		for unit in "$INITD_DIR/$XRAY_SERVICE" "$INITD_DIR/$CF_SERVICE"; do
			if [ ! -f "$unit" ] || [ -L "$unit" ] || ! grep -q '^# Managed-By: suoha$' "$unit"; then
				die "服务文件不属于本脚本: $unit"
			fi
		done
		rc-service "$XRAY_SERVICE" "$action"
		rc-service "$CF_SERVICE" "$action"
	else
		for unit in "$SYSTEMD_DIR/$XRAY_SERVICE.service" "$SYSTEMD_DIR/$CF_SERVICE.service"; do
			if [ ! -f "$unit" ] || [ -L "$unit" ] || ! grep -q '^# Managed-By: suoha$' "$unit"; then
				die "服务文件不属于本脚本: $unit"
			fi
		done
		systemctl "$action" "$XRAY_SERVICE.service" "$CF_SERVICE.service"
	fi
}

service_status() {
	local service=$1
	require_service_operations
	if $IS_ALPINE; then
		rc-service "$service" status >/dev/null 2>&1 && echo active || echo inactive
	else
		systemctl is-active "$service.service" 2>/dev/null || true
	fi
}

manage_menu() {
	local menu tunnel_id domain
	if is_owned_install; then
		require_root
		ensure_service_manager
	elif is_quick_active; then
		manage_quick
		return
	else
		echo "当前没有可管理的服务。"
		echo "请先选择 1) 临时隧道，或 2) 安装常驻服务。"
		read -r -p "按回车返回主菜单..." _ || true
		return 0
	fi
	while true; do
		clear_screen
		echo "argo $(service_status "$CF_SERVICE")"
		echo "xray $(service_status "$XRAY_SERVICE")"
		echo "1.查看安装信息  2.启动服务  3.停止服务  4.重启服务"
		echo "5.卸载服务      6.查看当前链接  0.返回主菜单"
		read -r -p "请选择菜单(默认0): " menu || menu=0
		[ -z "$menu" ] && menu=0
		case "$menu" in
			1)
				tunnel_id=$(awk -F': *' '/^tunnel:/{gsub(/[\"[:space:]]/,"",$2); print $2; exit}' "$SUOHA_DIR/config.yaml")
				domain=$(awk -F= '$1=="domain"{print $2; exit}' "$SUOHA_DIR/install.meta" 2>/dev/null)
				echo "域名: ${domain:-未知}"
				echo "Tunnel UUID: ${tunnel_id:-未知}"
				read -r -p "按回车继续..." _ || true ;;
			2) service_action start ;;
			3) service_action stop ;;
			4) service_action restart ;;
			5)
				uninstall
				read -r -p "按回车返回主菜单..." _ || true
				return 0 ;;
			6) cat "$SUOHA_DIR/v2ray.txt"; read -r -p "按回车继续..." _ || true ;;
			0) return 0 ;;
		esac
	done
}

###############################################################################
# 退出清理和主入口
###############################################################################

on_exit() {
	local status=$?
	if ! $INSTALL_COMMITTED; then
		install_abort_cleanup
	fi
	if ! $QUICK_KEEP; then
		stop_quick_processes
		if valid_owner_marker "$QUICK_DIR/.suoha-owned" quick "$QUICK_DIR"; then
			safe_remove_owned_dir "$QUICK_DIR" quick
		fi
	fi
	if [ -n "$QUICK_NEW_DIR" ] && [ -d "$QUICK_NEW_DIR" ]; then
		stop_pidfile "$QUICK_NEW_DIR/xray.pid" "$QUICK_NEW_DIR/xray/xray run"
		stop_pidfile "$QUICK_NEW_DIR/cloudflared.pid" "$QUICK_NEW_DIR/cloudflared-linux tunnel --url"
		if valid_owner_marker "$QUICK_NEW_DIR/.suoha-staging-owned" quick-staging "$QUICK_NEW_DIR"; then
			safe_remove_quick_staging_dir "$QUICK_NEW_DIR"
		fi
	fi
	if ! $PRESERVE_INSTALL_WORK && [ -n "$INSTALL_WORK" ] && [ -d "$INSTALL_WORK" ]; then
		if valid_owner_marker "$INSTALL_WORK/.suoha-work-owned" install-work "$INSTALL_WORK"; then
			safe_remove_install_work "$INSTALL_WORK"
		fi
	fi
	release_lock
	return "$status"
}

read_protocol_and_ip() {
	local allow_xhttp=${1:-true}
	if [ "$allow_xhttp" = true ]; then
		read -r -p "请选择 Xray 协议(默认1.VLESS+WS推荐,2.VMess+WS兼容,3.VLESS+XHTTP实验): " PROTOCOL || return 1
	else
		read -r -p "请选择 Xray 协议(默认1.VLESS+WS推荐,2.VMess+WS兼容；Quick Tunnel 不支持 XHTTP 流式下行): " PROTOCOL || return 1
	fi
	[ -z "$PROTOCOL" ] && PROTOCOL=1
	if [ "$PROTOCOL" != 1 ] && [ "$PROTOCOL" != 2 ] && { [ "$allow_xhttp" != true ] || [ "$PROTOCOL" != 3 ]; }; then
		echo "请输入正确的 Xray 协议"
		return 1
	fi
	read -r -p "请选择 Argo 连接模式 IPv4 或 IPv6(输入4或6,默认4): " IPS || return 1
	[ -z "$IPS" ] && IPS=4
	if [ "$IPS" != 4 ] && [ "$IPS" != 6 ]; then
		echo "请输入正确的 Argo 连接模式"
		return 1
	fi
	ISP=$(get_isp "$IPS")
}

main_menu() {
	local mode
	local need_pause
	os_detect
	while true; do
		clear_screen
		echo "Xray + Cloudflare Tunnel 部署工具"
		echo
		if is_owned_install; then
			echo "状态: 常驻服务已安装"
			echo "安装目录: $SUOHA_DIR"
			echo "临时目录: $QUICK_DIR"
		elif is_quick_active; then
			echo "状态: 临时隧道运行中"
			echo "数据目录: $QUICK_DIR"
		else
			echo "状态: 未运行"
			echo "临时数据目录: $QUICK_DIR"
			echo "常驻安装目录: $SUOHA_DIR"
		fi
		echo
		echo "1) 临时隧道"
		echo "2) 安装常驻服务"
		echo "3) 卸载服务"
		echo "4) 清理临时隧道缓存"
		echo "5) 管理已安装服务"
		echo "6) 完全清除本工具"
		echo "0) 退出"
		read -r -p "请选择模式(默认0): " mode || mode=0
		[ -z "$mode" ] && mode=0
		need_pause=true
		case "$mode" in
			1)
				bash "$SCRIPT_PATH" --run-quick || warn "临时隧道操作失败" ;;
			2)
				if [ "${EUID:-$(id -u)}" -ne 0 ]; then
					echo "[错误] 此模式需要 root 权限"
				else
					bash "$SCRIPT_PATH" --run-install || warn "常驻安装操作失败"
				fi
				;;
			3)
				if [ "${EUID:-$(id -u)}" -ne 0 ]; then
					echo "[错误] 此模式需要 root 权限"
				else
					bash "$SCRIPT_PATH" --uninstall || warn "卸载操作未完成"
				fi
				;;
			4)
				bash "$SCRIPT_PATH" --clear || warn "清理操作未完成" ;;
			5)
				bash "$SCRIPT_PATH" --manage || warn "管理操作失败"
				need_pause=false ;;
			6)
				if [ "${EUID:-$(id -u)}" -ne 0 ]; then
					echo "[错误] 此模式需要 root 权限"
				else
					bash "$SCRIPT_PATH" --purge || warn "完全清除未完成"
				fi ;;
			0)
				echo "退出成功"
				return 0 ;;
			*)
				echo "无效菜单选项" ;;
		esac
		if $need_pause; then
			read -r -p "按回车返回主菜单..." _ || true
		fi
	done
}

entrypoint() {
	local action="${1:-}"
	validate_layout
	os_detect
	if [ "$action" = --yes ]; then
		ASSUME_YES=true
		shift
		action="${1:-}"
	elif [ "${2:-}" = --yes ]; then
		ASSUME_YES=true
	fi
	install_tool_command
	trap on_exit EXIT
	trap 'exit 130' INT TERM HUP
	case "$action" in
		--run-quick)
			acquire_lock
			ensure_download_deps
			read_protocol_and_ip false || die "未读取到有效参数"
			quicktunnel "$PROTOCOL" "$IPS" "$ISP" ;;
		--run-install)
			require_root
			acquire_lock
			ensure_download_deps
			ensure_dep install coreutils
			ensure_service_manager
			if is_owned_install; then
				manage_menu
			else
				read_protocol_and_ip true || die "未读取到有效参数"
				installtunnel "$PROTOCOL" "$IPS" "$ISP"
			fi ;;
		manage|--manage) acquire_lock; manage_menu ;;
		uninstall|--uninstall) require_root; acquire_lock; ensure_service_manager; uninstall ;;
		clear|--clear) acquire_lock; clear_cache ;;
		purge|--purge) require_root; acquire_lock; purge_all ;;
		*)
			if [ "$(basename "$0")" = suoha ] && is_owned_install; then
				acquire_lock
				manage_menu
			else
				main_menu
			fi ;;
	esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	entrypoint "$@"
fi
