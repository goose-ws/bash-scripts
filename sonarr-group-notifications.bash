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
# Groups Sonarr "On Import" custom-script notifications per series so downloading a batch or
# full season produces a single summary message once the series queue drains, rather than
# flooding chat with individual alerts. Batches at or below ${maxConcurrent} send individual
# episode notifications (with titles); batches above ${maxConcurrent} send a grouped summary:
#
#   Multiple Episodes Downloaded
#   Friends
#   Season 1 Episodes 8,12 [BluRay-720p & HDTV-1080p]
#   Season 2 Episode 7 [SDTV]
#   Season 4 Episodes 1,4-6 [WEBDL-1080p]
#
# Supports running inside Sonarr's Docker container, on the Docker host, or bare-metal, as
# well as symlinked script/env pairs (e.g., sonarr-group-notifications-4k.bash).

#############################
##        Changelog        ##
#############################
# 2026-12-17
# Rewrote script to current repo standard and fixed lockfile, queue, and multi-season grouping bugs
# Replaced broken array/PID lockfile with flock (+ atomic mkdir spin-lock fallback)
# Fixed queue counting off-by-one bug, excluded current episodeIds for season-pack safety, and skipped failed/paused items
# Buffered batches with episode titles so total <= maxConcurrent sends individual alerts and > maxConcurrent sends grouped summary
# Fixed list2range sorting/deduplication/quoting (resolves TODO), quality joining with spaces, and singular/plural Episode(s)
# Fixed sendSingleNotification zero-padding bug (replaced invalid `set 4=...` with printf %02d)
# Fixed sonarrIp vs undefined sonarrContainerName mismatch and EnableSsl/SslPort handling
# Added optional direct sonarrBaseUrl/sonarrApiKey overrides and --flush/--flush-all for stale batches
# Upgraded Telegram notifications to jq JSON payloads with multi-channel, thread, silent, and HTML-escaping support + Discord & Apprise
# Hardened symlink-aware .env/notes handling, SIGTERM trap, secret redaction, and syntax-checked self-update
# 2023-03-14
# Fixed padded zeroes for individual notifications
# Fixed quality values not being cleared when processing a new season
# Fixed grammatical reference to number of episodes if it is only one
# 2023-03-12
# Initial commit

#############################
##       Installation      ##
#############################
# Non-Docker:
#   1. Place this script and sonarr-group-notifications.env in a persistent directory.
# Docker (recommended: mount inside /config/):
#   1. Place this script and sonarr-group-notifications.env in /config/ (or another mounted dir).
#   2. Run 'chmod +x' and chown both files to match the UID/GID Sonarr runs as.
# Common:
#   3. Copy sonarr-group-notifications.env.example to sonarr-group-notifications.env and edit it.
#   4. In Sonarr: Settings > Connect > Add Connection > Custom Script:
#      - Notification Triggers: check "On File Import" / "On Import" (and optionally "On Episode File Import Upgrade")
#      - Path: path to sonarr-group-notifications.bash (container-relative if running inside Docker)
#   5. Click "Test" and "Save".

