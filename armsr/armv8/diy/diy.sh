#!/bin/bash
#
# N1（斐讯 N1 / s905d）编译前准备
# 调用位置：workflow 的 "Prepare & Install feeds" 步骤；工作目录：openwrt 源码根目录
# 版本号：环境变量 FW_VERSION（手动输入优先，未输入时由 workflow 自动取上游 25.12 系列最新稳定 tag，取不到则回退 25.12）
#

set -euo pipefail

log() { printf '[diy] %s\n' "$*"; }

# 第 4 参为稀疏检出目录列表（空格分隔，用于包多的大仓库）
clone_repo() {
    local repo="$1" dest="$2" branch="${3:-}" sparse_dirs="${4:-}" i
    local args=(--depth=1 --single-branch -q)

    [ -n "$branch" ] && args+=(-b "$branch")
    [ -n "$sparse_dirs" ] && args+=(--filter=blob:none --sparse)

    for i in 1 2 3; do
        rm -rf "$dest"
        if git clone "${args[@]}" "$repo" "$dest" \
            && { [ -z "$sparse_dirs" ] || git -C "$dest" sparse-checkout set $sparse_dirs; }; then
            return 0
        fi
        log "WARN: 克隆 ${repo} 失败（第 ${i}/3 次），重试 ..."
        sleep 3
    done

    log "ERROR: 克隆 ${repo} 三次均失败"
    return 1
}

CLONE_PIDS=()

clone_bg() {
    clone_repo "$@" &
    CLONE_PIDS+=($!)
}

wait_clones() {
    local pid fail=0

    for pid in "${CLONE_PIDS[@]}"; do
        wait "$pid" || fail=1
    done

    if [ "$fail" -ne 0 ]; then
        log "ERROR: 存在克隆失败的仓库，中止"
        exit 1
    fi
}

github_latest_tag() {
    local repo="$1"
    local glob="$2"
    local regex="$3"
    local i t
    for i in 1 2 3; do
        t="$(git ls-remote --tags --refs "$repo" "$glob" 2>/dev/null \
            | sed -n 's#.*refs/tags/##p' \
            | grep -E "$regex" \
            | sort -V \
            | tail -n1)"
        if [ -n "$t" ]; then
            printf '%s\n' "$t"
            return 0
        fi
        log "WARN: 第 ${i}/3 次解析 ${repo} 的 tag 失败"
        sleep 2
    done
    return 1
}

fetch_sha256() {
    local url="$1" dest="${2:-}"
    local tmp hash
    if [ -n "$dest" ]; then
        mkdir -p "$(dirname "$dest")"
        tmp="$(mktemp "$(dirname "$dest")/.tmp.XXXXXX")"
    else
        tmp="$(mktemp)"
    fi
    if ! curl -fsSL --connect-timeout 15 --max-time 120 --retry 3 --retry-all-errors "$url" -o "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    hash="$(sha256sum "$tmp" | awk '{print $1}')"
    if [ -n "$dest" ]; then
        mv -f "$tmp" "$dest"
    else
        rm -f "$tmp"
    fi
    printf '%s\n' "$hash"
}

install_pkg() {
    rm -rf "$2"
    cp -rf "$1" "$2"
}

update_pkg_version() {
    local name="$1" repo="$2" glob="$3" regex="$4" mk="$5" hash_tpl="$6" critical="$7"
    local tag ver hash

    tag="$(github_latest_tag "$repo" "$glob" "$regex" || true)"
    if [ -z "$tag" ]; then
        if [ "$critical" = 1 ]; then
            log "ERROR: 无法获取 ${name} 版本"
            return 1
        fi
        log "WARN: 无法获取 ${name} 版本，保留仓库自带版本"
        return 0
    fi

    ver="${tag#v}"
    hash="$(fetch_sha256 "${hash_tpl//%s/${ver}}" "dl/${name}-${ver}.tar.gz" || true)"
    if [ -z "$hash" ]; then
        if [ "$critical" = 1 ]; then
            log "ERROR: ${name} 源码下载失败"
            return 1
        fi
        log "WARN: ${name} 源码下载失败，保留仓库自带版本"
        return 0
    fi

    sed -i "s|^PKG_VERSION:=.*$|PKG_VERSION:=${ver}|" "$mk"
    sed -i "s|^PKG_HASH:=.*$|PKG_HASH:=${hash}|" "$mk"
    if ! grep -qxF "PKG_VERSION:=${ver}" "$mk" || ! grep -qxF "PKG_HASH:=${hash}" "$mk"; then
        if [ "$critical" = 1 ]; then
            log "ERROR: ${name} Makefile 版本/哈希替换未命中"
            return 1
        fi
        log "WARN: ${name} Makefile 版本/哈希替换未命中"
        return 0
    fi
    log "${name} -> ${tag}"
}

[ -x ./scripts/feeds ] || { log "ERROR: 请在 openwrt 源码根目录执行"; exit 1; }

# ---------------------------------------------------------------------------
# 1/9 写入固件版本号
# ---------------------------------------------------------------------------
version="${FW_VERSION:-}"
[ -n "${version}" ] || { log "ERROR: 缺少环境变量 FW_VERSION"; exit 1; }

case "${version}" in
    *[!0-9A-Za-z._+-]*)
        log "ERROR: 版本号 ${version} 含非法字符"
        exit 1
        ;;
esac

# shellcheck disable=SC2016
prefix='VERSION_NUMBER:=$(if $(VERSION_NUMBER),$(VERSION_NUMBER),'
line="${prefix}${version})"

grep -q "^${prefix}" include/version.mk || { log "ERROR: 找不到 VERSION_NUMBER 默认值行"; exit 1; }
sed -i "s|^${prefix}.*)\$|${line}|" include/version.mk
grep -qxF "${line}" include/version.mk || { log "ERROR: 版本号写入失败"; exit 1; }
log "固件版本号: ${version}"

# 版本描述插入源码最后提交日期：%D %V <提交日期> %C；%V/%R 不动，不影响版本号校验
build_date="$(git log -1 --format=%cd --date=format:%Y%m%d 2>/dev/null || true)"
case "$build_date" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) log "WARN: 无法获取源码最后提交日期，回退为构建当天日期"; build_date="$(date +%Y%m%d)" ;;
esac

# 版本描述统一以小写 openwrt 开头（LuCI 固件版本行取自 os-release 的 OPENWRT_RELEASE）；发行版标识 NAME/ID/DISTRIB_ID 仍是 ImmortalWrt
rel_file="package/base-files/files/etc/openwrt_release"
if [ -f "$rel_file" ] && grep -q "^DISTRIB_DESCRIPTION='%D %V %C'$" "$rel_file"; then
    sed -i "s|^DISTRIB_DESCRIPTION='%D %V %C'$|DISTRIB_DESCRIPTION='openwrt %V ${build_date} %C'|" "$rel_file"
else
    log "WARN: openwrt_release 模板格式不符，跳过版本描述修改"
fi

os_file="package/base-files/files/usr/lib/os-release"
if [ -f "$os_file" ] && grep -q '^OPENWRT_RELEASE="%D %V %C"$' "$os_file"; then
    sed -i "s|^OPENWRT_RELEASE=\"%D %V %C\"$|OPENWRT_RELEASE=\"openwrt %V ${build_date} %C\"|" "$os_file"
else
    log "WARN: os-release 模板格式不符，跳过版本描述修改"
fi
if [ -f "$os_file" ] && grep -q '^PRETTY_NAME="%D %V"$' "$os_file"; then
    sed -i 's|^PRETTY_NAME="%D %V"$|PRETTY_NAME="openwrt %V"|' "$os_file"
else
    log "WARN: os-release PRETTY_NAME 模板格式不符，跳过版本描述修改"
fi

log "版本描述编译日期: ${build_date}"

# ---------------------------------------------------------------------------
# 2/9 更新 feeds
# ---------------------------------------------------------------------------
log "更新 feeds ..."
./scripts/feeds update -a
log "feeds 更新完成"

# ---------------------------------------------------------------------------
# 3/9 调整 feeds
# ---------------------------------------------------------------------------
log "删除 feeds 里的同名旧包"
# vlmcsd
for pkg in xray-core sing-box v2ray-geodata tcping geoview chinadns-ng vlmcsd; do
    rm -rf "feeds/packages/net/${pkg}"
done

# LuCI 在线用户数统计兼容 eth0
luci_online="feeds/luci/modules/luci-base/root/usr/share/rpcd/ucode/luci"
if [ -f "$luci_online" ]; then
    if grep -q 'br-lan)' "$luci_online"; then
        sed -i 's#br-lan)#br-lan|eth0|lan[0-9]*)#' "$luci_online"
        log "在线用户数统计已兼容 eth0/lan"
    fi
else
    log "WARN: 未找到 LuCI getOnlineUsers，跳过在线用户数修复"
fi

# process_list 改为 /proc 直读（busybox top 有竞态）
luci_sys="feeds/luci/modules/luci-base/ucode/sys.uc"
if [ -f "$luci_sys" ] && grep -q '^export function process_list() {' "$luci_sys"; then
    if python3 - "$luci_sys" <<'PY'
import sys

path = sys.argv[1]
text = open(path, encoding="utf-8").read()

old_import = "import { basename, readlink, readfile, open, popen, stat, glob } from 'fs';"
new_import = "import { basename, readlink, readfile, open, popen, stat, glob, lsdir } from 'fs';"
if old_import in text:
    text = text.replace(old_import, new_import, 1)
elif new_import not in text:
    sys.exit("fs import line not found")

new_func = r'''export function process_list() {
	const list = [];
	const users = {};
	let memtotal = 0;

	for (let line in split(readfile('/etc/passwd') ?? '', '\n')) {
		const f = split(line, ':');

		if (length(f) >= 3 && f[0] != '')
			users[f[2]] = f[0];
	}

	const mm = match(readfile('/proc/meminfo') ?? '', /MemTotal:[ \t]+([0-9]+)/);

	if (mm)
		memtotal = +mm[1];

	const cpu_total = () => {
		const cm = match(readfile('/proc/stat') ?? '', /^cpu ([0-9 ]+)/);
		let sum = 0;

		if (cm)
			for (let v in split(trim(cm[1]), ' '))
				sum += +v;

		return sum;
	};

	const pid_ticks = (pid) => {
		const s = readfile(`/proc/${pid}/stat`);

		if (!s)
			return null;

		const m = match(trim(s), /^([0-9]+) \(.*\) (.*)$/);

		if (!m)
			return null;

		const f = split(m[2], ' ');

		return (+f[11] ?? 0) + (+f[12] ?? 0);
	};

	const first = {};

	for (let pid in lsdir('/proc') ?? [])
		if (match(pid, /^[0-9]+$/)) {
			const t = pid_ticks(pid);

			if (t != null)
				first[pid] = t;
		}

	const t0 = cpu_total();

	/* 间隔 200ms 计算 %CPU 差分（ucode 原生毫秒级 sleep） */
	sleep(200);

	const dtot = (cpu_total() - t0) || 1;

	for (let pid in lsdir('/proc') ?? []) {
		if (!match(pid, /^[0-9]+$/))
			continue;

		const s = readfile(`/proc/${pid}/stat`);

		if (!s)
			continue;

		const m = match(trim(s), /^([0-9]+) \((.*)\) (.*)$/);

		if (!m)
			continue;

		const f = split(m[3], ' ');
		const utime = +f[11] ?? 0;
		const stime = +f[12] ?? 0;
		const vsize = +f[20] ?? 0;
		const cmdline = readfile(`/proc/${pid}/cmdline`);
		let command = null;

		if (length(cmdline)) {
			const args = split(cmdline, uchr(0));

			for (let arg in args)
				if (length(arg))
					command = (command == null) ? arg : command + ' ' + arg;
		}

		if (command == null)
			command = `[${m[2]}]`;

		const st = readfile(`/proc/${pid}/status`);
		const um = st ? match(st, /Uid:\x09([0-9]+)/) : null;
		const user = um ? (users[um[1]] ?? um[1]) : 'root';
		const rm = st ? match(st, /VmRSS:[ \t]+([0-9]+)/) : null;
		const rss = rm ? +rm[1] : 0;

		const dcpu = (utime + stime) - (first[pid] ?? (utime + stime));

		push(list, {
			PID: pid,
			PPID: f[1],
			USER: user,
			STAT: f[0],
			VSZ: int(vsize / 1024),
			'%MEM': (memtotal ? int(rss * 100 / memtotal) : 0) + '%',
			'%CPU': (dcpu > 0 ? int(dcpu * 100 / dtot) : 0) + '%',
			COMMAND: command
		});
	}

	return list;
};'''

