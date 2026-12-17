#!/bin/sh

/etc/fiio_config/usrdata_cfg_check.sh &
/usr/project/switch_usb.sh 0 &  # 开机切换到X2000烧录模式
echo 0 > /proc/sys/kernel/printk    # 关闭内核日志，解决wifi和u盘插入影响到pmw灯闪烁的问题
cp -f /usr/project/config/zlog_player.conf /usr/data/fiio/log/ # 将日志配置每次都拷贝一次(出货固件时，日本配置会再关闭Debug等级)
cp -f /usr/project/config/zlog_ui.conf /usr/data/fiio/log/ # 将日志配置每次都拷贝一次(出货固件时，日本配置会再关闭Debug等级)
rm -f /usr/data/fiio/ota_patch.json
rm -f /usr/data/fiio/ota_upgrade
rm -f /usr/data/fiio/ota_url
rm -f /usr/data/fiio/bt_state

COREDUMP_FLAG="0"
if [ -f "/etc/product_version/version.in" ]; then
    echo "========SYS INFO=========="
    cat /etc/product_version/version.in
    echo "========SYS INFO=========="

    BUILD_TYPE=$(grep "^BUILD_TYPE=" /etc/product_version/version.in | cut -d'=' -f2 | tr -d '\r')
    echo "BUILD_TYPE = $BUILD_TYPE"
    if [ "$BUILD_TYPE" = "debug" ]; then
        COREDUMP_FLAG="1"
        echo 0 > /proc/sys/kernel/randomize_va_space
        echo 7 > /proc/sys/kernel/printk 
    fi
fi

if [ "$COREDUMP_FLAG" == "1" ]; then
    echo "set core dump"
    # 启用 core dump 生成
    ulimit -c unlimited

    # 设置 core dump 文件保存路径
    echo "/usr/data/fiio/log/core.%e.%t" | tee /proc/sys/kernel/core_pattern
fi

# 设置LD_LIBRARY_PATH环境变量
export LD_LIBRARY_PATH="/usr/lib:/usr/lib/pulseaudio/:/usr/data/lib:/usr/data/lib/ffmpeg"

APP_CARD=/tmp/sdcard
APP_REQUEST_DIR=/run/fiio-apps
APP_REQUEST=$APP_REQUEST_DIR/launch
APP_LOG=/usr/data/fiio/log/process_failed.txt

PLAYER_BINARY=mq_player
if [ "$COREDUMP_FLAG" = "1" ]; then
    PLAYER_BINARY=/usr/data/mq_player
fi

if mkdir -p -m 0700 "$APP_REQUEST_DIR"; then
    rmdir "$APP_REQUEST" 2>/dev/null
    rm -f "$APP_REQUEST"
fi

start_fiio() {
    local startup_reason=${1:-boot}
    if [ "$COREDUMP_FLAG" = "1" ]; then
        # 调试固件单独记录堆损坏等 stderr 信息，给 core 留出写盘时间。
        FIIO_UI_STARTUP_REASON="$startup_reason" MALLOC_CHECK_=3 /usr/data/mq_ui 2>/usr/data/fiio/log/mq_ui_stderr.log &
        PID_UI=$!
        sleep 2
        MALLOC_CHECK_=3 "$PLAYER_BINARY" 2>/usr/data/fiio/log/mq_player_stderr.log &
        PID_PLAYER=$!
        ( sleep 6; cmd_watchdog start 60000; sleep 6; cmd_watchdog start 60000 ) &
    else
        FIIO_UI_STARTUP_REASON="$startup_reason" mq_ui &
        PID_UI=$!
        sleep 2
        "$PLAYER_BINARY" &
        PID_PLAYER=$!
    fi
}

stop_fiio() {
    if [ "$1" = "handover" ]; then
        kill -TERM "$PID_PLAYER" "$PID_UI" 2>/dev/null
        for check in 1 2 3 4 5 6 7 8 9 10; do
            if ! kill -0 "$PID_PLAYER" 2>/dev/null && ! kill -0 "$PID_UI" 2>/dev/null; then
                break
            fi
            usleep 50000
        done
    fi

    kill -KILL "$PID_PLAYER" "$PID_UI" 2>/dev/null
    wait "$PID_PLAYER" 2>/dev/null
    wait "$PID_UI" 2>/dev/null
    killall -9 udhcpc wpa_supplicant curl wget bluetoothd bluealsa brcm_patchram_plus 2>/dev/null
}

