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
# Checks your Sonarr libraries for video files imported with "TBA" or "TBD" in the filename,
# refreshes series metadata in Sonarr, and triggers a file rename once an actual episode title
# is available. Supports standard (SxxExx) and daily (YYYY-MM-DD) shows, multiple Docker-based
# Sonarr instances, bare-metal Sonarr, and symlinked script/env pairs
# (e.g., sonarr-update-tba-4k.bash -> sonarr-update-tba.bash).
#
# Tip: In Sonarr, set:
#   Settings > Media Management > Episode Title Requires > "Only for Bulk Season Releases" or "Never"
# so Sonarr can import TBA episodes automatically for this script to rename later.

#############################
##        Changelog        ##
#############################
# 2026-12-17
# Added support for daily shows (YYYY-MM-DD air-date filename format)
# Cached /api/v3/series and /api/v3/episode responses per instance (invalidated after RefreshSeries)
# Fixed jq syntax crash on leading-zero episode numbers (S01E01-S01E09)
# Fixed containerIp array being clobbered by getContainerIp and optimized docker inspect to one call
# Moved regex filtering to host grep -E for BusyBox compatibility and tightened TBA/TBD word boundaries
# Added EnableSsl/SslPort support and switched jq lookups to safe --arg/--argjson escaping
# Added 120s timeout and full terminal-state handling to /api/v3/command/<id> polling
# Fixed fallthrough bug on already-renamed files, duplicate rename log line, and refreshedSeries reset per instance
# Fixed Discord webhook JSON POST body, empty-message guard, and copy-pasted Plex header
# Upgraded sendTelegramMessage to JSON payloads with proper multi-channel, thread, and silent support + optional Apprise
# Hardened symlink-aware .env/lockfile handling, SIGTERM trap, and syntax-checked self-update
# 2026-06-11
# Added a pre-rename metadata check to skip rename commands if the episode title is still TBA/TBD
# Added an escape condition for "failed" task statuses in the API polling loops to prevent the script from hanging
# 2026-02-23
# Updated output verbosity levels
# 2025-07-06
# Allow for Upper or Lowercase S and E.
# 2025-07-04
# Removed 'docker' from the dependency array, in addition to the previous edit
# 2025-05-24
# Removed the check for docker socket permission, if docker is not required
# Added support for Discord messages
# 2025-03-25
# Added a safety check to verify the file names match the S#E# pattern, as other formats (Daily shows)
# will not parse correctly. Added a TODO to address daily shows...eventually.

#############################
##       Installation      ##
#############################
# 1. Download the script .bash file somewhere safe
# 2. Copy sonarr-update-tba.env.example to sonarr-update-tba.env in the same directory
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

depArr=("awk" "basename" "chmod" "cp" "curl" "date" "grep" "head" "jq" "md5sum" "mktemp" "printf" "realpath" "rm" "sort" "tr")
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
updateURL="https://raw.githubusercontent.com/goose-ws/bash-scripts/main/sonarr-update-tba.bash"
lineBreak=$'\n\n'

# Safe defaults prior to loading .env
outputVerbosity="1"
lockAcquired="0"
updateCheck="No"
commandPollTimeout="120"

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
        2) logLevel="[warn] ";; # Warning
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
    else
        printOutput "1" "Discord webhook returned HTTP ${httpCode}: ${body}"
        return 1
    fi
}