marker = "export function process_list() {"
start = text.index(marker)
end = text.index("\n};", start) + len("\n};")
text = text[:start] + new_func + text[end:]
open(path, "w", encoding="utf-8").write(text)
PY
    then
        log "process_list 已替换为 /proc 直读实现"
    else
        log "WARN: process_list 替换失败（上游漂移），保留原实现"
    fi
else
    log "WARN: 未找到 LuCI sys.uc 的 process_list，跳过替换"
fi

# 进程页失败弹提示
luci_processes="feeds/luci/modules/luci-mod-status/htdocs/luci-static/resources/view/status/processes.js"
if [ -f "$luci_processes" ] && grep -q 'expect: { result: \[\] }' "$luci_processes" \
    && ! grep -q 'reject: true' "$luci_processes"; then
    sed -i 's/expect: { result: \[\] }/expect: { result: [] }, reject: true/' "$luci_processes"
    log "进程页失败可见化（reject: true）已应用"
fi

luci_config="feeds/luci/modules/luci-base/root/etc/config/luci"
if [ -f "$luci_config" ]; then
    sed -i "s|option lang 'auto'|option lang 'zh_cn'|" "$luci_config"
fi
log "feeds 调整完成"

# ---------------------------------------------------------------------------
# 4/9 引入外部组件
# ---------------------------------------------------------------------------

# ---- 4.1 并行克隆全部第三方仓库 --------------------------------------------
log "并行克隆第三方仓库 ..."
clone_bg https://github.com/sbwml/packages_lang_golang clone/golang 27.x
clone_bg https://github.com/Openwrt-Passwall/openwrt-passwall-packages clone/passwall_packages ""
clone_bg https://github.com/Openwrt-Passwall/openwrt-passwall2 clone/passwall2 ""
clone_bg https://github.com/svenshi/luci-app-oxidns clone/oxidnsluci ""
clone_bg https://github.com/sbwml/luci-app-openlist2 clone/openlist2 ""
clone_bg https://github.com/linkease/ddnstox-openwrt-package clone/ddnstox ""
clone_bg https://github.com/nikkinikki-org/OpenWrt-nikki clone/nikki ""
clone_bg https://github.com/GuNanOvO/openwrt-tailscale clone/tailscale ""
clone_bg https://github.com/Tokisaki-Galaxy/luci-app-tailscale-community clone/tailscaleluci ""
clone_bg https://github.com/ophub/luci-app-amlogic clone/amlogic ""
clone_bg https://github.com/jerrykuku/luci-theme-argon clone/argon ""
clone_bg https://github.com/sbwml/autocore-arm clone/autocore openwrt-25.12
clone_bg https://github.com/OneNAS-space/vlmcsd clone/vlmcsd ""
clone_bg https://github.com/OneNAS-space/luci-app-vlmcsd clone/vlmcsdluci ""
clone_bg https://github.com/sbwml/luci-app-airconnect clone/airconnect ""
clone_bg https://github.com/sbwml/package_libs_ngtcp2 clone/ngtcp2 ""
clone_bg https://github.com/sbwml/package_libs_nghttp3 clone/nghttp3 ""
clone_bg https://github.com/MichaelJiangg/uulink-traffic-monitor clone/uulink ""
wait_clones
log "仓库克隆完成（${#CLONE_PIDS[@]} 个）"

# ---- 4.2 落盘与目录特例 -----------------------------------------------------
# golang
install_pkg clone/golang feeds/packages/lang/golang

install_pkg clone/passwall_packages package/passwall_packages
install_pkg clone/passwall2 package/passwall2
rm -rf package/passwall_packages/chinadns-ng
# chinadns-ng 非必需
sed -i '/^[[:space:]]*select PACKAGE_chinadns-ng$/d' package/passwall2/luci-app-passwall2/Makefile

# 固化每日 06:30 geo 更新，oxidns 内部 cron 06:45 跟随；另固化非隐私旁路由架构默认值
P2_DEFAULT=package/passwall2/luci-app-passwall2/root/usr/share/passwall2/0_default_config
if [ -f "$P2_DEFAULT" ] && grep -q '^config global_rules$' "$P2_DEFAULT"; then
    if ! grep -q 'update_week_mode' "$P2_DEFAULT"; then
        sed -i "s|^\(\toption geosite_update '1'\)$|\1\n\toption update_week_mode '7'\n\toption update_time_mode '6:30'|" "$P2_DEFAULT"
    fi
    grep -q "option update_week_mode '7'" "$P2_DEFAULT" || { log "ERROR: passwall2 0_default_config 写入 geo 更新计划失败"; exit 1; }

    if ! grep -q "option dns_redirect" "$P2_DEFAULT"; then
        sed -i "s|^\(\toption node 'rulenode'\)$|\1\n\toption dns_redirect '0'|" "$P2_DEFAULT"
    fi
    sed -i "s|^\toption direct_dns_protocol 'auto'$|\toption direct_dns_protocol 'udp'\n\toption direct_dns '119.29.29.29'|" "$P2_DEFAULT"
    sed -i "s|^\toption remote_dns_protocol 'tcp'$|\toption remote_dns_protocol 'doh'\n\toption remote_dns_doh 'https://1.1.1.1/dns-query'\n\toption remote_dns_detour 'remote'|" "$P2_DEFAULT"
    sed -i "/^\toption remote_dns '1\.1\.1\.1'$/d" "$P2_DEFAULT"
    sed -i "s|^\toption tcp_proxy_way 'redirect'$|\toption tcp_proxy_way 'tproxy'|" "$P2_DEFAULT"
    if ! grep -q 'udp_no_redir_ports' "$P2_DEFAULT"; then
        sed -i "s|^\(\toption ipv6_tproxy '0'\)$|\1\n\toption tcp_no_redir_ports '53,23,135,139,445,548,631,693,3389,5900,6881:6889,22000'\n\toption udp_no_redir_ports '53,123,137,138,438,443,500,639,1900,3478,3479,4500,5349,5353,6881:6889,8443,21027,22000,41641'|" "$P2_DEFAULT"
    fi
    sed -i "s|^\toption sniffing_override_dest '0'$|\toption sniffing_override_dest '1'|" "$P2_DEFAULT"
    sed -i "s|^\toption domainStrategy 'IPOnDemand'$|\toption domainStrategy 'AsIs'|" "$P2_DEFAULT"
    sed -i "s|^\toption write_ipset_direct '1'$|\toption write_ipset_direct '0'|" "$P2_DEFAULT"

    for p2_check in \
        "option dns_redirect '0'" \
        "option tcp_proxy_way 'tproxy'" \
        "option sniffing_override_dest '1'" \
        "option domainStrategy 'AsIs'" \
        "option write_ipset_direct '0'" \
        "option udp_no_redir_ports"; do
        grep -q "$p2_check" "$P2_DEFAULT" || log "WARN: passwall2 0_default_config 架构项未命中（上游漂移）：${p2_check}"
    done
else
    log "ERROR: passwall2 0_default_config 不存在或结构漂移"
    exit 1
fi

# 补齐 Xray sniffing_override_dest=1 排除域名（保留完整域名分流，仅排除伪 SNI / 调度 IP 敏感服务）
P2_EXCLUDED=package/passwall2/luci-app-passwall2/root/usr/share/passwall2/domains_excluded
if [ -f "$P2_EXCLUDED" ]; then
    cat > "$P2_EXCLUDED" <<'EOF'
# 无点号伪 SNI / 局域网主机名
dotless:
Mijia Cloud

# 小米 / 米家智能家居（IoT 长连调度 / App 主控 / 物模型）
domain:io.mi.com
domain:home.mi.com
domain:miot-spec.org
domain:mijia.tech

# 向日葵 / 贝锐远程桌面（主控 / 调度 / 中转 / 资源）
domain:oray.com
domain:oray.net
domain:orayimg.com
domain:sunlogin.net

# 网易 UU 远程（原 GameViewer：主控 / 调度 / 节点中转）
domain:uuyc.163.com
domain:gv.163.com
domain:uu.163.com
domain:163jiasu.com
domain:gameviewer.cn

# Apple APNs 推送与 iMessage/FaceTime 注册（不排除整段 apple.com，避免破坏 Apple_Proxy 分流）
domain:push.apple.com
domain:ess.apple.com

# 微信 C2C 媒体/文件传输
domain:c2c.wechat.com

# Vivox 游戏语音
domain:vivox.com
EOF
    for p2_ex in 'dotless:' 'domain:io.mi.com' 'domain:home.mi.com' 'domain:oray.com' 'domain:oray.net' 'domain:sunlogin.net' 'domain:uuyc.163.com' 'domain:163jiasu.com' 'domain:push.apple.com' 'domain:c2c.wechat.com' 'domain:vivox.com'; do
        grep -qxF "$p2_ex" "$P2_EXCLUDED" || { log "ERROR: passwall2 domains_excluded 写入校验失败：${p2_ex}"; exit 1; }
    done
else
    log "WARN: 未找到 passwall2 domains_excluded，跳过排除域名补齐"
fi

# luci-app-oxidns
install_pkg clone/oxidnsluci package/luci-app-oxidns

# oxidns 核心（release 预编译 aarch64，版本由 stage3_oxidns 追新，此处为自洽回退值）
mkdir -p package/oxidns
cat > package/oxidns/Makefile <<'EOF'
include $(TOPDIR)/rules.mk

PKG_NAME:=oxidns
PKG_VERSION:=1.7.1
PKG_RELEASE:=1

PKG_SOURCE:=oxidns-$(PKG_VERSION)-aarch64-unknown-linux-musl.tar.gz
PKG_SOURCE_URL:=https://github.com/svenshi/oxidns/releases/download/v$(PKG_VERSION)/
PKG_SOURCE_URL_FILE:=oxidns-aarch64-unknown-linux-musl.tar.gz
PKG_HASH:=2e58721f840c3a4f1b92ed953857f14a65d2e825f8072917c262f7e34e2f21bd
PKG_BUILD_DIR:=$(BUILD_DIR)/oxidns-$(PKG_VERSION)

PKG_MAINTAINER:=Sven Shi <isvenshi@gmail.com>
PKG_LICENSE:=GPL-3.0-or-later
PKG_LICENSE_FILES:=LICENSE

include $(INCLUDE_DIR)/package.mk

# 散包 tar：默认 unpack 解到 BUILD_DIR 根，必须显式解进 PKG_BUILD_DIR
define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	gzip -dc "$(DL_DIR)/$(PKG_SOURCE)" | tar -C $(PKG_BUILD_DIR) -xf -
endef

define Build/Compile
	# nothing to do
endef

define Package/oxidns
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=IP Addresses and Names
  TITLE:=OxiDNS DNS server (prebuilt aarch64)
  URL:=https://github.com/svenshi/oxidns
  DEPENDS:=+ca-bundle
endef

define Package/oxidns/description
  Rust DNS server with geosite/geoip routing, DoH/DoT/DoQ upstreams and WebUI.
  Installed from the upstream release asset; configuration lives in /etc/oxidns/.
endef

define Package/oxidns/install
	$(INSTALL_DIR) $(1)/usr/bin $(1)/usr/share/oxidns $(1)/etc/oxidns
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/oxidns $(1)/usr/bin/
	$(CP) $(PKG_BUILD_DIR)/webui $(1)/usr/share/oxidns/webui
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/config.yaml $(1)/etc/oxidns/config.yaml
	# DNS 单层架构：oxidns 直接接管 :53；官方默认 webui 路径相对 working-dir 解析
	$(SED) 's|listen: ":5335"|listen: ":53"|' $(1)/etc/oxidns/config.yaml
	$(SED) 's|root: "./webui"|root: "/usr/share/oxidns/webui"|' $(1)/etc/oxidns/config.yaml
endef

define Package/oxidns/conffiles
/etc/oxidns/config.yaml
endef

$(eval $(call BuildPackage,oxidns))
EOF

# openlist2
install_pkg clone/openlist2 package/openlist2

# ddnstox
install_pkg clone/ddnstox package/ddnstox

# nikki
install_pkg clone/nikki/nikki package/nikki
install_pkg clone/nikki/luci-app-nikki package/luci-app-nikki
install_pkg clone/nikki/mihomo-meta package/mihomo-meta

# autocore
mkdir -p feeds/packages/utils
install_pkg clone/autocore feeds/packages/utils/autocore

