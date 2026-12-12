#!/usr/bin/env bash

# 若被用 sh（dash）執行，自動改用 bash 重新執行
[ -n "$BASH_VERSION" ] || exec bash "$0" "$@"

export LC_ALL=C

# ------------------------------ 設定 ---------------------------------
CHIP=gpiochip0
LEDS=(24 23 22 27 17)           # 5 顆 LED（由左到右）
SLOT_MS=${SLOT_MS:-800}         # 一個和弦（原曲一拍）的長度，毫秒（800 = 全曲約 60 秒）
PWM_SYSFS=${PWM_SYSFS:-/sys/class/pwm}
STOP_CMD="sudo pkill -f '^bash .*Project\.sh'"

# ------------------------------ 檢查 ---------------------------------
ACTION=${1:-play} REQ_MODE=""
case $ACTION in
    play|test) ;;
    1|2)       REQ_MODE=$ACTION ACTION=play ;;
    *)  echo "用法： $0 [1|2|test]"
        echo "  1 = 單聲部、2 = 雙聲部、test = 接線測試；不加參數會在開始前詢問模式"
        exit 1 ;;
esac
if (( BASH_VERSINFO[0] < 5 )); then
    echo "需要 bash 5 以上版本"; exit 1
fi
if ! command -v gpioset >/dev/null 2>&1; then
    echo "找不到 gpioset，請先執行： sudo apt install gpiod"; exit 1
fi
if ! gpioset --help 2>&1 | grep -q -- '--toggle'; then
    echo "需要 libgpiod v2 版的 gpioset（要有 -t / --toggle 參數）"; exit 1
