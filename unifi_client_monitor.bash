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
# Monitors /var/log/daemon.log on a UniFi OS gateway (e.g., UDM Pro) for DHCPACK entries,
# logs newly seen (VLAN, MAC, IP) tuples to SQLite, resolves local PTR names via DNS, and
# sends Telegram (and optional Apprise) notifications.
#
# Use '--install' to persist across reboots and firmware updates via a /data/on_boot.d/
# wrapper that recreates and starts a dedicated systemd service (unifi-client-monitor.service).

#############################
##        Changelog        ##
#############################
# 2026-12-17
# Added external .env support (unifi_client_monitor.env) and updateCheck / safe self-update
# Added --install/--uninstall using a regular on_boot.d wrapper + systemd service with --no-block startup
# Added atomic temp-file download and --version verification when bootstrapping yq
# Added --foreground mode and ran readLog directly in daemon PID so the lockfile is kept alive
# Fixed Telegram early-boot crashes by retrying transient curl errors instead of calling badExit
# Migrated Telegram payloads to yq v4 JSON POST (removes xxd dependency), added HTML escaping, telegramAddr fallback, and optional Apprise
# Replaced brittle syslog read -r parsing with timestamp-agnostic DHCPACK regex and single-stream tail -n +1 -F
# Added explicit PATH, mkdir -p for logDir, host -W 5 timeout, SQLite busy timeout, and arch detection
# 2025-05-10
# Derived scriptName from realPath to avoid symlink-induced DB duplicates
# Extracted processDhcpLine helper and added message_thread_id support

#############################
##       Installation      ##
#############################
# 1. Place this script at '/data/scripts/unifi_client_monitor.bash' and run 'chmod +x'.
# 2. Copy 'unifi_client_monitor.env.example' to 'unifi_client_monitor.env' and configure it.
# 3. Run '/data/scripts/unifi_client_monitor.bash --install' to create the systemd service and on_boot.d wrapper.

#############################
##      Sanity checks      ##
#############################
if [[ -z "${BASH_VERSINFO[0]}" || "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "This script requires Bash version 4 or greater"
    exit 255
fi

# Explicit PATH for cron, systemd, and on_boot.d
PATH="/root/bin:/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# Symlink-aware paths: .env follows invoked name when present; DB/lock/log follow realPath
# to avoid symlink-induced duplicate SQLite databases.
invokedDir="$(cd "$(dirname "${0}")" && pwd)"
invokedName="$(basename "${0}")"
realPath="$(realpath "${0}")"
targetDir="${realPath%/*}"
targetName="$(basename "${realPath}")"
baseName="${targetName%.*}"

envFile="${invokedDir}/${invokedName%.*}.env"
if ! [[ -e "${envFile}" ]] && [[ -e "${targetDir}/${baseName}.env" ]]; then
    envFile="${targetDir}/${baseName}.env"
fi

sqliteDb="${targetDir}/${baseName}.db"
lockFile="${targetDir}/.${baseName}.lock"
logDir="${targetDir}/logs"
logFile="${logDir}/${baseName}.log"
daemonLog="/var/log/daemon.log"
serviceName="unifi-client-monitor"
serviceFile="/etc/systemd/system/${serviceName}.service"
bootFile="/data/on_boot.d/11-unifi-client-monitor.sh"
updateURL="https://raw.githubusercontent.com/goose-ws/bash-scripts/main/unifi_client_monitor.bash"

# Safe defaults prior to loading .env
outputVerbosity="3"
lockAcquired="0"
updateCheck="No"
telegramAddr="api.telegram.org"

# Enable ANSI colors only when writing to an interactive terminal
if [[ -t 1 ]]; then
    colorRed=$'\033[0;31m'
    colorYellow=$'\033[0;33m'
    colorGreen=$'\033[0;32m'
    colorCyan=$'\033[0;36m'
    colorPurple=$'\033[0;35m'
    colorReset=$'\033[0m'
else
    colorRed=""
    colorYellow=""
    colorGreen=""
    colorCyan=""
    colorPurple=""
    colorReset=""
fi

#############################
##    Standard Functions   ##
#############################
printOutput () {
    local level="${1}"
    local msg="${2}"
    local logLevel

    if [[ -n "${telegramBotId}" ]]; then
        msg="${msg//${telegramBotId}/[REDACTED_BOT_TOKEN]}"
    fi

    case "${level}" in
        0) logLevel="[${colorRed}reqrd${colorReset}]";;
        1) logLevel="[${colorRed}error${colorReset}]";;
        2) logLevel="[${colorYellow}warn${colorReset}] ";;
        3) logLevel="[${colorGreen}info${colorReset}] ";;
        4) logLevel="[${colorCyan}verb${colorReset}] ";;
        5) logLevel="[${colorPurple}DEBUG${colorReset}]";;
        *) logLevel="[${colorGreen}info${colorReset}] ";;
    esac

    if [[ "${level}" -le "${outputVerbosity}" ]]; then
        printf '%s   ::   %s   ::   %s %s\n' "${invokedName}" "$(date "+%Y-%m-%d %H:%M:%S")" "${logLevel}" "${msg}"
    fi
}