# tailscale（fork 替换官方 feed 包）
install_pkg clone/tailscale/package/tailscale feeds/packages/net/tailscale

# luci-app-tailscale-community
install_pkg clone/tailscaleluci/luci-app-tailscale-community package/luci-app-tailscale-community
# 无 PKG_VERSION 行，i18n 版本会回退 0
ts_luci_mk="package/luci-app-tailscale-community/Makefile"
if [ -f "$ts_luci_mk" ] && ! grep -q '^PKG_VERSION:=' "$ts_luci_mk"; then
    sed -i 's|^LUCI_TITLE:=LuCI support for Tailscale$|LUCI_TITLE:=LuCI support for Tailscale\nPKG_VERSION:=4.5.2\nPKG_PO_VERSION:=$(PKG_VERSION)|' "$ts_luci_mk"
fi
if [ -f "$ts_luci_mk" ] && grep -q '^PKG_PO_VERSION:=\$(PKG_VERSION)$' "$ts_luci_mk"; then
    log "luci-app-tailscale-community 版本号已补齐"
else
    log "WARN: luci-app-tailscale-community 的 PKG_VERSION/PKG_PO_VERSION 未补齐，i18n 包版本可能回退为 0"
fi
# fork 的 Makefile 只认 $(TOPDIR)/upx/upx，无则跳过压缩
if command -v upx >/dev/null 2>&1; then
    mkdir -p upx
    ln -sf "$(command -v upx)" upx/upx
fi

install_pkg clone/amlogic/luci-app-amlogic feeds/luci/applications/luci-app-amlogic
# openwrt-backup 在 ophub 打包阶段会被覆盖，默认清单补丁改由 99-amlogic-backup-fix 运行时应用

# argon 3.0 合一，禁引 argon-config（文件冲突）
rm -rf feeds/luci/applications/luci-app-argon-config
install_pkg clone/argon feeds/luci/themes/luci-theme-argon

# luci-app-vlmcsd
install_pkg clone/vlmcsd package/vlmcsd
install_pkg clone/vlmcsdluci package/luci-app-vlmcsd

# airconnect
install_pkg clone/airconnect/airconnect package/airconnect
airc_cfg="package/airconnect/files/airconnect.config"
if [ -f "$airc_cfg" ]; then
    sed -i "s|'br-lan'|'eth0'|g" "$airc_cfg"
    grep -q "'eth0'" "$airc_cfg" || log "WARN: airconnect.config 默认网口未命中 eth0"
fi
airc_init="package/airconnect/files/airconnect.init"
if [ -f "$airc_init" ]; then
    sed -i 's|"br-lan"|"eth0"|g' "$airc_init"
    grep -q '"eth0"' "$airc_init" || log "WARN: airconnect.init 默认网口未命中 eth0"
fi
install_pkg clone/airconnect/luci-app-airconnect package/luci-app-airconnect

# ngtcp2 / nghttp3 必须成对替换
install_pkg clone/ngtcp2 feeds/packages/libs/ngtcp2
install_pkg clone/nghttp3 feeds/packages/libs/nghttp3

# nlbwmon 皮肤（uulink-traffic-monitor）：display.js 与皮肤基线一致才覆盖，避免回退上游视图修复
# 皮肤仓库的 www/ 对应 LuCI 源码树的 htdocs/
nlbw_app=feeds/luci/applications/luci-app-nlbwmon
uu_res=luci-static/resources/view
nlbw_js="$nlbw_app/htdocs/$uu_res/nlbw/display.js"
if [ -f "$nlbw_js" ] && [ -f "clone/uulink/upstream/www/$uu_res/nlbw/display.js" ]; then
    if python3 - "$nlbw_js" "clone/uulink/upstream/www/$uu_res/nlbw/display.js" <<'PY'
import re
import sys


def norm(path):
    text = open(path, encoding="utf-8").read()
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    text = re.sub(r"(^|[^:\x22\x27])//[^\n]*", r"\1", text, flags=re.M)
    return re.sub(r"\s+", "", text)


sys.exit(0 if norm(sys.argv[1]) == norm(sys.argv[2]) else 1)
PY
    then
        install_pkg "clone/uulink/files/www/$uu_res/nlbw/display.js" "$nlbw_js"
        if grep -q "'#325AB4'" "$nlbw_js"; then
            log "nlbwmon 皮肤 display.js 已覆盖"
        else
            log "WARN: nlbwmon 皮肤 display.js 覆盖校验未命中"
        fi
    else
        log "WARN: luci-app-nlbwmon display.js 与皮肤基线不一致（上游漂移），跳过 display.js 皮肤"
    fi
else
    log "WARN: 未找到 luci-app-nlbwmon display.js，跳过皮肤"
fi
nlbw_css="$nlbw_app/htdocs/$uu_res/nlbw.css"
if [ -f "$nlbw_css" ] && [ -f "clone/uulink/files/www/$uu_res/nlbw.css" ]; then
    install_pkg "clone/uulink/files/www/$uu_res/nlbw.css" "$nlbw_css"
    log "nlbwmon 皮肤 nlbw.css 已覆盖"
else
    log "WARN: 未找到 nlbw.css，跳过该项皮肤"
fi
nlbw_menu="$nlbw_app/root/usr/share/luci/menu.d/luci-app-nlbwmon.json"
if [ -f "$nlbw_menu" ] && [ -f "clone/uulink/files/usr/share/luci/menu.d/luci-app-nlbwmon.json" ]; then
    install_pkg "clone/uulink/files/usr/share/luci/menu.d/luci-app-nlbwmon.json" "$nlbw_menu"
    log "nlbwmon 皮肤菜单文件已覆盖"
else
    log "WARN: 未找到 luci-app-nlbwmon menu.d，跳过菜单皮肤"
fi

log "组件落盘完成（golang / passwall×2 / oxidns / openlist2 / ddnstox / nikki / autocore / amlogic / argon / vlmcsd / airconnect / ngtcp2+nghttp3 / nlbwmon 皮肤）"

# ---- 4.3 统一确定外部组件版本 ----------------------------------------------
log "确定外部组件版本 ..."

# 并行 stage3：xray/mihomo 失败中止编译，其余回退自带版本
stage3_bg() {  # $1=组件名 $2=任务函数名：后台执行并登记 PID:名字
    "$2" &
    BG_PIDS+=("${!}:$1")
}
wait_stage3() {
    local item pid name
    for item in "${BG_PIDS[@]}"; do
        pid="${item%%:*}"
        name="${item#*:}"
        if ! wait "$pid"; then
            case "$name" in
                xray|mihomo) log "ERROR: ${name} 组件版本更新失败，中止编译"; exit 1 ;;
                *) log "WARN: ${name} 组件版本更新任务失败，保留仓库自带版本" ;;
            esac
        fi
    done
    BG_PIDS=()
}

stage3_xray() {
    update_pkg_version "xray-core" \
        https://github.com/XTLS/Xray-core.git 'v*' '^v[0-9]+(\.[0-9]+)+$' \
        package/passwall_packages/xray-core/Makefile \
        'https://codeload.github.com/XTLS/Xray-core/tar.gz/v%s?' 1
}
BG_PIDS=()
stage3_bg xray stage3_xray

# mihomo 稳定版，排除 alpha/rc
stage3_mihomo() {
    local mihomo_tag mihomo_ver
    mihomo_tag="$(github_latest_tag https://github.com/MetaCubeX/mihomo.git 'v*' '^v[0-9]+(\.[0-9]+)+$' || true)"
    [ -n "$mihomo_tag" ] || { log "ERROR: 无法获取 mihomo 版本"; return 1; }
    mihomo_ver="${mihomo_tag#v}"
    sed -i "s|^PKG_VERSION:=.*$|PKG_VERSION:=${mihomo_ver}|" package/mihomo-meta/Makefile
    sed -i "s|^PKG_SOURCE_VERSION:=.*$|PKG_SOURCE_VERSION:=${mihomo_tag}|" package/mihomo-meta/Makefile
    sed -i "s|^PKG_BUILD_VERSION:=.*$|PKG_BUILD_VERSION:=${mihomo_tag}|" package/mihomo-meta/Makefile
    sed -i "s|^PKG_MIRROR_HASH:=.*$|PKG_MIRROR_HASH:=skip|" package/mihomo-meta/Makefile
    if ! grep -qxF "PKG_VERSION:=${mihomo_ver}" package/mihomo-meta/Makefile \
        || ! grep -qxF "PKG_SOURCE_VERSION:=${mihomo_tag}" package/mihomo-meta/Makefile \
        || ! grep -qxF "PKG_BUILD_VERSION:=${mihomo_tag}" package/mihomo-meta/Makefile \
        || ! grep -qxF "PKG_MIRROR_HASH:=skip" package/mihomo-meta/Makefile; then
        log "ERROR: mihomo Makefile 版本替换未命中"
        return 1
    fi
    log "mihomo -> ${mihomo_tag}"
}
stage3_bg mihomo stage3_mihomo

# 跟随 sbwml 自洽 pin，不做前端追新

stage3_singbox() {
    update_pkg_version "sing-box" \
        https://github.com/SagerNet/sing-box.git 'v*' '^v[0-9]+(\.[0-9]+)+$' \
        package/passwall_packages/sing-box/Makefile \
        'https://codeload.github.com/SagerNet/sing-box/tar.gz/v%s?' 0
}
stage3_bg sing-box stage3_singbox

# geoview
stage3_geoview() {
    update_pkg_version "geoview" \
        https://github.com/snowie2000/geoview.git '*' '^[0-9]+(\.[0-9]+)+$' \
        package/passwall_packages/geoview/Makefile \
        'https://codeload.github.com/snowie2000/geoview/tar.gz/%s?' 0
}
stage3_bg geoview stage3_geoview

# oxidns 追新，失败保留回退版本
stage3_oxidns() {
    local ox_tag ox_ver ox_hash
    ox_tag="$(github_latest_tag https://github.com/svenshi/oxidns.git 'v*' '^v[0-9]+(\.[0-9]+)+$' || true)"
    [ -n "$ox_tag" ] || { log "WARN: 无法获取 oxidns 版本，保留内置回退版本"; return 0; }
    ox_ver="${ox_tag#v}"
    # 资产名按 aarch64 字面写
    ox_hash="$(fetch_sha256 "https://github.com/svenshi/oxidns/releases/download/v${ox_ver}/oxidns-aarch64-unknown-linux-musl.tar.gz" "dl/oxidns-${ox_ver}-aarch64-unknown-linux-musl.tar.gz" || true)"
    if [ -z "$ox_hash" ]; then
        log "WARN: oxidns ${ox_tag} 资产下载失败，保留内置回退版本"
        return 0
    fi
    sed -i "s|^PKG_VERSION:=.*$|PKG_VERSION:=${ox_ver}|" package/oxidns/Makefile
    sed -i "s|^PKG_HASH:=.*$|PKG_HASH:=${ox_hash}|" package/oxidns/Makefile
    if grep -qxF "PKG_VERSION:=${ox_ver}" package/oxidns/Makefile && grep -qxF "PKG_HASH:=${ox_hash}" package/oxidns/Makefile; then
        log "oxidns -> ${ox_tag}"
    else
        log "WARN: oxidns Makefile 版本/哈希替换未命中"
    fi
}
stage3_bg oxidns stage3_oxidns

