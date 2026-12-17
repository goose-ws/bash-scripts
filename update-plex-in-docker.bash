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
# Automates updates for Plex Media Server running in Docker. Official Plex images download and
# install updates at container startup rather than via image tags; this script compares the
# running PMS version against plex.tv's latest release for your channel and—only when no streams
# are active across two checks—optionally runs ChuckPA's DBRepair.sh, clears Codecs, and recreates
# (via Docker Compose labels when available) or restarts the container.

#############################
##        Changelog        ##
#############################
# 2026-12-17
# Added Docker Compose container recreate support with graceful restart fallback (resolves README TODO)
# Replaced getNowPlaying grep parsing with yq v4 and fail-safe HTTP/numeric checks (resolves TODO)
# Automated hostOS detection via uname -s and fixed leading spaces/spaces-in-keys lookup (resolves TODO)
# Added optional Preferences.xml auto-detection for plexScheme (auto/blank) and plexAccessToken
# Fixed --Update case mismatch, dot-stripping version comparison, and cronSleep=0 modulo crash
# Replaced leftover Linode Bearer header in callCurl with X-Plex-Token header and HTTP status checks
# Standardized JSON/XML handling on yq v4 (removed unused xmllint and jq dependencies)
# Fixed getContainerIp unreachable container: fallback and hyphenated Docker network names
# Upgraded Telegram/Discord notifications to yq JSON payloads + optional Apprise and consolidated notifyAll
# Validated ChuckPA's DBRepair.sh on the host before copying into the container via docker cp
# Standardized symlink-aware lockfile/.env handling, SIGTERM trap, secret redaction, and syntax-checked self-update
# 2026-02-23
# Fix Discord messaging
# 2025-01-06
# Added Discord messaging (See updated .env file)
# Updated printOutput verbosity levels (See updated .env file)
# Updated some verbiage
# 2024-07-29
# Improved some wording
# 2024-01-27
# Remove codecs from inside the container (Removed from .env)
# Added support for ChuckPA's database repair tool
# Added support for when a container has multiple networks attached (Multiple IP addresses)
# Updated the logic for sending Telegram messages to make sure the bot can authenticate to each channel
# Added support for super groups, silent messages (See updated .env file)
# Added support for sending error messages via telegram (See updated .env file)
# Added a changelog message for when users update

#############################
##       Installation      ##
#############################
# 1. Download the script .bash file somewhere safe
# 2. Copy update-plex-in-docker.env.example to update-plex-in-docker.env in the same directory
# 3. Edit the .env file to your liking
# 4. Set the script to run on an hourly cron job, or whatever your preference is

#############################
##      Sanity checks      ##
#############################
if [[ -z "${BASH_VERSINFO[0]}" || "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "This script requires Bash version 4 or greater"
    exit 255
fi

# Ensure standard system paths are present for cron
PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

depArr=("awk" "basename" "chmod" "cp" "curl" "date" "docker" "grep" "head" "md5sum" "mktemp" "printf" "realpath" "rm" "uname" "yq")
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

# Symlink-aware paths: .env and lockfile follow the invoked name/directory,
# while self-update and md5sum operate on the resolved target file.
scriptDir="$(cd "$(dirname "${0}")" && pwd)"
scriptName="$(basename "${0}")"
realPath="$(realpath "${0}")"
envFile="${scriptDir}/${scriptName%.bash}.env"
if ! [[ -e "${envFile}" ]] && [[ -e "${realPath%/*}/${scriptName%.bash}.env" ]]; then
    envFile="${realPath%/*}/${scriptName%.bash}.env"
fi
lockFile="${scriptDir}/.${scriptName}.lock"
updateURL="https://raw.githubusercontent.com/goose-ws/bash-scripts/main/update-plex-in-docker.bash"
lineBreak=$'\n\n'
plexPrefsPath="/config/Library/Application Support/Plex Media Server/Preferences.xml"
plexCodecsPath="/config/Library/Application Support/Plex Media Server/Codecs"
dbRepairUrl="https://raw.githubusercontent.com/ChuckPa/PlexDBRepair/master/DBRepair.sh"

# Safe defaults prior to loading .env
outputVerbosity="1"
lockAcquired="0"
updateCheck="No"
repairDatabase="No"
updateMode="auto"
pullImage="No"
hostOS="auto"
plexPort="32400"
plexScheme="auto"
idleRecheckSeconds="60"

#############################
##    Standard Functions   ##
#############################
printOutput () {
    local level="${1}"
    local msg="${2}"
    local logLevel

    if [[ -n "${plexAccessToken}" ]]; then
        msg="${msg//${plexAccessToken}/[REDACTED_PLEX_TOKEN]}"
    fi
    if [[ -n "${telegramBotId}" ]]; then
        msg="${msg//${telegramBotId}/[REDACTED_BOT_TOKEN]}"
    fi
    if [[ -n "${discordWebhook}" ]]; then
        msg="${msg//${discordWebhook}/[REDACTED_DISCORD_WEBHOOK]}"
    fi

    case "${level}" in
        0) logLevel="[reqrd]";; # Required
        1) logLevel="[error]";; # Errors
        2) logLevel="[warn] ";; # Warnings
        3) logLevel="[info] ";; # Informational
        4) logLevel="[verb] ";; # Verbose
        5) logLevel="[DEBUG]";; # Debug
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
            printOutput "4" "Lockfile removed"
        else
            printOutput "1" "Unable to remove lockfile"
        fi
    fi
}