ensureCoreDeps () {
    # Best-effort recovery of yq and sqlite3 (commonly wiped after UniFi firmware upgrades)
    if ! command -v yq > /dev/null 2>&1; then
        local arch yqBin tmpYq
        arch="$(uname -m 2>/dev/null)"
        case "${arch}" in
            aarch64|arm64) yqBin="yq_linux_arm64";;
            x86_64|amd64)  yqBin="yq_linux_amd64";;
            armv7l|armhf)  yqBin="yq_linux_arm";;
            *) yqBin="yq_linux_arm64";;
        esac
        printOutput "2" "yq not found; attempting download (${yqBin})"
        tmpYq="$(mktemp)"
        if [[ -n "${tmpYq}" ]]; then
            if command -v curl > /dev/null 2>&1; then
                curl -fsSL --connect-timeout 10 --max-time 60 \
                    "https://github.com/mikefarah/yq/releases/latest/download/${yqBin}" -o "${tmpYq}" || rm -f "${tmpYq}"
            elif command -v wget > /dev/null 2>&1; then
                wget -T 30 --tries=2 -q \
                    "https://github.com/mikefarah/yq/releases/latest/download/${yqBin}" -O "${tmpYq}" || rm -f "${tmpYq}"
            else
                rm -f "${tmpYq}"
            fi

            if [[ -s "${tmpYq}" ]]; then
                chmod +x "${tmpYq}"
                if "${tmpYq}" --version > /dev/null 2>&1; then
                    mv -f "${tmpYq}" /usr/bin/yq
                else
                    printOutput "1" "Downloaded yq binary failed verification"
                    rm -f "${tmpYq}"
                fi
            fi
        fi
    fi

    if ! command -v sqlite3 > /dev/null 2>&1 && command -v apt-get > /dev/null 2>&1; then
        printOutput "2" "sqlite3 not found; attempting apt-get install"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq > /dev/null 2>&1 \
            && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq sqlite3 > /dev/null 2>&1
    fi

    local -a depsArr=("awk" "basename" "chmod" "cp" "curl" "date" "grep" "head" "host" "md5sum" "mkdir" "mktemp" "printf" "realpath" "rm" "sqlite3" "tail" "uname" "yq")
    local depFail="0"
    local dep
    for dep in "${depsArr[@]}"; do
        if ! command -v "${dep}" > /dev/null 2>&1; then
            printOutput "1" "Missing dependency [${dep}]"
            depFail="1"
        fi
    done
    if [[ "${depFail}" -eq 1 ]]; then
        printOutput "1" "Dependency check failed"
        exit 255
    fi
}

acquireLock () {
    if [[ -e "${lockFile}" ]]; then
        local existingPid
        existingPid="$(<"${lockFile}")"
        if [[ -n "${existingPid}" ]] && kill -0 "${existingPid}" > /dev/null 2>&1; then
            printOutput "3" "Already running PID [${existingPid}], exiting"
            exit 0
        else
            printOutput "2" "Removing stale lockfile for PID [${existingPid:-unknown}]"
            rm -f "${lockFile}"
        fi
    fi
    echo "${$}" > "${lockFile}"
    lockAcquired="1"
}

removeLock () {
    if [[ "${lockAcquired}" -eq 1 ]]; then
        if rm -f "${lockFile}"; then
            lockAcquired="0"
            if [[ "${1}" != "silent" ]]; then
                printOutput "4" "Lockfile removed"
            fi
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
        printOutput "1" "${2} [Error code: ${1}]"
        exit "${1}"
    fi
}