sendTelegramMessage () {
    # $1 = HTML text to send
    # $2 = Optional override channel (e.g., error channel)
    # Channel entries support optional modifiers:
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

    local entry chanId extraParams payload pair key val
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
            continue
        elif [[ -z "${telegramOutput}" ]]; then
            printOutput "1" "Curl to Telegram (getChat ${chanId}) returned an empty string"
            continue
        elif [[ "$(jq -M -r '.ok // false' <<<"${telegramOutput}" 2>/dev/null)" != "true" ]]; then
            printOutput "1" "Telegram channel check failed for ${chanId}"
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
        elif [[ -z "${telegramOutput}" ]]; then
            printOutput "1" "Curl to Telegram (sendMessage) returned an empty string"
        elif [[ "$(jq -M -r '.ok // false' <<<"${telegramOutput}" 2>/dev/null)" != "true" ]]; then
            printOutput "1" "Failed to send Telegram message: $(jq -c . <<<"${telegramOutput}" 2>/dev/null || echo "${telegramOutput}")"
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

    tmpFile="$(mktemp)" || badExit "5" "Unable to create temporary file for update"

    if ! curl -fsSL --connect-timeout 10 --max-time 30 "${updateURL}" -o "${tmpFile}"; then
        rm -f "${tmpFile}"
        badExit "5" "Unable to download update from ${updateURL}"
    fi

    if ! [[ -s "${tmpFile}" ]] || ! head -n 1 "${tmpFile}" | grep -q "^#!.*bash"; then
        rm -f "${tmpFile}"
        badExit "5" "Downloaded file does not appear to be a valid bash script"
    fi

    if ! bash -n "${tmpFile}" > /dev/null 2>&1; then
        rm -f "${tmpFile}"
        badExit "5" "Downloaded update failed bash syntax check"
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
        badExit "4" "Update downloaded, but unable to replace or chmod +x ${realPath}"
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
    local spec="${1}"
    resolvedIp=""

    if isValidIPv4 "${spec}"; then
        resolvedIp="${spec}"
        printOutput "4" "Using direct IP address: ${resolvedIp}"
        return 0
    fi

    printOutput "3" "Attempting to automatically determine IP address for: ${spec}"

    if [[ "${spec%%:*}" != "docker" ]]; then
        badExit "2" "Unknown container daemon or invalid IPv4: ${spec}"
    fi

    local cName="${spec#docker:}"
    local inspectJson
    inspectJson="$(docker inspect "${cName}" 2>&1)" || badExit "3" "Failed to inspect Docker container '${cName}': ${inspectJson}"

    local -a networks=()
    readarray -t networks < <(jq -M -r '.[0].NetworkSettings.Networks // {} | keys[]' <<<"${inspectJson}")

    if [[ "${#networks[@]}" -eq 0 ]]; then
        printOutput "4" "No direct networks defined; checking HostConfig.NetworkMode"
        local netMode
        netMode="$(jq -M -r '.[0].HostConfig.NetworkMode // empty' <<<"${inspectJson}")"
        printOutput "4" "Host config network mode: ${netMode}"
        if [[ "${netMode}" == "host" ]]; then
            resolvedIp="127.0.0.1"
        elif [[ "${netMode%%:*}" == "container" ]]; then
            local parentTarget="${netMode#container:}"
            printOutput "4" "Networking routed through container [${parentTarget}]; retrieving IP"
            local parentJson
            parentJson="$(docker inspect "${parentTarget}" 2>&1)" || badExit "3" "Failed to inspect parent container '${parentTarget}'"
            resolvedIp="$(jq -M -r '.[0].NetworkSettings.Networks // {} | to_entries | map(.value.IPAddress) | map(select(length > 0)) | .[0] // empty' <<<"${parentJson}")"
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
            candidateIp="$(jq -M -r --arg net "${net}" '.[0].NetworkSettings.Networks[$net].IPAddress // empty' <<<"${inspectJson}")"
            if isValidIPv4 "${candidateIp}"; then
                resolvedIp="${candidateIp}"
                break
            fi
        done
    fi

    if ! isValidIPv4 "${resolvedIp}"; then
        badExit "3" "Unable to determine valid IPv4 address for: ${spec}"
    fi

    printOutput "4" "Container IP address: ${resolvedIp}"
}