stage3_geodata() {
    local geoip_tag geosite_tag geoip_hash geosite_hash
    geoip_tag="$(github_latest_tag https://github.com/Loyalsoldier/geoip.git '*' '^[0-9]{12}$' || true)"
    geosite_tag="$(github_latest_tag https://github.com/Loyalsoldier/v2ray-rules-dat.git '*' '^[0-9]{12}$' || true)"
    if [ -n "$geoip_tag" ] && [ -n "$geosite_tag" ]; then
        geoip_hash="$(fetch_sha256 "https://github.com/Loyalsoldier/geoip/releases/download/${geoip_tag}/geoip.dat" "dl/geoip.dat.${geoip_tag}" || true)"
        geosite_hash="$(fetch_sha256 "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/download/${geosite_tag}/geosite.dat" "dl/geosite.dat.${geosite_tag}" || true)"
        if [ -n "$geoip_hash" ] && [ -n "$geosite_hash" ]; then
            sed -i "s|^GEOIP_VER:=.*$|GEOIP_VER:=${geoip_tag}|" package/passwall_packages/v2ray-geodata/Makefile
            sed -i "s|^GEOSITE_VER:=.*$|GEOSITE_VER:=${geosite_tag}|" package/passwall_packages/v2ray-geodata/Makefile
            sed -i "/define Download\/geoip/,/endef/ s|^[[:space:]]*HASH:=.*$|  HASH:=${geoip_hash}|" package/passwall_packages/v2ray-geodata/Makefile
            sed -i "/define Download\/geosite/,/endef/ s|^[[:space:]]*HASH:=.*$|  HASH:=${geosite_hash}|" package/passwall_packages/v2ray-geodata/Makefile
            if grep -qxF "GEOIP_VER:=${geoip_tag}" package/passwall_packages/v2ray-geodata/Makefile \
                && grep -qxF "GEOSITE_VER:=${geosite_tag}" package/passwall_packages/v2ray-geodata/Makefile \
                && grep -qxF "  HASH:=${geoip_hash}" package/passwall_packages/v2ray-geodata/Makefile \
                && grep -qxF "  HASH:=${geosite_hash}" package/passwall_packages/v2ray-geodata/Makefile; then
                log "v2ray-geodata -> geoip ${geoip_tag} / geosite ${geosite_tag}"
            else
                log "WARN: v2ray-geodata Makefile 版本/哈希替换未完全命中"
            fi
        else
            log "WARN: geo 数据下载失败，保留原版本"
        fi
    else
        log "WARN: 无法获取 geo 数据版本，保留原版本"
    fi
}
stage3_bg geodata stage3_geodata

# ddnstox
stage3_ddnstox() {
    local ddnsto_html ddnsto_ver ddnsto_hash
    ddnsto_html="$(curl -fsSL --connect-timeout 15 --max-time 60 --retry 3 --retry-all-errors https://fw0.koolcenter.com/binary/ddnsto/op_custom/ 2>/dev/null || true)"
    ddnsto_ver="$(printf '%s' "$ddnsto_html" \
        | grep -oE 'ddnsto-custom-binary-[0-9.]+\.tar\.gz' \
        | sed 's|^ddnsto-custom-binary-||; s|\.tar\.gz$||' \
        | sort -Vu | tail -n1)"
    if [ -n "$ddnsto_ver" ]; then
        ddnsto_hash="$(fetch_sha256 "https://fw0.koolcenter.com/binary/ddnsto/op_custom/ddnsto-custom-binary-${ddnsto_ver}.tar.gz" "dl/ddnsto-custom-binary-${ddnsto_ver}.tar.gz" || true)"
        if [ -n "$ddnsto_hash" ]; then
            sed -i "s|^PKG_VERSION:=.*$|PKG_VERSION:=${ddnsto_ver}|" package/ddnstox/ddnstox/Makefile
            sed -i "s|^PKG_HASH:=.*$|PKG_HASH:=${ddnsto_hash}|" package/ddnstox/ddnstox/Makefile
            if grep -qxF "PKG_VERSION:=${ddnsto_ver}" package/ddnstox/ddnstox/Makefile \
                && grep -qxF "PKG_HASH:=${ddnsto_hash}" package/ddnstox/ddnstox/Makefile; then
                log "ddnstox -> ${ddnsto_ver}"
            else
                log "WARN: ddnstox Makefile 版本/哈希替换未命中"
            fi
        else
            log "WARN: ddnstox ${ddnsto_ver} 下载失败，保留原版本"
        fi
    else
        log "WARN: 无法获取 ddnstox 最新版本，保留原版本"
    fi
}
stage3_bg ddnstox stage3_ddnstox

# tcping
stage3_tcping() {
    local tcping_commit
    tcping_commit="$(git ls-remote https://github.com/Lienol/tcping.git HEAD 2>/dev/null | awk '{print $1; exit}')"
    if [ -n "$tcping_commit" ]; then
        sed -i "s|^PKG_SOURCE_VERSION:=.*$|PKG_SOURCE_VERSION:=${tcping_commit}|" package/passwall_packages/tcping/Makefile
        sed -i "s|^PKG_MIRROR_HASH:=.*$|PKG_MIRROR_HASH:=skip|" package/passwall_packages/tcping/Makefile
        if grep -qxF "PKG_SOURCE_VERSION:=${tcping_commit}" package/passwall_packages/tcping/Makefile \
            && grep -qxF "PKG_MIRROR_HASH:=skip" package/passwall_packages/tcping/Makefile; then
            log "tcping -> ${tcping_commit:0:7}"
        else
            log "WARN: tcping Makefile 版本替换未命中"
        fi
    else
        log "WARN: 无法获取 tcping 最新提交，保留原版本"
    fi
}
stage3_bg tcping stage3_tcping

wait_stage3
log "外部组件版本确定完成"

# ---- 4.4 修正独立 LuCI 包的版本号 ------------------------------------------
# findrev 回退 0，显式写 PKG_PO_VERSION
fix_luci_po_version() {
    makefile="$1"
    [ -f "$makefile" ] || return 0
    grep -q '^PKG_VERSION:=' "$makefile" || return 0
    if grep -q '^PKG_PO_VERSION:=' "$makefile"; then
        return 0
    fi
    sed -i "/^PKG_VERSION:=/a PKG_PO_VERSION:=\$(PKG_VERSION)" "$makefile"
}

fix_luci_po_version package/luci-app-nikki/Makefile
fix_luci_po_version package/luci-app-oxidns/Makefile
fix_luci_po_version package/openlist2/luci-app-openlist2/Makefile
fix_luci_po_version package/ddnstox/luci-app-ddnstox/Makefile
fix_luci_po_version package/passwall2/luci-app-passwall2/Makefile
fix_luci_po_version feeds/luci/applications/luci-app-amlogic/Makefile
fix_luci_po_version package/luci-app-airconnect/Makefile

# 无 PKG_VERSION 行，i18n 版本会回退 0
vlmcsd_luci_mk="package/luci-app-vlmcsd/Makefile"
if [ -f "$vlmcsd_luci_mk" ] && ! grep -q '^PKG_VERSION:=' "$vlmcsd_luci_mk"; then
    sed -i 's|^LUCI_DEPENDS:=+vlmcsd$|LUCI_DEPENDS:=+vlmcsd\nPKG_VERSION:=1.0.0\nPKG_PO_VERSION:=$(PKG_VERSION)|' "$vlmcsd_luci_mk"
fi
if [ -f "$vlmcsd_luci_mk" ] && grep -q '^PKG_PO_VERSION:=\$(PKG_VERSION)$' "$vlmcsd_luci_mk"; then
    log "luci-app-vlmcsd 版本号已补齐"
else
    log "WARN: luci-app-vlmcsd 的 PKG_VERSION/PKG_PO_VERSION 未补齐，i18n 包版本可能回退为 0"
fi
log "LuCI 包版本修正完成"

# ---------------------------------------------------------------------------
# 5/9 调整 LuCI 菜单分类
# ---------------------------------------------------------------------------
log "调整 LuCI 菜单分类"
openlist2_menu="package/openlist2/luci-app-openlist2/root/usr/share/luci/menu.d/luci-app-openlist2.json"
if [ -f "$openlist2_menu" ]; then
    sed -i 's|admin/services/openlist2|admin/nas/openlist2|g' "$openlist2_menu"
    if grep -q 'admin/nas/openlist2' "$openlist2_menu"; then
        log "openlist2 菜单已移至 NAS 目录"
    else
        log "WARN: openlist2 菜单移动未生效，仍为 admin/services"
    fi
else
    log "WARN: 未找到 luci-app-openlist2 menu.d，跳过菜单调整"
fi

ksmbd_menu="feeds/luci/applications/luci-app-ksmbd/root/usr/share/luci/menu.d/luci-app-ksmbd.json"
if [ -f "$ksmbd_menu" ]; then
    sed -i 's|admin/services/ksmbd|admin/nas/ksmbd|g' "$ksmbd_menu"
    if grep -q 'admin/nas/ksmbd' "$ksmbd_menu"; then
        log "ksmbd 菜单已移至 NAS 目录"
    else
        log "WARN: ksmbd 菜单移动未生效，仍为 admin/services"
    fi
else
    log "WARN: 未找到 feeds luci-app-ksmbd，跳过菜单调整"
fi

# passwall2 / nikki 上游默认即在 services 目录
# tailscale 上游默认在 VPN 目录，归位到 network
ts_menu="package/luci-app-tailscale-community/root/usr/share/luci/menu.d/luci-app-tailscale-community.json"
if [ -f "$ts_menu" ]; then
    sed -i 's|admin/vpn/tailscale|admin/network/tailscale|g' "$ts_menu"
    if grep -q 'admin/network/tailscale' "$ts_menu"; then
        log "tailscale 菜单已移至 network 目录"
    else
        log "WARN: tailscale 菜单归位未生效，仍为 admin/vpn"
    fi
else
    log "WARN: 未找到 luci-app-tailscale-community menu.d，跳过菜单调整"
fi

# nlbwmon 上游默认在 services 目录，归位到 network
nlbw_menu="feeds/luci/applications/luci-app-nlbwmon/root/usr/share/luci/menu.d/luci-app-nlbwmon.json"
nlbw_config="feeds/luci/applications/luci-app-nlbwmon/htdocs/luci-static/resources/view/nlbw/config.js"
if [ -f "$nlbw_menu" ]; then
    sed -i 's|admin/services/nlbw|admin/network/nlbw|g' "$nlbw_menu"
    # config.js 的下载备份链接硬编码菜单路径
    [ -f "$nlbw_config" ] && sed -i 's|admin/services/nlbw|admin/network/nlbw|g' "$nlbw_config"
    if grep -q 'admin/network/nlbw' "$nlbw_menu" && ! grep -q 'admin/services/nlbw' "$nlbw_menu" \
        && { [ ! -f "$nlbw_config" ] || ! grep -q 'admin/services/nlbw' "$nlbw_config"; }; then
        log "nlbwmon 菜单已移至 network 目录"
    else
        log "WARN: nlbwmon 菜单归位未生效，仍为 admin/services"
    fi
else
    log "WARN: 未找到 luci-app-nlbwmon menu.d，跳过菜单调整"
fi

log "LuCI 菜单分类调整完成"

# ---------------------------------------------------------------------------
# 6/9 写入运行时优化文件
# ---------------------------------------------------------------------------
log "写入运行时优化文件"
mkdir -p files/etc/sysctl.d files/etc/modprobe.d files/etc/uci-defaults files/etc/hotplug.d/net files/etc/hotplug.d/iface files/etc/rc.d files/etc/apk/keys files/usr/libexec/platform

# nikki / passwall apk 源公钥
curl -fsSL --connect-timeout 15 --max-time 60 --retry 3 --retry-all-errors "https://nikkinikki.pages.dev/public-key.pem" \
    -o files/etc/apk/keys/nikki.pem
if ! grep -q 'BEGIN PUBLIC KEY' files/etc/apk/keys/nikki.pem; then
    log "ERROR: nikki feed 公钥下载失败"
    exit 1
fi
curl -fsSL --connect-timeout 15 --max-time 60 --retry 3 --retry-all-errors "https://master.dl.sourceforge.net/project/openwrt-passwall-build/apk.pub" \
    -o files/etc/apk/keys/openwrt-passwall-build.pem
if ! grep -q 'BEGIN PUBLIC KEY' files/etc/apk/keys/openwrt-passwall-build.pem; then
    log "ERROR: passwall feed 公钥下载失败"
    exit 1
fi
log "nikki / passwall feed 公钥写入完成"

cat > files/etc/sysctl.d/20-network-tuning.conf <<'EOF'
# N1 网络性能调优：BBR 配套 fq + TCP 缓冲
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.core.netdev_max_backlog=2048
net.core.netdev_budget=600
net.core.netdev_budget_usecs=8000
net.core.rmem_max=8388608
net.core.wmem_max=8388608
net.ipv4.tcp_rmem=4096 131072 8388608
net.ipv4.tcp_wmem=4096 65536 8388608
net.ipv4.tcp_slow_start_after_idle=0
net.ipv4.tcp_mtu_probing=1
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_max_syn_backlog=8192
net.ipv4.ip_local_port_range=10240 65535
net.netfilter.nf_conntrack_max=262144
net.netfilter.nf_conntrack_buckets=65536
net.netfilter.nf_conntrack_tcp_max_retrans=5
# 单臂旁路由关闭 ICMP 重定向，避免客户端绕过旁路由直连主路由
net.ipv4.conf.all.send_redirects=0
net.ipv4.conf.default.send_redirects=0
net.ipv4.conf.eth0.send_redirects=0
EOF

