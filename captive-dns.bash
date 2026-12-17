#!/usr/bin/env bash

#############################
##         Issues          ##
#############################
# If you experience any issues, please let me know here:
# https://github.com/goose-ws/bash-scripts
# These scripts are purely a passion project of convenience for myself, so pull requests welcome :)

#############################
##          About          ##
#############################
# This script serves to manage captive DNS on a UDM Pro. Captive DNS meaning it will *force*
# all clients to use a specific DNS server via iptables if they are not querying or originating
# from the ${allowedDNS[*]} ranges. Useful for forcing devices with hard-coded DNS to use your
# Pi-hole (e.g., Google Home) while being flexible enough to fail over if the primary DNS server
# goes down.

#############################
##        Changelog        ##
#############################
# 2026-12-17
# Migrated DNAT exclusions to dedicated CAPTIVE_DNS chains to support multiple CIDRs (Issue #14)
# Added TCP DNS redirection alongside UDP for IPv4 and IPv6 captive modes
# Moved IPv6 reject rules into a dedicated CAPTIVE_DNS_BLOCK chain for clean teardown
# Fixed .env loading order for -s, -d, and -r flags
# Fixed --update case matching, --install heredoc quoting, and lockfile ownership handling
# Improved IPv4/CIDR, domain, port, and secondaryDNS validation with explicit error output
# Added self-healing check if UniFi reloads/flushes PREROUTING jump rules
# 2026-06-09
# Refactored the payload logic for efficiency and readability
# Added message_thread_id support for Telegram Supergroup threads
# Added jq and ping to dependency check
# 2025-09-16
# Added a third DNS check attempt if the first two fail
# 2024-07-13
# Added support for multiple allowed lookup ranges (See updated .env)
# 2024-06-28
# Added the '-w 30' flag to iptables calls to try and avoid timeout issues

#############################
##       Installation      ##
#############################
# This script is meant for UniFi OS v2.4+ (Debian-based). It will not work on older versions.
# It also depends on BoostChicken's UniFi Utilities: https://github.com/unifi-utilities/unifios-utilities
# so that scripts in '/data/on_boot.d/' execute on each boot.
#
# 0. Install BoostChicken's on-boot functionality to preserve across reboots.
# 1. Place this script at '/data/scripts/captive-dns.bash'
# 2. Set the script as executable (chmod +x).
# 3. Copy 'captive-dns.env.example' to 'captive-dns.env' and edit it to your liking.
# 4. Run '/data/scripts/captive-dns.bash --install' to install to cron and on_boot.d.

#############################
##      Sanity checks      ##
#############################
if [[ -z "${BASH_VERSINFO[0]}" || "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "This script requires Bash version 4 or greater"
    exit 255
fi

# Define PATH for cron
PATH="/root/bin:/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
depArr=("awk" "basename" "chmod" "cp" "curl" "date" "echo" "grep" "host" "ip6tables" "iptables" "jq" "md5sum" "mktemp" "ping" "realpath" "rm" "sort")
depFail="0"
for i in "${depArr[@]}"; do
    if [[ "${i:0:1}" == "/" ]]; then
        if ! [[ -e "${i}" ]]; then
            echo -e "${i}\tnot found"
            depFail="1"
        fi
    else
        if ! command -v "${i}" > /dev/null 2>&1; then
            echo -e "${i}\tnot found"
            depFail="1"
        fi
    fi
done
if [[ "${depFail}" -eq 1 ]]; then
    echo "Dependency check failed"
    exit 255
fi

realPath="$(realpath "${0}")"
scriptName="$(basename "${0}")"
envFile="${realPath%/*}/${scriptName%.bash}.env"
lockFile="${realPath%/*}/.${scriptName}.lock"
updateURL="https://raw.githubusercontent.com/goose-ws/bash-scripts/main/captive-dns.bash"
lineBreak=$'\n\n'

# Safe defaults before .env is loaded
outputVerbosity="1"
lockAcquired="0"
ipv6Mode="none"
telegramAddr="api.telegram.org"

# Chain names
v4NatChain="CAPTIVE_DNS"
v6NatChain="CAPTIVE_DNS"
v6BlockChain="CAPTIVE_DNS_BLOCK"

#############################
##    Standard Functions   ##
#############################
printOutput () {
    local level="${1}"
    local msg="${2}"
    local logLevel
    case "${level}" in
        0) logLevel="[reqrd]";;
        1) logLevel="[error]";;
        2) logLevel="[info] ";;
        3) logLevel="[verb] ";;
        *) logLevel="[info] ";;
    esac
    if [[ "${level}" -le "${outputVerbosity}" ]]; then
        echo "${0##*/}   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   ${logLevel} ${msg}"
    fi
}

