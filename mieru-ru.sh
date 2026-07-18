#!/bin/bash
#
# mieru — скрипт установки и управления (форк Misaka-blog/mieru-script)
# Оригинал: https://github.com/Misaka-blog/mieru-script
# Перевод на русский + исправления: см. блок CHANGELOG ниже
#
# CHANGELOG (что изменено относительно оригинала):
#   1. ИСПРАВЛЕН БАГ: ${PACKAGE_INSTALL} использовался без индекса [int],
#      из-за чего реальная команда установки пакета (apt/yum) не подставлялась.
#   2. Определение внешнего IP переведено на несколько сервисов с фоллбэком
#      (оригинал полагался на единственный ip.p3terx.com).
#   3. Получение последней версии mieru теперь имеет фоллбэк на GitHub API,
#      если jsdelivr недоступен (актуально при блокировках jsdelivr).
#   4. Добавлена проверка/открытие порта в файрволе (ufw/firewalld), если он активен.
#   5. Добавлена валидация ввода порта (число, диапазон 1-65535).
#   6. Добавлен явный выбор протокола TCP/UDP при настройке (mieru поддерживает оба).
#   7. Полное удаление теперь также чистит /root/mieru и systemd-юнит.
#   8. Все строки переведены на русский язык.
#   9. Добавлен пункт меню: QR-код клиентского конфига (устанавливает клиент
#      mieru, генерирует официальную ссылку mieru:// через `mieru export config`
#      и показывает её в виде QR-кода в терминале через qrencode).
#  10. Добавлен пункт меню: включение BBR (congestion control) на сервере.
#  11. (история, снято) Добавлялся пункт меню установки Cloudflare WARP —
#      сначала как полный туннель (менял маршрут по умолчанию, что могло
#      необратимо обрывать SSH), затем как более безопасный SOCKS5-прокси.
#      В итоге функциональность полностью убрана из скрипта по решению
#      пользователя — минимализм и предсказуемость важнее. Если WARP
#      понадобится, ставьте и настраивайте его отдельно вручную:
#      https://pkg.cloudflareclient.com/

export LANG=en_US.UTF-8

RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
PLAIN="\033[0m"

red(){
    echo -e "\033[31m\033[01m$1\033[0m"
}

green(){
    echo -e "\033[32m\033[01m$1\033[0m"
}

yellow(){
    echo -e "\033[33m\033[01m$1\033[0m"
}

# Определение системы и способа установки зависимостей
REGEX=("debian" "ubuntu" "centos|red hat|kernel|oracle linux|alma|rocky" "'amazon linux'" "fedora")
RELEASE=("Debian" "Ubuntu" "CentOS" "CentOS" "Fedora")
PACKAGE_UPDATE=("apt-get update" "apt-get update" "yum -y update" "yum -y update" "yum -y update")
PACKAGE_INSTALL=("apt -y install" "apt -y install" "yum -y install" "yum -y install" "yum -y install")
PACKAGE_REMOVE=("apt -y remove" "apt -y remove" "yum -y remove" "yum -y remove" "yum -y remove")
PACKAGE_UNINSTALL=("apt -y autoremove" "apt -y autoremove" "yum -y autoremove" "yum -y autoremove" "yum -y autoremove")

[[ $EUID -ne 0 ]] && red "Внимание: запустите скрипт от пользователя root" && exit 1

CMD=("$(grep -i pretty_name /etc/os-release 2>/dev/null | cut -d \" -f2)" "$(hostnamectl 2>/dev/null | grep -i system | cut -d : -f2)" "$(lsb_release -sd 2>/dev/null)" "$(grep -i description /etc/lsb-release 2>/dev/null | cut -d \" -f2)" "$(grep . /etc/redhat-release 2>/dev/null)" "$(grep . /etc/issue 2>/dev/null | cut -d \\ -f1 | sed '/^[ ]*$/d')")

for i in "${CMD[@]}"; do
    SYS="$i" && [[ -n $SYS ]] && break
done

for ((int = 0; int < ${#REGEX[@]}; int++)); do
    [[ $(echo "$SYS" | tr '[:upper:]' '[:lower:]') =~ ${REGEX[int]} ]] && SYSTEM="${RELEASE[int]}" && [[ -n $SYSTEM ]] && break
done

[[ -z $SYSTEM ]] && red "Операционная система вашего VPS пока не поддерживается!" && exit 1

archAffix(){
    case "$(uname -m)" in
        x86_64 | amd64 ) echo 'amd64' ;;
        armv8 | arm64 | aarch64 ) echo 'arm64' ;;
        * ) red "Неподдерживаемая архитектура процессора!" && exit 1 ;;
    esac
}