htmlEscape () {
    local s="${1}"
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
    printf '%s' "${s}"
}

sqlEscape () {
    printf '%s' "${1//\'/\'\'}"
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

tgCurl () {
    # Usage: tgCurl <URL> [JSON_BODY]
    # Sets global tgResponse; retries transient network/DNS/timeout errors without killing the daemon.
    local url="${1}"
    local body="${2}"
    local -a delays=(5 10 20)
    local attempt=0
    local rc=0

    while true; do
        if [[ -n "${body}" ]]; then
            tgResponse="$(curl -skL --connect-timeout 10 --max-time 20 \
                -H "Host: api.telegram.org" \
                -H "Content-Type: application/json" \
                -X POST -d "${body}" \
                "${url}" 2>&1)"
        else
            tgResponse="$(curl -skL --connect-timeout 10 --max-time 20 \
                -H "Host: api.telegram.org" \
                "${url}" 2>&1)"
        fi
        rc="${?}"

        if [[ "${rc}" -eq 0 && -n "${tgResponse}" ]]; then
            return 0
        fi

        # Retry transient failures: DNS (6), connect (7), timeout (28), TLS (35), empty (52), recv (56)
        if [[ "${rc}" =~ ^(6|7|28|35|52|56)$ && "${attempt}" -lt "${#delays[@]}" ]]; then
            printOutput "2" "Telegram curl error (${rc}); retrying in ${delays[${attempt}]}s (attempt $((attempt + 1))/${#delays[@]})"
            sleep "${delays[${attempt}]}"
            attempt=$((attempt + 1))
            continue
        fi

        printOutput "1" "Telegram curl failed (exit ${rc}): ${tgResponse:-<empty>}"
        return 1
    done
}

sendTelegramMessage () {
    local messageText="${1}"
    if [[ -z "${telegramBotId}" ]] || [[ -z "${telegramChannelId[0]}" ]]; then
        return 0
    fi

    local tgHost="${telegramAddr:-api.telegram.org}"
    local baseUrl="https://${tgHost}/bot${telegramBotId}"

    if ! tgCurl "${baseUrl}/getMe"; then
        return 1
    fi
    if [[ "$(yq -p json '.ok // false' <<<"${tgResponse}" 2>/dev/null)" != "true" ]]; then
        printOutput "1" "Telegram bot API check failed"
        return 1
    fi
    printOutput "4" "Telegram bot API key authenticated [$(yq -p json '.result.username // "unknown"' <<<"${tgResponse}" 2>/dev/null)]"

    local entry chanId extraParams payload pair key val anyFailed=0
    local -a pairs
    for entry in "${telegramChannelId[@]}"; do
        [[ -z "${entry}" ]] && continue

        chanId="${entry%%&*}"
        extraParams="${entry#${chanId}}"

        # Backwards compatibility if telegramThreadId is set separately in .env
        if [[ -n "${telegramThreadId}" && "${extraParams}" != *"message_thread_id="* ]]; then
            extraParams="${extraParams}&message_thread_id=${telegramThreadId}"
        fi

        payload="$(CHAT_ID="${chanId}" TEXT="${messageText}" yq -n -o json \
            '.chat_id = strenv(CHAT_ID) | .text = strenv(TEXT) | .parse_mode = "HTML"')"

        if [[ -n "${extraParams}" ]]; then
            IFS='&' read -ra pairs <<< "${extraParams#&}"
            for pair in "${pairs[@]}"; do
                [[ -z "${pair}" || "${pair}" != *=* ]] && continue
                key="${pair%%=*}"
                val="${pair#*=}"
                if [[ "${key}" == "silent" ]]; then
                    key="disable_notification"
                fi
                if [[ "${val}" =~ ^[0-9]+$ || "${val}" == "true" || "${val}" == "false" ]]; then
                    payload="$(K="${key}" V="${val}" yq -p json -o json '.[strenv(K)] = env(V)' <<<"${payload}")"
                else
                    payload="$(K="${key}" V="${val}" yq -p json -o json '.[strenv(K)] = strenv(V)' <<<"${payload}")"
                fi
            done
        fi

        if ! tgCurl "${baseUrl}/getChat?chat_id=${chanId}"; then
            anyFailed=1
            continue
        fi
        if [[ "$(yq -p json '.ok // false' <<<"${tgResponse}" 2>/dev/null)" != "true" ]]; then
            printOutput "1" "Telegram channel check failed for ${chanId}"
            anyFailed=1
            continue
        fi
        printOutput "4" "Telegram channel authenticated [$(yq -p json '.result.title // .result.username // .result.id' <<<"${tgResponse}" 2>/dev/null)]"

        if ! tgCurl "${baseUrl}/sendMessage" "${payload}"; then
            anyFailed=1
            continue
        fi
        if [[ "$(yq -p json '.ok // false' <<<"${tgResponse}" 2>/dev/null)" != "true" ]]; then
            printOutput "1" "Failed to send Telegram message: $(yq -p json -o json '.' <<<"${tgResponse}" 2>/dev/null || echo "${tgResponse}")"
            anyFailed=1
        else
            printOutput "4" "Telegram message sent successfully"
        fi
    done

    return "${anyFailed}"
}

sendAppriseMessage () {
    local bodyText="${1}"
    if [[ -z "${appriseUrl}" ]]; then
        return 0
    fi

    local payload response httpCode body rc
    payload="$(TITLE="UniFi Client Monitor" BODY="${bodyText}" yq -n -o json '.title = strenv(TITLE) | .body = strenv(BODY)')"

    response="$(curl -skL --connect-timeout 10 --max-time 20 -X POST \
        -H "Content-Type: application/json" \
        -d "${payload}" \
        -w $'\n%{http_code}' \
        "${appriseUrl}" 2>&1)"
    rc="${?}"
    if [[ "${rc}" -ne 0 ]]; then
        printOutput "1" "Curl to Apprise returned exit code: ${rc}"
        return 1
    fi
    httpCode="${response##*$'\n'}"
    body="${response%$'\n'*}"
    if [[ "${httpCode}" =~ ^2[0-9][0-9]$ ]]; then
        printOutput "4" "Apprise message sent successfully (HTTP ${httpCode})"
    else
        printOutput "1" "Apprise returned HTTP ${httpCode}: ${body}"
        return 1
    fi
}

selfUpdate () {
    local tmpFile oldStartLine newStartLine line
    local -a changelogArr=()

    oldStartLine="0"
    while IFS= read -r line; do
        if [[ "${line}" == "##        Changelog        ##" ]]; then
            oldStartLine="1"
        elif [[ "${oldStartLine}" -eq 1 ]]; then
            oldStartLine="2"
        elif [[ "${oldStartLine}" -eq 2 ]]; then
            oldStartLine="${line}"
            break
        fi
    done < "${realPath}"

    tmpFile="$(mktemp)" || badExit "3" "Unable to create temporary file for update"

    if ! curl -fsSL --connect-timeout 10 --max-time 30 "${updateURL}" -o "${tmpFile}"; then
        rm -f "${tmpFile}"
        badExit "3" "Unable to download update from ${updateURL}"
    fi

    if ! [[ -s "${tmpFile}" ]] || ! head -n 1 "${tmpFile}" | grep -q "^#!.*bash"; then
        rm -f "${tmpFile}"
        badExit "3" "Downloaded file does not appear to be a valid bash script"
    fi

    if ! bash -n "${tmpFile}" > /dev/null 2>&1; then
        rm -f "${tmpFile}"
        badExit "3" "Downloaded update failed bash syntax check"
    fi

    if [[ "$(md5sum "${tmpFile}" | awk '{print $1}')" == "$(md5sum "${realPath}" | awk '{print $1}')" ]]; then
        rm -f "${tmpFile}"
        printOutput "0" "Already running the latest version"
        exit 0
    fi

    newStartLine="0"
    while IFS= read -r line; do
        if [[ "${newStartLine}" -eq 2 ]]; then
            if [[ "${line}" == "${oldStartLine}" || "${line}" == "#############################" ]]; then
                break
            fi
            if [[ "${line:2:1}" =~ ^[0-9]$ ]]; then
                changelogArr+=(" ${line#\#}")
            else
                changelogArr+=("  - ${line#\#}")
            fi
        elif [[ "${newStartLine}" -eq 1 ]]; then
            newStartLine="2"
        elif [[ "${line}" == "##        Changelog        ##" ]]; then
            newStartLine="1"
        fi
    done < "${tmpFile}"

    if cp "${tmpFile}" "${realPath}" && chmod +x "${realPath}"; then
        rm -f "${tmpFile}"
        printOutput "0" "Update complete (run 'systemctl restart ${serviceName}' to reload if running as a service)"
        if [[ "${#changelogArr[@]}" -gt 0 ]]; then
            printOutput "0" "Changelog:"
            for line in "${changelogArr[@]}"; do
                printOutput "0" "${line}"
            done
        fi
        exit 0
    else
        rm -f "${tmpFile}"
        badExit "2" "Update downloaded, but unable to replace or chmod +x ${realPath}"
    fi
}

loadEnv () {
    if [[ -e "${envFile}" ]]; then
        # shellcheck source=/dev/null
        source "${envFile}"
    else
        badExit "5" "Error: \"${envFile}\" does not appear to exist"
    fi

    # Resolve logFile again if logDir was customized in .env
    logFile="${logDir}/${baseName}.log"

    # Strip accidental CR/LF from tokens read from files
    telegramBotId="${telegramBotId//$'\r'/}"
    telegramBotId="${telegramBotId//$'\n'/}"
    telegramAddr="${telegramAddr:-api.telegram.org}"

    if ! [[ "${updateCheck,,}" =~ ^(yes|no|true|false)$ ]]; then
        printOutput "2" "Invalid updateCheck [${updateCheck}], assuming No"
        updateCheck="No"
    fi
    if ! [[ "${outputVerbosity}" =~ ^[0-5]$ ]]; then
        printOutput "2" "Invalid outputVerbosity [${outputVerbosity}], assuming level 3 (Info)"
        outputVerbosity="3"
    fi
    if ! isValidIPv4 "${localDNS}"; then
        badExit "6" "Invalid localDNS IPv4 address in ${envFile}: ${localDNS:-<empty>}"
    fi
}

installService () {
    mkdir -p "${logDir}"

    if ! [[ -d "/data/on_boot.d" ]]; then
        badExit "7" "/data/on_boot.d does not exist; install on-boot-script support first"
    fi

    # Remove existing symlink/file first so redirecting to ${bootFile} cannot overwrite ${realPath}
    if [[ -L "${bootFile}" || -e "${bootFile}" ]]; then
        rm -f "${bootFile}"
    fi

    cat <<EOF > "${serviceFile}"
[Unit]
Description=UniFi Client Monitor (DHCPACK watcher)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=/usr/bin/env bash ${realPath} --foreground
Restart=always
RestartSec=15
StandardOutput=append:${logFile}
StandardError=append:${logFile}

[Install]
WantedBy=multi-user.target
EOF

    cat <<EOF > "${bootFile}"
#!/bin/sh
mkdir -p "${logDir}"
cat <<'UNIT' > "${serviceFile}"
[Unit]
Description=UniFi Client Monitor (DHCPACK watcher)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=/usr/bin/env bash ${realPath} --foreground
Restart=always
RestartSec=15
StandardOutput=append:${logFile}
StandardError=append:${logFile}

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable ${serviceName}.service
systemctl start --no-block ${serviceName}.service
EOF
    chmod +x "${bootFile}"

    if command -v systemctl > /dev/null 2>&1; then
        systemctl daemon-reload
        systemctl enable --now "${serviceName}.service"
        printOutput "0" "Installed ${serviceName}.service and boot wrapper ${bootFile}"
    else
        printOutput "2" "systemctl not found; wrote ${bootFile} only"
    fi
    exit 0
}

uninstallService () {
    if command -v systemctl > /dev/null 2>&1; then
        systemctl disable --now "${serviceName}.service" > /dev/null 2>&1 || true
    fi
    rm -f "${serviceFile}" "${bootFile}"
    if command -v systemctl > /dev/null 2>&1; then
        systemctl daemon-reload
    fi
    printOutput "0" "Removed ${serviceName}.service and ${bootFile}"
    exit 0
}

#############################
##     Unique Functions    ##
#############################
sqDb () {
    local query="${1}"
    local sqOutput
    if sqOutput="$(sqlite3 -cmd ".timeout 5000" "${sqliteDb}" "${query}" 2>&1)"; then
        if [[ -n "${sqOutput}" ]]; then
            printf '%s\n' "${sqOutput}"
        fi
        return 0
    else
        local escQ escOut
        escQ="$(sqlEscape "${query}")"
        escOut="$(sqlEscape "${sqOutput}")"
        sqlite3 -cmd ".timeout 5000" "${sqliteDb}" \
            "INSERT INTO db_log (COMMAND, OUTPUT, TIME) VALUES ('${escQ}', '${escOut}', '$(date '+%Y-%m-%d %H:%M:%S')');" > /dev/null 2>&1 || true
        printOutput "1" "SQLite error: ${sqOutput}"
        return 1
    fi
}

initDb () {
    if sqlite3 -cmd ".timeout 5000" "${sqliteDb}" \
        "CREATE TABLE IF NOT EXISTS client(
            INT_ID INTEGER PRIMARY KEY AUTOINCREMENT,
            VLAN INTEGER,
            MAC TEXT,
            IP TEXT,
            NAME TEXT,
            CREATED TEXT
        );
        CREATE TABLE IF NOT EXISTS db_log(
            INT_ID INTEGER PRIMARY KEY AUTOINCREMENT,
            COMMAND TEXT,
            OUTPUT TEXT,
            TIME TEXT
        );"; then
        printOutput "4" "Verified sqlite DB schema [${sqliteDb}]"
    else
        badExit "1" "Failed to initialize sqlite DB [${sqliteDb}]"
    fi
}