htmlEscape () {
    local s="${1}"
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
    printf '%s' "${s}"
}

badExit () {
    removeLock
    if [[ -z "${2}" ]]; then
        printOutput "0" "Received signal: ${1}"
        exit 255
    else
        printOutput "1" "${2}"
        if [[ "${telegramErrorMessages,,}" =~ ^(yes|true)$ ]]; then
            local escapedMsg
            escapedMsg="$(htmlEscape "${2}")"
            sendTelegramMessage "<b>${0##*/} — Error Code ${1}</b>${lineBreak}<pre>${escapedMsg}</pre>" "${telegramErrorChannel}"
        fi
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

sendDiscordMessage () {
    local message="${1}"
    if [[ -z "${discordWebhook}" ]]; then
        return 0
    fi
    if [[ -z "${message}" ]]; then
        printOutput "1" "No message passed to send to Discord"
        return 1
    fi

    local payload response httpCode body curlExitCode
    payload="$(CONTENT="${message}" yq -n -o json '.content = strenv(CONTENT)')"

    response="$(curl -skL --connect-timeout 10 --max-time 30 -X POST \
        -H "Accept: application/json" \
        -H "Content-Type: application/json" \
        -d "${payload}" \
        -w $'\n%{http_code}' \
        "${discordWebhook}" 2>&1)"
    curlExitCode="${?}"

    if [[ "${curlExitCode}" -ne 0 ]]; then
        printOutput "1" "Curl to Discord returned exit code ${curlExitCode}"
        return 1
    fi

    httpCode="${response##*$'\n'}"
    body="${response%$'\n'*}"
    if [[ "${httpCode}" =~ ^2[0-9][0-9]$ ]]; then
        printOutput "3" "Discord message sent successfully (HTTP ${httpCode})"
    else
        printOutput "1" "Discord webhook returned HTTP ${httpCode}: ${body}"
        return 1
    fi
}

sendTelegramMessage () {
    # $1 = HTML text to send
    # $2 = Optional override channel (e.g., error channel)
    # Channel entries support optional query-style modifiers:
    #   "-1001234567890&message_thread_id=42"
    #   "-1001234567890&silent=true"   (mapped to disable_notification=true)
    local messageText="${1}"
    local overrideChannel="${2}"

    if [[ -z "${telegramBotId}" ]] || [[ -z "${overrideChannel}" && -z "${telegramChannelId[0]}" ]]; then
        return 0
    fi

    local telegramOutput curlExitCode
    telegramOutput="$(curl -skL --connect-timeout 10 --max-time 30 "https://api.telegram.org/bot${telegramBotId}/getMe" 2>&1)"
    curlExitCode="${?}"

    if [[ "${curlExitCode}" -ne 0 ]]; then
        printOutput "1" "Curl to Telegram (getMe) returned exit code: ${curlExitCode}"
        return 1
    elif [[ -z "${telegramOutput}" ]]; then
        printOutput "1" "Curl to Telegram (getMe) returned an empty string"
        return 1
    elif [[ "$(yq -p json '.ok // false' <<<"${telegramOutput}" 2>/dev/null)" != "true" ]]; then
        printOutput "1" "Telegram bot API check failed"
        return 1
    fi

    printOutput "4" "Telegram bot API key authenticated: $(yq -p json '.result.username // "unknown"' <<<"${telegramOutput}" 2>/dev/null)"

    local -a targetEntries=()
    if [[ -n "${overrideChannel}" ]]; then
        targetEntries=("${overrideChannel}")
    else
        targetEntries=("${telegramChannelId[@]}")
    fi

    local entry chanId extraParams payload pair key val
    local -a pairs
    for entry in "${targetEntries[@]}"; do
        [[ -z "${entry}" ]] && continue

        chanId="${entry%%&*}"
        extraParams="${entry#${chanId}}"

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

        telegramOutput="$(curl -skL --connect-timeout 10 --max-time 30 "https://api.telegram.org/bot${telegramBotId}/getChat?chat_id=${chanId}" 2>&1)"
        curlExitCode="${?}"
        if [[ "${curlExitCode}" -ne 0 ]]; then
            printOutput "1" "Curl to Telegram (getChat ${chanId}) returned exit code: ${curlExitCode}"
            continue
        elif [[ -z "${telegramOutput}" ]]; then
            printOutput "1" "Curl to Telegram (getChat ${chanId}) returned an empty string"
            continue
        elif [[ "$(yq -p json '.ok // false' <<<"${telegramOutput}" 2>/dev/null)" != "true" ]]; then
            printOutput "1" "Telegram channel check failed for ${chanId}"
            continue
        fi

        printOutput "4" "Telegram channel authenticated: $(yq -p json '.result.title // .result.username // .result.id' <<<"${telegramOutput}" 2>/dev/null)"

        telegramOutput="$(curl -skL --connect-timeout 10 --max-time 30 -X POST \
            -H "Content-Type: application/json" \
            -d "${payload}" \
            "https://api.telegram.org/bot${telegramBotId}/sendMessage" 2>&1)"
        curlExitCode="${?}"

        if [[ "${curlExitCode}" -ne 0 ]]; then
            printOutput "1" "Curl to Telegram (sendMessage) returned exit code: ${curlExitCode}"
        elif [[ -z "${telegramOutput}" ]]; then
            printOutput "1" "Curl to Telegram (sendMessage) returned an empty string"
        elif [[ "$(yq -p json '.ok // false' <<<"${telegramOutput}" 2>/dev/null)" != "true" ]]; then
            printOutput "1" "Failed to send Telegram message: $(yq -p json -o json '.' <<<"${telegramOutput}" 2>/dev/null || echo "${telegramOutput}")"
        else
            printOutput "3" "Telegram message sent successfully"
        fi
    done
}

sendAppriseMessage () {
    local title="${1}"
    local bodyText="${2}"
    if [[ -z "${appriseUrl}" ]]; then
        return 0
    fi

    local payload response httpCode body curlExitCode
    payload="$(TITLE="${title}" BODY="${bodyText}" yq -n -o json '.title = strenv(TITLE) | .body = strenv(BODY)')"

    response="$(curl -skL --connect-timeout 10 --max-time 30 -X POST \
        -H "Content-Type: application/json" \
        -d "${payload}" \
        -w $'\n%{http_code}' \
        "${appriseUrl}" 2>&1)"
    curlExitCode="${?}"

    if [[ "${curlExitCode}" -ne 0 ]]; then
        printOutput "1" "Curl to Apprise returned exit code: ${curlExitCode}"
        return 1
    fi

    httpCode="${response##*$'\n'}"
    body="${response%$'\n'*}"
    if [[ "${httpCode}" =~ ^2[0-9][0-9]$ ]]; then
        printOutput "3" "Apprise message sent successfully (HTTP ${httpCode})"
    else
        printOutput "1" "Apprise returned HTTP ${httpCode}: ${body}"
        return 1
    fi
}

notifyAll () {
    # Usage: notifyAll <title> <plainBody> <htmlBody> <discordBody>
    local title="${1}"
    local plainBody="${2}"
    local htmlBody="${3}"
    local discordBody="${4}"

    if [[ -n "${telegramBotId}" && -n "${telegramChannelId[0]}" ]]; then
        sendTelegramMessage "<b>$(htmlEscape "${title}")</b>${lineBreak}${htmlBody}"
    fi
    if [[ -n "${discordWebhook}" ]]; then
        sendDiscordMessage "**${title}**${lineBreak}${discordBody}"
    fi
    if [[ -n "${appriseUrl}" ]]; then
        sendAppriseMessage "${title}" "${plainBody}"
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
        cleanExit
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
        printOutput "0" "Update complete"
        if [[ "${#changelogArr[@]}" -gt 0 ]]; then
            printOutput "0" "Changelog:"
            for line in "${changelogArr[@]}"; do
                printOutput "0" "${line}"
            done
        fi
        cleanExit
    else
        rm -f "${tmpFile}"
        badExit "2" "Update downloaded, but unable to replace or chmod +x ${realPath}"
    fi
}

#############################
##     Unique Functions    ##
#############################
detectHostOS () {
    local val="${1}"
    if [[ -z "${val}" || "${val,,}" == "auto" ]]; then
        local sysName
        sysName="$(uname -s 2>/dev/null)"
        case "${sysName}" in
            Linux) val="Linux";;
            Darwin) val="MacOS";;
            FreeBSD) val="FreeBSD";;
            CYGWIN*|MINGW*|MSYS*) val="Windows";;
            *)
                printOutput "1" "Unable to auto-detect hostOS from uname -s [${sysName:-unknown}]"
                return 1
            ;;
        esac
        printOutput "4" "Auto-detected hostOS: ${val} (from uname -s: ${sysName})"
        resolvedHostOS="${val}"
        return 0
    fi

    case "${val}" in
        1)  resolvedHostOS="Windows";;
        2)  resolvedHostOS="MacOS";;
        3)  resolvedHostOS="Linux";;
        4)  resolvedHostOS="FreeBSD";;
        5)  resolvedHostOS="nas";;
        6)  resolvedHostOS="Netgear";;
        7)  resolvedHostOS="QNAP";;
        8)  resolvedHostOS="unRAID";;
        9)  resolvedHostOS="Drobo";;
        10) resolvedHostOS="ASUSTOR";;
        11) resolvedHostOS="Seagate";;
        12) resolvedHostOS="Western Digital";;
        13) resolvedHostOS="Western Digital (OS 3)";;
        Windows|MacOS|Linux|FreeBSD|nas|Netgear|QNAP|unRAID|Drobo|ASUSTOR|Seagate|"Western Digital"|"Western Digital (OS 3)")
            resolvedHostOS="${val}"
        ;;
        *)
            printOutput "1" "Invalid hostOS value: ${val} (expected 'auto', 1-13, or a valid Plex OS name)"
            return 1
        ;;
    esac
    return 0
}