cat > files/etc/sysctl.d/99-zram.conf <<'EOF'
# zram 配套：优先换出到压缩内存
vm.page-cluster=0
vm.swappiness=100
EOF

cat > files/etc/uci-defaults/99-zram-size <<'EOF'
#!/bin/sh
# flippy 打包会把 system.zram_size_mb 置 0，恢复为 256MB
if uci -q get system.@system[0] >/dev/null 2>&1; then
	uci -q set system.@system[0].zram_size_mb='256'
	uci -q set system.@system[0].zram_comp_algo='lz4'
	uci -q commit system
fi
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-zram-size

cat > files/etc/uci-defaults/99-firewall-flow-offload <<'EOF'
#!/bin/sh
# 旁路由关闭流卸载与 Fullcone，保留 lan 区域 masquerade 防异步路由
[ -f /etc/config/firewall ] || exit 0
if uci -q get firewall.@defaults[0] >/dev/null 2>&1; then
	uci -q set firewall.@defaults[0].flow_offloading='0'
	uci -q set firewall.@defaults[0].flow_offloading_hw='0'
	uci -q set firewall.@defaults[0].fullcone='0'
	uci -q set firewall.@defaults[0].fullcone6='0'
fi
if uci -q get firewall.@zone[0] >/dev/null 2>&1 && [ "$(uci -q get firewall.@zone[0].name)" = "lan" ]; then
	uci -q set firewall.@zone[0].masq='1'
	uci -q set firewall.@zone[0].mtu_fix='1'
	if uci -q get network.wan6 >/dev/null 2>&1; then
		uci -q del_list firewall.@zone[0].network='wan6'
		uci -q add_list firewall.@zone[0].network='wan6'
	fi
fi
if ! uci -q get network.wan >/dev/null 2>&1; then
	if uci -q get firewall.@zone[1] >/dev/null 2>&1 && [ "$(uci -q get firewall.@zone[1].name)" = "wan" ]; then
		uci -q delete firewall.@zone[1]
	fi
	i=0
	while uci -q get "firewall.@forwarding[$i]" >/dev/null 2>&1; do
		if [ "$(uci -q get "firewall.@forwarding[$i].src")" = "wan" ] || [ "$(uci -q get "firewall.@forwarding[$i].dest")" = "wan" ]; then
			uci -q delete "firewall.@forwarding[$i]"
		else
			i=$((i + 1))
		fi
	done
	i=0
	while uci -q get "firewall.@rule[$i]" >/dev/null 2>&1; do
		if [ "$(uci -q get "firewall.@rule[$i].src")" = "wan" ] || [ "$(uci -q get "firewall.@rule[$i].dest")" = "wan" ]; then
			uci -q delete "firewall.@rule[$i]"
		else
			i=$((i + 1))
		fi
	done
fi
uci -q commit firewall
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-firewall-flow-offload

cat > files/etc/firewall.user <<'EOF'
#!/bin/sh
# 独立表优先级早于 PassWall2(-151)，仅作用于 eth0 转发/入站，不干扰本机 OxiDNS 上游
if command -v flock >/dev/null 2>&1; then
	exec 9>/var/lock/n1guard.lock
	flock -w 10 9 || { logger -t n1guard "lock timeout, skip reload"; exit 1; }
fi

wg_rules=""
for p in $(
	for sec in $(uci show network 2>/dev/null | sed -n "s/^network\.\([^.=]*\)\.proto='wireguard'$/\1/p"); do
		uci -q get "network.${sec}.listen_port" 2>/dev/null
	done | grep -E '^[0-9]+$' | sort -u
); do
	if [ "$p" -ge 1 ] && [ "$p" -le 65535 ]; then
		wg_rules="${wg_rules}
		iifname \"eth0\" meta nfproto ipv6 udp dport ${p} counter accept comment \"v6guard-allow-wireguard\""
	fi
done

lan_v6_rules=""
for pfx in $(
	ip -6 route show dev eth0 2>/dev/null \
		| awk '!/ via / && $1 ~ /^[23][0-9a-fA-F:]*\/([1-9][0-9]?|1[01][0-9]|12[0-8])$/ {print $1}' \
		| sort -u
); do
	lan_v6_rules="${lan_v6_rules}
		iifname \"eth0\" ip6 saddr ${pfx} counter accept comment \"v6guard-allow-lan-gua\""
done

# 公共加密 DNS 白名单：仅放行 DoH3/DoT/DoQ 端口，其余公网仍由 doh-block/quicguard/dotguard 拒绝
dns_exempt="223.5.5.5, 223.6.6.6, 1.12.12.12, 120.53.53.53"

if ! nft -f - <<NFT; then
add table inet n1guard
delete table inet n1guard
table inet n1guard {
	# 常见公共 DoH 解析器专用 IP（仅 TCP 443）；只收专用段，共享 CDN 不收，白名单先行放行
	set doh_v4 {
		type ipv4_addr
		flags interval
		elements = {
			# Cloudflare / Google
			1.0.0.1-1.0.0.3, 1.1.1.1-1.1.1.3, 104.16.248.249, 104.16.249.249,
			162.159.61.3-162.159.61.5, 172.64.41.3-172.64.41.5, 8.8.8.8, 8.8.4.4,
			# Quad9 / OpenDNS / AdGuard / CleanBrowsing
			9.9.9.0/24, 149.112.112.0/24, 146.112.41.0/24,
			208.67.220.220, 208.67.222.222, 208.67.220.123, 208.67.222.123,
			94.140.14.0/24, 94.140.15.0/24, 185.228.168.9, 185.228.168.10, 185.228.168.168,
			# NextDNS / ControlD / Mullvad / Comodo
			45.90.28.0, 45.90.30.0, 76.76.2.0/24, 194.242.2.2, 8.20.247.20, 8.26.56.26,
			# AliDNS / DNSPod / 360
			223.5.5.5, 223.6.6.6, 1.12.12.12, 120.53.53.53, 106.55.91.174,
			101.198.192.33, 101.198.193.29
		}
	}
	set doh_v6 {
		type ipv6_addr
		flags interval
		elements = {
			# Cloudflare / Google
			2606:4700:4700::1111, 2606:4700:4700::1001, 2606:4700:4700::1112, 2606:4700:4700::1002,
			2606:4700:4700::1113, 2606:4700:4700::1003, 2606:4700::6810:f8f9, 2606:4700::6810:f9f9,
			2a06:98c1:52::3, 2a06:98c1:52::4, 2a06:98c1:52::5, 2803:f800:53::3, 2803:f800:53::4,
			2803:f800:53::5, 2001:4860:4860::8888, 2001:4860:4860::8844,
			# Quad9 / OpenDNS / AdGuard / NextDNS / ControlD / Mullvad / Comodo / AliDNS
			2620:fe::/48, 2620:119:35::/48, 2620:119:53::/48, 2620:119:fc::/48, 2a10:50c0::/32,
			2a07:a8c0::/32, 2a07:a8c1::/32, 2606:1a40::/48, 2a07:e340::2, 2a02:1788:8ff::/48,
			2400:3200::1, 2400:3200:baba::1
		}
	}

	chain input_guard {
		type filter hook input priority filter - 1; policy accept;
		iifname "eth0" meta l4proto { tcp, udp } th dport { 2001, 2003 } counter drop comment "psw2-block-lan-tproxy"
		iifname "eth0" meta nfproto ipv6 ct state established,related counter accept comment "v6guard-allow-estab"
		iifname "eth0" ip6 saddr fe80::/10 counter accept comment "v6guard-allow-linklocal"
		iifname "eth0" ip6 saddr fc00::/7 counter accept comment "v6guard-allow-ula"${lan_v6_rules}
		iifname "eth0" meta nfproto ipv6 icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, nd-router-advert, packet-too-big } counter accept comment "v6guard-allow-icmpv6"
		iifname "eth0" meta nfproto ipv6 udp dport 41641 counter accept comment "v6guard-allow-tailscale"${wg_rules}
		iifname "eth0" meta nfproto ipv6 counter drop comment "v6guard-block-global-v6"
	}

	chain prerouting_guard {
		type filter hook prerouting priority mangle - 2; policy accept;
		iifname "eth0" ip daddr { ${dns_exempt} } udp dport { 443, 8443, 853 } counter accept comment "dns-encrypted-allow-udp"
		iifname "eth0" ip daddr { ${dns_exempt} } tcp dport 853 counter accept comment "dns-encrypted-allow-tcp"
		iifname "eth0" fib daddr type != local ip daddr @doh_v4 tcp dport 443 counter reject with tcp reset comment "doh-block-tcp-v4"
		iifname "eth0" fib daddr type != local ip6 daddr @doh_v6 tcp dport 443 counter reject with tcp reset comment "doh-block-tcp-v6"
		iifname "eth0" fib daddr type != local ip daddr != { 10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16 } udp dport { 443, 8443 } counter reject comment "quicguard-reject-v4"
		iifname "eth0" fib daddr type != local ip6 daddr != { fc00::/7, fe80::/10 } udp dport { 443, 8443 } counter reject comment "quicguard-reject-v6"
		iifname "eth0" fib daddr type != local ip daddr != { 10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16 } tcp dport 853 counter reject with tcp reset comment "dotguard-tcp-v4"
		iifname "eth0" fib daddr type != local ip6 daddr != { fc00::/7, fe80::/10 } tcp dport 853 counter reject with tcp reset comment "dotguard-tcp-v6"
		iifname "eth0" fib daddr type != local ip daddr != { 10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16 } udp dport 853 counter reject comment "dotguard-udp-v4"
		iifname "eth0" fib daddr type != local ip6 daddr != { fc00::/7, fe80::/10 } udp dport 853 counter reject comment "dotguard-udp-v6"
	}

	chain dstnat_v6_dns {
		type nat hook prerouting priority dstnat; policy accept;
		iifname "eth0" meta nfproto ipv6 fib daddr type != local tcp dport 53 counter redirect to :53 comment "dns-hijack-v6-tcp"
		iifname "eth0" meta nfproto ipv6 fib daddr type != local udp dport 53 counter redirect to :53 comment "dns-hijack-v6-udp"
	}
}
NFT
	logger -t n1guard "failed to load inet n1guard table"
fi

if [ -f /etc/oxidns/rules/httpdns-fw.nft ] && ! nft -f /etc/oxidns/rules/httpdns-fw.nft; then
	logger -t n1guard "failed to load /etc/oxidns/rules/httpdns-fw.nft"
fi
exit 0
EOF

chmod 755 files/etc/firewall.user

cat > files/etc/uci-defaults/99-firewall-v6-quic-guard <<'EOF'
#!/bin/sh
[ -f /etc/config/firewall ] || exit 0
if ! uci -q get firewall.v6guard >/dev/null 2>&1; then
	uci -q set firewall.v6guard=include
	uci -q set firewall.v6guard.path='/etc/firewall.user'
	uci -q set firewall.v6guard.type='script'
	uci -q set firewall.v6guard.fw4_compatible='1'
fi
lan_ip="$(uci -q get network.lan.ipaddr)"
if [ -n "$lan_ip" ] && ! uci -q get firewall.dns_hijack >/dev/null 2>&1; then
	uci -q set firewall.dns_hijack=redirect
	uci -q set firewall.dns_hijack.name='Force-LAN-DNS-to-OxiDNS'
	uci -q set firewall.dns_hijack.src='lan'
	uci -q set firewall.dns_hijack.dest='lan'
	uci -q set firewall.dns_hijack.src_dip="!${lan_ip}"
	uci -q set firewall.dns_hijack.src_dport='53'
	uci -q set firewall.dns_hijack.proto='tcp udp'
	uci -q set firewall.dns_hijack.target='DNAT'
	uci -q set firewall.dns_hijack.dest_ip="${lan_ip}"
	uci -q set firewall.dns_hijack.dest_port='53'
	uci -q set firewall.dns_hijack.family='ipv4'
	uci -q set firewall.dns_hijack.reflection='0'
fi
uci -q commit firewall
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-firewall-v6-quic-guard

cat > files/etc/uci-defaults/99-disable-unused-services <<'EOF'
#!/bin/sh
# 未配置 SMB 共享时默认停用 ksmbd/wsdd2，避免空监听全网口
if [ -f /etc/config/ksmbd ] && ! grep -q '^config share' /etc/config/ksmbd; then
	for s in ksmbd wsdd2; do
		[ -x "/etc/init.d/$s" ] && /etc/init.d/"$s" disable >/dev/null 2>&1 || true
	done
