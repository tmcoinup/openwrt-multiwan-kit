#!/bin/sh


for id in $(seq 101 122)
do

    DEV="wan$id"
    TABLE="$id"


    # 接口是否存在
    if ! ip link show "$DEV" >/dev/null 2>&1
    then
        continue
    fi


    # 获取默认网关
    GW=$(ip route show dev $DEV | awk '/default/ {print $3}')


    # 没有网关，跳过
    if [ -z "$GW" ]
    then
        continue
    fi


    # 清空旧路由
    ip route flush table $TABLE


    # 添加直连网段
    NET=$(ip route show dev $DEV | awk '/proto kernel/ {print $1}')


    if [ -n "$NET" ]
    then
        ip route add $NET dev $DEV table $TABLE
    fi


    # 添加默认路由
    ip route add default via $GW dev $DEV table $TABLE


done
