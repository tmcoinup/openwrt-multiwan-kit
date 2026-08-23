#!/bin/sh
# shellcheck shell=dash disable=SC2034

# 运行态读取和主动探测单独拆分，测试时可替换 ubus/jsonfilter/ping。

MW_UBUS_BIN="${MW_UBUS_BIN:-/bin/ubus}"
MW_JSONFILTER_BIN="${MW_JSONFILTER_BIN:-/usr/bin/jsonfilter}"
MW_PING_BIN="${MW_PING_BIN:-/bin/ping}"
MW_SYS_CLASS_NET="${MW_SYS_CLASS_NET:-/sys/class/net}"

mw_parse_filtered() {
	local filtered="$1"
	local assignment key value old_ifs

	MW_UP=''
	MW_PENDING=''
	MW_DEVICE=''
	MW_FALLBACK_DEVICE=''
	MW_IP=''
	MW_MASK=''
	MW_GATEWAY=''

	old_ifs=$IFS
	IFS=';'
	for assignment in $filtered; do
		while [ "${assignment# }" != "$assignment" ]; do assignment=${assignment# }; done
		assignment=${assignment#export }
		key=${assignment%%=*}
		value=${assignment#*=}
		case "$value" in \'*) value=${value#\'}; value=${value%\'} ;; esac
		case "$key" in
			J_UP) MW_UP="$value" ;;
			J_PENDING) MW_PENDING="$value" ;;
			J_DEVICE) MW_DEVICE="$value" ;;
			J_FALLBACK_DEVICE) MW_FALLBACK_DEVICE="$value" ;;
			J_IP) MW_IP="$value" ;;
			J_MASK) MW_MASK="$value" ;;
			J_GATEWAY) MW_GATEWAY="$value" ;;
		esac
	done
	IFS=$old_ifs
}

# 一次抓取接口快照。任何解析异常都返回失败，调用方必须失败关闭，
# 即不能把“读取状态失败”误认为“网络失败”并重启接口。
mw_read_snapshot() {
	local filtered

	# 一个 jsonfilter 进程提取全部字段；不 eval 其 export 文本，只做固定键解析。
	# jsonfilter 在某些可选字段缺失时会输出已有字段但返回非零；只要输出非空，
	# 后续固定键解析仍然安全，不能把正常 NO_IP 误判成 UNKNOWN。
	filtered=$("$MW_UBUS_BIN" call "network.interface.$MW_IFACE" status 2>/dev/null | "$MW_JSONFILTER_BIN" \
		-e 'J_UP=@.up' \
		-e 'J_PENDING=@.pending' \
		-e 'J_DEVICE=@.l3_device' \
		-e 'J_FALLBACK_DEVICE=@.device' \
		-e 'J_IP=@["ipv4-address"][0].address' \
		-e 'J_MASK=@["ipv4-address"][0].mask' \
		-e 'J_GATEWAY=@.route[@.target="0.0.0.0" && @.mask=0].nexthop' \
		2>/dev/null) || true
	[ -n "$filtered" ] || return 1

	mw_parse_filtered "$filtered"
	[ -n "$MW_DEVICE" ] || MW_DEVICE="$MW_FALLBACK_DEVICE"

	case "$MW_UP" in 1|true) MW_UP='true' ;; 0|false) MW_UP='false' ;; *) return 1 ;; esac
	case "$MW_PENDING" in 1|true) MW_PENDING='true' ;; 0|false) MW_PENDING='false' ;; *) MW_PENDING='unknown' ;; esac

	case "$MW_DEVICE" in
		wan10[1-9]|wan11[0-9]|wan12[0-2]) ;;
		*) return 1 ;;
	esac
	case "$MW_IP$MW_GATEWAY" in *[!0-9.]*) return 1 ;; esac
	case "$MW_MASK" in ''|*[!0-9]*) [ -z "$MW_IP" ] || return 1 ;; esac
	[ -z "$MW_MASK" ] || { [ "$MW_MASK" -ge 0 ] && [ "$MW_MASK" -le 32 ]; } || return 1

	return 0
}

mw_carrier_is_up() {
	local carrier_file="$MW_SYS_CLASS_NET/$MW_DEVICE/carrier"
	local carrier

	[ -r "$carrier_file" ] || return 1
	IFS= read -r carrier < "$carrier_file" || return 1
	[ "$carrier" = '1' ]
}

# 当前固件没有 arping/timeout；网关已实测响应 ICMP，因此使用绑定设备的
# BusyBox ping。-I 很关键，否则重叠的 192.168.30.0/24 会选错 WAN。
mw_probe_gateway() {
	[ -n "$MW_GATEWAY" ] || return 1
	"$MW_PING_BIN" -4 -I "$MW_DEVICE" -c 1 \
		-W "$MW_PROBE_TIMEOUT" -w "$((MW_PROBE_TIMEOUT + 1))" \
		-q "$MW_GATEWAY" >/dev/null 2>&1
}