fi
# 未启用 Tailscale 时禁用守护进程并同步 service_enabled='0'，避免 UI 脱节与未登录常驻刷屏
ts_en="$(uci -q get tailscale.settings.service_enabled 2>/dev/null || true)"
if [ "$ts_en" = "0" ] || { [ -z "$ts_en" ] && [ ! -s /etc/tailscale/tailscaled.state ]; }; then
	[ -f /etc/config/tailscale ] && uci -q get tailscale.settings >/dev/null 2>&1 && uci -q set tailscale.settings.service_enabled='0'
	[ -x /etc/init.d/tailscale ] && /etc/init.d/tailscale disable >/dev/null 2>&1 || true
fi
# 关闭 Tailscale 冗余日志，避免持续冲刷 128KB syslog 环形缓冲
if [ -f /etc/config/tailscale ] && uci -q get tailscale.settings >/dev/null 2>&1; then
	uci -q set tailscale.settings.log_stdout='0'
	uci -q set tailscale.settings.log_stderr='0'
	uci -q set tailscale.settings.fw_mode='nftables'
	uci -q set tailscale.settings.dns_mode='disabled'
	uci -q set tailscale.settings.disable_fw_config='1'
	uci -q commit tailscale
fi
# OpenList2 仅播放使用：延迟启动避开 OxiDNS 规则加载窗口，限制并发与日志体积，避免 /tmp 内存盘与 2GB 内存承压
if [ -f /etc/config/openlist2 ] && uci -q get openlist2.@openlist2[0] >/dev/null 2>&1; then
	uci -q set openlist2.@openlist2[0].delayed_start='15'
	uci -q set openlist2.@openlist2[0].max_concurrency='64'
	uci -q set openlist2.@openlist2[0].log_max_size='2'
	uci -q set openlist2.@openlist2[0].log_max_backups='2'
	uci -q set openlist2.@openlist2[0].log_max_age='7'
	uci -q set openlist2.@openlist2[0].log_compress='0'
	uci -q set openlist2.@openlist2[0].auto_memory_limit='4'
	uci -q commit openlist2
fi
# 关闭 OxiDNS stdout/stderr 写入 syslog，避免冲刷 128KB 环形缓冲
if [ -f /etc/config/oxidns ] && uci -q get oxidns.main >/dev/null 2>&1; then
	uci -q set oxidns.main.log_syslog='0'
	uci -q commit oxidns
fi
# 按需启用的辅助服务未显式开启时默认停用，避免默认常驻或空监听端口
if [ -x /etc/init.d/nikki ] && [ "$(uci -q get nikki.config.enabled 2>/dev/null)" != "1" ]; then
	/etc/init.d/nikki disable >/dev/null 2>&1 || true
fi
if [ -x /etc/init.d/passwall2_server ] && [ "$(uci -q get passwall2_server.global.enable 2>/dev/null)" != "1" ]; then
	/etc/init.d/passwall2_server disable >/dev/null 2>&1 || true
fi
if [ -x /etc/init.d/vlmcsd ] && [ "$(uci -q get vlmcsd.config.enabled 2>/dev/null)" != "1" ]; then
	/etc/init.d/vlmcsd disable >/dev/null 2>&1 || true
fi
if [ -x /etc/init.d/ttyd ] && uci -q get ttyd.@ttyd[0] >/dev/null 2>&1; then
	ttyd_changed=0
	if [ "$(uci -q get ttyd.@ttyd[0].debug 2>/dev/null)" != "1" ]; then
		uci -q set ttyd.@ttyd[0].debug='1'
		ttyd_changed=1
	fi
	if [ -z "$(uci -q get ttyd.@ttyd[0].command 2>/dev/null)" ]; then
		uci -q set ttyd.@ttyd[0].command='/bin/login'
		ttyd_changed=1
	fi
	[ "$ttyd_changed" = "1" ] && uci -q commit ttyd
	if [ "$(uci -q get ttyd.@ttyd[0].enable 2>/dev/null)" = "0" ]; then
		/etc/init.d/ttyd disable >/dev/null 2>&1 || true
	fi
fi
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-disable-unused-services

cat > files/etc/modprobe.d/nf_conntrack.conf <<'EOF'
options nf_conntrack hashsize=65536
EOF

cat > files/etc/modprobe.d/blacklist-brcmfmac.conf <<'EOF'
blacklist brcmfmac
blacklist brcmfmac_wcc
blacklist brcmfmac_bca
blacklist brcmfmac_cyw
blacklist brcmutil
blacklist bcmdhd
blacklist cfg80211
blacklist mac80211
blacklist rfkill
blacklist mt76
blacklist rt2x00lib
blacklist rtw88_core
blacklist rtw88_8822b
blacklist rtw88_8822c
blacklist rtw88_8822bs
blacklist rtw88_8822cs
blacklist mt7921_common
blacklist ath10k_core
blacklist rtl8188eu
blacklist rtl8188fu
blacklist 8189fs
blacklist ssv6051
install brcmfmac /bin/true
install brcmfmac_wcc /bin/true
install brcmfmac_bca /bin/true
install brcmfmac_cyw /bin/true
install brcmutil /bin/true
install bcmdhd /bin/true
install cfg80211 /bin/true
install mac80211 /bin/true
install rfkill /bin/true
install mt76 /bin/true
install rt2x00lib /bin/true
install rtw88_core /bin/true
install rtw88_8822b /bin/true
install rtw88_8822c /bin/true
install rtw88_8822bs /bin/true
install rtw88_8822cs /bin/true
install mt7921_common /bin/true
install ath10k_core /bin/true
install rtl8188eu /bin/true
install rtl8188fu /bin/true
install 8189fs /bin/true
install ssv6051 /bin/true
EOF

cat > files/etc/uci-defaults/99-disable-brcmfmac <<'EOF'
#!/bin/sh
# 彻底禁用 N1 板载及外置 WiFi 模块自动加载，仅保留有线与 USB 有线网卡
for m in brcmfmac brcmutil bcmdhd 8189fs rtl8188eu rtl8188fu ssv6051 \
	ath10k ath10k-pci ath10k_core ath10k_sdio ath10k_usb \
	mt7601u mt7663u mt76x0u mt76x2e mt76x2u mt7915e mt7921e \
	rt2500-usb rt2800-usb rt2x00-usb rtw88_8822bs rtw88_8822cs; do
	rm -f "/etc/modules.d/$m" "/etc/modules-boot.d/$m"
done
rm -f /etc/modprobe.d/brcmfmac.conf /etc/config/wireless
for m in brcmfmac_wcc brcmfmac_bca brcmfmac_cyw brcmfmac brcmutil bcmdhd \
	mt7921e mt7921_common mt7915e mt792x_lib mt76x2e mt76x2u mt76x2_common mt76x0u mt76x0_common \
	mt7663u mt7663_usb_sdio_common mt7615_common mt7601u mt7602_lib mt76x02_usb mt76x02_lib \
	mt76_usb mt76_connac_lib mt76 rt2800usb rt2800lib rt2500usb rt2x00usb rt2x00lib \
	rtw88_8822bs rtw88_8822cs rtw88_8822b rtw88_8822c rtw88_sdio rtw88_core ath10k_sdio ath10k_usb ath10k_pci \
	ath10k_core ath rtl8188eu rtl8188fu 8189fs ssv6051 libarc4 mac80211 cfg80211 rfkill; do
	rmmod "$m" 2>/dev/null || true
done
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-disable-brcmfmac

cat > files/etc/rc.d/S96-disable-wifi <<'EOF'
#!/bin/sh
# 双重校验后解绑板载 SDIO WiFi 控制器 d0070000.mmc（绝不触碰 eMMC d0074000.mmc）
if [ -e /sys/bus/platform/drivers/meson-gx-mmc/d0070000.mmc ] \
	&& grep -qs '^MMC_TYPE=SDIO$' /sys/devices/platform/soc/d0000000.apb/d0070000.mmc/mmc_host/mmc*/mmc*:*/uevent; then
	echo d0070000.mmc > /sys/bus/platform/drivers/meson-gx-mmc/unbind 2>/dev/null || true
	logger -t disable-wifi "Unbound onboard SDIO WiFi controller d0070000.mmc"
fi

# 多轮尝试卸载可能已加载的 WiFi 内核模块
for _pass in 1 2 3 4; do
	for m in brcmfmac_wcc brcmfmac_bca brcmfmac_cyw brcmfmac brcmutil bcmdhd \
		mt7921e mt7921_common mt7915e mt792x_lib mt76x2e mt76x2u mt76x2_common mt76x0u mt76x0_common \
		mt7663u mt7663_usb_sdio_common mt7615_common mt7601u mt76x02_usb mt76x02_lib \
		mt76_usb mt76_connac_lib mt76 rt2800usb rt2800lib rt2500usb rt2x00usb rt2x00lib \
		rtw88_8822bs rtw88_8822cs rtw88_8822b rtw88_8822c rtw88_sdio rtw88_core ath10k_sdio ath10k_usb ath10k_pci \
		ath10k_core ath rtl8188eu rtl8188fu 8189fs ssv6051 libarc4 mac80211 cfg80211 rfkill; do
		rmmod "$m" 2>/dev/null || true
	done
done
exit 0
EOF

chmod 755 files/etc/rc.d/S96-disable-wifi

cat > files/etc/hotplug.d/iface/95-airconnect-v6 <<'EOF'
#!/bin/sh
# 上游 IPv6 前缀变更时防抖重启 airconnect，避免 airupnp 绑定已失效的旧地址
[ "$INTERFACE" = "wan6" ] || exit 0
[ "$ACTION" = "ifup" -o "$ACTION" = "ifupdate" ] || exit 0
[ -x /etc/init.d/airconnect ] || exit 0
/etc/init.d/airconnect enabled || exit 0
[ "$(uci -q get airconnect.config.enabled)" = "1" ] || exit 0

(
	if command -v flock >/dev/null 2>&1; then
		exec 9>/var/lock/airconnect-v6.lock
		flock -w 15 9 || exit 0
	fi
	sleep 2
	/etc/init.d/airconnect restart >/dev/null 2>&1 9>&- || true
) >/dev/null 2>&1 &
exit 0
EOF

chmod 755 files/etc/hotplug.d/iface/95-airconnect-v6

cat > files/etc/hotplug.d/iface/96-n1guard-v6 <<'EOF'
#!/bin/sh
# 上游 IPv6 前缀变更时刷新 n1guard，由 firewall.user 内部阻塞锁串行化防止并发或丢尾事件
[ "$INTERFACE" = "wan6" ] || exit 0
[ "$ACTION" = "ifup" -o "$ACTION" = "ifupdate" ] || exit 0
[ -x /etc/firewall.user ] || exit 0

/etc/firewall.user >/dev/null 2>&1 || true
exit 0
EOF

chmod 755 files/etc/hotplug.d/iface/96-n1guard-v6

cat > files/usr/libexec/platform/packet-steering.sh <<'EOF'
#!/bin/sh
# 包装默认 packet-steering.uc：保留 steering_flows 与其他网卡配置，强制 eth0 RPS/XPS=0x7（避免抢占 CPU3 硬中断）
steering_flows="$(uci -q get network.@globals[0].steering_flows)"
opts=""
[ "${steering_flows:-0}" -gt 0 ] 2>/dev/null && opts="-l $steering_flows"

prev_rps=""
[ -r /sys/class/net/eth0/queues/rx-0/rps_cpus ] && prev_rps="$(cat /sys/class/net/eth0/queues/rx-0/rps_cpus 2>/dev/null)"

if [ -x /usr/libexec/network/packet-steering.uc ]; then
	/usr/libexec/network/packet-steering.uc $opts "$@"
fi

if [ "${1:-}" != "0" ]; then
	for q in /sys/class/net/eth0/queues/rx-*/rps_cpus /sys/class/net/eth0/queues/tx-*/xps_cpus; do
		[ -w "$q" ] || continue
		echo 7 > "$q" 2>/dev/null || true
	done
	if [ -r /sys/class/net/eth0/queues/rx-0/rps_cpus ]; then
		new_rps="$(cat /sys/class/net/eth0/queues/rx-0/rps_cpus 2>/dev/null)"
		if [ -n "$prev_rps" ] && [ "$new_rps" != "$prev_rps" ]; then
			logger -t rps-4cpu "packet-steering: eth0 rx-0 rps_cpus ${prev_rps} -> ${new_rps}"
		fi
	fi
fi
exit 0
EOF

chmod 755 files/usr/libexec/platform/packet-steering.sh