processDhcpLine () {
    local line="${1}"

    # Matches both 3-token BSD syslog timestamps and 1-token ISO-8601 timestamps
    if ! [[ "${line}" =~ DHCPACK\(br([0-9]+)\)[[:space:]]+([0-9]{1,3}(\.[0-9]{1,3}){3})[[:space:]]+([0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5})([[:space:]]+(.*))?$ ]]; then
        return 0
    fi

    local _vlan="${BASH_REMATCH[1]}"
    local _addr="${BASH_REMATCH[2]}"
    local _mac="${BASH_REMATCH[4],,}"
    local _name="${BASH_REMATCH[7]}"

    _name="${_name//$'\r'/}"
    _name="${_name#"${_name%%[![:space:]]*}"}"
    _name="${_name%"${_name##*[![:space:]]}"}"
    [[ -z "${_name}" ]] && _name="[No client name]"

    if ! isValidIPv4 "${_addr}"; then
        printOutput "1" "Ignoring DHCPACK with invalid IPv4 [${_addr}]"
        return 0
    fi

    local escMac escAddr escName dbCount
    escMac="$(sqlEscape "${_mac}")"
    escAddr="$(sqlEscape "${_addr}")"
    escName="$(sqlEscape "${_name}")"

    dbCount="$(sqDb "SELECT COUNT(1) FROM client WHERE VLAN = '${_vlan}' AND MAC = '${escMac}' AND IP = '${escAddr}';")" || return 1
    if ! [[ "${dbCount}" =~ ^[0-9]+$ ]]; then
        printOutput "1" "Unexpected DB count [${dbCount}] for MAC [${_mac}]"
        return 1
    fi
    if [[ "${dbCount}" -ne 0 ]]; then
        printOutput "4" "Skipping previously logged client [${_name}] (VLAN ${_vlan} | ${_mac} | ${_addr})"
        return 0
    fi

    local _locName
    if _locName="$(host -W 5 "${_addr}" "${localDNS}" 2>/dev/null)" && [[ "${_locName}" == *" domain name pointer "* ]]; then
        _locName="$(tail -n 1 <<<"${_locName}")"
        _locName="${_locName#* domain name pointer }"
        _locName="${_locName%.}"
    else
        _locName="[No local DNS record found]"
    fi

    local _macCount _macLogged="No"
    _macCount="$(sqDb "SELECT COUNT(1) FROM client WHERE MAC = '${escMac}';")" || _macCount=0
    if [[ "${_macCount}" =~ ^[0-9]+$ && "${_macCount}" -gt 0 ]]; then
        _macLogged="Yes"
    fi

    if sqDb "INSERT INTO client (VLAN, MAC, IP, NAME, CREATED) VALUES ('${_vlan}', '${escMac}', '${escAddr}', '${escName}', '$(date '+%Y-%m-%d %H:%M:%S')');"; then
        printOutput "3" "Logged new client [${_name}] on VLAN [${_vlan}] | MAC [${_mac}] | IP [${_addr}] | PTR [${_locName}]"

        local htmlMsg plainMsg
        printf -v htmlMsg '<b>UniFi Client Monitor</b>\n\nClient Name: <code>%s</code>\nLocal Name: <code>%s</code>\nVLAN ID: <code>%s</code>\nMAC Address: <code>%s</code>\nMAC seen before: <code>%s</code>\nIP Address: <code>%s</code>' \
            "$(htmlEscape "${_name}")" \
            "$(htmlEscape "${_locName}")" \
            "${_vlan}" \
            "${_mac}" \
            "${_macLogged}" \
            "${_addr}"
        sendTelegramMessage "${htmlMsg}" || true

        if [[ -n "${appriseUrl}" ]]; then
            printf -v plainMsg 'Client Name: %s\nLocal Name: %s\nVLAN ID: %s\nMAC Address: %s\nMAC seen before: %s\nIP Address: %s' \
                "${_name}" "${_locName}" "${_vlan}" "${_mac}" "${_macLogged}" "${_addr}"
            sendAppriseMessage "${plainMsg}" || true
        fi
    else
        printOutput "1" "Failed to log new client [${_name}] on VLAN [${_vlan}] | MAC [${_mac}] | IP [${_addr}]"
    fi
}

readLog () {
    while ! [[ -r "${daemonLog}" ]]; do
        printOutput "3" "Waiting for ${daemonLog} to exist..."
        sleep 5
    done

    printOutput "3" "Monitoring ${daemonLog} (backfill + follow)"
    local line
    while IFS= read -r line; do
        processDhcpLine "${line}"
    done < <(tail -q -n +1 -F "${daemonLog}")
}

#############################
##  Positional parameters  ##
#############################
runMode="daemon"
case "${1,,}" in
    "-h"|"--help")
        echo "-h  --help        Displays this help message"
        echo "-u  --update      Self-update to the most recent version"
        echo "--foreground      Run monitor in foreground (used by systemd)"
        echo "--install         Install systemd service and /data/on_boot.d wrapper"
        echo "--uninstall       Remove systemd service and /data/on_boot.d wrapper"
        exit 0
    ;;
    "-u"|"--update")
        selfUpdate
    ;;
    "--foreground")
        runMode="foreground"
    ;;
    "--install")
        ensureCoreDeps
        loadEnv
        installService
    ;;
    "--uninstall")
        uninstallService
    ;;
    "")
        runMode="daemon"
    ;;
    *)
        echo "Unknown option: ${1} (use --help for usage)"
        exit 1
    ;;