sonarrRequest () {
    # Usage: sonarrRequest <METHOD> <ENDPOINT_PATH> [JSON_BODY]
    # Sets globals: apiBody, apiHttpCode
    local method="${1}"
    local endpoint="${2}"
    local body="${3}"
    local url="${sonarrBaseUrl}${endpoint}"
    local rawResponse curlExitCode

    printOutput "5" "Sonarr API ${method} ${url}"
    if [[ -n "${body}" ]]; then
        rawResponse="$(curl -skL --connect-timeout 10 --max-time 30 \
            -X "${method}" \
            -H "X-Api-Key: ${sonarrApiKey}" \
            -H "Content-Type: application/json" \
            -H "Accept: application/json" \
            -d "${body}" \
            -w $'\n%{http_code}' \
            "${url}" 2>&1)"
    else
        rawResponse="$(curl -skL --connect-timeout 10 --max-time 30 \
            -X "${method}" \
            -H "X-Api-Key: ${sonarrApiKey}" \
            -H "Content-Type: application/json" \
            -H "Accept: application/json" \
            -w $'\n%{http_code}' \
            "${url}" 2>&1)"
    fi
    curlExitCode="${?}"

    if [[ "${curlExitCode}" -ne 0 ]]; then
        printOutput "1" "Curl (${method} ${endpoint}) returned exit code ${curlExitCode}: ${rawResponse}"
        apiBody="${rawResponse}"
        apiHttpCode="000"
        return 1
    fi

    apiHttpCode="${rawResponse##*$'\n'}"
    apiBody="${rawResponse%$'\n'*}"
    return 0
}

waitForSonarrCommand () {
    local cmdId="${1}"
    if ! [[ "${cmdId}" =~ ^[0-9]+$ ]]; then
        printOutput "2" "Invalid command ID [${cmdId}]; sleeping 15 seconds as fallback"
        sleep 15
        return 1
    fi

    local elapsed=0
    local status=""

    sleep 1
    while [[ "${elapsed}" -lt "${commandPollTimeout}" ]]; do
        if ! sonarrRequest "GET" "${apiCommand}/${cmdId}" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
            printOutput "2" "Unable to retrieve command ID ${cmdId} (HTTP ${apiHttpCode}); sleeping 15 seconds"
            sleep 15
            return 1
        fi

        status="$(jq -M -r '.status // empty' <<<"${apiBody}" 2>/dev/null)"
        case "${status,,}" in
            completed)
                printOutput "3" "Command [${cmdId}] completed"
                return 0
            ;;
            failed|aborted|cancelled|orphaned)
                printOutput "2" "Command [${cmdId}] ended with status: ${status,,}"
                return 1
            ;;
            "")
                printOutput "2" "Command [${cmdId}] returned empty status; sleeping 15 seconds"
                sleep 15
                return 1
            ;;
            *)
                printOutput "4" "Command [${cmdId}] status: ${status,,} (${elapsed}s)"
            ;;
        esac

        sleep 2
        elapsed=$((elapsed + 2))
    done

    printOutput "2" "Command [${cmdId}] timed out after ${commandPollTimeout}s (last status: ${status:-unknown})"
    return 1
}

isIgnored () {
    local targetId="${1}"
    local instance="${2}"
    shift 2
    local ignoreId

    for ignoreId in "$@"; do
        [[ -z "${ignoreId}" ]] && continue
        if [[ "${ignoreId}" == "${instance}:${targetId}" ]]; then
            return 0
        fi
        if [[ "${#containerIp[@]}" -eq 1 && "${ignoreId}" == "${targetId}" ]]; then
            return 0
        fi
        if [[ "${#containerIp[@]}" -gt 1 && ! "${ignoreId}" =~ ^.+:[0-9]+$ ]]; then
            printOutput "1" "Invalid format for ignore ID with multiple instances [${ignoreId}] (expected '<instance>:<id>')"
        fi
    done
    return 1
}

pathExists () {
    local instance="${1}"
    local path="${2}"
    if [[ "${instance%%:*}" == "docker" ]]; then
        docker exec "${instance#docker:}" test -e "${path}" > /dev/null 2>&1
    else
        [[ -e "${path}" ]]
    fi
}

ensureEpisodesCached () {
    # Usage: ensureEpisodesCached <cacheKey> <endpoint>
    local cacheKey="${1}"
    local endpoint="${2}"

    if [[ -n "${episodesCache[${cacheKey}]+x}" ]]; then
        return 0
    fi

    if ! sonarrRequest "GET" "${endpoint}" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
        return 1
    fi

    episodesCache["${cacheKey}"]="${apiBody}"
    return 0
}