cat > files/etc/uci-defaults/99-firewall-include-cleanup <<'EOF'
#!/bin/sh
# /var、/tmp 运行期路径开机时不存在，保留
[ -f /etc/config/firewall ] || exit 0

i=0
while uci -q get firewall.@include[$i] >/dev/null 2>&1; do
	path=$(uci -q get firewall.@include[$i].path)
	case "$path" in
		""|/var/*|/tmp/*)
			i=$((i + 1))
			;;
		*)
			if [ -f "$path" ]; then
				i=$((i + 1))
			else
				uci -q delete firewall.@include[$i]
			fi
			;;
	esac
done
uci -q commit firewall
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-firewall-include-cleanup

cat > files/etc/uci-defaults/99-dnsmasq-tuning <<'EOF'
#!/bin/sh
# dnsmasq 仅作为本机回环（1745）权威局域网名称/PTR 层，绝不外发上游
if [ -f /etc/config/dhcp ] && uci -q get dhcp.@dnsmasq[0] >/dev/null 2>&1; then
	uci -q set dhcp.@dnsmasq[0].port='1745'
	uci -q delete dhcp.@dnsmasq[0].interface
	uci -q add_list dhcp.@dnsmasq[0].interface='loopback'
	uci -q set dhcp.@dnsmasq[0].boguspriv='1'
	uci -q set dhcp.@dnsmasq[0].cachesize='0'
	uci -q delete dhcp.@dnsmasq[0].use_stale_cache
	uci -q set dhcp.@dnsmasq[0].nonegcache='1'
	uci -q set dhcp.@dnsmasq[0].rebind_protection='0'
	uci -q set dhcp.@dnsmasq[0].ednspacket_max='1232'
	uci -q commit dhcp
fi

# 写进 dnsmasq.conf 防止 passwall2 helper_dnsmasq.lua 重启时清除 UCI noresolv
if [ -f /etc/dnsmasq.conf ]; then
	grep -qxF 'no-resolv' /etc/dnsmasq.conf || printf '\nno-resolv\n' >> /etc/dnsmasq.conf
	# passwall2 会向 dnsmasq conf-dir 注入 server=127.0.0.1#2002，local=/#/ 使其失效
	grep -qxF 'local=/#/' /etc/dnsmasq.conf || printf 'local=/#/\n' >> /etc/dnsmasq.conf
	grep -qxF 'local=/local/' /etc/dnsmasq.conf || printf 'local=/local/\n' >> /etc/dnsmasq.conf
	grep -qxF 'local=/localdomain/' /etc/dnsmasq.conf || printf 'local=/localdomain/\n' >> /etc/dnsmasq.conf
	grep -qxF 'local=/home.arpa/' /etc/dnsmasq.conf || printf 'local=/home.arpa/\n' >> /etc/dnsmasq.conf
	grep -qxF 'local=/in-addr.arpa/' /etc/dnsmasq.conf || printf 'local=/in-addr.arpa/\n' >> /etc/dnsmasq.conf
	grep -qxF 'local=/ip6.arpa/' /etc/dnsmasq.conf || printf 'local=/ip6.arpa/\n' >> /etc/dnsmasq.conf
	grep -qxF 'log-facility=/dev/null' /etc/dnsmasq.conf || printf 'log-facility=/dev/null\n' >> /etc/dnsmasq.conf
fi

# 旁路由不提供 DHCP/RA 服务，避免与主路由抢租约或冲突 IPv6 RA
if [ -f /etc/config/dhcp ] && uci -q get dhcp.lan >/dev/null 2>&1; then
	uci -q set dhcp.lan.ignore='1'
	uci -q set dhcp.lan.dynamicdhcp='0'
	uci -q set dhcp.lan.dhcpv4='disabled'
	uci -q set dhcp.lan.dhcpv6='disabled'
	uci -q set dhcp.lan.ra='disabled'
	uci -q set dhcp.lan.ndp='disabled'
	uci -q commit dhcp
fi

exit 0
EOF

chmod 755 files/etc/uci-defaults/99-dnsmasq-tuning

cat > files/etc/uci-defaults/99-luci-lang <<'EOF'
#!/bin/sh
uci -q set luci.main.lang='zh_cn'
uci -q commit luci
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-luci-lang

cat > files/etc/uci-defaults/99-custom-feeds <<'EOF'
#!/bin/sh
. /etc/openwrt_release

case "$DISTRIB_RELEASE" in
    *25.12*) branch="openwrt-25.12" ;;
    *) branch="SNAPSHOT" ;;
esac
arch="$DISTRIB_ARCH"
release="$(printf '%s' "$DISTRIB_RELEASE" | cut -d. -f1-2)"
list="/etc/apk/repositories.d/customfeeds.list"

mkdir -p /etc/apk/repositories.d
touch "$list"

# 原文件末尾不是换行时先补一个，避免和新行拼在一起
if [ -s "$list" ] && [ -n "$(tail -c 1 "$list")" ]; then
    printf '\n' >> "$list"
fi

add_feed() {
    url="$1"
    grep -qxF "$url" "$list" || printf '%s\n' "$url" >> "$list"
}

add_feed "https://nikkinikki.pages.dev/${branch}/${arch}/nikki/packages.adb"
add_feed "https://master.dl.sourceforge.net/project/openwrt-passwall-build/releases/packages-${release}/${arch}/passwall_luci/packages.adb"
add_feed "https://master.dl.sourceforge.net/project/openwrt-passwall-build/releases/packages-${release}/${arch}/passwall_packages/packages.adb"
add_feed "https://master.dl.sourceforge.net/project/openwrt-passwall-build/releases/packages-${release}/${arch}/passwall2/packages.adb"

exit 0
EOF

chmod 755 files/etc/uci-defaults/99-custom-feeds

cat > files/etc/uci-defaults/99-distfeeds-video <<'EOF'
#!/bin/sh
. /etc/openwrt_release

list="/etc/apk/repositories.d/distfeeds.list"
[ -f "$list" ] || exit 0

case "$DISTRIB_RELEASE" in
	*[!0-9.]*|""|*..* ) exit 0 ;;
	*.*.*) ;;
	*) exit 0 ;;
esac

new="https://mirrors.ustc.edu.cn/openwrt/releases/${DISTRIB_RELEASE}/packages/${DISTRIB_ARCH}/video/packages.adb"

# 版本跟随固件
if grep -q '/video/packages.adb' "$list" && ! grep -qxF "$new" "$list"; then
	sed -i "s|.*video/packages\.adb.*|$new|" "$list"
fi

exit 0
EOF

chmod 755 files/etc/uci-defaults/99-distfeeds-video

cat > files/etc/uci-defaults/99-amlogic-backup-fix <<'EOF'
#!/bin/sh
# 播种并归一化 amlogic 备份清单：折叠逐文件 config、细化 nikki、移除固件自带脚本、补齐状态目录，并修补 openwrt-backup 内嵌默认清单
# ophub 在线升级只认清单文件，全新刷写后若缺失会回退到新镜像未打补丁的默认清单
list="/etc/amlogic_backup_list.conf"
bak="/usr/sbin/openwrt-backup"
# nlbwmon 协议映射位于 /usr，不在 ./etc/config/ 内
set -- ./etc/oxidns/ ./etc/openlist2/ ./etc/ksmbd/ ./etc/vlmcsd.ini \
	./etc/nikki/profiles/ ./etc/nikki/subscriptions/ ./etc/nikki/mixin.yaml \
	./etc/nikki/run/providers/ ./etc/nikki/run/cache.db ./usr/share/nlbwmon/protocols

if ! grep -q '^\./' "$list" 2>/dev/null; then
	seed="$(sed -n "/BACKUP_LIST='/,/'\$/p" "$bak" 2>/dev/null | sed -e "s/BACKUP_LIST=//; s/'//g; s/\\\\//g; s/ //g" | grep '^\./')"
	if printf '%s\n' "$seed" | grep -qxF './etc/config/'; then
		printf '%s\n' "$seed" > "$list"
	else
		# 内嵌清单格式漂移时的兜底
		printf '%s\n' ./etc/config/ ./etc/crontabs/ ./etc/rc.local ./etc/shadow ./etc/hosts \
			./etc/dnsmasq.conf ./etc/dnsmasq.d/ ./etc/ssh/*key* ./etc/ssl/private/ \
			./etc/sysupgrade.conf ./etc/tailscale/ ./etc/urandom.seed ./root/.ssh/ \
			./etc/amlogic_backup_list.conf "$@" > "$list"
	fi
fi

if [ -f "$list" ]; then
	tmp="$(mktemp)"
	# 逐文件枚举会漏掉后装组件的 config
	sed -e 's/^[[:space:]]*//;s/[[:space:]]*$//' -e '/^$/d' -e '/^\.\/etc\/config\/[^/][^/]*$/d' "$list" \
		| grep -vxE '^\./(etc/nikki/|etc/firewall\.user|etc/bin/|etc/bin/refresh-ll\.sh|usr/share/bandix/|etc/dropbear/)$' > "$tmp" || true
	grep -qxF './etc/config/' "$tmp" || printf '%s\n' './etc/config/' >> "$tmp"
	for p in "$@"; do
		grep -qxF "$p" "$tmp" || printf '%s\n' "$p" >> "$tmp"
	done

	if cmp -s "$tmp" "$list"; then
		rm -f "$tmp"
	else
		mv -f "$tmp" "$list"
	fi
	chmod 644 "$list"
fi

if [ -f "$bak" ] && grep -q '^\./etc/amlogic_backup_list\.conf \\$' "$bak"; then
	tmp="$(mktemp)"
	awk -v add="$*" '
		NR == FNR { sub(/[[:space:]]*\\$/, ""); seen[$0] = 1; next }
		/^\.\/etc\/firewall\.user[[:space:]]*\\$/ { next }
		/^\.\/etc\/amlogic_backup_list\.conf \\$/ {
			print
			if (!done) {
				n = split(add, arr, " ")
				for (i = 1; i <= n; i++) if (arr[i] != "" && !(arr[i] in seen)) print arr[i] " \\"
				done = 1
			}
			next
		}
		{ print }
	' "$bak" "$bak" > "$tmp"
	if ! cmp -s "$tmp" "$bak"; then
		mv -f "$tmp" "$bak"
		chmod 755 "$bak"
	else
		rm -f "$tmp"
	fi
fi
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-amlogic-backup-fix

cat > files/etc/uci-defaults/99-fstab-rom-fix <<'EOF'
#!/bin/sh
# ophub 刷机脚本会把 /rom 设为 enabled='1' 指向根分区，导致开机 block 报错
[ -f /etc/config/fstab ] || exit 0
i=0
changed=0
while uci -q get "fstab.@mount[$i]" >/dev/null 2>&1; do
	if [ "$(uci -q get "fstab.@mount[$i].target" 2>/dev/null)" = "/rom" ] \
		&& [ "$(uci -q get "fstab.@mount[$i].enabled" 2>/dev/null)" = "1" ]; then
		uci -q set "fstab.@mount[$i].enabled=0"
		changed=1
	fi
	i=$((i + 1))
done
[ "$changed" = "1" ] && uci -q commit fstab
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-fstab-rom-fix

cat > files/etc/uci-defaults/99-mitigations-off <<'EOF'
#!/bin/sh
# 写入 boot 分区 uEnv.txt
[ -f /boot/uEnv.txt ] || mount /boot 2>/dev/null
[ -f /boot/uEnv.txt ] || exit 0
grep -q 'mitigations=off' /boot/uEnv.txt && exit 0

cp -f /boot/uEnv.txt /boot/uEnv.txt.bak 2>/dev/null
sed -i 's/\r$//' /boot/uEnv.txt

if grep -q '^APPEND=' /boot/uEnv.txt; then
	sed -i '/^APPEND=/ s/$/ mitigations=off/' /boot/uEnv.txt
	sync
	logger -t n1-tuning "mitigations=off 已写入 /boot/uEnv.txt，重启后生效"
fi

exit 0
EOF

chmod 755 files/etc/uci-defaults/99-mitigations-off

cat > files/etc/uci-defaults/99-hold-core-packages <<'EOF'
#!/bin/sh
# apk 无 hold 命令：改写 world 为 名字=版本 固定内置版本
world=/etc/apk/world
db=/lib/apk/db/installed
[ -f "$world" ] && [ -f "$db" ] || exit 0

pkgver() {
	awk -v p="$1" '
		/^P:/ { n = substr($0, 3) }
		/^V:/ { if (n == p) { print substr($0, 3); exit } }
	' "$db"
}