acquireLock () {
    if [[ -e "${lockFile}" ]]; then
        local existingPid
        existingPid="$(<"${lockFile}")"
        if [[ -n "${existingPid}" ]] && kill -s 0 "${existingPid}" > /dev/null 2>&1; then
            printOutput "1" "Lockfile present (PID ${existingPid}), exiting"
            exit 0
        else
            printOutput "2" "Removing stale lockfile for PID ${existingPid:-unknown}"
        fi
    fi
    echo "${$}" > "${lockFile}"
    lockAcquired="1"
}

removeLock () {
    if [[ "${lockAcquired}" -eq 1 ]]; then
        if rm -f "${lockFile}"; then
            lockAcquired="0"
            printOutput "3" "Lockfile removed"
        else
            printOutput "1" "Unable to remove lockfile"
        fi
    fi
}

badExit () {
    removeLock
    if [[ -z "${2}" ]]; then
        printOutput "0" "Received signal: ${1}"
        exit 255
    else
        if [[ "${telegramErrorMessages,,}" =~ ^(yes|true)$ ]]; then
            sendTelegramMessage "<b>${0##*/}</b>${lineBreak}Error Code ${1}:${lineBreak}${2}" "${telegramErrorChannel}"
        fi
        printOutput "1" "${2}"
        exit "${1}"
    fi
}

cleanExit () {
    if [[ "${1}" == "silent" ]]; then
        outputVerbosity="0"
    fi
    removeLock
    exit 0
}