invalidateSeriesEpisodesCache () {
    local sid="${1}"
    local k
    for k in "${!episodesCache[@]}"; do
        if [[ "${k}" == "${sid}:"* ]]; then
            unset "episodesCache[${k}]"
        fi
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
    badExit "6" "Error: \"${envFile}\" does not appear to exist"
fi

# Strip accidental CR/LF from tokens read from files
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

if [[ "${#containerIp[@]}" -eq 0 ]]; then
    printOutput "1" "No Sonarr instances defined in containerIp=()"
    varFail="1"
fi

if [[ "${varFail}" -eq 1 ]]; then
    badExit "7" "Configuration validation failed in ${envFile}; see errors above"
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
# Undocumented configurable regex for locating TBA/TBD video files by filename.
# Matches TBA or TBD bounded by non-alphanumeric chars in the filename (avoiding e.g. "FOOTBALL").
if [[ -z "${findRegex}" ]]; then
    findRegex=".*/([^/]*[^[:alnum:]/])?TB[AD]([^[:alnum:]/][^/]*)?\.([Aa][Ss][Ff]|[Aa][Vv][Ii]|[Mm][Oo][Vv]|[Mm][Pp]4|([Mm][Pp][Ee][Gg])?[Tt][Ss]|[Mm][Kk][Vv]|[Ww][Mm][Vv])$"
fi
printOutput "5" "Find Regex: ${findRegex}"

declare -a msgPlainArr=()
declare -a msgHtmlArr=()
declare -a msgDiscordArr=()

for containerName in "${containerIp[@]}"; do
    printOutput "3" "Processing instance: ${containerName}"
    isDocker="0"
    dockerTarget=""

    if [[ "${containerName%%:*}" == "docker" ]]; then
        isDocker="1"
        dockerTarget="${containerName#docker:}"
        printOutput "5" "Docker detected (${dockerTarget})"
        if ! command -v docker > /dev/null 2>&1; then
            badExit "8" "Docker CLI not found in PATH"
        fi
        if ! docker version > /dev/null 2>&1; then
            badExit "8" "Do not appear to have permission to access the Docker socket"
        fi
        printOutput "5" "Docker socket validated"
    fi

    getContainerIp "${containerName}"

    # Read Sonarr config.xml
    sonarrConfigXml=""
    if [[ "${isDocker}" -eq 1 ]]; then
        sonarrConfigPath="/config/config.xml"
        if ! docker exec "${dockerTarget}" test -r "${sonarrConfigPath}" > /dev/null 2>&1; then
            badExit "1" "Failed to validate Sonarr config in Docker (${dockerTarget}) at: ${sonarrConfigPath}"
        fi
        sonarrConfigXml="$(docker exec "${dockerTarget}" cat "${sonarrConfigPath}" | tr -d '\r')"
    else
        printOutput "5" "Bare-metal Sonarr detected; reading config from disk"
        if [[ "${#containerIp[@]}" -ne 1 ]]; then
            badExit "9" "Multiple non-Docker Sonarr instances are not supported in a single .env (use a symlinked .bash/.env pair)"
        fi
        if [[ -z "${sonarrConfig}" ]]; then
            badExit "10" "The \${sonarrConfig} variable must be defined for non-Docker instances of Sonarr"
        elif ! [[ -r "${sonarrConfig}" ]]; then
            badExit "11" "Sonarr config file does not exist or is not readable: ${sonarrConfig}"
        fi
        sonarrConfigXml="$(tr -d '\r' < "${sonarrConfig}")"
    fi

    if [[ -z "${sonarrConfigXml}" ]]; then
        badExit "12" "Failed to read Sonarr config file"
    fi
    printOutput "3" "Configuration file retrieved"

    # Extract connection details from config.xml
    sonarrEnableSsl="$(getXmlTag "${sonarrConfigXml}" "EnableSsl")"
    sonarrPort="$(getXmlTag "${sonarrConfigXml}" "Port")"
    sonarrSslPort="$(getXmlTag "${sonarrConfigXml}" "SslPort")"
    sonarrApiKey="$(getXmlTag "${sonarrConfigXml}" "ApiKey")"
    sonarrUrlBase="$(getXmlTag "${sonarrConfigXml}" "UrlBase")"

    if [[ "${sonarrEnableSsl,,}" == "true" && "${sonarrSslPort}" =~ ^[0-9]+$ ]]; then
        sonarrScheme="https"
        sonarrPort="${sonarrSslPort}"
    else
        sonarrScheme="http"
    fi

    if ! [[ "${sonarrPort}" =~ ^[0-9]+$ ]]; then
        badExit "13" "Failed to obtain valid port from config.xml"
    fi
    if [[ -z "${sonarrApiKey}" ]]; then
        badExit "14" "Failed to obtain API key from config.xml"
    fi

    if [[ -n "${sonarrUrlBase}" ]]; then
        [[ "${sonarrUrlBase:0:1}" != "/" ]] && sonarrUrlBase="/${sonarrUrlBase}"
        sonarrUrlBase="${sonarrUrlBase%/}"
        printOutput "4" "URL base: ${sonarrUrlBase}"
    else
        printOutput "4" "No URL base configured"
    fi

    sonarrBaseUrl="${sonarrScheme}://${resolvedIp}:${sonarrPort}${sonarrUrlBase}"
    printOutput "4" "Sonarr URL: ${sonarrBaseUrl}"

    # Verify Sonarr API connectivity & version
    printOutput "3" "Checking API functionality"
    if ! sonarrRequest "GET" "/api/v3/system/status"; then
        badExit "15" "Unable to reach Sonarr API at ${sonarrBaseUrl}"
    elif [[ "${apiHttpCode}" == "401" ]] || grep -q '"error": "Unauthorized"' <<<"${apiBody}"; then
        badExit "16" "Sonarr API authorization failure (HTTP ${apiHttpCode})"
    elif ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
        badExit "15" "Sonarr API returned HTTP ${apiHttpCode}"
    fi

    sonarrVersion="$(jq -M -r '.version // empty' <<<"${apiBody}" 2>/dev/null)"
    sonarrMajor="${sonarrVersion%%.*}"
    if [[ "${sonarrMajor}" == "3" || "${sonarrMajor}" == "4" ]]; then
        printOutput "4" "Detected Sonarr v${sonarrVersion} (API v3)"
        apiRootFolder="/api/v3/rootfolder"
        apiSeries="/api/v3/series"
        apiCommand="/api/v3/command"
        apiEpisode="/api/v3/episode"
    else
        badExit "17" "Unsupported Sonarr version [${sonarrVersion:-unknown}]; only v3/v4 (API v3) is supported"
    fi

    # Retrieve root folders (libraries)
    if ! sonarrRequest "GET" "${apiRootFolder}" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
        printOutput "1" "Failed to retrieve root folders for ${containerName} (HTTP ${apiHttpCode}) — skipping instance"
        continue
    fi
    librariesJson="${apiBody}"
    numLibraries="$(jq -M 'length' <<<"${librariesJson}")"
    printOutput "3" "Detected ${numLibraries} libraries"

    libraryArr=()
    while IFS=$'\t' read -r libraryId libraryPath; do
        [[ -z "${libraryPath}" ]] && continue
        libraryPath="${libraryPath%/}"
        if isIgnored "${libraryId}" "${containerName}" "${ignoreLibrary[@]}"; then
            printOutput "3" "Library ID [${libraryId}] set to be ignored in config — skipping"
            continue
        fi
        libraryArr+=("${libraryPath}")
        printOutput "4" "- ${libraryPath} [Library ID: ${libraryId}]"
    done < <(jq -M -r '.[] | "\(.id)\t\(.path)"' <<<"${librariesJson}")

    # Search each library for TBA/TBD video files
    files=()
    for libPath in "${libraryArr[@]}"; do
        printOutput "3" "Checking for TBA/TBD items in ${libPath}"
        if [[ "${isDocker}" -eq 1 ]]; then
            if ! docker exec "${dockerTarget}" test -d "${libPath}" > /dev/null 2>&1; then
                printOutput "1" "Directory does not appear to exist in container: ${libPath} — skipping"
                continue
            fi
            while IFS= read -r foundFile; do
                [[ -z "${foundFile}" ]] && continue
                printOutput "4" "Found TBA/TBD item: ${foundFile}"
                files+=("${libPath}"$'\x1f'"${foundFile}")
            done < <(docker exec "${dockerTarget}" find "${libPath}" -type f 2>/dev/null | tr -d '\r' | grep -E "${findRegex}" | sort)
        else
            if ! [[ -d "${libPath}" ]]; then
                printOutput "1" "Directory does not appear to exist: ${libPath} — skipping"
                continue
            fi
            while IFS= read -r foundFile; do
                [[ -z "${foundFile}" ]] && continue
                printOutput "4" "Found TBA/TBD item: ${foundFile}"
                files+=("${libPath}"$'\x1f'"${foundFile}")
            done < <(find "${libPath}" -type f 2>/dev/null | tr -d '\r' | grep -E "${findRegex}" | sort)
        fi
    done

    printOutput "3" "Located ${#files[@]} file(s) to process"
    if [[ "${#files[@]}" -eq 0 ]]; then
        continue
    fi

    # Fetch all series once per instance to avoid repeated API calls
    if ! sonarrRequest "GET" "${apiSeries}" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
        printOutput "1" "Failed to retrieve series list for ${containerName} (HTTP ${apiHttpCode}) — skipping instance"
        continue
    fi
    allSeriesJson="${apiBody}"

    unset refreshedSeries episodesCache
    declare -A refreshedSeries=()
    declare -A episodesCache=()

    for entry in "${files[@]}"; do
        rootFolder="${entry%%$'\x1f'*}"
        file="${entry#*$'\x1f'}"
        fileName="${file##*/}"

        printOutput "5" "Library: ${rootFolder} | File: ${file#"${rootFolder}"}"
        printOutput "3" "Processing ${fileName}"

        # Skip if file was already renamed earlier in this run
        if ! pathExists "${containerName}" "${file}"; then
            printOutput "4" "File no longer exists at original path (already renamed) — skipping"
            continue
        fi

        # Extract episode identifier: standard SxxExx or daily YYYY-MM-DD
        matchMode=""
        fileSeasonNum=""
        fileEpisodeNum=""
        fileAirDate=""
        epCode=""
        if [[ "${fileName}" =~ [Ss]([0-9]+)[Ee]([0-9]+) ]]; then
            matchMode="standard"
            rawSeason="${BASH_REMATCH[1]}"
            rawEpisode="${BASH_REMATCH[2]}"
            fileSeasonNum="$(( 10#${rawSeason} ))"
            fileEpisodeNum="$(( 10#${rawEpisode} ))"
            epCode="S${rawSeason}E${rawEpisode}"
            printOutput "4" "Extracted ${epCode} (Season ${fileSeasonNum}, Episode ${fileEpisodeNum})"
        elif [[ "${fileName}" =~ (^|[^0-9])([0-9]{4}-[0-9]{2}-[0-9]{2})([^0-9]|$) ]]; then
            matchMode="daily"
            fileAirDate="${BASH_REMATCH[2]}"
            epCode="${fileAirDate}"
            printOutput "4" "Extracted daily air date: ${fileAirDate}"
        else
            printOutput "2" "Unable to extract S#E# or YYYY-MM-DD from [${fileName}] — skipping"
            continue
        fi

        # Resolve series from root folder + top-level series folder
        relPath="${file#"${rootFolder}/"}"
        seriesFolder="${relPath%%/*}"
        seriesPath="${rootFolder}/${seriesFolder}"
        printOutput "5" "Series Path: ${seriesPath}"

        seriesMatchesJson="$(jq -M -c --arg path "${seriesPath}" '[.[] | select((.path | rtrimstr("/")) == $path)]' <<<"${allSeriesJson}")"
        matchCount="$(jq -M 'length' <<<"${seriesMatchesJson}")"
        if [[ "${matchCount}" -eq 0 ]]; then
            printOutput "1" "Unable to match series path [${seriesPath}] in Sonarr — skipping"
            continue
        elif [[ "${matchCount}" -gt 1 ]]; then
            printOutput "1" "Matched multiple series (${matchCount}) for path [${seriesPath}] — skipping"
            continue
        fi

        seriesId="$(jq -M -r '.[0].id' <<<"${seriesMatchesJson}")"
        seriesTitle="$(jq -M -r '.[0].title' <<<"${seriesMatchesJson}")"
        if ! [[ "${seriesId}" =~ ^[0-9]+$ ]]; then
            printOutput "1" "Invalid series ID [${seriesId}] for [${seriesPath}] — skipping"
            continue
        fi
        printOutput "4" "Found series: ${seriesTitle} [Series ID: ${seriesId}]"

        if isIgnored "${seriesId}" "${containerName}" "${ignoreSeries[@]}"; then
            printOutput "3" "Series ID [${seriesId}] set to be ignored in config — skipping"
            continue
        fi

        # Determine episode query endpoint & cache key
        if [[ "${matchMode}" == "standard" ]]; then
            epCacheKey="${seriesId}:${fileSeasonNum}"
            epEndpoint="${apiEpisode}?seriesId=${seriesId}&seasonNumber=${fileSeasonNum}"
        else
            epCacheKey="${seriesId}:all"
            epEndpoint="${apiEpisode}?seriesId=${seriesId}"
        fi

        if ! ensureEpisodesCached "${epCacheKey}" "${epEndpoint}"; then
            printOutput "1" "Failed to retrieve episodes for ${seriesTitle} (${epCode}) — skipping"
            continue
        fi

        if [[ "${matchMode}" == "standard" ]]; then
            epMatchesJson="$(jq -M -c --argjson ep "${fileEpisodeNum}" '[.[] | select(.episodeNumber == $ep)]' <<<"${episodesCache[${epCacheKey}]}")"
        else
            epMatchesJson="$(jq -M -c --arg date "${fileAirDate}" '[.[] | select(.airDate == $date and (.episodeFileId // 0) > 0)]' <<<"${episodesCache[${epCacheKey}]}")"
        fi

        uniqueFileCount="$(jq -M '[.[].episodeFileId // 0 | select(. > 0)] | unique | length' <<<"${epMatchesJson}")"
        if [[ "${uniqueFileCount}" -eq 0 ]]; then
            printOutput "1" "Unable to obtain valid episodeFileId for ${seriesTitle} [${epCode}] — skipping"
            continue
        elif [[ "${uniqueFileCount}" -gt 1 ]]; then
            printOutput "2" "Matched multiple distinct episode files (${uniqueFileCount}) for ${seriesTitle} [${epCode}] — skipping"
            continue
        fi

        epId="$(jq -M -r '.[0].episodeFileId // 0' <<<"${epMatchesJson}")"
        sonarrEpId="$(jq -M -r '.[0].id // 0' <<<"${epMatchesJson}")"
        if ! [[ "${epId}" =~ ^[0-9]+$ ]] || [[ "${epId}" -eq 0 ]] || ! [[ "${sonarrEpId}" =~ ^[0-9]+$ ]] || [[ "${sonarrEpId}" -eq 0 ]]; then
            printOutput "1" "Invalid episode metadata for ${seriesTitle} [${epCode}] (fileId=${epId:-empty}, epId=${sonarrEpId:-empty}) — skipping"
            continue
        fi
        printOutput "4" "Found episode ID: ${epId} (Sonarr episode record: ${sonarrEpId})"

        if isIgnored "${epId}" "${containerName}" "${ignoreEpisodes[@]}"; then
            printOutput "3" "Episode ID [${epId}] set to be ignored in config — skipping"
            continue
        fi

        # Refresh series metadata once per run
        if [[ -z "${refreshedSeries[${seriesId}]+x}" ]]; then
            printOutput "3" "Issuing refresh command for: ${seriesTitle}"
            refreshPayload="$(jq -n --argjson sid "${seriesId}" '{name: "RefreshSeries", seriesId: $sid}')"
            if sonarrRequest "POST" "${apiCommand}" "${refreshPayload}" && [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
                commandId="$(jq -M -r '.id // empty' <<<"${apiBody}")"
                refreshedSeries["${seriesId}"]=1
                waitForSonarrCommand "${commandId}"
                invalidateSeriesEpisodesCache "${seriesId}"
            else
                printOutput "1" "Failed to trigger RefreshSeries for ${seriesTitle} (HTTP ${apiHttpCode}) — skipping"
                continue
            fi
        else
            printOutput "4" "Series ID [${seriesId}] has already been refreshed this run"
        fi

        # Verify episode title in Sonarr is no longer TBA/TBD/placeholder before issuing rename
        printOutput "4" "Verifying episode title has updated from TBA/TBD in Sonarr"
        if ! ensureEpisodesCached "${epCacheKey}" "${epEndpoint}"; then
            printOutput "1" "Failed to re-fetch episode metadata for ${seriesTitle} [${epCode}] — skipping"
            continue
        fi
        currentEpTitle="$(jq -M -r --argjson eid "${sonarrEpId}" '[.[] | select(.id == $eid)][0].title // empty' <<<"${episodesCache[${epCacheKey}]}")"

        if [[ -z "${currentEpTitle}" || "${currentEpTitle,,}" == "tba" || "${currentEpTitle,,}" == "tbd" || "${currentEpTitle,,}" =~ ^episode[[:space:]]+[0-9]+$ ]]; then
            printOutput "3" "Metadata for ${seriesTitle} [${epCode}] is still [${currentEpTitle:-empty}] — skipping rename"
            continue
        fi

        # Issue rename command for the specific episode file
        printOutput "3" "Issuing rename command for: ${seriesTitle} [${epCode}] -> ${currentEpTitle}"
        renamePayload="$(jq -n --argjson sid "${seriesId}" --argjson fid "${epId}" '{name: "RenameFiles", seriesId: $sid, files: [$fid]}')"
        if sonarrRequest "POST" "${apiCommand}" "${renamePayload}" && [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
            commandId="$(jq -M -r '.id // empty' <<<"${apiBody}")"
            waitForSonarrCommand "${commandId}"
        else
            printOutput "1" "Failed to trigger RenameFiles for ${seriesTitle} [${epCode}] (HTTP ${apiHttpCode})"
            continue
        fi

        # Confirm the old TBA/TBD file path is gone
        if ! pathExists "${containerName}" "${file}"; then
            escapedSeries="$(htmlEscape "${seriesTitle}")"
            escapedTitle="$(htmlEscape "${currentEpTitle}")"
            msgPlainArr+=("[${containerName}] Renamed ${seriesTitle} - ${epCode} to: ${currentEpTitle}")
            msgHtmlArr+=("[${containerName}] Renamed ${escapedSeries} - ${epCode} to: <i>${escapedTitle}</i>")
            msgDiscordArr+=("[${containerName}] Renamed ${seriesTitle} - ${epCode} to: *${currentEpTitle}*")
            printOutput "3" "Renamed file ${seriesTitle} - ${epCode} to: ${currentEpTitle}"
        else
            printOutput "3" "File name unchanged after rename command for: ${seriesTitle} ${epCode}"
        fi
    done
done

# Send notifications only if at least one file was renamed
if [[ "${#msgPlainArr[@]}" -gt 0 ]]; then
    hostShort="$(hostname -s 2>/dev/null || cut -d. -f1 /etc/hostname)"

    if [[ -n "${telegramBotId}" && -n "${telegramChannelId[0]}" ]]; then
        printOutput "4" "Counted ${#msgHtmlArr[@]} Telegram notification line(s)"
        eventText="<b>Sonarr file rename for $(htmlEscape "${hostShort}")</b>${lineBreak}$(printf '%s\n' "${msgHtmlArr[@]}")"
        sendTelegramMessage "${eventText}"
    fi

    if [[ -n "${discordWebhook}" ]]; then
        printOutput "4" "Counted ${#msgDiscordArr[@]} Discord notification line(s)"
        eventText="**Sonarr file rename for ${hostShort}**${lineBreak}$(printf '%s\n' "${msgDiscordArr[@]}")"
        sendDiscordMessage "${eventText}"
    fi

    if [[ -n "${appriseUrl}" ]]; then
        printOutput "4" "Counted ${#msgPlainArr[@]} Apprise notification line(s)"
        sendAppriseMessage "Sonarr file rename for ${hostShort}" "$(printf '%s\n' "${msgPlainArr[@]}")"
    fi
fi

#############################
##       End of file       ##
#############################
cleanExit