esac

#############################
##   Bootstrap & Run       ##
#############################
ensureCoreDeps
loadEnv
mkdir -p "${logDir}"

if [[ "${updateCheck,,}" =~ ^(yes|true)$ ]]; then
    remoteContent="$(curl -fsSL --connect-timeout 3 --max-time 5 "${updateURL}" 2>/dev/null)"
    if [[ -n "${remoteContent}" ]]; then
        newest="$(printf '%s' "${remoteContent}" | md5sum | awk '{print $1}')"
        current="$(md5sum "${realPath}" | awk '{print $1}')"
        if [[ "${newest}" != "${current}" ]]; then
            printOutput "0" "A newer version is available (run '${invokedName} --update')"
        fi
    fi
fi

# Manual detached launch (fallback when not invoked via systemd --foreground)
if [[ "${runMode}" == "daemon" && -z "${DAEMONIZED}" ]]; then
    if [[ -e "${lockFile}" ]]; then
        existingPid="$(<"${lockFile}")"
        if [[ -n "${existingPid}" ]] && kill -0 "${existingPid}" > /dev/null 2>&1; then
            printOutput "3" "Already running PID [${existingPid}], exiting"
            exit 0
        fi
    fi
    DAEMONIZED=1 setsid bash "${realPath}" --foreground </dev/null >> "${logFile}" 2>&1 &
    printOutput "3" "Started ${baseName} in background [PID ${!}] -> ${logFile}"
    exit 0
fi

# Foreground/daemon worker: holds lockfile for its full lifetime
trap "badExit SIGINT" INT
trap "badExit SIGQUIT" QUIT
trap "badExit SIGTERM" TERM
trap "removeLock silent" EXIT

acquireLock
initDb
readLog