isValidIPv4 () {
    local ip="${1}"
    if ! [[ "${ip}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        return 1
    fi
    local o
    for o in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
        if [[ "${#o}" -gt 1 && "${o:0:1}" == "0" ]] || (( 10#${o} > 255 )); then
            return 1
        fi
    done
    return 0
}

isValidIPv4OrCIDR () {
    local entry="${1}"
    local ip="${entry%%/*}"
    if ! isValidIPv4 "${ip}"; then
        return 1
    fi
    if [[ "${entry}" == */* ]]; then
        local prefix="${entry#*/}"
        if ! [[ "${prefix}" =~ ^[0-9]{1,2}$ ]] || (( 10#${prefix} > 32 )); then
            return 1
        fi
    fi
    return 0
}

sendTelegramMessage () {
    local messageText="${1}"
    local overrideChannel="${2}"

    if [[ -z "${telegramBotId}" ]] || [[ -z "${overrideChannel}" && -z "${telegramChannelId[0]}" ]]; then
        return 0
    fi

    local tgHost="${telegramAddr:-api.telegram.org}"
    local telegramOutput curlExitCode

    telegramOutput="$(curl -skL --connect-timeout 10 --max-time 30 -H "Host: api.telegram.org" "https://${tgHost}/bot${telegramBotId}/getMe" 2>&1)"
    curlExitCode="${?}"

    if [[ "${curlExitCode}" -ne 0 ]]; then
        printOutput "1" "Curl to Telegram (getMe) returned exit code: ${curlExitCode}"
        return 1
    elif [[ -z "${telegramOutput}" ]]; then
        printOutput "1" "Curl to Telegram (getMe) returned an empty string"
        return 1
    elif [[ "$(jq -M -r ".ok" <<<"${telegramOutput}" 2>/dev/null)" != "true" ]]; then
        printOutput "1" "Telegram bot API check failed"
        return 1
    fi

    printOutput "2" "Telegram bot API key authenticated: $(jq -M -r ".result.username" <<<"${telegramOutput}" 2>/dev/null)"

    local targetChannels=()
    local useThread="1"
    if [[ -n "${overrideChannel}" ]]; then
        targetChannels=("${overrideChannel}")
        # Error notifications omit message_thread_id by default; change to "1" if you want them threaded
        useThread="0"
    else
        targetChannels=("${telegramChannelId[@]}")
    fi

    local chanId threadParam line
    for chanId in "${targetChannels[@]}"; do
        threadParam=""
        if [[ "${useThread}" -eq 1 && -n "${telegramThreadId}" ]]; then
            threadParam="&message_thread_id=${telegramThreadId}"
        fi

        telegramOutput="$(curl -skL --connect-timeout 10 --max-time 30 -H "Host: api.telegram.org" "https://${tgHost}/bot${telegramBotId}/getChat?chat_id=${chanId}" 2>&1)"
        curlExitCode="${?}"

        if [[ "${curlExitCode}" -ne 0 ]]; then
            printOutput "1" "Curl to Telegram (getChat ${chanId}) returned exit code: ${curlExitCode}"
            continue
        elif [[ -z "${telegramOutput}" ]]; then
            printOutput "1" "Curl to Telegram (getChat ${chanId}) returned an empty string"
            continue
        elif [[ "$(jq -M -r ".ok" <<<"${telegramOutput}" 2>/dev/null)" != "true" ]]; then
            printOutput "1" "Telegram channel check failed for ${chanId}"
            continue
        fi

        printOutput "2" "Telegram channel authenticated: $(jq -M -r ".result.title // .result.username // .result.id" <<<"${telegramOutput}" 2>/dev/null)"

        telegramOutput="$(curl -skL --connect-timeout 10 --max-time 30 -H "Host: api.telegram.org" \
            --data-urlencode "text=${messageText}" \
            "https://${tgHost}/bot${telegramBotId}/sendMessage?chat_id=${chanId}${threadParam}&parse_mode=html" 2>&1)"
        curlExitCode="${?}"

        if [[ "${curlExitCode}" -ne 0 ]]; then
            printOutput "1" "Curl to Telegram (sendMessage) returned exit code: ${curlExitCode}"
        elif [[ -z "${telegramOutput}" ]]; then
            printOutput "1" "Curl to Telegram (sendMessage) returned an empty string"
        elif [[ "$(jq -M -r ".ok" <<<"${telegramOutput}" 2>/dev/null)" != "true" ]]; then
            printOutput "1" "Failed to send Telegram message:"
            while IFS= read -r line; do printOutput "1" "${line}"; done < <(jq . <<<"${telegramOutput}" 2>/dev/null || echo "${telegramOutput}")
        else
            printOutput "2" "Telegram message sent successfully"
        fi
    done
}

loadEnv () {
    local requireValid="${1:-strict}"
    if [[ -e "${envFile}" ]]; then
        # shellcheck source=/dev/null
        source "${envFile}"
    else
        if [[ "${requireValid}" == "optional" ]]; then
            return 0
        fi
        badExit "5" "Error: \"${envFile}\" does not appear to exist"
    fi

    # Normalize optional defaults
    if ! [[ "${updateCheck,,}" =~ ^(yes|no|true|false)$ ]]; then updateCheck="No"; fi
    if ! [[ "${outputVerbosity}" =~ ^[0-3]$ ]]; then outputVerbosity="1"; fi
    telegramAddr="${telegramAddr:-api.telegram.org}"
    ipv6Mode="${ipv6Mode:-none}"

    if [[ "${requireValid}" == "optional" ]]; then
        return 0
    fi

    local varFail="0"
    local z

    if [[ "${#allowedDNS[@]}" -eq 0 ]]; then
        printOutput "1" "allowedDNS array is empty"
        varFail="1"
    else
        for z in "${allowedDNS[@]}"; do
            if ! isValidIPv4OrCIDR "${z}"; then
                printOutput "1" "Invalid allowedDNS entry: ${z}"
                varFail="1"
            fi
        done
    fi

    if ! isValidIPv4 "${primaryDNS}"; then
        printOutput "1" "Invalid primaryDNS: ${primaryDNS:-<empty>}"
        varFail="1"
    fi

    if [[ -n "${secondaryDNS}" ]] && ! isValidIPv4 "${secondaryDNS}"; then
        printOutput "1" "Invalid secondaryDNS: ${secondaryDNS}"
        varFail="1"
    fi

    if ! isValidIPv4 "${tertiaryDNS}"; then
        printOutput "1" "Invalid tertiaryDNS: ${tertiaryDNS:-<empty>}"
        varFail="1"
    fi

    if ! [[ "${dnsPort}" =~ ^[0-9]{1,5}$ ]] || (( 10#${dnsPort} < 1 || 10#${dnsPort} > 65535 )); then
        printOutput "1" "Invalid dnsPort: ${dnsPort:-<empty>}"
        varFail="1"
    fi

    if ! [[ "${testDomain}" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; then
        printOutput "1" "Invalid testDomain: ${testDomain:-<empty>}"
        varFail="1"
    fi

    if [[ "${#vlanInterfaces[@]}" -eq 0 ]]; then
        printOutput "1" "vlanInterfaces array is empty"
        varFail="1"
    fi

    if ! [[ "${ipv6Mode,,}" =~ ^(none|off|disable|captive)$ ]]; then
        printOutput "1" "Invalid ipv6Mode: ${ipv6Mode} (expected: none, off, disable, or captive)"
        varFail="1"
    fi

    if [[ "${varFail}" -eq 1 ]]; then
        badExit "6" "Configuration validation failed in ${envFile}; see errors above"
    fi
}

checkForUpdate () {
    local remoteHash localHash
    remoteHash="$(curl -fsSL --connect-timeout 3 --max-time 5 "${updateURL}" 2>/dev/null | md5sum | awk '{print $1}')"
    if [[ -z "${remoteHash}" ]]; then
        printOutput "3" "Unable to check remote version"
        return 0
    fi
    localHash="$(md5sum "${realPath}" | awk '{print $1}')"
    if [[ "${remoteHash}" != "${localHash}" ]]; then
        printOutput "0" "A newer version is available (run '${0##*/} --update')"
    else
        printOutput "3" "Script is up to date"
    fi
}

selfUpdate () {
    local tmpFile remoteHash localHash
    tmpFile="$(mktemp)" || badExit "9" "Failed to create temporary file for update"

    if ! curl -fsSL --connect-timeout 10 --max-time 30 "${updateURL}" -o "${tmpFile}"; then
        rm -f "${tmpFile}"
        badExit "9" "Failed to download update from ${updateURL}"
    fi

    if ! [[ -s "${tmpFile}" ]] || ! head -n 1 "${tmpFile}" | grep -q "^#!.*bash"; then
        rm -f "${tmpFile}"
        badExit "9" "Downloaded update does not appear to be a valid bash script"
    fi

    if ! bash -n "${tmpFile}" > /dev/null 2>&1; then
        rm -f "${tmpFile}"
        badExit "9" "Downloaded update failed bash syntax check"
    fi

    remoteHash="$(md5sum "${tmpFile}" | awk '{print $1}')"
    localHash="$(md5sum "${realPath}" | awk '{print $1}')"

    if [[ "${remoteHash}" == "${localHash}" ]]; then
        rm -f "${tmpFile}"
        printOutput "0" "Already running the latest version"
        cleanExit
    fi

    if cp "${tmpFile}" "${realPath}" && chmod +x "${realPath}"; then
        rm -f "${tmpFile}"
        printOutput "0" "Updated ${scriptName} successfully"
        cleanExit
    else
        rm -f "${tmpFile}"
        badExit "9" "Failed to replace ${realPath}"
    fi
}

#############################
##     Unique Functions    ##
#############################
removeRules () {
    local ruleNum
    printOutput "3" "Initiating rule removal"

    # IPv4 NAT PREROUTING jumps + CAPTIVE_DNS chain
    while IFS= read -r ruleNum; do
        [[ -z "${ruleNum}" ]] && continue
        printOutput "2" "Removing IPv4 NAT PREROUTING jump rule ${ruleNum}"
        iptables -w 30 -t nat -D PREROUTING "${ruleNum}"
    done < <(iptables -w 30 -n -t nat -L PREROUTING --line-numbers 2>/dev/null | awk -v c="${v4NatChain}" '$2 == c {print $1}' | sort -nr)

    if iptables -w 30 -t nat -L "${v4NatChain}" > /dev/null 2>&1; then
        printOutput "2" "Flushing and deleting IPv4 NAT chain ${v4NatChain}"
        iptables -w 30 -t nat -F "${v4NatChain}"
        iptables -w 30 -t nat -X "${v4NatChain}"
    fi

    # IPv6 filter INPUT & FORWARD jumps + CAPTIVE_DNS_BLOCK chain
    local chain
    for chain in INPUT FORWARD; do
        while IFS= read -r ruleNum; do
            [[ -z "${ruleNum}" ]] && continue
            printOutput "2" "Removing IPv6 ${chain} jump rule ${ruleNum}"
            ip6tables -w 30 -D "${chain}" "${ruleNum}"
        done < <(ip6tables -w 30 -n -L "${chain}" --line-numbers 2>/dev/null | awk -v c="${v6BlockChain}" '$2 == c {print $1}' | sort -nr)
    done

    if ip6tables -w 30 -L "${v6BlockChain}" > /dev/null 2>&1; then
        printOutput "2" "Flushing and deleting IPv6 filter chain ${v6BlockChain}"
        ip6tables -w 30 -F "${v6BlockChain}"
        ip6tables -w 30 -X "${v6BlockChain}"
    fi

    # IPv6 NAT PREROUTING jumps + CAPTIVE_DNS chain
    while IFS= read -r ruleNum; do
        [[ -z "${ruleNum}" ]] && continue
        printOutput "2" "Removing IPv6 NAT PREROUTING jump rule ${ruleNum}"
        ip6tables -w 30 -t nat -D PREROUTING "${ruleNum}"
    done < <(ip6tables -w 30 -n -t nat -L PREROUTING --line-numbers 2>/dev/null | awk -v c="${v6NatChain}" '$2 == c {print $1}' | sort -nr)

    if ip6tables -w 30 -t nat -L "${v6NatChain}" > /dev/null 2>&1; then
        printOutput "2" "Flushing and deleting IPv6 NAT chain ${v6NatChain}"
        ip6tables -w 30 -t nat -F "${v6NatChain}"
        ip6tables -w 30 -t nat -X "${v6NatChain}"
    fi

    printOutput "3" "Rule removal complete"
}

addRules () {
    local targetV4="${1}"
    local allowedV4Input="${2}"
    local targetV6=""
    local allowedV6=""
    local z intfc proto
    local -a allowAddr allowAddrV6

    printOutput "3" "Initiating rule adding"
    if ! isValidIPv4 "${targetV4}"; then
        badExit "1" "${targetV4} is not a valid IPv4 address"
    fi

    read -r -a allowAddr <<<"${allowedV4Input}"
    if [[ "${#allowAddr[@]}" -eq 0 ]]; then
        allowAddr=("${targetV4}")
    fi
    for z in "${allowAddr[@]}"; do
        if ! isValidIPv4OrCIDR "${z}"; then
            badExit "2" "${z} is not a valid IPv4 address or CIDR range"
        fi
    done

    # Infer corresponding IPv6 variables based on the active IPv4 target
    if [[ "${targetV4}" == "${primaryDNS}" ]]; then
        targetV6="${primaryDNSv6}"
        allowedV6="${allowedDNSv6[*]}"
    elif [[ -n "${secondaryDNS}" && "${targetV4}" == "${secondaryDNS}" ]]; then
        targetV6="${secondaryDNSv6}"
        allowedV6="${secondaryDNSv6}"
    elif [[ "${targetV4}" == "${tertiaryDNS}" ]]; then
        targetV6="${tertiaryDNSv6}"
        allowedV6="${tertiaryDNSv6}"
    fi

    # Build IPv4 CAPTIVE_DNS NAT chain
    iptables -w 30 -t nat -N "${v4NatChain}" 2>/dev/null || iptables -w 30 -t nat -F "${v4NatChain}"
    for z in "${allowAddr[@]}"; do
        iptables -w 30 -t nat -A "${v4NatChain}" -s "${z}" -j RETURN
        iptables -w 30 -t nat -A "${v4NatChain}" -d "${z}" -j RETURN
    done
    for proto in udp tcp; do
        iptables -w 30 -t nat -A "${v4NatChain}" -p "${proto}" --dport "${dnsPort}" -j DNAT --to-destination "${targetV4}:${dnsPort}"
    done

    # Build IPv6 chain depending on ipv6Mode
    if [[ "${ipv6Mode,,}" == "disable" ]]; then
        ip6tables -w 30 -N "${v6BlockChain}" 2>/dev/null || ip6tables -w 30 -F "${v6BlockChain}"
        ip6tables -w 30 -A "${v6BlockChain}" -p udp --dport "${dnsPort}" -j REJECT --reject-with icmp6-port-unreachable
        ip6tables -w 30 -A "${v6BlockChain}" -p tcp --dport "${dnsPort}" -j REJECT --reject-with tcp-reset
    elif [[ "${ipv6Mode,,}" == "captive" && -n "${targetV6}" ]]; then
        read -r -a allowAddrV6 <<<"${allowedV6}"
        if [[ "${#allowAddrV6[@]}" -eq 0 ]]; then
            allowAddrV6=("${targetV6}")
        fi
        ip6tables -w 30 -t nat -N "${v6NatChain}" 2>/dev/null || ip6tables -w 30 -t nat -F "${v6NatChain}"
        for z in "${allowAddrV6[@]}"; do
            ip6tables -w 30 -t nat -A "${v6NatChain}" -s "${z}" -j RETURN
            ip6tables -w 30 -t nat -A "${v6NatChain}" -d "${z}" -j RETURN
        done
        for proto in udp tcp; do
            ip6tables -w 30 -t nat -A "${v6NatChain}" -p "${proto}" --dport "${dnsPort}" -j DNAT --to-destination "[${targetV6}]:${dnsPort}"
        done
    fi

    # Attach VLAN interfaces to the chains
    for intfc in "${vlanInterfaces[@]}"; do
        printOutput "2" "Forcing interface ${intfc} to ${targetV4}:${dnsPort} (IPv4 UDP/TCP)"
        for proto in udp tcp; do
            iptables -w 30 -t nat -A PREROUTING -i "${intfc}" -p "${proto}" --dport "${dnsPort}" -j "${v4NatChain}"
        done

        if [[ "${ipv6Mode,,}" == "disable" ]]; then
            printOutput "2" "Rejecting IPv6 DNS on interface ${intfc} (UDP/TCP)"
            for proto in udp tcp; do
                ip6tables -w 30 -I INPUT -i "${intfc}" -p "${proto}" --dport "${dnsPort}" -j "${v6BlockChain}"
                ip6tables -w 30 -I FORWARD -i "${intfc}" -p "${proto}" --dport "${dnsPort}" -j "${v6BlockChain}"
            done
        elif [[ "${ipv6Mode,,}" == "captive" && -n "${targetV6}" ]]; then
            printOutput "2" "Forcing interface ${intfc} to [${targetV6}]:${dnsPort} (IPv6 UDP/TCP)"
            for proto in udp tcp; do
                ip6tables -w 30 -t nat -A PREROUTING -i "${intfc}" -p "${proto}" --dport "${dnsPort}" -j "${v6NatChain}"
            done
        fi
    done

    printOutput "3" "Rule adding complete"
}

showRules () {
    echo "--- IPv4 Captive DNS Jumps (NAT PREROUTING) ---"
    iptables -w 30 -n -v -t nat -L PREROUTING --line-numbers | awk -v c="${v4NatChain}" 'NR<=2 || $4 == c'
    echo ""
    echo "--- IPv4 Captive DNS Chain (${v4NatChain}) ---"
    if iptables -w 30 -t nat -L "${v4NatChain}" > /dev/null 2>&1; then
        iptables -w 30 -n -v -t nat -L "${v4NatChain}" --line-numbers
    else
        echo "(not active)"
    fi

    if ip6tables -w 30 -t nat -L "${v6NatChain}" > /dev/null 2>&1; then
        echo ""
        echo "--- IPv6 Captive DNS Jumps (NAT PREROUTING) ---"
        ip6tables -w 30 -n -v -t nat -L PREROUTING --line-numbers | awk -v c="${v6NatChain}" 'NR<=2 || $4 == c'
        echo ""
        echo "--- IPv6 Captive DNS Chain (${v6NatChain}) ---"
        ip6tables -w 30 -n -v -t nat -L "${v6NatChain}" --line-numbers
    fi

    if ip6tables -w 30 -L "${v6BlockChain}" > /dev/null 2>&1; then
        echo ""
        echo "--- IPv6 Rejection Jumps (INPUT) ---"
        ip6tables -w 30 -n -v -L INPUT --line-numbers | awk -v c="${v6BlockChain}" 'NR<=2 || $4 == c'
        echo ""
        echo "--- IPv6 Rejection Jumps (FORWARD) ---"
        ip6tables -w 30 -n -v -L FORWARD --line-numbers | awk -v c="${v6BlockChain}" 'NR<=2 || $4 == c'
        echo ""
        echo "--- IPv6 Rejection Chain (${v6BlockChain}) ---"
        ip6tables -w 30 -n -v -L "${v6BlockChain}" --line-numbers
    fi
}

testDNS () {
    local target="${1}"
    local delays=(5 15 0)
    local attempt=1
    local delay

    printOutput "3" "Initiating DNS test via lookup of [${testDomain}] on ${target}"
    for delay in "${delays[@]}"; do
        if host -W 5 "${testDomain}" "${target}" > /dev/null 2>&1; then
            printOutput "2" "DNS test attempt ${attempt} succeeded: ${target}"
            return 0
        fi
        printOutput "1" "DNS test attempt ${attempt} failed: ${target}"
        if [[ "${delay}" -gt 0 ]]; then
            sleep "${delay}"
        fi
        attempt=$((attempt + 1))
    done
    return 1
}

#############################
##       Signal Traps      ##
#############################
trap "badExit SIGINT" INT
trap "badExit SIGQUIT" QUIT
trap "badExit SIGTERM" TERM

#############################
##  Positional parameters  ##
#############################
case "${1,,}" in
    "-h"|"--help")
        echo "-h  --help      Displays this help message"
        echo "-u  --update    Self-update to the most recent version"
        echo "-r  --rules     Displays current captive DNS rules"
        echo "-d  --delete    Deletes current captive DNS rules"
        echo "-s  --set       Sets captive DNS rules: -s <target_ip> [\"allowed_cidr1 allowed_cidr2\"]"
        echo "--install       Installs script to cron and on_boot.d"
        echo "--uninstall     Removes the script from cron and on_boot.d"
        cleanExit "silent"
    ;;
    "-u"|"--update")
        acquireLock
        loadEnv "optional"
        selfUpdate
    ;;
    "-r"|"--rules")
        loadEnv "optional"
        showRules
        cleanExit "silent"
    ;;
    "-d"|"--delete")
        acquireLock
        loadEnv "optional"
        removeRules
        cleanExit
    ;;
    "-s"|"--set")
        shift
        acquireLock
        loadEnv "strict"
        manualTarget="${1}"
        manualAllowed="${2}"
        if ! isValidIPv4 "${manualTarget}"; then
            badExit "1" "Usage: ${scriptName} -s <target_ipv4> [\"allowed_cidrs\"] (${manualTarget:-<empty>} is not a valid IPv4 address)"
        fi
        if [[ -z "${manualAllowed}" ]]; then
            if [[ "${manualTarget}" == "${primaryDNS}" ]]; then
                manualAllowed="${allowedDNS[*]}"
            else
                manualAllowed="${manualTarget}"
            fi
        fi
        # Validate allowed entries before tearing down active rules
        read -r -a manualAllowArr <<<"${manualAllowed}"
        for z in "${manualAllowArr[@]}"; do
            if ! isValidIPv4OrCIDR "${z}"; then
                badExit "2" "${z} is not a valid IPv4 address or CIDR range"
            fi
        done
        removeRules
        addRules "${manualTarget}" "${manualAllowed}"
        cleanExit
    ;;
    "--install")
        cronFile="/etc/cron.d/${scriptName%.bash}"
        bootFile="/data/on_boot.d/10-captive-dns.sh"
        echo "* * * * * root ${realPath}" > "${cronFile}"
        chmod 644 "${cronFile}"
        /etc/init.d/cron restart
        if [[ -d "/data/on_boot.d" ]]; then
            cat <<EOF > "${bootFile}"
#!/bin/sh
echo "* * * * * root ${realPath}" > "${cronFile}"
chmod 644 "${cronFile}"
/etc/init.d/cron restart
EOF
            chmod +x "${bootFile}"
        else
            printOutput "1" "Warning: /data/on_boot.d does not exist; cron installed, but boot persistence was skipped"
        fi
        cleanExit "silent"
    ;;
    "--uninstall")
        rm -f "/etc/cron.d/${scriptName%.bash}" "/data/on_boot.d/10-captive-dns.sh"
        /etc/init.d/cron restart
        cleanExit "silent"
    ;;
    "")
        # Continue to main payload
    ;;
    *)
        echo "Unknown option: ${1} (use --help for usage)"
        exit 1
    ;;
esac

#############################
##   Initiate .env & Lock  ##
#############################
acquireLock
loadEnv "strict"

#############################
##         Payload         ##
#############################
printOutput "2" "Verifying internet connectivity"
if ! ping -w 5 -c 1 "${tertiaryDNS}" > /dev/null 2>&1; then
    badExit "7" "Internet appears to be offline"
else
    printOutput "3" "Internet connectivity verified"
fi

if [[ "${updateCheck,,}" =~ ^(yes|true)$ ]]; then
    checkForUpdate
fi

# Fetch currently active captive DNS IP from our dedicated chain
readarray -t captiveDNS < <(iptables -w 30 -n -t nat -L "${v4NatChain}" 2>/dev/null | grep -Eo "to:([0-9]{1,3}\.){3}[0-9]{1,3}:${dnsPort}" | grep -Eo "([0-9]{1,3}\.){3}[0-9]{1,3}" | sort -u)

if [[ "${#captiveDNS[@]}" -ge 2 ]]; then
    badExit "8" "More than one captive DNS entry found in ${v4NatChain}"
fi

# Verify PREROUTING jumps match expected VLAN count (UDP + TCP per interface)
expectedJumps=$(( ${#vlanInterfaces[@]} * 2 ))
activeJumps="$(iptables -w 30 -n -t nat -L PREROUTING 2>/dev/null | awk -v c="${v4NatChain}" '$1 == c {count++} END {print count+0}')"

# Determine current state
currentCaptive="null [None set]"
currentName="null"
if [[ "${#captiveDNS[@]}" -eq 1 && "${activeJumps}" -gt 0 ]]; then
    currentCaptive="${captiveDNS[0]}"
    if [[ "${currentCaptive}" == "${primaryDNS}" ]]; then currentName="primary"
    elif [[ -n "${secondaryDNS}" && "${currentCaptive}" == "${secondaryDNS}" ]]; then currentName="secondary"
    elif [[ "${currentCaptive}" == "${tertiaryDNS}" ]]; then currentName="tertiary"
    else currentName="unknown"
    fi
fi

printOutput "3" "Current Captive DNS is ${currentName}: ${currentCaptive} (${activeJumps}/${expectedJumps} PREROUTING jumps)"

# Test sequentially to find the best available DNS
desiredDns="${tertiaryDNS}"
desiredName="tertiary"
allowedDesired="${tertiaryDNS}"

printOutput "2" "Testing Primary DNS server: ${primaryDNS}"
if testDNS "${primaryDNS}"; then
    printOutput "2" "Primary DNS check succeeded"
    desiredDns="${primaryDNS}"
    desiredName="primary"
    allowedDesired="${allowedDNS[*]}"
else
    printOutput "1" "Primary DNS check failed"
    if [[ -n "${secondaryDNS}" && "${secondaryDNS}" != "${tertiaryDNS}" ]]; then
        printOutput "2" "Testing Secondary DNS server: ${secondaryDNS}"
        if testDNS "${secondaryDNS}"; then
            printOutput "2" "Secondary DNS check succeeded"
            desiredDns="${secondaryDNS}"
            desiredName="secondary"
            allowedDesired="${secondaryDNS}"
        else
            printOutput "1" "Secondary DNS check failed"
            printOutput "2" "Falling back to Tertiary DNS server: ${tertiaryDNS}"
        fi
    else
        printOutput "2" "No separate Secondary DNS configured; falling back to Tertiary DNS server: ${tertiaryDNS}"
    fi
fi

# Execute state change or repair incomplete jumps if needed
if [[ "${currentCaptive}" != "${desiredDns}" ]]; then
    printOutput "2" "Changing Captive DNS from ${currentCaptive} to ${desiredDns}"
    removeRules
    addRules "${desiredDns}" "${allowedDesired}"
    eventText="<b>Captive DNS Status Change</b>${lineBreak}Captive DNS switched from ${currentName} [${currentCaptive}] to ${desiredName} [${desiredDns}]"
    sendTelegramMessage "${eventText}"
elif [[ "${activeJumps}" -ne "${expectedJumps}" ]]; then
    printOutput "2" "Detected incomplete PREROUTING jumps (${activeJumps}/${expectedJumps}); reapplying rules for ${desiredName} [${desiredDns}]"
    removeRules
    addRules "${desiredDns}" "${allowedDesired}"
else
    printOutput "2" "Captive DNS is already correctly set to ${desiredName} [${desiredDns}]. No action needed."
fi

#############################
##       End of file       ##
#############################
cleanExit