# Определение внешнего IP с фоллбэком на несколько сервисов
check_ip() {
    ipv4=""
    ipv6=""
    for svc in "ip.sb" "ifconfig.me" "icanhazip.com"; do
        [[ -z $ipv4 ]] && ipv4=$(curl -s4m5 "$svc" 2>/dev/null | sed -n 1p)
        [[ -z $ipv6 ]] && ipv6=$(curl -s6m5 "$svc" 2>/dev/null | sed -n 1p)
        [[ -n $ipv4 && -n $ipv6 ]] && break
    done
}

# Получение последней версии mieru: jsdelivr -> фоллбэк на GitHub API
get_latest_version(){
    last_version=$(curl -s https://data.jsdelivr.com/v1/package/gh/enfein/mieru | sed -n 4p | tr -d ',"' | awk '{print $1}')
    if [[ -z $last_version ]]; then
        yellow "jsdelivr недоступен, пробуем GitHub API..."
        last_version=$(curl -s https://api.github.com/repos/enfein/mieru/releases/latest | grep -oP '"tag_name":\s*"v\K[^"]+')
    fi
    if [[ -z $last_version ]]; then
        red "Не удалось определить последнюю версию mieru. Проверьте подключение к интернету/GitHub." && exit 1
    fi
}

# Открытие порта в файрволе, если он активен
open_port(){
    local port=$1
    local proto=$2
    if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
        ufw allow "${port}/${proto,,}" >/dev/null 2>&1
        yellow "Порт $port/$proto открыт в ufw"
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        firewall-cmd --permanent --add-port="${port}/${proto,,}" >/dev/null 2>&1
        firewall-cmd --reload >/dev/null 2>&1
        yellow "Порт $port/$proto открыт в firewalld"
    fi
}

inst_mita(){
    if [[ ! $SYSTEM == "CentOS" ]]; then
        ${PACKAGE_UPDATE[int]}
    fi
    ${PACKAGE_INSTALL[int]} curl wget sudo

    get_latest_version
    if [[ $SYSTEM == "CentOS" ]]; then
        [[ $(archAffix) == "amd64" ]] && arch="x86_64" || [[ $(archAffix) == "arm64" ]] && arch="aarch64"
        wget -N https://github.com/enfein/mieru/releases/download/v"$last_version"/mita-"$last_version"-1."$arch".rpm
        rpm -ivh mita-$last_version-1.$arch.rpm
        rm -f mita-$last_version-1.$arch.rpm
    else
        wget -N https://github.com/enfein/mieru/releases/download/v"$last_version"/mita_"$last_version"_$(archAffix).deb
        dpkg -i mita_"$last_version"_$(archAffix).deb
        rm -f mita_"$last_version"_$(archAffix).deb
    fi

    edit_conf
}

unst_mita(){
    mita stop 2>/dev/null
    systemctl disable mita 2>/dev/null
    ${PACKAGE_UNINSTALL[int]} mita
    rm -rf /root/mieru
    green "mieru полностью удалён"
}

mita_switch(){
    yellow "Выберите нужное действие:"
    echo ""
    echo -e " ${GREEN}1.${PLAIN} Запустить mieru"
    echo -e " ${GREEN}2.${PLAIN} Остановить mieru"
    echo -e " ${GREEN}3.${PLAIN} Перезапустить mieru"
    echo ""
    read -rp "Введите номер [0-3]: " switchInput
    case $switchInput in
        1 ) mita start ;;
        2 ) mita stop ;;
        3 ) mita stop && mita start ;;
        * ) exit 1 ;;
    esac
}