#############################
##      Sanity checks      ##
#############################
if [[ -z "${BASH_VERSINFO[0]}" || "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "This script requires Bash version 4 or greater"
    exit 255
fi

# Ensure standard paths are available under Sonarr/cron
PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

depArr=("awk" "basename" "chmod" "cp" "curl" "date" "find" "grep" "head" "jq" "md5sum" "mkdir" "mktemp" "printf" "realpath" "rm" "sort" "tr")
depFail="0"
for i in "${depArr[@]}"; do
    if ! command -v "${i}" > /dev/null 2>&1; then
        echo -e "${i}\tnot found"
        depFail="1"
    fi
done
if [[ "${depFail}" -eq 1 ]]; then
    echo "Dependency check failed"
    exit 255
fi

# Symlink-aware paths: .env, lockfile, and notes follow the invoked name/dir,
# while self-update and md5sum operate on the resolved target file.
scriptDir="$(cd "$(dirname "${0}")" && pwd)"
scriptName="$(basename "${0}")"
realPath="$(realpath "${0}")"
envFile="${scriptDir}/${scriptName%.bash}.env"
if ! [[ -e "${envFile}" ]] && [[ -e "${realPath%/*}/${scriptName%.bash}.env" ]]; then
    envFile="${realPath%/*}/${scriptName%.bash}.env"
fi
lockFile="${scriptDir}/.${scriptName}.lock"
lockDir="${scriptDir}/.${scriptName}.lockdir"
notesDir="${scriptDir}/.${scriptName%.bash}-notes"
updateURL="https://raw.githubusercontent.com/goose-ws/bash-scripts/main/sonarr-group-notifications.bash"
lineBreak=$'\n\n'

# Safe defaults prior to loading .env
outputVerbosity="2"
updateCheck="No"
maxConcurrent="3"
staleBatchMinutes="60"
lockTimeout="120"
lockAcquired="0"
lockMode=""

#############################
##    Standard Functions   ##
#############################
printOutput () {
    local level="${1}"
    local msg="${2}"
    local logLevel

    if [[ -n "${sonarrApiKey}" ]]; then
        msg="${msg//${sonarrApiKey}/[REDACTED_API_KEY]}"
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
    if command -v flock > /dev/null 2>&1; then
        exec 9>"${lockFile}" || badExit "22" "Unable to open lockfile: ${lockFile}"
        if ! flock -w "${lockTimeout}" 9; then
            badExit "22" "Timed out waiting for lock after ${lockTimeout}s"
        fi
        lockMode="flock"
        lockAcquired="1"
        return 0
    fi

    # Fallback: atomic mkdir spin-lock with stale-PID recovery
    local waited=0
    local existingPid=""
    while ! mkdir "${lockDir}" 2>/dev/null; do
        if [[ -e "${lockDir}/pid" ]]; then
            existingPid="$(<"${lockDir}/pid")"
            if [[ -n "${existingPid}" ]] && ! kill -0 "${existingPid}" > /dev/null 2>&1; then
                printOutput "2" "Removing stale lockdir for PID ${existingPid}"
                rm -rf "${lockDir}"
                continue
            fi
        fi
        if [[ "${waited}" -ge "${lockTimeout}" ]]; then
            badExit "22" "Timed out waiting for lockdir after ${lockTimeout}s"
        fi
        sleep 1
        waited=$((waited + 1))
    done
    echo "${$}" > "${lockDir}/pid"
    lockMode="mkdir"
    lockAcquired="1"
}

removeLock () {
    if [[ "${lockAcquired}" -eq 1 ]]; then
        if [[ "${lockMode}" == "flock" ]]; then
            exec 9>&- 2>/dev/null || true
        elif [[ "${lockMode}" == "mkdir" ]]; then
            rm -rf "${lockDir}" 2>/dev/null || true
        fi
        lockAcquired="0"
        printOutput "4" "Lock released"
    fi
}

htmlEscape () {
    local s="${1}"
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
    printf '%s' "${s}"
}

sanitizeField () {
    # Replace pipe/CR/LF so fields stay safe in single-line pipe-delimited notes files
    local s="${1}"
    s="${s//$'\r'/ }"
    s="${s//$'\n'/ }"
    s="${s//|/\/}"
    printf '%s' "${s}"
}

badExit () {
    removeLock
    if [[ -z "${2}" ]]; then
        printOutput "0" "Received signal: ${1}"
        exit 255
    else
        printOutput "1" "${2}"
        if [[ "${telegramErrorMessages,,}" =~ ^(yes|true)$ && "${skipErrorNotify:-0}" -eq 0 ]]; then
            local escapedMsg
            escapedMsg="$(htmlEscape "${2}")"
            sendTelegramMessage "<b>${0##*/} — Error Code ${1}</b>${lineBreak}<pre>${escapedMsg}</pre>" "${telegramErrorChannel}" || true
        fi
        exit "${1}"
    fi
}

cleanExit () {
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
    payload="$(jq -n --arg content "${message}" '{content: $content}')"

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
        return 0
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
    elif [[ "$(jq -M -r '.ok // false' <<<"${telegramOutput}" 2>/dev/null)" != "true" ]]; then
        printOutput "1" "Telegram bot API check failed"
        return 1
    fi

    printOutput "4" "Telegram bot API key authenticated: $(jq -M -r '.result.username // "unknown"' <<<"${telegramOutput}" 2>/dev/null)"

    local -a targetEntries=()
    if [[ -n "${overrideChannel}" ]]; then
        targetEntries=("${overrideChannel}")
    else
        targetEntries=("${telegramChannelId[@]}")
    fi

    local entry chanId extraParams payload pair key val anyFailed=0
    local -a pairs
    for entry in "${targetEntries[@]}"; do
        [[ -z "${entry}" ]] && continue

        chanId="${entry%%&*}"
        extraParams="${entry#${chanId}}"

        payload="$(jq -n \
            --arg chat_id "${chanId}" \
            --arg text "${messageText}" \
            '{chat_id: $chat_id, text: $text, parse_mode: "HTML"}')"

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
                    payload="$(jq --arg k "${key}" --argjson v "${val}" '. + {($k): $v}' <<<"${payload}")"
                else
                    payload="$(jq --arg k "${key}" --arg v "${val}" '. + {($k): $v}' <<<"${payload}")"
                fi
            done
        fi

        telegramOutput="$(curl -skL --connect-timeout 10 --max-time 30 "https://api.telegram.org/bot${telegramBotId}/getChat?chat_id=${chanId}" 2>&1)"
        curlExitCode="${?}"
        if [[ "${curlExitCode}" -ne 0 ]]; then
            printOutput "1" "Curl to Telegram (getChat ${chanId}) returned exit code: ${curlExitCode}"
            anyFailed=1
            continue
        elif [[ -z "${telegramOutput}" ]]; then
            printOutput "1" "Curl to Telegram (getChat ${chanId}) returned an empty string"
            anyFailed=1
            continue
        elif [[ "$(jq -M -r '.ok // false' <<<"${telegramOutput}" 2>/dev/null)" != "true" ]]; then
            printOutput "1" "Telegram channel check failed for ${chanId}"
            anyFailed=1
            continue
        fi

        printOutput "4" "Telegram channel authenticated: $(jq -M -r '.result.title // .result.username // .result.id' <<<"${telegramOutput}" 2>/dev/null)"

        telegramOutput="$(curl -skL --connect-timeout 10 --max-time 30 -X POST \
            -H "Content-Type: application/json" \
            -d "${payload}" \
            "https://api.telegram.org/bot${telegramBotId}/sendMessage" 2>&1)"
        curlExitCode="${?}"

        if [[ "${curlExitCode}" -ne 0 ]]; then
            printOutput "1" "Curl to Telegram (sendMessage) returned exit code: ${curlExitCode}"
            anyFailed=1
        elif [[ -z "${telegramOutput}" ]]; then
            printOutput "1" "Curl to Telegram (sendMessage) returned an empty string"
            anyFailed=1
        elif [[ "$(jq -M -r '.ok // false' <<<"${telegramOutput}" 2>/dev/null)" != "true" ]]; then
            printOutput "1" "Failed to send Telegram message: $(jq -c . <<<"${telegramOutput}" 2>/dev/null || echo "${telegramOutput}")"
            anyFailed=1
        else
            printOutput "3" "Telegram message sent successfully"
        fi
    done

    return "${anyFailed}"
}

sendAppriseMessage () {
    local title="${1}"
    local bodyText="${2}"
    if [[ -z "${appriseUrl}" ]]; then
        return 0
    fi

    local payload response httpCode body curlExitCode
    payload="$(jq -n --arg title "${title}" --arg body "${bodyText}" '{title: $title, body: $body}')"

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
        return 0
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
    local rc=0

    if [[ -n "${telegramBotId}" && -n "${telegramChannelId[0]}" ]]; then
        sendTelegramMessage "<b>$(htmlEscape "${title}")</b>${lineBreak}${htmlBody}" || rc=1
    fi
    if [[ -n "${discordWebhook}" ]]; then
        sendDiscordMessage "**${title}**${lineBreak}${discordBody}" || rc=1
    fi
    if [[ -n "${appriseUrl}" ]]; then
        sendAppriseMessage "${title}" "${plainBody}" || rc=1
    fi
    return "${rc}"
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
getXmlTag () {
    local xml="${1}"
    local tag="${2}"
    local match
    match="$(grep -Eo "<${tag}>[^<]*</${tag}>" <<<"${xml}" | head -n 1)"
    match="${match#<${tag}>}"
    match="${match%</${tag}>}"
    printf '%s' "${match}"
}

getContainerIp () {
    local cName="${1}"
    local inspectJson
    resolvedIp=""

    if ! command -v docker > /dev/null 2>&1; then
        badExit "1" "Docker CLI not found, and sonarrIp [${cName}] is not an IPv4 address"
    fi
    if ! docker version > /dev/null 2>&1; then
        badExit "1" "Unable to access Docker socket for container '${cName}'"
    fi

    inspectJson="$(docker inspect "${cName}" 2>&1)" || badExit "1" "Failed to inspect Docker container '${cName}': ${inspectJson}"

    local -a networks=()
    readarray -t networks < <(jq -M -r '.[0].NetworkSettings.Networks // {} | keys[]' <<<"${inspectJson}")

    if [[ "${#networks[@]}" -eq 0 ]]; then
        local netMode
        netMode="$(jq -M -r '.[0].HostConfig.NetworkMode // empty' <<<"${inspectJson}")"
        if [[ "${netMode}" == "host" ]]; then
            resolvedIp="127.0.0.1"
        elif [[ "${netMode%%:*}" == "container" ]]; then
            local parentTarget="${netMode#container:}"
            local parentJson
            parentJson="$(docker inspect "${parentTarget}" 2>&1)" || badExit "1" "Failed to inspect parent container '${parentTarget}'"
            resolvedIp="$(jq -M -r '.[0].NetworkSettings.Networks // {} | to_entries | map(.value.IPAddress) | map(select(length > 0)) | .[0] // empty' <<<"${parentJson}")"
        fi
    else
        local net candidateIp
        for net in "${networks[@]}"; do
            if [[ "${net}" == "host" ]]; then
                resolvedIp="127.0.0.1"
                break
            fi
            candidateIp="$(jq -M -r --arg net "${net}" '.[0].NetworkSettings.Networks[$net].IPAddress // empty' <<<"${inspectJson}")"
            if isValidIPv4 "${candidateIp}"; then
                resolvedIp="${candidateIp}"
                break
            fi
        done
    fi

    if ! isValidIPv4 "${resolvedIp}"; then
        badExit "1" "Unable to determine valid IPv4 address for Docker container '${cName}'"
    fi
}

resolveSonarrConnection () {
    # Allow explicit override via sonarrBaseUrl + sonarrApiKey in .env
    if [[ -n "${sonarrBaseUrl}" && -n "${sonarrApiKey}" ]]; then
        sonarrBaseUrl="${sonarrBaseUrl%/}"
        printOutput "4" "Using configured sonarrBaseUrl: ${sonarrBaseUrl}"
        return 0
    fi

    local isDockerTarget="0"
    local dockerTarget=""
    local cfgPath="${sonarrConfig:-/config/config.xml}"
    local configXml=""
    resolvedIp=""

    if isValidIPv4 "${sonarrIp}"; then
        resolvedIp="${sonarrIp}"
    elif [[ -e "/.dockerenv" ]]; then
        resolvedIp="127.0.0.1"
    else
        isDockerTarget="1"
        dockerTarget="${sonarrIp#docker:}"
        if [[ -z "${dockerTarget}" ]]; then
            badExit "1" "Please define sonarrIp (or sonarrBaseUrl + sonarrApiKey) in ${envFile}"
        fi
        getContainerIp "${dockerTarget}"
    fi

    if [[ "${isDockerTarget}" -eq 1 ]]; then
        if ! docker exec "${dockerTarget}" test -r "${cfgPath}" > /dev/null 2>&1; then
            badExit "2" "Unable to read Sonarr config inside container '${dockerTarget}' at: ${cfgPath}"
        fi
        configXml="$(docker exec "${dockerTarget}" cat "${cfgPath}" | tr -d '\r')"
    else
        if ! [[ -r "${cfgPath}" ]]; then
            badExit "2" "Unable to read Sonarr config file at: ${cfgPath}"
        fi
        configXml="$(tr -d '\r' < "${cfgPath}")"
    fi

    if [[ -z "${configXml}" ]]; then
        badExit "2" "Sonarr config file appears to be empty: ${cfgPath}"
    fi

    local enableSsl port sslPort urlBase
    enableSsl="$(getXmlTag "${configXml}" "EnableSsl")"
    port="$(getXmlTag "${configXml}" "Port")"
    sslPort="$(getXmlTag "${configXml}" "SslPort")"
    urlBase="$(getXmlTag "${configXml}" "UrlBase")"
    sonarrApiKey="${sonarrApiKey:-$(getXmlTag "${configXml}" "ApiKey")}"

    local scheme="http"
    if [[ "${enableSsl,,}" == "true" ]]; then
        scheme="https"
        if ! [[ "${sslPort}" =~ ^[0-9]+$ ]]; then
            badExit "4" "EnableSsl is True, but SslPort could not be determined from config.xml"
        fi
        port="${sslPort}"
    fi

    if ! [[ "${port}" =~ ^[0-9]+$ ]]; then
        badExit "3" "Unable to determine valid Sonarr port from config.xml"
    fi
    if [[ -z "${sonarrApiKey}" ]]; then
        badExit "6" "Unable to determine Sonarr API key from config.xml"
    fi

    if [[ -n "${urlBase}" ]]; then
        [[ "${urlBase:0:1}" != "/" ]] && urlBase="/${urlBase}"
        urlBase="${urlBase%/}"
    fi

    sonarrBaseUrl="${scheme}://${resolvedIp}:${port}${urlBase}"
    printOutput "4" "Resolved Sonarr URL: ${sonarrBaseUrl}"
}

sonarrGet () {
    # Usage: sonarrGet <ENDPOINT_PATH>
    # Sets globals: apiBody, apiHttpCode
    local endpoint="${1}"
    local rawResponse curlExitCode

    rawResponse="$(curl -skL --connect-timeout 10 --max-time 30 \
        -H "X-Api-Key: ${sonarrApiKey}" \
        -H "Accept: application/json" \
        -w $'\n%{http_code}' \
        "${sonarrBaseUrl}${endpoint}" 2>&1)"
    curlExitCode="${?}"

    if [[ "${curlExitCode}" -ne 0 ]]; then
        printOutput "1" "Sonarr GET ${endpoint} failed (curl exit ${curlExitCode})"
        apiBody="${rawResponse}"
        apiHttpCode="000"
        return 1
    fi

    apiHttpCode="${rawResponse##*$'\n'}"
    apiBody="${rawResponse%$'\n'*}"
    return 0
}

list2range () {
    # Converts a sorted list of integer episode numbers into compact ranges (e.g. "1 4 5 6" -> "1,4-6")
    local -a nums=("$@")
    local -a ranges=()
    local count="${#nums[@]}"
    [[ "${count}" -eq 0 ]] && return 0

    local start="$(( 10#${nums[0]} ))"
    local prev="${start}"
    local i cur

    for (( i=1; i<count; i++ )); do
        cur="$(( 10#${nums[i]} ))"
        if (( cur == prev + 1 )); then
            prev="${cur}"
        else
            if (( start == prev )); then
                ranges+=("${start}")
            else
                ranges+=("${start}-${prev}")
            fi
            start="${cur}"
            prev="${cur}"
        fi
    done

    if (( start == prev )); then
        ranges+=("${start}")
    else
        ranges+=("${start}-${prev}")
    fi

    local IFS=','
    printf '%s' "${ranges[*]}"
}

countRemainingQueueItems () {
    # Prints the number of other active queue items for the same series.
    # Excludes the current episode ID(s) so season-pack siblings sharing downloadId still trigger grouping.
    local seriesId="${1}"
    local downloadId="${2}"
    local currentEpIdsCsv="${3}"

    if ! sonarrGet "/api/v3/queue/details" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
        printOutput "2" "Unable to query /api/v3/queue/details (HTTP ${apiHttpCode}); assuming 0 remaining items"
        printf '0'
        return 0
    fi

    if ! jq -e 'type == "array"' > /dev/null 2>&1 <<<"${apiBody}"; then
        printOutput "2" "Unexpected /api/v3/queue/details payload; assuming 0 remaining items"
        printf '0'
        return 0
    fi

    local epIdsJson="[]"
    if [[ -n "${currentEpIdsCsv}" ]]; then
        epIdsJson="$(jq -cR 'split(",") | map(gsub("^\\s+|\\s+$"; "") | select(test("^[0-9]+$")) | tonumber)' <<<"${currentEpIdsCsv}")"
    fi

    local count
    count="$(jq -r \
        --argjson sid "${seriesId}" \
        --arg dlid "${downloadId}" \
        --argjson epIds "${epIdsJson}" \
        '[ .[]
           | select(.seriesId == $sid)
           | select(
               if ($epIds | length) > 0 then
                   (.episodeId as $eid | ($epIds | index($eid) | not))
               else
                   ($dlid == "" or (.downloadId // "") != $dlid)
               end
             )
           | select(((.status // "") | ascii_downcase) as $st | ($st != "failed" and $st != "paused" and $st != "warning" and $st != "delay"))
           | select(((.trackedDownloadStatus // "ok") | ascii_downcase) != "error")
         ] | length' <<<"${apiBody}")"

    if ! [[ "${count}" =~ ^[0-9]+$ ]]; then
        count="0"
    fi
    printf '%s' "${count}"
}

sendSingleNotification () {
    local seriesTitle="${1}"
    local epTitle="${2}"
    local seasonNum="$(( 10#${3} ))"
    local epNum="$(( 10#${4} ))"
    local quality="${5}"
    local isUpgrade="${6}"

    local seCode
    printf -v seCode 'S%02dE%02d' "${seasonNum}" "${epNum}"

    local title="Episode Downloaded"
    if [[ "${isUpgrade,,}" == "true" ]]; then
        title="Episode Upgraded"
    fi

    local plainBody="${seriesTitle} - ${seCode}: ${epTitle} [${quality}]"
    local htmlBody="$(htmlEscape "${seriesTitle}") - ${seCode}: $(htmlEscape "${epTitle}") [$(htmlEscape "${quality}")]"
    local discordBody="*${seriesTitle}* - ${seCode}: ${epTitle} [${quality}]"

    notifyAll "${title}" "${plainBody}" "${htmlBody}" "${discordBody}"
}

flushNotesFile () {
    local targetFile="${1}"
    [[ -f "${targetFile}" ]] || return 0

    local -a sortedLines=()
    readarray -t sortedLines < <(sort -t '|' -k1,1n -k2,2n "${targetFile}")

    local -a epRows=()
    local -a seasons=()
    local -A seenSeason=()
    local -A seenEp=()
    local -A seasonEpsMap=()
    local -A seasonQualMap=()
    local -A seenSeasonQual=()

    local seriesTitle=""
    local allUpgrades="1"
    local totalEpisodes=0

    local rawLine season episode quality isUpgrade rowSeries epTitle key qualKey
    for rawLine in "${sortedLines[@]}"; do
        [[ -z "${rawLine}" ]] && continue
        IFS='|' read -r season episode quality isUpgrade rowSeries epTitle <<<"${rawLine}"

        if ! [[ "${season}" =~ ^[0-9]+$ && "${episode}" =~ ^[0-9]+$ ]]; then
            printOutput "2" "Skipping malformed notes line: ${rawLine}"
            continue
        fi

        season="$(( 10#${season} ))"
        episode="$(( 10#${episode} ))"
        quality="${quality:-Unknown}"
        epTitle="${epTitle:-[Unknown Title]}"
        [[ -z "${seriesTitle}" && -n "${rowSeries}" ]] && seriesTitle="${rowSeries}"
        [[ "${isUpgrade,,}" != "true" ]] && allUpgrades="0"

        key="${season}:${episode}"
        if [[ -n "${seenEp[${key}]+x}" ]]; then
            # Track any distinct quality even on duplicate episode entries
            qualKey="${season}|${quality}"
            if [[ -z "${seenSeasonQual[${qualKey}]+x}" ]]; then
                seenSeasonQual["${qualKey}"]=1
                if [[ -n "${seasonQualMap[${season}]}" ]]; then
                    seasonQualMap["${season}"]+=$'\x1f'"${quality}"
                else
                    seasonQualMap["${season}"]="${quality}"
                fi
            fi
            continue
        fi
        seenEp["${key}"]=1
        totalEpisodes=$((totalEpisodes + 1))
        epRows+=("${season}|${episode}|${quality}|${isUpgrade}|${epTitle}")

        if [[ -z "${seenSeason[${season}]+x}" ]]; then
            seenSeason["${season}"]=1
            seasons+=("${season}")
        fi

        if [[ -n "${seasonEpsMap[${season}]}" ]]; then
            seasonEpsMap["${season}"]+=" ${episode}"
        else
            seasonEpsMap["${season}"]="${episode}"
        fi

        qualKey="${season}|${quality}"
        if [[ -z "${seenSeasonQual[${qualKey}]+x}" ]]; then
            seenSeasonQual["${qualKey}"]=1
            if [[ -n "${seasonQualMap[${season}]}" ]]; then
                seasonQualMap["${season}"]+=$'\x1f'"${quality}"
            else
                seasonQualMap["${season}"]="${quality}"
            fi
        fi
    done

    if [[ "${totalEpisodes}" -eq 0 ]]; then
        rm -f "${targetFile}"
        return 0
    fi

    seriesTitle="${seriesTitle:-${sonarr_series_title:-Unknown Series}}"

    # At or below threshold: send individual episode notifications with titles
    if [[ "${totalEpisodes}" -le "${maxConcurrent}" ]]; then
        printOutput "3" "Flushing ${totalEpisodes} episode(s) for [${seriesTitle}] individually (<= maxConcurrent ${maxConcurrent})"
        local row
        for row in "${epRows[@]}"; do
            IFS='|' read -r season episode quality isUpgrade epTitle <<<"${row}"
            sendSingleNotification "${seriesTitle}" "${epTitle}" "${season}" "${episode}" "${quality}" "${isUpgrade}" || true
        done
        rm -f "${targetFile}"
        return 0
    fi

    # Above threshold: send a single grouped summary matching:
    #   Multiple Episodes Downloaded
    #   <Series Title>
    #   Season X Episodes 1,4-6 [WEBDL-1080p & HDTV-720p]
    local header="Multiple Episodes Downloaded"
    if [[ "${allUpgrades}" -eq 1 ]]; then
        header="Multiple Episodes Upgraded"
    fi

    local plainBody="${seriesTitle}"
    local htmlBody="$(htmlEscape "${seriesTitle}")"
    local discordBody="**${seriesTitle}**"

    local s epOut epWord qualLine qualHtml idx
    local -a seasonEps=() qualArr=()
    for s in "${seasons[@]}"; do
        read -r -a seasonEps <<<"${seasonEpsMap[${s}]}"
        epOut="$(list2range "${seasonEps[@]}")"
        if [[ "${#seasonEps[@]}" -eq 1 ]]; then
            epWord="Episode"
        else
            epWord="Episodes"
        fi

        IFS=$'\x1f' read -r -a qualArr <<<"${seasonQualMap[${s}]}"
        qualLine=""
        for (( idx=0; idx<${#qualArr[@]}; idx++ )); do
            if [[ "${idx}" -eq 0 ]]; then
                qualLine="${qualArr[${idx}]}"
            else
                qualLine+=" & ${qualArr[${idx}]}"
            fi
        done
        qualHtml="$(htmlEscape "${qualLine}")"

        plainBody+=$'\n'"Season ${s} ${epWord} ${epOut} [${qualLine}]"
        htmlBody+=$'\n'"Season ${s} ${epWord} ${epOut} [${qualHtml}]"
        discordBody+=$'\n'"Season ${s} ${epWord} ${epOut} [${qualLine}]"
    done

    printOutput "3" "Flushing grouped notification for [${seriesTitle}] (${totalEpisodes} episodes across ${#seasons[@]} season(s))"
    notifyAll "${header}" "${plainBody}" "${htmlBody}" "${discordBody}" || true
    rm -f "${targetFile}"
}

flushStaleBatches () {
    local mode="${1}" # "stale" or "all"
    local -a batchFiles=()

    if [[ "${mode}" == "all" ]]; then
        readarray -t batchFiles < <(find "${notesDir}" -maxdepth 1 -type f -name '[0-9]*' | sort)
    else
        if ! [[ "${staleBatchMinutes}" =~ ^[0-9]+$ ]] || [[ "${staleBatchMinutes}" -eq 0 ]]; then
            printOutput "3" "staleBatchMinutes is 0/disabled; nothing flushed"
            return 0
        fi
        readarray -t batchFiles < <(find "${notesDir}" -maxdepth 1 -type f -name '[0-9]*' -mmin "+${staleBatchMinutes}" | sort)
    fi

    if [[ "${#batchFiles[@]}" -eq 0 ]]; then
        printOutput "3" "No pending batch files to flush"
        return 0
    fi

    local bf
    for bf in "${batchFiles[@]}"; do
        printOutput "3" "Flushing pending batch file: ${bf}"
        flushNotesFile "${bf}"
    done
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
runMode="event"
case "${1,,}" in
    "-h"|"--help")
        echo "-h  --help       Displays this help message"
        echo "-u  --update     Self-update to the most recent version"
        echo "-t  --test       Test Sonarr API and notification connectivity"
        echo "--flush          Flush pending series batches older than staleBatchMinutes"
        echo "--flush-all      Flush all pending series batches immediately"
        exit 0
    ;;
    "-u"|"--update")
        acquireLock
        selfUpdate
    ;;
    "-t"|"--test")
        runMode="test"
    ;;
    "--flush")
        runMode="flush"
    ;;
    "--flush-all")
        runMode="flush-all"
    ;;
    "")
        runMode="event"
    ;;
    *)
        echo "Unknown option: ${1} (use --help for usage)"
        exit 1
    ;;
esac

#############################
##   Load .env & Setup     ##
#############################
if [[ -e "${envFile}" ]]; then
    # shellcheck source=/dev/null
    source "${envFile}"
else
    skipErrorNotify=1
    badExit "7" "Error: \"${envFile}\" does not appear to exist"
fi

# Strip accidental CR/LF from tokens read from files
telegramBotId="${telegramBotId//$'\r'/}"
telegramBotId="${telegramBotId//$'\n'/}"
sonarrApiKey="${sonarrApiKey//$'\r'/}"
sonarrApiKey="${sonarrApiKey//$'\n'/}"

if ! [[ "${updateCheck,,}" =~ ^(yes|no|true|false)$ ]]; then
    updateCheck="No"
fi
if ! [[ "${outputVerbosity}" =~ ^[0-5]$ ]]; then
    outputVerbosity="2"
fi
if ! [[ "${maxConcurrent}" =~ ^[0-9]+$ ]]; then
    printOutput "2" "Invalid maxConcurrent [${maxConcurrent}], defaulting to 3"
    maxConcurrent="3"
fi
if ! [[ "${staleBatchMinutes}" =~ ^[0-9]+$ ]]; then
    printOutput "2" "Invalid staleBatchMinutes [${staleBatchMinutes}], defaulting to 60"
    staleBatchMinutes="60"
fi
if ! [[ "${lockTimeout}" =~ ^[0-9]+$ ]] || [[ "${lockTimeout}" -eq 0 ]]; then
    lockTimeout="120"
fi

mkdir -p "${notesDir}" || badExit "8" "Unable to create notes directory: ${notesDir}"
if ! [[ -w "${notesDir}" ]]; then
    badExit "8" "Notes directory is not writable: ${notesDir}"
fi

# Optional update notice (silent/non-fatal)
if [[ "${updateCheck,,}" =~ ^(yes|true)$ ]]; then
    remoteContent="$(curl -fsSL --connect-timeout 3 --max-time 5 "${updateURL}" 2>/dev/null)"
    if [[ -n "${remoteContent}" ]]; then
        newest="$(printf '%s' "${remoteContent}" | md5sum | awk '{print $1}')"
        current="$(md5sum "${realPath}" | awk '{print $1}')"
        if [[ "${newest}" != "${current}" ]]; then
            printOutput "0" "A newer version is available (run '${scriptName} --update')"
        fi
    fi
fi

#############################
##    Acquire Lock & Run   ##
#############################
acquireLock

if [[ "${sonarr_eventtype}" == "Test" || "${runMode}" == "test" ]]; then
    printOutput "3" "Running connectivity test"
    resolveSonarrConnection

    if ! sonarrGet "/api/v3/system/status" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
        badExit "15" "Sonarr API test failed (HTTP ${apiHttpCode})"
    fi
    appName="$(jq -M -r '.appName // empty' <<<"${apiBody}" 2>/dev/null)"
    if [[ "${appName}" != "Sonarr" ]]; then
        badExit "15" "Unexpected Sonarr appName: ${appName:-empty}"
    fi
    printOutput "3" "Sonarr API check succeeded (version: $(jq -M -r '.version // "unknown"' <<<"${apiBody}"))"

    testMsg="Connectivity test succeeded for ${scriptName} on $(hostname -s 2>/dev/null || echo 'Sonarr')."
    notifyAll "Sonarr Group Notifications Test" "${testMsg}" "$(htmlEscape "${testMsg}")" "${testMsg}" \
        || badExit "14" "One or more notification channel tests failed; see errors above"

    cleanExit
fi

if [[ "${runMode}" == "flush" ]]; then
    flushStaleBatches "stale"
    cleanExit
elif [[ "${runMode}" == "flush-all" ]]; then
    flushStaleBatches "all"
    cleanExit
fi

# Ignore unsupported event types gracefully (in case extra triggers are checked in Sonarr)
if [[ -n "${sonarr_eventtype}" && "${sonarr_eventtype}" != "Download" && "${sonarr_eventtype}" != "Upgrade" ]]; then
    printOutput "3" "Ignoring unsupported Sonarr event type [${sonarr_eventtype}]"
    cleanExit
fi

# Validate required Sonarr On Import environment variables
if ! [[ "${sonarr_series_id}" =~ ^[0-9]+$ ]]; then
    badExit "16" "Invalid or missing sonarr_series_id: ${sonarr_series_id:-<empty>}"
fi
if ! [[ "${sonarr_episodefile_seasonnumber}" =~ ^[0-9]+$ ]]; then
    badExit "16" "Invalid or missing sonarr_episodefile_seasonnumber: ${sonarr_episodefile_seasonnumber:-<empty>}"
fi
if ! [[ "${sonarr_episodefile_episodecount}" =~ ^[0-9]+$ ]] || [[ "${sonarr_episodefile_episodecount}" -lt 1 ]]; then
    badExit "16" "Invalid or missing sonarr_episodefile_episodecount: ${sonarr_episodefile_episodecount:-<empty>}"
fi

resolveSonarrConnection

IFS=',' read -ra seriesEpNum <<< "${sonarr_episodefile_episodenumbers}"
IFS='|' read -ra seriesEpTitle <<< "${sonarr_episodefile_episodetitles}"

if [[ "${#seriesEpNum[@]}" -eq 0 ]]; then
    badExit "17" "Unable to parse episode numbers from sonarr_episodefile_episodenumbers"
fi

notesFile="${notesDir}/${sonarr_series_id}"
safeSeriesTitle="$(sanitizeField "${sonarr_series_title:-Unknown Series}")"
safeQuality="$(sanitizeField "${sonarr_episodefile_quality:-Unknown}")"
safeUpgrade="${sonarr_isupgrade:-False}"
safeSeason="$(( 10#${sonarr_episodefile_seasonnumber} ))"

for (( idx=0; idx<${#seriesEpNum[@]}; idx++ )); do
    rawEp="${seriesEpNum[${idx}]}"
    rawEp="${rawEp//[[:space:]]/}"
    if ! [[ "${rawEp}" =~ ^[0-9]+$ ]]; then
        printOutput "2" "Skipping non-numeric episode number [${rawEp}]"
        continue
    fi
    safeEp="$(( 10#${rawEp} ))"
    safeEpTitle="$(sanitizeField "${seriesEpTitle[${idx}]:-[Unknown Title]}")"
    printf '%s|%s|%s|%s|%s|%s\n' \
        "${safeSeason}" "${safeEp}" "${safeQuality}" "${safeUpgrade}" "${safeSeriesTitle}" "${safeEpTitle}" >> "${notesFile}"
done

remainingItems="$(countRemainingQueueItems "${sonarr_series_id}" "${sonarr_download_id}" "${sonarr_episodefile_episodeids}")"
printOutput "3" "Buffered ${#seriesEpNum[@]} episode(s) for [${safeSeriesTitle}] (remaining active queue items for series: ${remainingItems})"

if [[ "${remainingItems}" -eq 0 ]]; then
    flushNotesFile "${notesFile}"
else
    printOutput "3" "Holding notification in ${notesFile} until remaining queue items finish"
fi

cleanExit