fi
# 10# 強制十進位（避免 0800 這種開頭是 0 的數字被當成八進位）
if ! [[ $SLOT_MS =~ ^[0-9]{1,5}$ ]] || (( 10#$SLOT_MS < 450 || 10#$SLOT_MS > 3000 )); then
    echo "SLOT_MS 必須是 450 ~ 3000 之間的整數"; exit 1
fi
SLOT_MS=$(( 10#$SLOT_MS ))
TICK_US=$(( SLOT_MS * 1000 / 8 ))        # 1 個和弦 = 8 tick
LATE_MAX=$(( TICK_US * 3 / 10 ))         # 慢超過這麼多就重新對齊節拍（800 時 = 30 毫秒，比最短的音短）
MAX_SLEEP=$(( 16 * TICK_US + 1000000 ))  # 最長的等待 + 1 秒，超過就當作系統時間被校時跳動

# ---------------------------- 單一執行 -------------------------------
# 同時只能有一個 Project.sh 在控制 LED 和蜂鳴器（例如 SSH 斷線後舊的還在背景播放）
# 鎖在 GPIO 晶片上：不管是哪一份複本、有沒有用 sudo，都會互相擋住
if   [[ -r /dev/$CHIP ]]; then LOCK_SRC=/dev/$CHIP
elif [[ -r $0 ]];         then LOCK_SRC=$0
else                           LOCK_SRC=/dev/null      # 沒東西可鎖：只開一個空的 fd，不上鎖
fi
exec {LOCK_FD}<"$LOCK_SRC"
if [[ $LOCK_SRC != /dev/null ]] && command -v flock >/dev/null 2>&1 && ! flock -n "$LOCK_FD"; then
    echo "另一個 Project.sh 正在執行中（可能是 SSH 斷線前啟動、還在背景播放的那個，"
    echo "播完約 1 分鐘後會自己結束並關燈）。"
    echo "  要立刻停止它：回到那個視窗按 Ctrl+C，或執行： $STOP_CMD"
    exit 1
fi

# 把計時誤差 (timer slack) 從預設 50 微秒降到 1 奈秒（失敗也沒關係）
{ echo 1 > "/proc/$BASHPID/timerslack_ns"; } 2>/dev/null

# ---------------------------- 演奏模式 -------------------------------
MODE=2                          # 1 = 單聲部、2 = 雙聲部
MODE_TAG=("" "單聲部" "雙聲部")
KEYS=0                          # 1 = 等下一個音的時候順便讀鍵盤（只在演奏中）
SHOW_TAG=0                      # 1 = 狀態列顯示目前模式（只在演奏中）
BI=0 BON=0                      # 伴奏播到第幾個音、那個音是不是正在響（切換模式時要用）
CUR_M="" CUR_B="" CUR_MASK=0    # 狀態列目前顯示的主旋律、伴奏、LED
NOBASS_SAID=0

# 標準輸入是終端機、而且程式在前景執行（不是加 & 丟到背景）時，才讀鍵盤、改終端機設定
is_foreground() {
    local s f
    { s=$(< "/proc/$$/stat"); } 2>/dev/null || return 1
    s=${s##*) }                     # 去掉開頭的「pid (程式名稱) 」
    read -r -a f <<< "$s"           # f[2] = 自己的行程群組，f[5] = 終端機前景的行程群組
    [[ -n ${f[5]} && ${f[2]} == "${f[5]}" ]]
}
TTY_OK=0
if [[ -t 0 ]] && command -v stty >/dev/null 2>&1 && is_foreground; then
    TTY_OK=1
fi

# ---------------------------- 計時工具 -------------------------------
# 用 bash 內建的 read -t 當 sleep，不必每次都開新程序，時間比較準
exec {SLEEP_FD}<> <(:)

# 系統時間 (EPOCHREALTIME) 可能在播放中被網路校時「跳」一下（Pi 沒有電池時鐘，常發生）；
# /proc/uptime（開機後經過的時間）不會跳，拿它對照，偵測到跳動就扣掉，節拍不受影響。
CLK_OFF=0 LAST_W="" LAST_U=""
now_us() {                                          # 現在時間（微秒，已扣掉校時跳動）
    local w1 w2 u d try
    for (( try = 0; try < 3; try++ )); do
        w1=${EPOCHREALTIME//[!0-9]/}
        if ! { read -r u _ < /proc/uptime; } 2>/dev/null || [[ $u != +([0-9]).[0-9][0-9] ]]; then
            u=""; break                             # 讀不到 uptime：不做校時補償
        fi
        w2=${EPOCHREALTIME//[!0-9]/}
        (( w2 - w1 >= 0 && w2 - w1 < 20000 )) && break   # 兩次讀取之間沒被耽擱、沒跳動，對照才準
        u=""; w1=$w2
    done
    if [[ -n $u ]]; then
        u=$(( 10#${u/./} * 10000 ))                 # 百分之一秒 -> 微秒
        if [[ -n $LAST_W ]]; then
            d=$(( (w1 - LAST_W) - (u - LAST_U) ))   # 系統時間比開機時間多走（或少走）了多少
            (( d > 50000 || d < -50000 )) && CLK_OFF=$(( CLK_OFF + d ))
        fi
        LAST_W=$w1 LAST_U=$u w1=$w2
    fi
    NOW=$(( w1 - CLK_OFF ))
}

sleep_until() {                                     # 睡到指定時間（微秒）；演奏中順便讀鍵盤
    local rem secs key rc
    while :; do                                     # 被按鍵或訊號提早叫醒就再睡
        now_us
        rem=$(( $1 - NOW ))
        (( rem > 0 )) || return 0
        (( rem > MAX_SLEEP )) && rem=$MAX_SLEEP     # 防止系統時間往回跳時卡住
        printf -v secs '%d.%06d' $(( rem / 1000000 )) $(( rem % 1000000 ))
        if (( KEYS )); then
            read -rsn1 -t "$secs" key; rc=$?
            if (( rc == 0 )); then on_key "$key"; continue; fi
            (( rc > 128 )) || KEYS=0                # 不是逾時而是讀不到（終端機斷線）：不再讀鍵盤
        else
            read -r -t "$secs" -u "$SLEEP_FD" key
        fi
        (( rem == MAX_SLEEP )) && return 0
    done
}

snooze() { now_us; sleep_until $(( NOW + $1 * 1000 )); }   # 睡 N 毫秒

# ---------------------------- 聲部狀態 -------------------------------
# 聲部 0 = 主旋律（第一顆蜂鳴器，PWM 通道 0），聲部 1 = 伴奏（第二顆蜂鳴器，PWM 通道 1）
V_MODE=(off off)         # hw = 硬體 PWM 可以發聲、off = 不能用
V_DIR=("" "")            # 硬體 PWM 的控制目錄，例如 /sys/class/pwm/pwmchip0/pwm1
V_PIN=("" "")            # 顯示用的腳位
V_DESC=("" "")           # 顯示用的腳位說明
BASS_WHY=""              # 伴奏不能用的原因：nopwm / open
BASS_FAIL=""
PIN_GUESS=0              # 1 = 沒有 pinctrl 可查，腳位是用猜的

# ---------------------------- LED 控制 -------------------------------
# 一條 GPIO 同時只能被一個程序佔用，所以每次換 LED 狀態都要
# 先結束舊的 gpioset、等它釋放腳位，再開新的。
HOLD_PID=""      # 負責 LED 的 gpioset
HOLD_STATE=""

stop_proc() {
    [[ -n $1 ]] || return 0
    kill -KILL "$1" 2>/dev/null
    wait "$1" 2>/dev/null
    return 0
}

leds() {         # leds <位元遮罩>：第 i 個位元 = 第 i 顆 LED
    local mask=$1 i args=()
    for i in "${!LEDS[@]}"; do
        args+=( "${LEDS[i]}=$(( (mask >> i) & 1 ))" )
    done
    [[ "${args[*]}" == "$HOLD_STATE" && -n $HOLD_PID ]] && return 0
    stop_proc "$HOLD_PID"
    gpioset -c "$CHIP" "${args[@]}" {LOCK_FD}<&- &      # 子程序不繼承執行鎖
    HOLD_PID=$!
    HOLD_STATE="${args[*]}"
}

all_off() {
    gpioset -c "$CHIP" -t0 "${LEDS[@]/%/=0}" 2>/dev/null
}

# ---------------------------- 硬體 PWM -------------------------------
# 寫 sysfs 檔案用的是 bash 內建的 printf，不會開新程序
pwm_w() { { printf '%s' "$3" > "$1/$2"; } 2>/dev/null; }   # pwm_w <目錄> <檔名> <值>

pwm_open() {     # pwm_open <pwmchip 目錄> <通道編號>，成功時 REPLY = 控制目錄
    local dir=$1/pwm$2 i
    if [[ ! -d $dir ]]; then
        { printf '%s' "$2" > "$1/export"; } 2>/dev/null
    fi
    for (( i = 0; i < 150; i++ )); do            # 等系統開好檔案權限（通常 30 毫秒內）
        [[ -w $dir/period && -w $dir/duty_cycle && -w $dir/enable ]] && break
        snooze 20
    done
    # 上次若被強制結束，可能還在響：先把工作週期歸 0（剛 export 時會失敗，沒關係）
    pwm_w "$dir" duty_cycle 0
    # 再設週期 -> 工作週期 0（靜音）-> 開啟
    pwm_w "$dir" period 2272727 && pwm_w "$dir" duty_cycle 0 && pwm_w "$dir" enable 1 || return 1
    REPLY=$dir
}

pwm_close() {    # pwm_close <控制目錄>
    [[ -n $1 ]] || return 0
    pwm_w "$1" duty_cycle 0
    pwm_w "$1" enable 0
}

pin_desc() {     # pin_desc <GPIO> -> REPLY="GPIO18（實體第 12 腳）"
    local -A map=([12]=32 [13]=33 [18]=12 [19]=35)
    REPLY="GPIO$1（實體第 ${map[$1]:-?} 腳）"
}

is_bcm_pwm() {   # is_bcm_pwm <pwmchip 目錄>：是不是晶片內建的 PWM（Pi 3 是 3f20c000.pwm）
    local dev compat=""
    [[ -d $1 ]] || return 1
    dev=$(readlink -f "$1/device" 2>/dev/null)
    [[ -r $1/device/of_node/compatible ]] &&
        IFS= read -r -d '' compat < "$1/device/of_node/compatible"
    [[ $dev == *20c000.pwm || $compat == brcm,bcm2835-pwm ]]
}

pwm_mute_stale() {   # 上次若被 kill -9 強制結束，硬體 PWM 會一直響：先把每個通道都靜音
    local c d                            # 有執行鎖，所以這時不會有別的 Project.sh 在用 PWM
    for c in "$PWM_SYSFS"/pwmchip*; do
        is_bcm_pwm "$c" || continue
        for d in "$c"/pwm[0-9]*; do
            [[ -d $d ]] && pwm_w "$d" duty_cycle 0
        done
    done
}

CFG_FILES=(/boot/firmware/config.txt /boot/config.txt)
cfg_has_2chan() { grep -qsE '^[[:space:]]*dtoverlay=pwm-2chan' "${CFG_FILES[@]}"; }
cfg_has_1chan() { grep -qsE '^[[:space:]]*dtoverlay=pwm([^-_[:alnum:]]|$)' "${CFG_FILES[@]}"; }  # 含打成全形逗號的

no_pwm_help() {      # 主旋律沒有硬體 PWM：說明怎麼設定，然後結束
    echo
    echo "錯誤：$1，蜂鳴器無法發聲（這個版本只用硬體 PWM）。"
    if cfg_has_2chan || cfg_has_1chan; then
        echo "  config.txt 已經有 dtoverlay=pwm 的設定，但是沒有生效："
        echo "    改完有執行 sudo reboot 嗎？逗號是不是打成全形「，」？有沒有 dtparam=audio=off？"
    else
        echo "  請執行 sudo nano /boot/firmware/config.txt，在檔案最後面加上這兩行："
        echo "      dtparam=audio=off"
        echo "      dtoverlay=pwm-2chan,pin=18,func=2,pin2=19,func2=2"
        echo "  存檔後執行 sudo reboot，再執行一次 ./Project.sh test"
    fi
    exit 1
}

setup_buzzers() {    # 找出硬體 PWM：主旋律 = 通道 0（一定要有），伴奏 = 通道 1
    local c chip="" p line ch re='= PWM([01])(_([01]))?' seen=0
    local -a cpin=("" "")                # PWM 通道 -> 被設定成該通道的腳位
    for c in "$PWM_SYSFS"/pwmchip*; do
        if is_bcm_pwm "$c"; then chip=$c; break; fi
    done
    [[ -n $chip ]] || no_pwm_help "找不到硬體 PWM 晶片"
    # 找出哪些腳被 dtoverlay 設成 PWM 功能，各是哪一個通道
    if command -v pinctrl >/dev/null 2>&1; then
        for p in 18 12 19 13; do
            line=$(pinctrl get "$p" 2>/dev/null) || continue
            seen=1
            if [[ $line =~ $re ]]; then
                ch=${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}
                [[ -n ${cpin[ch]} ]] || cpin[ch]=$p
            fi
        done
    fi
    if (( !seen )); then                 # 沒有 pinctrl 可查：假設是預設的 GPIO18，
        cpin=(18 ""); PIN_GUESS=1        # config.txt 有雙通道設定才假設伴奏在 GPIO19
        cfg_has_2chan && cpin[1]=19
    fi

    # ---- 主旋律：通道 0 ----
    [[ -n ${cpin[0]} ]] || no_pwm_help "GPIO18 沒有被設定成硬體 PWM"
    pin_desc "${cpin[0]}"
    if ! pwm_open "$chip" 0; then
        echo
        if (( PIN_GUESS )); then printf '推測'; else printf '偵測到'; fi
        echo " $REPLY 已設定成硬體 PWM，但無法開啟 $chip/pwm0。"
        echo "  請再執行一次，或改用： sudo ./Project.sh"
        exit 1
    fi
    V_MODE[0]=hw V_DIR[0]=$REPLY V_PIN[0]=${cpin[0]}
    pin_desc "${V_PIN[0]}"; V_DESC[0]=$REPLY

    # ---- 伴奏：通道 1（不能用時只能單聲部，不中斷演出）----
    if [[ -z ${cpin[1]} ]]; then
        BASS_WHY=nopwm
    elif pwm_open "$chip" 1; then
        V_MODE[1]=hw V_DIR[1]=$REPLY V_PIN[1]=${cpin[1]}
        pin_desc "${V_PIN[1]}"; V_DESC[1]=$REPLY
    else
        BASS_WHY=open BASS_FAIL=$chip/pwm1
    fi
}

# ---------------------------- 發聲控制 -------------------------------
tone_on() {      # tone_on <聲部 0/1> <週期 ns>
    [[ ${V_MODE[$1]} == hw ]] || return 0
    local d=${V_DIR[$1]}
    # 工作週期平常是 0，任何週期都能直接寫；萬一失敗就先歸 0 再寫一次
    pwm_w "$d" period "$2" || { pwm_w "$d" duty_cycle 0; pwm_w "$d" period "$2"; }
    pwm_w "$d" duty_cycle $(( $2 / 2 ))         # 50% 方波 = 發聲
    pwm_w "$d" enable 1                  # 已開啟時核心不會做任何事；被關掉時自動恢復
}

tone_off() {     # tone_off <聲部 0/1>：工作週期 0 = 固定低電位 = 靜音
    [[ ${V_MODE[$1]} == hw ]] && pwm_w "${V_DIR[$1]}" duty_cycle 0
    return 0
}

note_start() { tone_on 0 "$2"; leds "$1"; }     # note_start <LED 遮罩> <週期 ns>：主旋律發聲 + 亮燈
note_stop()  { tone_off 0; leds 0; }            # 主旋律停聲 + 熄燈 = 閃一下

on_key() {       # 演奏中按鍵：1 = 單聲部、2 = 雙聲部，其他鍵不理會
    case $1 in
    1)  (( MODE == 1 )) && return 0
        MODE=1
        tone_off 1                                  # 伴奏立刻靜音（時間表照樣往前走）
        ;;
    2)  (( MODE == 2 )) && return 0
        if [[ ${V_MODE[1]} != hw ]]; then
            if (( !NOBASS_SAID )); then
                printf '\n   >> 伴奏無法使用（原因見開頭的說明），只能單聲部\n'
                NOBASS_SAID=1
                show_note "$CUR_M" "$CUR_B" "$CUR_MASK"
            fi
            return 0
        fi
        MODE=2
        (( BON )) && tone_on 1 "${N1_P[BI]}"         # 剛好在某個伴奏音的中間：立刻接上
        ;;
    *)  return 0 ;;
    esac
    printf '\n   >> 切換成 %d = %s\n' "$MODE" "${MODE_TAG[MODE]}"
    show_note "$CUR_M" "$CUR_B" "$CUR_MASK"
}

STTY_SAVE=""
cleanup() {
    trap - EXIT
    trap '' INT TERM HUP TSTP TTOU TTIN   # 收尾時忽略第二次 Ctrl+C / 斷線，確保一定關乾淨
    KEYS=0
    stop_proc "$HOLD_PID"
    local p i
    for p in $(jobs -p); do kill -KILL "$p" 2>/dev/null; done
    wait 2>/dev/null
    pwm_close "${V_DIR[0]}"
    pwm_close "${V_DIR[1]}"
    all_off
    if [[ -n $STTY_SAVE ]]; then
        for (( i = 0; i < 64; i++ )); do              # 丟掉演奏結束前多按的鍵，免得跑到命令列上
            read -rsn1 -t 0.01 p 2>/dev/null || break
        done
        stty "$STTY_SAVE" 2>/dev/null                 # 還原終端機設定（回顯、Ctrl+S 等）
    fi
    printf '\n'
}
trap cleanup EXIT
# Ctrl+C、kill、Ctrl+Z：停止並走收尾流程
trap 'trap "" INT TERM TSTP; exit 130' INT TERM TSTP
# SSH 斷線：不中斷，用當時的模式繼續播完（畫面輸出改丟掉、不再讀鍵盤）
trap 'exec >/dev/null 2>&1 </dev/null; KEYS=0 STTY_SAVE=""' HUP
# 萬一在背景讀到鍵盤：讓讀取直接失敗，不要讓程式被暫停
trap '' TTIN

# 關掉終端機的 Ctrl+S 暫停輸出功能（不小心按到會讓程式卡在印字、蜂鳴器一直響），結束時還原
if (( TTY_OK )); then
    STTY_SAVE=$(stty -g 2>/dev/null) && stty -ixon 2>/dev/null || STTY_SAVE=""
fi

# --------------------------- 音名 -> 頻率 ----------------------------
# 第 4 八度一個週期的長度（奈秒）：
#        C       C#      D       D#      E       F       F#      G       G#      A       A#      B
P4_NS=(3822256 3607730 3405243 3214122 3033727 2863457 2702743 2551050 2407871 2272727 2145169 2024770)
declare -A SEMI=([C]=0 [D]=2 [E]=4 [F]=5 [G]=7 [A]=9 [B]=11)
declare -A STEP=([C]=0 [D]=1 [E]=2 [F]=3 [G]=4 [A]=5 [B]=6)

note_info() {    # note_info F#5 -> PERIOD_NS(奈秒)、LEDI(0~4)
    local L acc oct s t d
    [[ $1 =~ ^([A-G])([#b]?)([0-9])$ ]] || return 1
    L=${BASH_REMATCH[1]} acc=${BASH_REMATCH[2]} oct=${BASH_REMATCH[3]}
    LEDI=$(( (oct * 7 + STEP[$L]) % 5 ))
    s=${SEMI[$L]}
    [[ $acc == "#" ]] && s=$(( s + 1 ))
    [[ $acc == "b" ]] && s=$(( s - 1 ))
    if   (( s > 11 )); then s=$(( s - 12 )); oct=$(( oct + 1 ))
    elif (( s < 0 ));  then s=$(( s + 12 )); oct=$(( oct - 1 )); fi
    t=${P4_NS[s]}
    if (( oct >= 4 )); then                      # 高一個八度 = 週期減半
        d=$(( 1 << (oct - 4) ))
        PERIOD_NS=$(( (t + d / 2) / d ))
    else                                         # 低一個八度 = 週期加倍
        PERIOD_NS=$(( t << (4 - oct) ))
    fi
    return 0
}

# ------------------------------ 顯示 ---------------------------------
START_US=0
show_note() {    # show_note <主旋律音名> <伴奏音名> <LED 遮罩>
    local i viz="" b=$2 tag=""
    for (( i = 0; i < ${#LEDS[@]}; i++ )); do
        if (( ($3 >> i) & 1 )); then viz+=" O"; else viz+=" ."; fi
    done
    if [[ ${V_MODE[1]} == hw ]]; then
        if (( SHOW_TAG )); then
            tag="[${MODE_TAG[MODE]}] "
            (( MODE == 1 )) && b="--"            # 單聲部：伴奏不出聲
        fi
        printf '\r   %s主旋律 %-4s  伴奏 %-4s  LED [%s ]   ' "$tag" "$1" "$b" "$viz"
    else
        printf '\r   主旋律 %-4s  LED [%s ]   ' "$1" "$viz"
    fi
}

show_section() { # show_section <段落名稱> <樂曲時間(微秒)>
    local e=$(( $2 / 1000000 ))
    printf '\n[%02d:%02d] %s\n' $(( e / 60 )) $(( e % 60 )) "$1"
}

# ------------------------------ 樂譜 ---------------------------------
# 格式：音名八度:長度   R = 休止   ! = 5 顆燈全亮   @ 開頭 = 段落名稱
# 長度單位 tick：一個和弦 = 原曲一拍(四分音符) = 8 tick
#                16=二分音符, 8=四分, 4=八分, 2=十六分, 1=三十二分, 6=附點八分
# 和弦進行（每 8 tick 換一個）：D  A  Bm  F#m  G  D  G  A
# 兩個聲部的總長度要一樣（現在都是 600 tick = 75 拍）

# 主旋律（第一顆蜂鳴器，LED 跟著它閃）
SONG=(
  "@1. 前奏：分解和弦 (D-A-Bm-F#m-G-D-G-A)"
  D4:2  A4:2  D5:2  F#5:2      A3:2  E4:2  A4:2  C#5:2
  B3:2  F#4:2 B4:2  D5:2       F#3:2 C#4:2 F#4:2 A4:2
  G3:2  D4:2  G4:2  B4:2       D4:2  A4:2  D5:2  F#5:2
  G3:2  D4:2  G4:2  B4:2       A3:2  E4:2  A4:2  C#5:2

  "@2. 主旋律 (Fa Mi Re Do Si La Si Do)"
  F#5:8 E5:8  D5:8  C#5:8      B4:8  A4:8  B4:8  C#5:8

  "@3. 第二句 (Re Do Si La Sol Fa Sol Mi)"
  D5:8  C#5:8 B4:8  A4:8       G4:8  F#4:8 G4:8  E4:8

  "@4. 八分音符變奏"
  D4:4  F#4:4 A4:4  G4:4       F#4:4 D4:4  F#4:4 E4:4
  D4:4  B3:4  D4:4  A4:4       G4:4  B4:4  A4:4  G4:4

  "@5. 跳躍變奏"
  F#4:4 D4:4  E4:4  C#5:4      D5:4  F#5:4 A5:4  A4:4
  B4:4  G4:4  A4:4  F#4:4      D4:4  D5:4  D5:6  C#5:2

  "@6. 十六分音符快速音群"
  D5:2  C#5:2 D5:2  D4:2       C#4:2 A4:2  E4:2  F#4:2
  D4:2  D5:2  C#5:2 B4:2       C#5:2 F#5:2 A5:2  B5:2
  G5:2  F#5:2 E5:2  G5:2       F#5:2 E5:2  D5:2  C#5:2
  B4:2  A4:2  G4:2  F#4:2      E4:2  G4:2  F#4:2 E4:2

  "@7. 經典快速音階（上）La Fa Sol La Fa Sol La..."
  A5:2  F#5:1 G5:1  A5:2 F#5:1 G5:1     A5:1  A4:1  B4:1 C#5:1 D5:1 E5:1 F#5:1 G5:1
  F#5:2 D5:1  E5:1  F#5:2 F#4:1 G4:1    A4:1  B4:1  A4:1 G4:1 A4:1 F#4:1 G4:1 A4:1
  G4:2  B4:1  A4:1  G4:2  F#4:1 E4:1    F#4:1 E4:1  D4:1 E4:1 F#4:1 G4:1 A4:1 B4:1
  G4:2  B4:1  A4:1  B4:2  C#5:1 D5:1    A4:1  B4:1  C#5:1 D5:1 E5:1 F#5:1 G5:1 A5:1

  "@8. 經典快速音階（下）"
  F#5:2 D5:1  E5:1  F#5:2 E5:1 D5:1     E5:1  C#5:1 D5:1 E5:1 F#5:1 E5:1 D5:1 C#5:1
  D5:2  B4:1  C#5:1 D5:2  D4:1 E4:1     F#4:1 G4:1  F#4:1 E4:1 F#4:1 D5:1 C#5:1 D5:1
  B4:2  D5:1  C#5:1 B4:2  A4:1 G4:1     A4:1  G4:1  F#4:1 G4:1 A4:1 B4:1 C#5:1 D5:1
  B4:2  D5:1  C#5:1 D5:2  C#5:1 B4:1    C#5:1 D5:1  E5:1 D5:1 C#5:1 D5:1 B4:1 C#5:1

  "@9. 尾聲：主旋律 + 伴奏"
  F#5:4 A4:2  D5:2      E5:4  A4:2  C#5:2     D5:4  F#4:2 B4:2      C#5:4 F#4:2 A4:2
  B4:4  D4:2  G4:2      A4:4  D4:2  F#4:2     B4:4  D4:2  G4:2      C#5:4 E4:2  A4:2
  D5:2  A4:2  F#4:2 A4:2   D5:16!
)

# 伴奏（第二顆蜂鳴器）：卡農著名的「固定低音」D A B F# G D G A，整首一直重複
# 每一行 = 一輪 8 個和弦 = 64 tick，和上面主旋律的段落一一對齊
BASS=(
  D4:8 A3:8 B3:8 F#3:8   G3:8 D3:8 G3:8 A3:8      # 1. 前奏：一個和弦一個長音
  D4:8 A3:8 B3:8 F#3:8   G3:8 D3:8 G3:8 A3:8      # 2. 主旋律
  D3:4 A3:4  A3:4 E4:4  B3:4 F#4:4  F#3:4 C#4:4   # 3. 第二句：根音 + 五度的八分音符，主旋律慢的時候
  G3:4 D4:4  D3:4 A3:4  G3:4 D4:4   A3:4 C#4:4    #    讓伴奏動起來（最後用三度 C#，避開主旋律的 E4）
  D4:8 A3:8 B3:8 F#3:8   G3:8 D3:8 G3:8 A3:8      # 4. 主旋律變快，伴奏回到長音穩住和聲
  D4:8 A3:8 B3:8 F#3:8   G3:8 D3:8 G3:8 A3:8      # 5.
  D4:8 A3:8 B3:8 F#3:8   G3:8 D3:8 G3:8 A3:8      # 6.
  D4:8 A3:8 B3:8 F#3:8   G3:8 D3:8 G3:8 A3:8      # 7.
  D4:8 A3:8 B3:8 F#3:8   G3:8 D3:8 G3:8 A3:8      # 8.
  D4:8 A3:8 B3:8 F#3:8   G3:8 D3:8 G3:8 A3:8      # 9. 尾聲
  D4:8 D3:16                                      #    結束和弦：低八度的 D 撐到最後
)

# --------------------------- 樂譜 -> 時間表 --------------------------
# 播放前先把每個音的開始 / 停止時間、週期、LED 都算好，播放時只要查表
#   N0_* = 主旋律、N1_* = 伴奏
#   _ON / _OFF：從樂曲開頭算起的開始 / 停止時間（微秒）
#   _P：週期（奈秒）  _NAME：音名  _MASK：LED 遮罩  _SEC：從這個音開始的段落名稱
N0_ON=() N0_OFF=() N0_P=() N0_NAME=() N0_MASK=() N0_SEC=()
N1_ON=() N1_OFF=() N1_P=() N1_NAME=() N1_MASK=() N1_SEC=()
PART_LEN=(0 0)   # 兩個聲部的總長度（微秒）
MAX_GAP=0        # 兩個事件之間最長的等待（微秒）

build_part() {   # build_part <樂譜陣列名稱> <聲部 0/1>
    local -n score=$1 on=N$2_ON off=N$2_OFF per=N$2_P nm=N$2_NAME mk=N$2_MASK sc=N$2_SEC
    local tok name ticks dur gap t=0 prev=0 accent=0 sec=""
    for tok in "${score[@]}"; do
        if [[ $tok == @* ]]; then sec=${tok#@}; accent=1; continue; fi
        if ! [[ $tok =~ ^([A-G][#b]?[0-9]|R):([0-9]{1,4})(!?)$ ]]; then
            printf '\n樂譜格式錯誤，略過：%s\n' "$tok"; continue
        fi
        name=${BASH_REMATCH[1]} ticks=$(( 10#${BASH_REMATCH[2]} ))
        [[ -n ${BASH_REMATCH[3]} ]] && accent=1
        dur=$(( ticks * TICK_US ))
        if [[ $name != R ]] && (( dur > 0 )); then
            gap=$(( dur / 8 ))                   # 音與音之間熄燈、停聲的時間
            (( gap < 20000 )) && gap=20000
            (( gap > 80000 )) && gap=80000
            (( gap > dur / 4 )) && gap=$(( dur / 4 ))
            note_info "$name"
            on+=( "$t" ); off+=( $(( t + dur - gap )) )
            per+=( "$PERIOD_NS" ); nm+=( "$name" )
            if (( accent )); then mk+=( 31 ); else mk+=( $(( 1 << LEDI )) ); fi
            sc+=( "$sec" ); sec="" accent=0
            (( t - prev > MAX_GAP )) && MAX_GAP=$(( t - prev ))
            (( dur - gap > MAX_GAP )) && MAX_GAP=$(( dur - gap ))
            prev=$(( t + dur - gap ))
        fi
        t=$(( t + dur ))
    done
    (( t - prev > MAX_GAP )) && MAX_GAP=$(( t - prev ))
    PART_LEN[$2]=$t
}

# ------------------------------ 播放 ---------------------------------
# 單一迴圈：每次找出兩個聲部中「下一個開始或停止」最早的時間點，睡到那時再改設定。
# 兩個聲部用同一個時鐘、同一張時間表，不需要多執行緒，也不會互相飄移。
# 單聲部時伴奏也照樣跟著時間表走（只是不出聲），所以隨時可以切回雙聲部。
play_song() {
    local mi=0 mon=0 mn bn t tm tb te m_ev b_ev end base INF=$(( 1 << 62 ))
    build_part SONG 0
    build_part BASS 1
    (( MAX_GAP + 1000000 > MAX_SLEEP )) && MAX_SLEEP=$(( MAX_GAP + 1000000 ))
    mn=${#N0_ON[@]} bn=0 end=${PART_LEN[0]}
    BI=0 BON=0 CUR_M="" CUR_B="" CUR_MASK=0
    if [[ ${V_MODE[1]} == hw ]]; then
        bn=${#N1_ON[@]}
        (( PART_LEN[1] > end )) && end=${PART_LEN[1]}
        if (( PART_LEN[0] != PART_LEN[1] )); then
            printf '\n注意：伴奏總長 %d tick，主旋律 %d tick，兩者不一樣，請檢查樂譜\n' \
                $(( PART_LEN[1] / TICK_US )) $(( PART_LEN[0] / TICK_US ))
        fi
    fi
    printf '\n  Canon in D - Pachelbel   (1 拍 = %d ms)\n' "$SLOT_MS"
    if (( TTY_OK )); then
        if [[ ${V_MODE[1]} == hw ]]; then
            printf '  演奏中隨時按 1 = 單聲部、2 = 雙聲部（不用按 Enter），Ctrl+C = 停止\n'
        else
            printf '  Ctrl+C = 停止\n'
        fi
        # 演奏中：按鍵不顯示、不必按 Enter（Ctrl+C 照樣有效），結束時由 cleanup 還原
        [[ -n $STTY_SAVE ]] && stty -echo -icanon min 1 time 0 2>/dev/null && KEYS=1
    fi
    SHOW_TAG=1
    leds 0
    now_us; START_US=$NOW; base=$(( NOW + 300000 ))
    while (( mi < mn || BI < bn )); do
        # 兩個聲部各自的下一個事件（開始或停止）時間，取比較早的那個
        tm=$INF tb=$INF
        if (( mi < mn )); then if (( mon )); then tm=${N0_OFF[mi]}; else tm=${N0_ON[mi]}; fi; fi
        if (( BI < bn )); then if (( BON )); then tb=${N1_OFF[BI]}; else tb=${N1_ON[BI]}; fi; fi
        t=$(( tm < tb ? tm : tb ))
        m_ev=$(( tm == t )) b_ev=$(( tb == t ))

        # 先印字（在等待的空檔），到時間再發聲
        if (( m_ev && !mon )); then
            [[ -n ${N0_SEC[mi]} ]] && show_section "${N0_SEC[mi]}" "$t"
            CUR_M=${N0_NAME[mi]} CUR_MASK=${N0_MASK[mi]}
        fi
        if (( b_ev && !BON )); then CUR_B=${N1_NAME[BI]}; fi
        if (( (m_ev && !mon) || (b_ev && !BON) )); then show_note "$CUR_M" "$CUR_B" "$CUR_MASK"; fi

        now_us; te=$(( base + t ))
        if (( te - NOW > MAX_SLEEP )); then         # 時鐘往回跳的最後保險（平常已在 now_us 扣掉）
            START_US=$(( START_US + NOW - te )); base=$(( base + NOW - te )); te=$NOW
        fi
        sleep_until "$te"                           # 等待中按 1 / 2 會立刻切換；回來時 NOW = 醒來的時間
        # 程式被卡住（例如畫面輸出塞住）而晚了 LATE_MAX 以上才醒來時，不要追趕錯過的時間
        # （後面的短音會被吃掉），而是以現在為準重新對齊節拍，兩個聲部一起往後移
        if (( NOW - te > LATE_MAX )); then
            base=$(( base + NOW - te ))
        fi

        if (( b_ev )); then          # 伴奏：只是改寫硬體 PWM 的設定檔，幾十微秒
            if (( BON )); then
                tone_off 1; BI=$(( BI + 1 )) BON=0
            else
                BON=1
                (( MODE == 2 )) && tone_on 1 "${N1_P[BI]}"   # 單聲部：時間照走，但不出聲
            fi
        fi
        if (( m_ev )); then          # 主旋律：發聲 + LED
            if (( mon )); then note_stop; mi=$(( mi + 1 )) mon=0
            else note_start "${N0_MASK[mi]}" "${N0_P[mi]}"; mon=1; fi
        fi
    done
    sleep_until $(( base + end ))
    KEYS=0 SHOW_TAG=0
    finale_lights
    now_us
    printf '\n\n  演奏結束（最後是 %d = %s），總長 %d 秒\n' "$MODE" "${MODE_TAG[MODE]}" $(( (NOW - START_US) / 1000000 ))
}

finale_lights() {    # 結尾燈光秀：來回跑馬燈兩次，再全亮閃兩下
    local r i
    for r in 1 2; do
        for i in 0 1 2 3 4 3 2 1; do leds $(( 1 << i )); snooze 70; done
    done
    for r in 1 2; do leds 31; snooze 200; leds 0; snooze 150; done
}

# ------------------------------ 測試 ---------------------------------
wiring_test() {
    local i n m b mask pair
    echo
    echo "[1] LED 由左到右逐顆點亮："
    for i in "${!LEDS[@]}"; do
        printf '    第 %d 顆 -> GPIO%s\n' $(( i + 1 )) "${LEDS[i]}"
        leds $(( 1 << i ))
        snooze 700
    done
    leds 0
    snooze 300

    echo "[2] 主旋律蜂鳴器 ${V_DESC[0]} 播放音階 Do Re Mi Fa Sol La Si Do："
    for n in C5 D5 E5 F5 G5 A5 B5 C6; do
        note_info "$n"
        mask=$(( 1 << LEDI ))
        show_note "$n" "" "$mask"
        note_start "$mask" "$PERIOD_NS"
        snooze 350
        note_stop
        snooze 60
    done
    printf '\n'

    if [[ ${V_MODE[1]} == hw ]]; then
        echo "[3] 伴奏蜂鳴器 ${V_DESC[1]} 播放低八度的音階："
        for n in C4 D4 E4 F4 G4 A4 B4 C5; do
            note_info "$n"
            mask=$(( 1 << LEDI ))
            show_note "" "$n" "$mask"
            tone_on 1 "$PERIOD_NS"; leds "$mask"
            snooze 350
            tone_off 1; leds 0
            snooze 60
        done
        printf '\n'
        echo "[4] 兩顆一起：卡農開頭 4 個和弦"
        for pair in F#5:D4 E5:A3 D5:B3 C#5:F#3; do
            m=${pair%%:*} b=${pair#*:}
            note_info "$b"; tone_on 1 "$PERIOD_NS"
            note_info "$m"; mask=$(( 1 << LEDI ))
            show_note "$m" "$b" "$mask"
            note_start "$mask" "$PERIOD_NS"
            snooze 600
            note_stop; tone_off 1
            snooze 80
        done
        printf '\n'
    else
        echo "[3] 伴奏：無法使用（原因見上方說明），略過"
    fi

    printf '\n測試結束：LED 順序正確、聽得出音階'
    [[ ${V_MODE[1]} == hw ]] && printf '和合聲'
    printf '，就可以執行 ./Project.sh\n'
    printf '主旋律沒聲音：確認訊號線插在 %s，另一腳接 GND\n' "${V_DESC[0]}"
    if [[ ${V_MODE[1]} == hw ]]; then
        printf '伴奏沒聲音：  確認訊號線插在 %s，另一腳接 GND\n' "${V_DESC[1]}"
    fi
}

# ------------------------------ 主程式 -------------------------------
gpio_busy_help() {   # gpio_busy_help <GPIO...>
    echo
    echo "無法控制 GPIO。目前這些腳位的佔用情形（看 consumer=）："
    gpioinfo -c "$CHIP" "$@" 2>/dev/null
    echo
    echo "  consumer=\"gpioset\"：可能是還在背景播放的 Project.sh，或上次被強制結束後留下的，"
    echo "      依序執行：  $STOP_CMD"
    echo "                  sudo pkill gpioset"
    echo "      然後再執行一次 ./Project.sh"
    echo "  其他程式（例如 python）：先把那個程式關掉"
    echo "  Permission denied：改用 sudo ./Project.sh"
    exit 1
}

bass_hint() {        # 伴奏沒有硬體 PWM 時，依 config.txt 的內容提示怎麼改
    if cfg_has_2chan && cfg_has_1chan; then
        # 兩行都在時，寫在後面的那行會蓋掉前面的設定，GPIO19 可能因此沒被設定成 PWM
        echo "          config.txt 裡 dtoverlay=pwm 和 dtoverlay=pwm-2chan 兩行都在："
        echo "          請刪掉 dtoverlay=pwm,pin=18,func=2 那一行，只留 pwm-2chan，然後 sudo reboot"
    elif cfg_has_2chan; then
        echo "          config.txt 已有 dtoverlay=pwm-2chan，但 GPIO19 沒有生效："
        echo "          改完有重開機嗎？逗號是不是打成全形「，」？"
    elif cfg_has_1chan; then
        echo "          config.txt 目前是單通道的 dtoverlay=pwm，請把那一行整行改成："
        echo "              dtoverlay=pwm-2chan,pin=18,func=2,pin2=19,func2=2"
        echo "          然後 sudo reboot（詳細步驟看程式開頭的說明）"
    else
        echo "          要開伴奏：設定方法請看程式開頭的說明"
    fi
}

setup() {
    pwm_mute_stale
    # 先確認 LED 腳位能用，再設定蜂鳴器
    gpioset -c "$CHIP" -t0 "${LEDS[@]/%/=0}" || gpio_busy_help "${LEDS[@]}"
    setup_buzzers
    echo "=============================================="
    echo "  樹莓派音樂 LED 燈 - 卡農 Canon in D"
    printf '  LED(左->右):'; printf ' GPIO%s' "${LEDS[@]}"; printf '\n'
    echo "  主旋律: ${V_DESC[0]}"
    echo "          硬體 PWM 通道 0"
    if [[ ${V_MODE[1]} == hw ]]; then
        echo "  伴  奏: ${V_DESC[1]}"
        echo "          硬體 PWM 通道 1"
    else
        echo "  伴  奏: 無法使用，只能用模式 1（單聲部）"
        case $BASS_WHY in
            open) echo "          無法開啟 $BASS_FAIL，可以再執行一次，或改用 sudo ./Project.sh" ;;
            *)    bass_hint ;;
        esac
    fi
    if (( PIN_GUESS )); then
        echo "  （無法用 pinctrl 確認腳位，上面的硬體 PWM 腳位是照預設值推測的；"
        echo "    如果剛改完 config.txt 還沒重開機，對應的蜂鳴器會沒聲音）"
    fi
    if grep -qs 'Headphones' /proc/asound/cards; then
        echo "  警告：類比音效 (dtparam=audio) 還開著，它和蜂鳴器共用 PWM，"
        echo "        有程式播放聲音時蜂鳴器會走音或沒聲。建議改成 dtparam=audio=off 並重開機。"
    fi
    echo "=============================================="
}

choose_mode() {      # 決定演奏模式：伴奏不能用 -> 1；有參數 -> 照參數；否則從鍵盤選
    local k rc
    if [[ ${V_MODE[1]} != hw ]]; then
        MODE=1
        echo "演奏模式：1 = 單聲部（伴奏無法使用，原因見上方說明）"
        return 0
    fi
    if [[ -n $REQ_MODE ]]; then
        MODE=$REQ_MODE
    elif (( TTY_OK )); then
        echo "請選擇演奏模式（演奏中也可以隨時按 1 / 2 切換）："
        echo "  1 = 單聲部（只有主旋律）"
        echo "  2 = 雙聲部（主旋律 + 伴奏）"
        printf '請按 1 或 2： '
        while :; do
            read -rsn1 k; rc=$?
            if (( rc == 0 )); then
                [[ $k == [12] ]] && { MODE=$k; printf '%s\n' "$k"; break; }
            elif (( rc <= 128 )); then           # 讀不到（例如 SSH 斷線）：不演奏
                printf '\n沒有收到輸入，程式結束\n'
                exit 1
            fi
        done
    else
        MODE=2
        echo "（沒有鍵盤可以輸入，使用 2 = 雙聲部；要指定模式請用 ./Project.sh 1 或 ./Project.sh 2）"
    fi
    printf '演奏模式：%d = %s\n' "$MODE" "${MODE_TAG[MODE]}"
}

case $ACTION in
    play)  setup; choose_mode; play_song ;;
    test)  setup; wiring_test ;;
esac