edit_conf(){
    mita stop 2>/dev/null

    while true; do
        read -p "Укажите порт mieru [1-65535] (Enter — случайный порт): " port
        if [[ -z $port ]]; then
            port=$(shuf -i 2000-65535 -n 1)
            break
        fi
        if ! [[ $port =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
            red "Некорректный порт. Введите число от 1 до 65535."
            continue
        fi
        if [[ -n $(ss -ntlp | awk '{print $4}' | sed 's/.*://g' | grep -w "$port") ]]; then
            red "Порт $port уже занят другим процессом, выберите другой."
            continue
        fi
        break
    done
    yellow "Порт mieru: $port"

    read -rp "Выберите протокол [1-TCP, 2-UDP, Enter=TCP]: " proto_choice
    if [[ $proto_choice == "2" ]]; then
        protocol="UDP"
    else
        protocol="TCP"
    fi
    yellow "Протокол: $protocol"

    read -rp "Введите имя пользователя для авторизации [Enter — сгенерировать случайное]: " user_name
    [[ -z $user_name ]] && user_name=$(date +%s%N | md5sum | cut -c 1-8)
    yellow "Имя пользователя: $user_name"

    read -rp "Введите пароль для авторизации [Enter — сгенерировать случайный]: " auth_pass
    [[ -z $auth_pass ]] && auth_pass=$(date +%s%N | md5sum | cut -c 1-8)
    yellow "Пароль: $auth_pass"

    yellow "Определяем оптимальное значение MTU, подождите..."
    check_ip
    MTUy=1500
    MTUc=10
    if [[ -n ${ipv6} && -z ${ipv4} ]]; then
        ping='ping6'
        IP1='2606:4700:4700::1001'
        IP2='2001:4860:4860::8888'
    else
        ping='ping'
        IP1='1.1.1.1'
        IP2='8.8.8.8'
    fi
    while true; do
        if ${ping} -c1 -W1 -s$((${MTUy} - 28)) -Mdo ${IP1} >/dev/null 2>&1 || ${ping} -c1 -W1 -s$((${MTUy} - 28)) -Mdo ${IP2} >/dev/null 2>&1; then
            MTUc=1
            MTUy=$((${MTUy} + ${MTUc}))
        else
            MTUy=$((${MTUy} - ${MTUc}))
            if [[ ${MTUc} = 1 ]]; then
                break
            fi
        fi
        if [[ ${MTUy} -le 1360 ]]; then
            MTUy='1360'
            break
        fi
    done
    MTU=$((${MTUy} - 80))
    green "Оптимальный MTU = $MTU установлен!"

    cat <<EOF > server_config.json
{
    "portBindings": [
        {
            "port": $port,
            "protocol": "$protocol"
        }
    ],
    "users": [
        {
            "name": "$user_name",
            "password": "$auth_pass"
        }
    ],
    "loggingLevel": "INFO",
    "mtu": $MTU
}
EOF
    mita apply config server_config.json
    rm -f server_config.json

    open_port "$port" "$protocol"

    warpv6=$(curl -s6m5 https://www.cloudflare.com/cdn-cgi/trace -k | grep warp | cut -d= -f2)
    warpv4=$(curl -s4m5 https://www.cloudflare.com/cdn-cgi/trace -k | grep warp | cut -d= -f2)
    if [[ $warpv4 =~ on|plus || $warpv6 =~ on|plus ]]; then
        wg-quick down wgcf >/dev/null 2>&1
        systemctl stop warp-go >/dev/null 2>&1
        check_ip
        systemctl start warp-go >/dev/null 2>&1
        wg-quick up wgcf >/dev/null 2>&1
    else
        check_ip
    fi

    [[ -z $ipv4 ]] && ip=$ipv6 || ip=$ipv4

    rm -rf /root/mieru
    mkdir /root/mieru >/dev/null 2>&1
    cat <<EOF > /root/mieru/client_config.json
{
    "profiles": [
        {
            "profileName": "default",
            "user": {
                "name": "$user_name",
                "password": "$auth_pass"
            },
            "servers": [
                {
                    "ipAddress": "$ip",
                    "domainName": "",
                    "portBindings": [
                        {
                            "port": $port,
                            "protocol": "$protocol"
                        }
                    ]
                }
            ],
            "mtu": 1400
        }
    ],
    "activeProfile": "default",
    "rpcPort": 8964,
    "socks5Port": 3080,
    "loggingLevel": "INFO"
}
EOF

    mita start
    result=$(mita status)

    if [[ $result =~ "mita server status is \"RUNNING\"" ]]; then
        green "Служба mieru успешно установлена!"
    else
        red "Не удалось запустить службу mieru, скрипт завершён." && exit 1
    fi
    yellow "Конфигурация клиента ниже, также сохранена в /root/mieru/client_config.json"
    red "$(cat /root/mieru/client_config.json)\n"
}

show_conf(){
    if [[ ! -f /root/mieru/client_config.json ]]; then
        red "Файл конфигурации не найден. Сначала выполните установку (пункт 1)."
        return
    fi
    yellow "Конфигурация клиента ниже, также сохранена в /root/mieru/client_config.json"
    red "$(cat /root/mieru/client_config.json)\n"
}

# Устанавливает клиентский бинарник mieru (если его ещё нет), чтобы можно было
# сгенерировать официальную ссылку mieru:// командой `mieru export config`.
install_mieru_client(){
    command -v mieru >/dev/null 2>&1 && return 0

    yellow "Клиент mieru не найден, устанавливаем..."
    get_latest_version
    if [[ $SYSTEM == "CentOS" ]]; then
        [[ $(archAffix) == "amd64" ]] && arch="x86_64" || [[ $(archAffix) == "arm64" ]] && arch="aarch64"
        wget -N https://github.com/enfein/mieru/releases/download/v"$last_version"/mieru-"$last_version"-1."$arch".rpm
        rpm -ivh mieru-$last_version-1.$arch.rpm
        rm -f mieru-$last_version-1.$arch.rpm
    else
        wget -N https://github.com/enfein/mieru/releases/download/v"$last_version"/mieru_"$last_version"_$(archAffix).deb
        dpkg -i mieru_"$last_version"_$(archAffix).deb
        rm -f mieru_"$last_version"_$(archAffix).deb
    fi

    if ! command -v mieru >/dev/null 2>&1; then
        red "Не удалось установить клиент mieru."
        return 1
    fi
    return 0
}

show_qr(){
    if [[ ! -f /root/mieru/client_config.json ]]; then
        red "Файл конфигурации не найден. Сначала выполните установку (пункт 1)."
        return
    fi

    install_mieru_client || return

    if ! command -v qrencode >/dev/null 2>&1; then
        yellow "Утилита qrencode не найдена, устанавливаем..."
        ${PACKAGE_INSTALL[int]} qrencode
        if ! command -v qrencode >/dev/null 2>&1; then
            red "Не удалось установить qrencode. На CentOS/RHEL может понадобиться репозиторий EPEL:"
            yellow "  yum install -y epel-release && yum install -y qrencode"
            return
        fi
    fi

    mieru apply config /root/mieru/client_config.json >/dev/null 2>&1
    local link
    # ВАЖНО: используем "export config simple" (mierus://), а не "export config"
    # (mieru://). Формат mieru:// — это base64 от protobuf, предназначен в
    # основном для обмена между официальными CLI-клиентами mieru. Сторонние
    # клиенты (плагины mieru для NekoBox, husi, Karing, ClashMi, Shadowrocket,
    # Clash Verge Rev) понимают именно человекочитаемый формат mierus://.
    link=$(mieru export config simple 2>/dev/null)

    if [[ -z $link ]]; then
        red "Не удалось сгенерировать ссылку mierus://. Проверьте вывод команды 'mieru describe config'."
        return
    fi

    echo "$link" > /root/mieru/share_link.txt
    yellow "Ссылка-конфиг mierus:// (сохранена в /root/mieru/share_link.txt):"
    green "$link"
    echo ""
    yellow "QR-код для импорта в клиент:"
    qrencode -t ANSIUTF8 "$link"
}

# Включение BBR — алгоритма управления перегрузкой TCP.
enable_bbr(){
    local current_qdisc current_cc
    current_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)
    current_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)

    if [[ $current_cc == "bbr" ]]; then
        green "BBR уже включён (qdisc=$current_qdisc, congestion_control=$current_cc)"
        return
    fi

    if ! modprobe tcp_bbr 2>/dev/null; then
        yellow "Модуль tcp_bbr не подгружается через modprobe — возможно, уже встроен в ядро, продолжаем."
    fi

    if ! sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        red "Ядро $(uname -r) не поддерживает BBR. Обновите ядро (актуально для некоторых сборок OpenVZ)."
        return
    fi

    # Убираем старые значения этих параметров, если они уже были заданы, и добавляем новые
    sed -i '/net.core.default_qdisc/d' /etc/sysctl.conf
    sed -i '/net.ipv4.tcp_congestion_control/d' /etc/sysctl.conf
    echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf
    echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf
    sysctl -p >/dev/null 2>&1

    current_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    if [[ $current_cc == "bbr" ]]; then
        green "BBR успешно включён!"
    else
        red "Не удалось включить BBR, проверьте настройки вручную (sysctl net.ipv4.tcp_congestion_control)."
    fi
}

menu() {
    clear
    echo "#############################################################"
    echo -e "#                 ${RED}mieru — скрипт установки (RU)${PLAIN}                #"
    echo -e "# ${GREEN}Форк${PLAIN}: перевод + исправления оригинала Misaka-blog        #"
    echo -e "# ${GREEN}Оригинал${PLAIN}: https://github.com/Misaka-blog/mieru-script    #"
    echo "#############################################################"
    echo ""
    echo -e " ${GREEN}1.${PLAIN} Установить mieru"
    echo -e " ${GREEN}2.${PLAIN} ${RED}Удалить mieru${PLAIN}"
    echo " -------------"
    echo -e " ${GREEN}3.${PLAIN} Остановить / запустить / перезапустить mieru"
    echo -e " ${GREEN}4.${PLAIN} Изменить конфигурацию mieru"
    echo -e " ${GREEN}5.${PLAIN} Показать конфигурацию клиента"
    echo -e " ${GREEN}6.${PLAIN} Показать QR-код клиента (ссылка mieru://)"
    echo " -------------"
    echo -e " ${GREEN}7.${PLAIN} Включить BBR"
    echo " -------------"
    echo -e " ${GREEN}0.${PLAIN} Выход"
    echo ""
    read -rp "Введите номер [0-7]: " menuInput
    case $menuInput in
        1 ) inst_mita ;;
        2 ) unst_mita ;;
        3 ) mita_switch ;;
        4 ) edit_conf ;;
        5 ) show_conf ;;
        6 ) show_qr ;;
        7 ) enable_bbr ;;
        * ) exit 1 ;;
    esac
}

menu