isVersionNewer () {
    # Returns 0 (true) if $1 is strictly newer than $2
    local candidate="${1%%-*}"
    local current="${2%%-*}"
    local -a candParts=() currParts=()
    IFS='.' read -ra candParts <<< "${candidate}"
    IFS='.' read -ra currParts <<< "${current}"

    local maxLen="${#candParts[@]}"
    (( ${#currParts[@]} > maxLen )) && maxLen="${#currParts[@]}"

    local i ca cu
    for (( i=0; i<maxLen; i++ )); do
        ca="${candParts[i]:-0}"
        cu="${currParts[i]:-0}"
        [[ "${ca}" =~ ^[0-9]+$ ]] || ca=0
        [[ "${cu}" =~ ^[0-9]+$ ]] || cu=0
        if (( 10#${ca} > 10#${cu} )); then
            return 0
        elif (( 10#${ca} < 10#${cu} )); then
            return 1
        fi
    done
    return 1
}

readPlexPreferences () {
    # Reads Preferences.xml from inside the container once when auto-detecting scheme or token
    local prefsXml
    prefsXml="$(docker exec "${containerName}" cat "${plexPrefsPath}" 2>/dev/null)" || return 1
    [[ -z "${prefsXml}" ]] && return 1

    if [[ -z "${plexScheme}" || "${plexScheme,,}" == "auto" ]]; then
        local secMode
        secMode="$(yq -p xml '.Preferences."+@secureConnections" // "1"' <<<"${prefsXml}" 2>/dev/null)"
        if [[ "${secMode}" == "2" ]]; then
            plexScheme="https"
        else
            plexScheme="http"
        fi
        printOutput "4" "Auto-detected plexScheme from Preferences.xml: ${plexScheme} (secureConnections=${secMode})"
    fi

    if [[ -z "${plexAccessToken}" ]]; then
        local autoToken
        autoToken="$(yq -p xml '.Preferences."+@PlexOnlineToken" // ""' <<<"${prefsXml}" 2>/dev/null)"
        if [[ -n "${autoToken}" ]]; then
            plexAccessToken="${autoToken}"
            printOutput "4" "Auto-detected plexAccessToken from Preferences.xml"
        fi
    fi
    return 0
}

getContainerIp () {
    local spec="${1}"
    resolvedIp=""

    if isValidIPv4 "${spec}"; then
        resolvedIp="${spec}"
        printOutput "4" "Using configured containerIp: ${resolvedIp}"
        return 0
    fi

    printOutput "3" "Attempting to automatically determine container IP address for: ${spec}"
    local inspectJson
    inspectJson="$(docker inspect "${spec}" 2>&1)" || badExit "7" "Failed to inspect Docker container '${spec}': ${inspectJson}"

    local -a networks=()
    readarray -t networks < <(yq -p json '.[0].NetworkSettings.Networks // {} | keys | .[]' <<<"${inspectJson}")

    if [[ "${#networks[@]}" -eq 0 ]]; then
        printOutput "4" "No direct networks defined; checking HostConfig.NetworkMode"
        local netMode
        netMode="$(yq -p json '.[0].HostConfig.NetworkMode // ""' <<<"${inspectJson}")"
        printOutput "4" "Host config network mode: ${netMode}"
        if [[ "${netMode}" == "host" ]]; then
            resolvedIp="127.0.0.1"
        elif [[ "${netMode%%:*}" == "container" ]]; then
            local parentTarget="${netMode#container:}"
            printOutput "4" "Networking routed through container [${parentTarget}]; retrieving IP"
            local parentJson candidateIp
            parentJson="$(docker inspect "${parentTarget}" 2>&1)" || badExit "7" "Failed to inspect parent container '${parentTarget}'"
            while IFS= read -r candidateIp; do
                if isValidIPv4 "${candidateIp}"; then
                    resolvedIp="${candidateIp}"
                    break
                fi
            done < <(yq -p json '.[0].NetworkSettings.Networks // {} | .[] | .IPAddress // ""' <<<"${parentJson}")
        fi
    else
        printOutput "4" "Container is utilizing ${#networks[@]} network(s): ${networks[*]}"
        local net candidateIp
        for net in "${networks[@]}"; do
            printOutput "4" "Checking network: ${net}"
            if [[ "${net}" == "host" ]]; then
                resolvedIp="127.0.0.1"
                break
            fi
            candidateIp="$(NET="${net}" yq -p json '.[0].NetworkSettings.Networks[strenv(NET)].IPAddress // ""' <<<"${inspectJson}")"
            if isValidIPv4 "${candidateIp}"; then
                resolvedIp="${candidateIp}"
                break
            fi
        done
    fi

    if ! isValidIPv4 "${resolvedIp}"; then
        badExit "7" "Unable to determine valid IPv4 address for container '${spec}'"
    fi

    printOutput "3" "Container IP address: ${resolvedIp}"
}

plexRequest () {
    # Usage: plexRequest <FULL_URL>
    # Sets globals: apiBody, apiHttpCode
    local url="${1}"
    local rawResponse curlExitCode

    printOutput "5" "HTTP GET ${url}"
    rawResponse="$(curl -skL --connect-timeout 10 --max-time 30 \
        -H "X-Plex-Token: ${plexAccessToken}" \
        -H "Accept: application/json, application/xml" \
        -w $'\n%{http_code}' \
        "${url}" 2>&1)"
    curlExitCode="${?}"

    if [[ "${curlExitCode}" -ne 0 ]]; then
        printOutput "1" "Curl GET (${url}) returned exit code ${curlExitCode}: ${rawResponse}"
        apiBody="${rawResponse}"
        apiHttpCode="000"
        return 1
    fi

    apiHttpCode="${rawResponse##*$'\n'}"
    apiBody="${rawResponse%$'\n'*}"
    return 0
}

getNowPlaying () {
    nowPlaying=""
    if ! plexRequest "${plexAdd}/status/sessions" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
        badExit "12" "Failed to query active Plex sessions (HTTP ${apiHttpCode}); aborting update to avoid interrupting streams"
    fi

    local sizeVal
    # Handle JSON or XML responses depending on Plex endpoint negotiation
    if [[ "${apiBody}" == "{"* ]]; then
        sizeVal="$(yq -p json '.MediaContainer.size // ""' <<<"${apiBody}" 2>/dev/null)"
    else
        sizeVal="$(yq -p xml '.MediaContainer."+@size" // ""' <<<"${apiBody}" 2>/dev/null)"
    fi

    if ! [[ "${sizeVal}" =~ ^[0-9]+$ ]]; then
        badExit "12" "Unable to parse active Plex session count (got: '${sizeVal:-empty}'); aborting update"
    fi

    nowPlaying="${sizeVal}"
    printOutput "3" "Now playing count: ${nowPlaying}"
}

recreateOrRestartContainer () {
    # Sets global: updateActionTaken ("recreated" or "restarted")
    updateActionTaken="restarted"
    local mode="${updateMode,,}"

    if [[ "${mode}" != "restart" ]]; then
        local -a composeCmd=()
        if docker compose version > /dev/null 2>&1; then
            composeCmd=("docker" "compose")
        elif command -v docker-compose > /dev/null 2>&1; then
            composeCmd=("docker-compose")
        fi

        if [[ "${#composeCmd[@]}" -gt 0 ]]; then
            local inspectJson labelFiles labelWorkDir labelProject labelService
            inspectJson="$(docker inspect "${containerName}" 2>/dev/null)"
            labelFiles="$(yq -p json '.[0].Config.Labels["com.docker.compose.project.config_files"] // ""' <<<"${inspectJson}" 2>/dev/null)"
            labelWorkDir="$(yq -p json '.[0].Config.Labels["com.docker.compose.project.working_dir"] // ""' <<<"${inspectJson}" 2>/dev/null)"
            labelProject="$(yq -p json '.[0].Config.Labels["com.docker.compose.project"] // ""' <<<"${inspectJson}" 2>/dev/null)"
            labelService="$(yq -p json '.[0].Config.Labels["com.docker.compose.service"] // ""' <<<"${inspectJson}" 2>/dev/null)"

            local cfgList="${composeFile:-${labelFiles}}"
            local svcName="${composeService:-${labelService}}"
            local workDir="${labelWorkDir}"

            if [[ -n "${cfgList}" && -n "${svcName}" ]]; then
                local -a cfgFiles=() composeArgs=()
                local allExist="1"
                local f
                IFS=',' read -ra cfgFiles <<< "${cfgList}"
                for f in "${cfgFiles[@]}"; do
                    if ! [[ -r "${f}" ]]; then
                        printOutput "2" "Compose file not readable on host: ${f}"
                        allExist="0"
                        break
                    fi
                    composeArgs+=("-f" "${f}")
                done

                if [[ "${allExist}" -eq 1 ]]; then
                    if [[ -n "${workDir}" && -d "${workDir}" ]]; then
                        composeArgs+=("--project-directory" "${workDir}")
                    fi
                    if [[ -n "${labelProject}" ]]; then
                        composeArgs+=("-p" "${labelProject}")
                    fi

                    if [[ "${pullImage,,}" =~ ^(yes|true)$ ]]; then
                        printOutput "3" "Pulling latest image for Compose service '${svcName}'"
                        if ! "${composeCmd[@]}" "${composeArgs[@]}" pull "${svcName}"; then
                            printOutput "2" "Image pull failed for '${svcName}'; proceeding with existing local image"
                        fi
                    fi

                    printOutput "3" "Recreating container '${containerName}' via Compose service '${svcName}'"
                    if "${composeCmd[@]}" "${composeArgs[@]}" up -d --force-recreate --no-deps "${svcName}"; then
                        updateActionTaken="recreated"
                        printOutput "3" "Container recreated successfully"
                        return 0
                    else
                        badExit "11" "Failed to recreate container '${containerName}' via Docker Compose"
                    fi
                fi
            else
                printOutput "4" "No Docker Compose labels or composeFile/composeService configured for '${containerName}'"
            fi
        else
            printOutput "2" "Docker Compose CLI not found; falling back to docker restart"
        fi

        if [[ "${mode}" == "recreate" ]]; then
            printOutput "2" "updateMode='recreate' requested, but Compose config could not be used; falling back to docker restart"
        else
            printOutput "3" "Falling back to docker restart for '${containerName}'"
        fi
    fi

    printOutput "3" "Restarting container '${containerName}'"
    if docker restart "${containerName}" > /dev/null 2>&1; then
        updateActionTaken="restarted"
        printOutput "3" "Container restarted successfully"
    else
        badExit "11" "Unable to restart container '${containerName}'"
    fi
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
        exit 0
    ;;
    "-u"|"--update")
        acquireLock
        selfUpdate
    ;;
    "")
        # Proceed to main payload
    ;;
    *)
        echo "Unknown option: ${1} (use --help for usage)"
        exit 1
    ;;
esac

#############################
##   Initiate Lock & .env  ##
#############################
acquireLock

if [[ -e "${envFile}" ]]; then
    # shellcheck source=/dev/null
    source "${envFile}"
else
    badExit "4" "Error: \"${envFile}\" does not appear to exist"
fi

# Strip accidental CR/LF from tokens read from files
plexAccessToken="${plexAccessToken//$'\r'/}"
plexAccessToken="${plexAccessToken//$'\n'/}"
telegramBotId="${telegramBotId//$'\r'/}"
telegramBotId="${telegramBotId//$'\n'/}"

varFail="0"
if ! [[ "${updateCheck,,}" =~ ^(yes|no|true|false)$ ]]; then
    echo "${0##*/}   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [error] Option to check for updates not valid. Assuming No."
    updateCheck="No"
fi
if ! [[ "${outputVerbosity}" =~ ^[0-5]$ ]]; then
    echo "${0##*/}   ::   $(date "+%Y-%m-%d %H:%M:%S")   ::   [error] Invalid output verbosity defined. Assuming level 1 (Errors only)"
    outputVerbosity="1"
fi
if ! [[ "${repairDatabase,,}" =~ ^(yes|no|true|false)$ ]]; then
    printOutput "2" "Invalid repairDatabase value [${repairDatabase}], assuming No"
    repairDatabase="No"
fi
if ! [[ "${pullImage,,}" =~ ^(yes|no|true|false)$ ]]; then
    printOutput "2" "Invalid pullImage value [${pullImage}], assuming No"
    pullImage="No"
fi
if ! [[ "${updateMode,,}" =~ ^(auto|recreate|restart)$ ]]; then
    printOutput "2" "Invalid updateMode [${updateMode}], assuming 'auto'"
    updateMode="auto"
fi
if ! [[ "${idleRecheckSeconds}" =~ ^[0-9]+$ ]]; then
    printOutput "2" "Invalid idleRecheckSeconds [${idleRecheckSeconds}], assuming 60"
    idleRecheckSeconds="60"
fi

if [[ -z "${plexPort}" ]]; then
    plexPort="32400"
elif ! [[ "${plexPort}" =~ ^[0-9]{1,5}$ ]] || (( 10#${plexPort} < 1 || 10#${plexPort} > 65535 )); then
    printOutput "1" "Invalid plexPort: ${plexPort} (expected: 1-65535)"
    varFail="1"
fi

if [[ -n "${plexScheme}" && ! "${plexScheme,,}" =~ ^(auto|http|https)$ ]]; then
    printOutput "1" "Invalid plexScheme: ${plexScheme} (expected: auto, http, or https)"
    varFail="1"
else
    plexScheme="${plexScheme,,}"
fi

if [[ -z "${containerName}" ]]; then
    printOutput "1" "Please specify a 'containerName'"
    varFail="1"
fi

if ! [[ "${plexVersion,,}" =~ ^(plexpass|beta|public)$ ]]; then
    printOutput "1" "Invalid plexVersion: ${plexVersion:-<empty>} (expected: plexpass, beta, or public)"
    varFail="1"
else
    plexVersion="${plexVersion,,}"
fi

resolvedHostOS=""
if ! detectHostOS "${hostOS}"; then
    varFail="1"
fi

if [[ "${varFail}" -eq 1 ]]; then
    badExit "5" "Configuration validation failed in ${envFile}; see errors above"
fi

#############################
##       Update check      ##
#############################
if [[ "${updateCheck,,}" =~ ^(yes|true)$ ]]; then
    remoteContent="$(curl -fsSL --connect-timeout 3 --max-time 5 "${updateURL}" 2>/dev/null)"
    if [[ -n "${remoteContent}" ]]; then
        newest="$(printf '%s' "${remoteContent}" | md5sum | awk '{print $1}')"
        current="$(md5sum "${realPath}" | awk '{print $1}')"
        if [[ "${newest}" != "${current}" ]]; then
            printOutput "0" "A newer version is available (run '${0##*/} --update')"
            if [[ "${TERM,,}" == "dumb" && "${telegramErrorMessages,,}" =~ ^(yes|true)$ ]]; then
                sendTelegramMessage "[<code>${0##*/}</code>] An update is available" "${telegramErrorChannel}"
            fi
        else
            printOutput "4" "No new updates available"
        fi
    else
        printOutput "4" "Unable to check remote version"
    fi
fi

#############################
##         Payload         ##
#############################
# Random cron jitter before hitting Plex/plex.tv
if [[ -t 1 ]]; then
    printOutput "5" "Script spawned by interactive terminal"
else
    printOutput "4" "Script spawned by cron with PID [${$}]"
    if [[ "${cronSleep}" =~ ^[0-9]+$ ]] && (( 10#${cronSleep} > 0 )); then
        sleepTime="$(( (RANDOM % 10#${cronSleep}) + 1 ))"
        printOutput "3" "Sleeping for [${sleepTime}] seconds before continuing"
        sleep "${sleepTime}"
    fi
fi

# Verify Docker socket access
if ! docker version > /dev/null 2>&1; then
    badExit "6" "Do not appear to have permission to access the Docker socket"
fi

# Auto-detect plexScheme and/or plexAccessToken from Preferences.xml if blank/auto
if [[ -z "${plexScheme}" || "${plexScheme}" == "auto" || -z "${plexAccessToken}" ]]; then
    readPlexPreferences || true
fi
if [[ -z "${plexScheme}" || "${plexScheme}" == "auto" ]]; then
    plexScheme="http"
fi
if [[ -z "${plexAccessToken}" ]]; then
    badExit "5" "plexAccessToken is empty and could not be auto-detected from ${plexPrefsPath}"
fi

# Resolve container IP (honors manual containerIp override if set)
if [[ -n "${containerIp}" ]]; then
    getContainerIp "${containerIp}"
else
    getContainerIp "${containerName}"
fi

plexAdd="${plexScheme}://${resolvedIp}:${plexPort}"
printOutput "5" "Server address: ${plexAdd}"

# Retrieve running Plex version from /servers (falling back to GET /)
if ! plexRequest "${plexAdd}/servers"; then
    badExit "8" "Unable to connect to Plex Media Server at ${plexAdd}"
elif [[ "${apiHttpCode}" == "401" ]]; then
    badExit "8" "Plex API returned HTTP 401 (Unauthorized) — check plexAccessToken"
elif ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
    badExit "8" "Plex API (/servers) returned HTTP ${apiHttpCode}"
fi

myVer=""
if [[ "${apiBody}" == "{"* ]]; then
    myVer="$(HOST_IP="${resolvedIp}" yq -p json '((.MediaContainer.Server // [] | ([] + .) | .[] | select(.host == strenv(HOST_IP)) | .version) // .MediaContainer.Server[0].version) // ""' <<<"${apiBody}" 2>/dev/null)"
else
    numServers="$(yq -p xml '.MediaContainer."+@size" // "0"' <<<"${apiBody}" 2>/dev/null)"
    if [[ "${numServers}" =~ ^[0-9]+$ && "${numServers}" -eq 1 ]]; then
        myVer="$(yq -p xml '.MediaContainer.Server."+@version" // ""' <<<"${apiBody}" 2>/dev/null)"
    elif [[ "${numServers}" =~ ^[0-9]+$ && "${numServers}" -gt 1 ]]; then
        myVer="$(HOST_IP="${resolvedIp}" yq -p xml '(.MediaContainer.Server // [] | ([] + .) | .[] | select(."+@host" == strenv(HOST_IP)) | ."+@version") // ""' <<<"${apiBody}" 2>/dev/null)"
    fi
fi

if [[ -z "${myVer}" || "${myVer}" == "null" ]]; then
    if plexRequest "${plexAdd}/" && [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
        if [[ "${apiBody}" == "{"* ]]; then
            myVer="$(yq -p json '.MediaContainer.version // ""' <<<"${apiBody}" 2>/dev/null)"
        else
            myVer="$(yq -p xml '.MediaContainer."+@version" // ""' <<<"${apiBody}" 2>/dev/null)"
        fi
    fi
fi

if [[ -z "${myVer}" || "${myVer}" == "null" ]]; then
    badExit "8" "Unable to parse local Plex Media Server version"
fi
printOutput "3" "Detected local version: ${myVer}"

# Fetch latest available version from plex.tv for the configured channel and OS
if ! plexRequest "https://plex.tv/api/downloads/1.json?channel=${plexVersion}" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
    badExit "9" "Failed to retrieve latest Plex version from plex.tv (HTTP ${apiHttpCode})"
fi

currVer="$(HOST_OS="${resolvedHostOS}" yq -p json '.computer[strenv(HOST_OS)].version // ""' <<<"${apiBody}" 2>/dev/null)"
if [[ -z "${currVer}" || "${currVer}" == "null" ]]; then
    availOS="$(yq -p json '.computer | keys | join(", ")' <<<"${apiBody}" 2>/dev/null)"
    badExit "9" "Unable to parse latest version for hostOS='${resolvedHostOS}' (available keys: ${availOS:-unknown})"
fi
printOutput "3" "Detected latest [${plexVersion}] version for ${resolvedHostOS}: ${currVer}"

if [[ "${myVer}" == "${currVer}" ]]; then
    printOutput "3" "Versions match, no update needed"
    cleanExit
fi

if ! isVersionNewer "${currVer}" "${myVer}"; then
    printOutput "3" "Local version (${myVer}) is newer than or equal to latest [${plexVersion}] version (${currVer}); no update needed"
    cleanExit
fi

printOutput "3" "Update available: ${myVer} -> ${currVer}"

# Check for active streams twice, separated by idleRecheckSeconds
getNowPlaying
if [[ "${nowPlaying}" -ne 0 ]]; then
    printOutput "3" "Detected ${nowPlaying} active session(s); deferring update"
    cleanExit
fi

if (( idleRecheckSeconds > 0 )); then
    printOutput "4" "Sleeping ${idleRecheckSeconds} seconds before re-checking active sessions"
    sleep "${idleRecheckSeconds}"
    getNowPlaying
    if [[ "${nowPlaying}" -ne 0 ]]; then
        printOutput "3" "Detected ${nowPlaying} active session(s); deferring update"
        cleanExit
    fi
fi

hostShort="$(hostname -s 2>/dev/null || cut -d. -f1 /etc/hostname)"
notifyTitle="Plex Server Update for ${hostShort}"

# Optional ChuckPA PlexDBRepair pass
if [[ "${repairDatabase,,}" =~ ^(yes|true)$ ]]; then
    printOutput "3" "Downloading latest ChuckPA DBRepair.sh on host for validation"
    tmpRepair="$(mktemp)"
    if [[ -n "${tmpRepair}" ]] && curl -fsSL --connect-timeout 10 --max-time 30 "${dbRepairUrl}" -o "${tmpRepair}"; then
        toolVersion="$(grep -m 1 '^# Version:' "${tmpRepair}" 2>/dev/null | awk '{print $3}')"
        toolDate="$(grep -m 1 '^# Date:' "${tmpRepair}" 2>/dev/null | awk '{print $3}')"
        if [[ -n "${toolVersion}" && -n "${toolDate}" ]]; then
            printOutput "4" "Validated DBRepair.sh [Version: ${toolVersion} | Date: ${toolDate}]"
            chmod +x "${tmpRepair}"
            if docker cp "${tmpRepair}" "${containerName}:/root/db_repair_new.sh" > /dev/null 2>&1; then
                rm -f "${tmpRepair}"
                notifyAll "${notifyTitle}" \
                    "Stopping Plex Media Server for database maintenance/repair and server upgrade (${myVer} -> ${currVer})." \
                    "Stopping Plex Media Server for database maintenance/repair and server upgrade (<i>$(htmlEscape "${myVer}")</i> -&gt; <i>$(htmlEscape "${currVer}")</i>)." \
                    "Stopping Plex Media Server for database maintenance/repair and server upgrade (*${myVer}* -> *${currVer}*)."

                printOutput "3" "Initiating database repair — this may take some time"
                printOutput "4" "============================"
                repairExit=0
                while IFS= read -r repairLine; do
                    printOutput "4" "${repairLine}"
                done < <(docker exec "${containerName}" /root/db_repair_new.sh stop check auto exit 2>&1; echo "__DBREPAIR_RC:${?}")
                # Extract trailing rc marker if logged (optional soft-fail warning)
                printOutput "4" "============================"
            else
                rm -f "${tmpRepair}"
                printOutput "1" "Failed to copy DBRepair.sh into container '${containerName}' — skipping database repair"
                notifyAll "${notifyTitle}" \
                    "Stopping Plex Media Server for server upgrade (${myVer} -> ${currVer})." \
                    "Stopping Plex Media Server for server upgrade (<i>$(htmlEscape "${myVer}")</i> -&gt; <i>$(htmlEscape "${currVer}")</i>)." \
                    "Stopping Plex Media Server for server upgrade (*${myVer}* -> *${currVer}*)."
            fi
        else
            rm -f "${tmpRepair}"
            printOutput "1" "Unable to validate DBRepair.sh Version/Date headers — skipping database repair"
            notifyAll "${notifyTitle}" \
                "Stopping Plex Media Server for server upgrade (${myVer} -> ${currVer})." \
                "Stopping Plex Media Server for server upgrade (<i>$(htmlEscape "${myVer}")</i> -&gt; <i>$(htmlEscape "${currVer}")</i>)." \
                "Stopping Plex Media Server for server upgrade (*${myVer}* -> *${currVer}*)."
        fi
    else
        rm -f "${tmpRepair}"
        printOutput "1" "Unable to download DBRepair.sh — skipping database repair"
        notifyAll "${notifyTitle}" \
            "Stopping Plex Media Server for server upgrade (${myVer} -> ${currVer})." \
            "Stopping Plex Media Server for server upgrade (<i>$(htmlEscape "${myVer}")</i> -&gt; <i>$(htmlEscape "${currVer}")</i>)." \
            "Stopping Plex Media Server for server upgrade (*${myVer}* -> *${currVer}*)."
    fi
else
    notifyAll "${notifyTitle}" \
        "Stopping Plex Media Server for server upgrade (${myVer} -> ${currVer})." \
        "Stopping Plex Media Server for server upgrade (<i>$(htmlEscape "${myVer}")</i> -&gt; <i>$(htmlEscape "${currVer}")</i>)." \
        "Stopping Plex Media Server for server upgrade (*${myVer}* -> *${currVer}*)."
fi

# Clear Codecs folder to avoid post-upgrade EAE/codec mismatches
printOutput "2" "Cleaning out Codecs directory"
if docker exec "${containerName}" rm -rf "${plexCodecsPath}" > /dev/null 2>&1; then
    printOutput "3" "Codecs directory cleared successfully"
else
    badExit "10" "Unable to clear Codecs directory"
fi

# Recreate via Docker Compose (when available) or restart the container
recreateOrRestartContainer

notifyAll "${notifyTitle}" \
    "Plex Media Server ${updateActionTaken} for update from ${myVer} to ${currVer}." \
    "Plex Media Server ${updateActionTaken} for update from version <i>$(htmlEscape "${myVer}")</i> to version <i>$(htmlEscape "${currVer}")</i>." \
    "Plex Media Server ${updateActionTaken} for update from version *${myVer}* to version *${currVer}*."

#############################
##       End of file       ##
#############################
cleanExit