for pkg in dnsmasq-full firewall4 luci-app-firewall; do
	grep -qx "$pkg" "$world" || continue
	ver="$(pkgver "$pkg")"
	case "$ver" in ''|*[!A-Za-z0-9.+_~-]*) continue ;; esac
	sed -i "s|^$pkg$|$pkg=$ver|" "$world"
done

exit 0
EOF

chmod 755 files/etc/uci-defaults/99-hold-core-packages

cat > files/etc/uci-defaults/99-system-ntp <<'EOF'
#!/bin/sh
# 国内源，不用 DHCP 广播 NTP
uci -q set system.ntp.use_dhcp='0'
uci -q delete system.ntp.server
for s in ntp.ntsc.ac.cn cn.ntp.org.cn ntp.aliyun.com ntp.tencent.com time.cloudflare.com; do
	uci -q del_list system.ntp.server="$s"
	uci -q add_list system.ntp.server="$s"
done
uci -q commit system
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-system-ntp

cat > files/etc/uci-defaults/99-system-logsize <<'EOF'
#!/bin/sh
if uci -q get system.@system[0] >/dev/null 2>&1; then
	uci -q set system.@system[0].log_size='128'
	uci -q set system.@system[0].conloglevel='1'
	uci -q set system.@system[0].cronloglevel='7'
	uci -q set system.@system[0].timezone='CST-8'
	uci -q set system.@system[0].zonename='Asia/Shanghai'
	uci -q set system.@system[0].clock_hourcycle='h23'
	uci -q commit system
fi
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-system-logsize

cat > files/etc/uci-defaults/99-openssh-sshd-user <<'EOF'
#!/bin/sh
# privilege separation 用户兜底
grep -q '^sshd:' /etc/passwd || echo 'sshd:x:22:22:sshd:/var/run/sshd:/bin/false' >> /etc/passwd
grep -q '^sshd:' /etc/group  || echo 'sshd:x:22:' >> /etc/group
grep -q '^sshd:' /etc/shadow || echo 'sshd:x:0:0:99999:7:::' >> /etc/shadow
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-openssh-sshd-user

# busybox 适配版：去掉 dircolors 与 /etc/bashrc 引用
mkdir -p files/root
cat > files/root/.bashrc <<'EOF'
alias rm='rm -i'
alias cp='cp -i'
alias mv='mv -i'

alias ls='ls --color=auto'
alias ll='ls -l --color=auto'
EOF

cat > files/root/.bash_profile <<'EOF'
[ -f ~/.bashrc ] && . ~/.bashrc
EOF

cat > files/etc/uci-defaults/99-root-shell-bash <<'EOF'
#!/bin/sh
if [ -x /bin/bash ] && ! grep -q '^root:.*:/bin/bash$' /etc/passwd; then
	sed -i 's|^\(root:.*:\)[^:]*$|\1/bin/bash|' /etc/passwd
fi
exit 0
EOF

chmod 755 files/etc/uci-defaults/99-root-shell-bash

cat > files/etc/hotplug.d/net/01-maximize_nic_rx_tx_buffers <<'EOF'
#!/bin/sh
[ "$ACTION" = "add" ] || exit 0
[ -z "$DEVICENAME" ] && exit 0
case "$DEVICENAME" in eth0|wlan*) exit 0 ;; esac

command -v ethtool >/dev/null 2>&1 || exit 0

NIC="$DEVICENAME"
[ ! -d "/sys/class/net/$NIC/device" ] && exit 0
[ "$(cat "/sys/class/net/$NIC/type" 2>/dev/null)" != "1" ] && exit 0

ETHTOOL_G="$(ethtool -g "$NIC" 2>/dev/null)"
[ -z "$ETHTOOL_G" ] && exit 0

RX_MAX="$(printf '%s\n' "$ETHTOOL_G" | awk '/Pre-set maximums:/{s=1;next} /Current hardware settings:/{s=0} s && /^RX:/{print $2; exit}')"
TX_MAX="$(printf '%s\n' "$ETHTOOL_G" | awk '/Pre-set maximums:/{s=1;next} /Current hardware settings:/{s=0} s && /^TX:/{print $2; exit}')"
RX_CUR="$(printf '%s\n' "$ETHTOOL_G" | awk '/Current hardware settings:/{s=1;next} s && /^RX:/{print $2; exit}')"
TX_CUR="$(printf '%s\n' "$ETHTOOL_G" | awk '/Current hardware settings:/{s=1;next} s && /^TX:/{print $2; exit}')"

set --
if [ -n "$RX_MAX" ] && [ "$RX_MAX" != "0" ] && [ "${RX_CUR:-0}" -lt "$RX_MAX" ] 2>/dev/null; then
    set -- "$@" rx "$RX_MAX"
fi
if [ -n "$TX_MAX" ] && [ "$TX_MAX" != "0" ] && [ "${TX_CUR:-0}" -lt "$TX_MAX" ] 2>/dev/null; then
    set -- "$@" tx "$TX_MAX"
fi
[ $# -gt 0 ] && ethtool -G "$NIC" "$@" 2>/dev/null

if ethtool -c "$NIC" 2>/dev/null | grep -q "Adaptive RX:"; then
    ethtool -C "$NIC" adaptive-rx on adaptive-tx on >/dev/null 2>&1
fi

# Tailscale/WireGuard UDP GRO 转发优化
ethtool -K "$NIC" rx-udp-gro-forwarding on rx-gro-list off >/dev/null 2>&1 || true

logger -t net-buffer "Maximized ring buffers for $NIC"
EOF

chmod 755 files/etc/hotplug.d/net/01-maximize_nic_rx_tx_buffers
log "运行时优化文件写入成功"

# ---------------------------------------------------------------------------
# 7/9 应用包内补丁
# ---------------------------------------------------------------------------
oxidns_init="$(find package/luci-app-oxidns -path '*/etc/init.d/oxidns' 2>/dev/null | head -n1 || true)"
if [ -n "$oxidns_init" ] && [ -f "$oxidns_init" ]; then
    if ! grep -q 'procd_set_param limits nofile=' "$oxidns_init"; then
        sed -i '/procd_set_param respawn/a \\tprocd_set_param limits nofile="65535 65535"' "$oxidns_init"
    fi
    if grep -q 'procd_set_param limits nofile="65535 65535"' "$oxidns_init"; then
        log "oxidns nofile 上限已调整为 65535"
    else
        log "WARN: oxidns nofile 上限补丁未生效"
    fi
    # SIGTERM 后须等进行中的规则 reload 收尾（AdRules 约 8s），procd 默认 5s 必被 SIGKILL
    if ! grep -q 'procd_set_param term_timeout ' "$oxidns_init"; then
        sed -i '/procd_set_param respawn/a \\tprocd_set_param term_timeout 15' "$oxidns_init"
    fi
    if grep -q 'procd_set_param term_timeout 15' "$oxidns_init"; then
        log "oxidns term_timeout 已调整为 15s"
    else
        log "WARN: oxidns term_timeout 补丁未生效"
    fi
    # oxidns 1.7.1 不处理 SIGHUP：procd 信号 reload 会直接终止进程，改为完整 restart
    if grep -q '^[[:space:]]*procd_send_signal oxidns[[:space:]]*$' "$oxidns_init"; then
        sed -i 's/^[[:space:]]*procd_send_signal oxidns[[:space:]]*$/\trestart/' "$oxidns_init"
    fi
    if grep -A1 '^[[:space:]]*reload_service()' "$oxidns_init" | grep -q '^[[:space:]]*restart[[:space:]]*$'; then
        log "oxidns reload 已改为 restart"
    else
        log "WARN: oxidns reload 补丁未生效"
    fi
else
    log "WARN: 未找到 oxidns init 脚本，跳过 nofile / term_timeout / reload 调整"
fi

p2_xray_lua="$(find package/passwall2 -name util_xray.lua 2>/dev/null | head -n1 || true)"
if [ -n "$p2_xray_lua" ] && [ -f "$p2_xray_lua" ]; then
    python3 - "$p2_xray_lua" <<'PYEOF'
import sys
path = sys.argv[1]
with open(path, 'r', encoding='utf-8') as f:
    s = f.read()

old1 = '\t\t\tsniffing = {\n\t\t\t\tenabled = xray_settings.sniffing_override_dest == "1" or node.protocol == "_shunt"\n\t\t\t}'
new1 = '\t\t\tsniffing = {\n\t\t\t\tenabled = (node ~= nil and node.protocol == "_shunt")\n\t\t\t}'
if old1 in s:
    s = s.replace(old1, new1, 1)

old2 = (
    '\t\t\tif #domain > 0 then\n'
    '\t\t\t\ttable.insert(dns.servers, 1, {\n'
    '\t\t\t\t\ttag = "dns-in-vpslist",\n'
    '\t\t\t\t\taddress = "localhost",\n'
    '\t\t\t\t\tdomains = domain,\n'
    '\t\t\t\t\tfinalQuery = true,\n'
    '\t\t\t\t\tdisableCache = false,\n'
    '\t\t\t\t\tserveStale = true,\n'
    '\t\t\t\t})'
)
new2 = (
    '\t\t\tif #domain > 0 then\n'
    '\t\t\t\tlocal _dm_port = tonumber(sys.exec("uci -q get dhcp.@dnsmasq[0].port")) or 53\n'
    '\t\t\t\tlocal _vps_dns = {\n'
    '\t\t\t\t\ttag = "dns-in-vpslist",\n'
    '\t\t\t\t\taddress = (_dm_port ~= 53 and _dm_port > 0) and "udp+local://127.0.0.1" or "localhost",\n'
    '\t\t\t\t\tport = (_dm_port ~= 53 and _dm_port > 0) and _dm_port or nil,\n'
    '\t\t\t\t\tdomains = domain,\n'
    '\t\t\t\t\tfinalQuery = true,\n'
    '\t\t\t\t\tdisableCache = false,\n'
    '\t\t\t\t\tserveStale = true,\n'
    '\t\t\t\t}\n'
    '\t\t\t\ttable.insert(dns.servers, 1, _vps_dns)'
)
if old2 in s:
    s = s.replace(old2, new2, 1)

old3 = '\tif #dns.servers == 0 or not has_default_server == "0" then\n\t\ttable.insert(dns.servers, 1, {\n\t\t\ttag = "local",\n\t\t\taddress = "localhost"\n\t\t})\n\tend'
new3 = '\tif #dns.servers == 0 or not has_default_server == "0" then\n\t\ttable.insert(dns.servers, 1, {\n\t\t\ttag = "local",\n\t\t\taddress = "localhost"\n\t\t})\n\t\tlocal _dm_port = tonumber(sys.exec("uci -q get dhcp.@dnsmasq[0].port")) or 53\n\t\tif node and node.address and node.address:match("[a-zA-Z]$") and _dm_port ~= 53 and _dm_port > 0 then\n\t\t\ttable.insert(dns.servers, 1, {\n\t\t\t\ttag = "dns-in-vpslist",\n\t\t\t\taddress = "udp+local://127.0.0.1",\n\t\t\t\tport = _dm_port,\n\t\t\t\tdomains = { "full:" .. node.address:lower() },\n\t\t\t\tfinalQuery = true,\n\t\t\t\tdisableCache = false,\n\t\t\t\tserveStale = true,\n\t\t\t})\n\t\tend\n\tend'
if old3 in s:
    s = s.replace(old3, new3, 1)

with open(path, 'w', encoding='utf-8') as f:
    f.write(s)
PYEOF
    if grep -q 'enabled = (node ~= nil and node.protocol == "_shunt")' "$p2_xray_lua" && grep -q 'udp+local://127.0.0.1' "$p2_xray_lua"; then
        log "passwall2 util_xray.lua 补丁已应用（关闭二跳重复嗅探 + dns-in-vpslist 走 dnsmasq 端口）"
    else
        log "WARN: passwall2 util_xray.lua 补丁未完全命中（上游漂移）"
    fi
else
    log "WARN: 未找到 passwall2 util_xray.lua，跳过补丁"
fi
log "补丁应用完成"

# ---------------------------------------------------------------------------
# 8/9 重建 feed 索引
# ---------------------------------------------------------------------------
log "重建 feed 索引 ..."
./scripts/feeds update -i
log "feed 索引重建完成"

# ---------------------------------------------------------------------------
# 9/9 清理
# ---------------------------------------------------------------------------
rm -rf clone
log "diy.sh 执行完成"