third_party_ready() {
    mountpoint -q "$APP_CARD" &&
        [ "$(cd "$app_dir" && pwd -P)" = "$app_dir" ] &&
        [ -f "$app_binary" ] && [ ! -L "$app_binary" ] && [ -x "$app_binary" ]
}

run_third_party_app() {
    local app_audio_mode=
    local app_power_manage=
    local app_long_press_exit=
    if ! {
        IFS= read -r app_binary &&
            { IFS= read -r app_audio_mode || [ -z "$app_audio_mode" ]; } &&
            { IFS= read -r app_power_manage || [ -z "$app_power_manage" ]; } &&
            { IFS= read -r app_long_press_exit || [ -z "$app_long_press_exit" ]; }
    } < "$APP_REQUEST"; then
        rm -f "$APP_REQUEST"
        return
    fi
    case "$app_audio_mode" in
        ''|self) app_audio_mode=self ;;
        managed) ;;
        *)
            rm -f "$APP_REQUEST"
            echo "Invalid third-party audio mode" >&2
            return
            ;;
    esac
    case "$app_long_press_exit" in
        ''|y) app_long_press_exit=y ;;
        n) ;;
        *)
            rm -f "$APP_REQUEST"
            echo "Invalid third-party long-press exit mode" >&2
            return
            ;;
    esac
    case "$app_power_manage" in
        ''|y) app_power_manage=y ;;
        n) ;;
        *)
            rm -f "$APP_REQUEST"
            echo "Invalid third-party power management mode" >&2
            return
            ;;
    esac
    case "$app_binary" in
        "$APP_CARD"/*) ;;
        *)
            rm -f "$APP_REQUEST"
            echo "Invalid third-party executable path" >&2
            return
            ;;
    esac
    app_dir=${app_binary%/*}
    sleep 1
    if ! third_party_ready; then
        rm -f "$APP_REQUEST"
        echo "Third-party app is unavailable: $app_binary" >&2
        return
    fi

    cmd_watchdog feed
    stop_fiio handover
    rm -f "$APP_REQUEST"

    cmd_watchdog feed
    (
        third_party_ready && cd "$app_dir" || exit 1
        exec "$PLAYER_BINARY" --app "./${app_binary##*/}" \
            "$app_audio_mode" "$app_power_manage" "$app_long_press_exit"
    ) 2>> "$APP_LOG" &
    app_pid=$!
    while kill -0 "$app_pid" 2>/dev/null; do
        cmd_watchdog feed
        sleep 1
    done
    wait "$app_pid"
    app_status=$?
    echo "$(date) - Third-party app exited ($app_status)" >> "$APP_LOG"

    cmd_watchdog feed
    start_fiio third_party_return
}

wait_for_app_request() {
    local checks_left=$1
    while [ "$checks_left" -gt 0 ] && [ ! -f "$APP_REQUEST" ]; do
        usleep 100000
        checks_left=$((checks_left - 1))
    done
}

start_fiio

if [ "$BUILD_TYPE" = "debug" ]; then
    cat "/proc/$PID_PLAYER/maps" >> /usr/data/fiio/log/mq_player_maps
    cat "/proc/$PID_UI/maps" >> /usr/data/fiio/log/mq_ui_maps
fi

wait_for_app_request 30
while true; do
    if [ -f "$APP_REQUEST" ]; then
        run_third_party_app
    fi

    failed_process=
    if ! kill -0 "$PID_UI" 2>/dev/null; then
        failed_process=mq_ui
        echo 0 > /sys/bus/platform/drivers/pwm-backlight/backlight/backlight/backlight/brightness
    elif ! kill -0 "$PID_PLAYER" 2>/dev/null; then
        failed_process=mq_player
    fi

    if [ -n "$failed_process" ]; then
        echo "$(date) - $failed_process Restarting" >> /usr/data/fiio/log/process_failed.txt
        stop_fiio crash
        if [ "$COREDUMP_FLAG" = "1" ]; then
            exit 0
        fi
        start_fiio
    fi
    wait_for_app_request 10
done
