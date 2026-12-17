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
# Searches your Plex Media Server for items titled "TBA" or "TBD" and attempts to refresh
# their metadata, notifying via Telegram, Discord, and/or Apprise when titles update.
# Supports Docker-based and direct-IP Plex instances as well as symlinked script/env pairs.

#############################
##        Changelog        ##
#############################
# 2026-12-17
# Added media library name to notification messages (resolved TODO)
# Standardized JSON handling on yq v4 (removed unlisted jq dependency) and updated depArr
# Fixed Discord webhook POST body, HTTP status checks, and empty-message guard
# Upgraded Telegram notifications to JSON payloads with proper multi-channel, thread, silent, and HTML-escaping support + optional Apprise
# Fixed single-library and multi-location Plex XML parsing, added GET / fallback for multi-server accounts
# Consolidated XML field extraction to one yq pass per item, deduplicated TBA/TBD matches, and handled non-episode items safely
# Fixed case-insensitive post-refresh check to reject empty, null, TBA/TBD, and "Episode N" placeholder titles
# Fixed unquoted hyphenated Docker network names and early exit on host networking in getContainerIp
# Switched X-Plex-Token to HTTP header with timeouts/HTTP status checks and added secret redaction
# Fixed outputVerbosity regex (0-5), plexScheme/plexPort validation, symlink-aware lockfile/.env handling, SIGTERM trap, and syntax-checked self-update
# 2025-01-06
# Added Discord support (See updated .env)
# Added a check to prevent false positive matches
# 2024-11-18
# Small verbiage update
# 2024-07-24
# Initial commit

#############################
##       Installation      ##
#############################
# 1. Download the script .bash file somewhere safe
# 2. Copy plex-update-tba.env.example to plex-update-tba.env in the same directory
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

depArr=("awk" "basename" "chmod" "cp" "curl" "date" "grep" "head" "md5sum" "mktemp" "printf" "realpath" "rm" "yq")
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
updateURL="https://raw.githubusercontent.com/goose-ws/bash-scripts/main/plex-update-tba.bash"
lineBreak=$'\n\n'

# Safe defaults prior to loading .env
outputVerbosity="1"
lockAcquired="0"
updateCheck="No"
refreshWaitSeconds="5"

#############################
##    Standard Functions   ##
#############################
printOutput () {
    local level="${1}"
    local msg="${2}"
    local logLevel

    if [[ -n "${plexToken}" ]]; then
        msg="${msg//${plexToken}/[REDACTED_PLEX_TOKEN]}"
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

    tmpFile="$(mktemp)" || badExit "4" "Unable to create temporary file for update"

    if ! curl -fsSL --connect-timeout 10 --max-time 30 "${updateURL}" -o "${tmpFile}"; then
        rm -f "${tmpFile}"
        badExit "4" "Unable to download update from ${updateURL}"
    fi

    if ! [[ -s "${tmpFile}" ]] || ! head -n 1 "${tmpFile}" | grep -q "^#!.*bash"; then
        rm -f "${tmpFile}"
        badExit "4" "Downloaded file does not appear to be a valid bash script"
    fi

    if ! bash -n "${tmpFile}" > /dev/null 2>&1; then
        rm -f "${tmpFile}"
        badExit "4" "Downloaded update failed bash syntax check"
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
        badExit "3" "Update downloaded, but unable to replace or chmod +x ${realPath}"
    fi
}

#############################
##     Unique Functions    ##
#############################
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
        badExit "1" "Unknown container daemon or invalid IPv4: ${spec}"
    fi

    if ! command -v docker > /dev/null 2>&1; then
        badExit "1" "Docker CLI not found in PATH"
    fi
    if ! docker version > /dev/null 2>&1; then
        badExit "1" "Do not appear to have permission to access the Docker socket"
    fi

    local cName="${spec#docker:}"
    local inspectJson
    inspectJson="$(docker inspect "${cName}" 2>&1)" || badExit "2" "Failed to inspect Docker container '${cName}': ${inspectJson}"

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
            parentJson="$(docker inspect "${parentTarget}" 2>&1)" || badExit "2" "Failed to inspect parent container '${parentTarget}'"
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
        badExit "2" "Unable to determine valid IPv4 address for: ${spec}"
    fi

    printOutput "4" "Container IP address: ${resolvedIp}"
}

plexRequest () {
    # Usage: plexRequest <METHOD> <ENDPOINT_PATH>
    # Sets globals: apiBody, apiHttpCode
    local method="${1}"
    local endpoint="${2}"
    local url="${plexAdd}${endpoint}"
    local rawResponse curlExitCode

    printOutput "5" "Plex API ${method} ${url}"
    rawResponse="$(curl -skL --connect-timeout 10 --max-time 30 \
        -X "${method}" \
        -H "X-Plex-Token: ${plexToken}" \
        -w $'\n%{http_code}' \
        "${url}" 2>&1)"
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

isIgnored () {
    local targetId="${1}"
    shift
    local ignoreId
    for ignoreId in "$@"; do
        [[ -n "${ignoreId}" && "${targetId}" == "${ignoreId}" ]] && return 0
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
    badExit "5" "Error: \"${envFile}\" does not appear to exist"
fi

# Strip accidental CR/LF from tokens read from files
plexToken="${plexToken//$'\r'/}"
plexToken="${plexToken//$'\n'/}"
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
if ! [[ "${refreshWaitSeconds}" =~ ^[0-9]+$ ]]; then
    printOutput "2" "Invalid refreshWaitSeconds [${refreshWaitSeconds}], defaulting to 5"
    refreshWaitSeconds="5"
fi

if [[ -z "${plexIp}" ]]; then
    printOutput "1" "Please define a container name (docker:<name>) or IPv4 address for plexIp"
    varFail="1"
fi
if ! [[ "${plexScheme,,}" =~ ^https?$ ]]; then
    printOutput "1" "Invalid plexScheme: ${plexScheme:-<empty>} (expected: http or https)"
    varFail="1"
else
    plexScheme="${plexScheme,,}"
fi
if ! [[ "${plexPort}" =~ ^[0-9]{1,5}$ ]] || (( 10#${plexPort} < 1 || 10#${plexPort} > 65535 )); then
    printOutput "1" "Invalid plexPort: ${plexPort:-<empty>} (expected: 1-65535)"
    varFail="1"
fi
if [[ -z "${plexToken}" ]]; then
    printOutput "1" "Please define your Plex access token (plexToken)"
    varFail="1"
fi

if [[ "${varFail}" -eq 1 ]]; then
    badExit "6" "Configuration validation failed in ${envFile}; see errors above"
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
getContainerIp "${plexIp}"
plexAdd="${plexScheme}://${resolvedIp}:${plexPort}"

# Validate Plex server connectivity and retrieve identity
if ! plexRequest "GET" "/servers"; then
    badExit "7" "Unable to initiate connection to Plex Media Server at ${plexAdd}"
elif [[ "${apiHttpCode}" == "401" ]]; then
    badExit "7" "Plex API returned HTTP 401 (Unauthorized) — check plexToken"
elif ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
    badExit "7" "Plex API (/servers) returned HTTP ${apiHttpCode}"
fi

serverVersion=""
serverMachineId=""
serverName=""

numServers="$(yq -p xml '.MediaContainer."+@size" // "0"' <<<"${apiBody}" 2>/dev/null)"
if [[ "${numServers}" =~ ^[0-9]+$ && "${numServers}" -eq 1 ]]; then
    serverVersion="$(yq -p xml '.MediaContainer.Server."+@version" // ""' <<<"${apiBody}")"
    serverMachineId="$(yq -p xml '.MediaContainer.Server."+@machineIdentifier" // ""' <<<"${apiBody}")"
    serverName="$(yq -p xml '.MediaContainer.Server."+@name" // ""' <<<"${apiBody}")"
elif [[ "${numServers}" =~ ^[0-9]+$ && "${numServers}" -gt 1 ]]; then
    serverVersion="$(HOST_IP="${resolvedIp}" yq -p xml '(.MediaContainer.Server // [] | ([] + .) | .[] | select(."+@host" == strenv(HOST_IP)) | ."+@version") // ""' <<<"${apiBody}")"
    serverMachineId="$(HOST_IP="${resolvedIp}" yq -p xml '(.MediaContainer.Server // [] | ([] + .) | .[] | select(."+@host" == strenv(HOST_IP)) | ."+@machineIdentifier") // ""' <<<"${apiBody}")"
    serverName="$(HOST_IP="${resolvedIp}" yq -p xml '(.MediaContainer.Server // [] | ([] + .) | .[] | select(."+@host" == strenv(HOST_IP)) | ."+@name") // ""' <<<"${apiBody}")"
fi

# Fallback to GET / identity endpoint if /servers did not match (e.g., Docker bridge IP vs advertised LAN IP)
if [[ -z "${serverName}" || -z "${serverVersion}" || -z "${serverMachineId}" ]]; then
    if plexRequest "GET" "/" && [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
        serverName="$(yq -p xml '.MediaContainer."+@friendlyName" // ""' <<<"${apiBody}")"
        serverVersion="$(yq -p xml '.MediaContainer."+@version" // ""' <<<"${apiBody}")"
        serverMachineId="$(yq -p xml '.MediaContainer."+@machineIdentifier" // ""' <<<"${apiBody}")"
    fi
fi

if [[ -z "${serverName}" || -z "${serverVersion}" || -z "${serverMachineId}" ]]; then
    badExit "9" "Unable to validate Plex Media Server identity at ${plexAdd}"
fi

# Retrieve libraries and cache ID -> Name mapping for notifications
if ! plexRequest "GET" "/library/sections/" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
    badExit "10" "Unable to retrieve libraries from Plex Media Server (HTTP ${apiHttpCode})"
fi

declare -A libraryNames=()
while IFS= read -r rawLine; do
    [[ -z "${rawLine}" ]] && continue
    rawLine="${rawLine//\\u001f/$'\x1f'}"
    IFS=$'\x1f' read -r libId libName libPaths <<<"${rawLine}"
    [[ -z "${libId}" ]] && continue
    libraryNames["${libId}"]="${libName:-Library ${libId}}"
    printOutput "4" "Found library [${libraryNames[${libId}]}] at path [${libPaths}] with ID [${libId}]"
done < <(yq -p xml '(.MediaContainer.Directory // [] | ([] + .) | .[] | ((."+@key" // "") + "\u001f" + (."+@title" // "") + "\u001f" + ((.Location // [] | ([] + .) | map(."+@path" // "") | join(", ")) // "")))' <<<"${apiBody}")

if [[ "${#libraryNames[@]}" -eq 0 ]]; then
    badExit "11" "No libraries detected in Plex Media Server"
fi

printOutput "3" "Validated Plex Media Server: ${serverName} [Version: ${serverVersion}] [Machine ID: ${serverMachineId}]"

searchPatterns=("TBA" "TBD")
declare -a plexArr=()
declare -A seenKeys=()
declare -A titleArr=()
declare -A itemLibraryArr=()

for pattern in "${searchPatterns[@]}"; do
    printOutput "3" "Checking for matching ${pattern} items in Plex"
    if ! plexRequest "GET" "/search?query=${pattern}" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
        printOutput "1" "Unable to perform search for pattern [${pattern}] (HTTP ${apiHttpCode})"
        continue
    fi

    while IFS= read -r rawLine; do
        [[ -z "${rawLine}" ]] && continue
        rawLine="${rawLine//\\u001f/$'\x1f'}"
        IFS=$'\x1f' read -r ratingKey itemTitle itemType itemLibraryId itemSeriesId itemSeasonId itemSeriesTitle itemSeasonIndex itemEpisodeIndex itemYear <<<"${rawLine}"
        [[ -z "${ratingKey}" ]] && continue

        # Require exact title match to avoid substring false positives
        if [[ "${itemTitle^^}" != "${pattern^^}" ]]; then
            printOutput "4" "Item title [${itemTitle}] does not match pattern [${pattern}] — skipping"
            continue
        fi

        # Deduplicate across TBA/TBD searches
        if [[ -n "${seenKeys[${ratingKey}]+x}" ]]; then
            continue
        fi
        seenKeys["${ratingKey}"]=1

        libName="${libraryNames[${itemLibraryId}]:-Library ${itemLibraryId}}"

        if [[ "${itemType}" == "episode" ]]; then
            if [[ "${itemSeasonIndex}" =~ ^[0-9]+$ && "${itemEpisodeIndex}" =~ ^[0-9]+$ ]]; then
                printf -v prettyTitle '%s - S%02dE%02d' "${itemSeriesTitle}" "$((10#${itemSeasonIndex}))" "$((10#${itemEpisodeIndex}))"
            else
                prettyTitle="${itemSeriesTitle} - S${itemSeasonIndex:-?}E${itemEpisodeIndex:-?}"
            fi
        else
            prettyTitle="${itemTitle}${itemYear:+ (${itemYear})}"
        fi

        printOutput "3" "Found ${pattern} item in [${libName}]: ${prettyTitle}"
        printOutput "4" "Library ID [${itemLibraryId}] | Series [${itemSeriesId:-n/a}] | Season [${itemSeasonId:-n/a}] | Rating Key [${ratingKey}]"

        if isIgnored "${itemLibraryId}" "${ignoreLibraries[@]}"; then
            printOutput "3" "Matched ignored library ID [${itemLibraryId}] — skipping"
            continue
        fi
        if [[ -n "${itemSeriesId}" ]] && isIgnored "${itemSeriesId}" "${ignoreSeries[@]}"; then
            printOutput "3" "Matched ignored series ID [${itemSeriesId}] — skipping"
            continue
        fi
        if [[ -n "${itemSeasonId}" ]] && isIgnored "${itemSeasonId}" "${ignoreSeasons[@]}"; then
            printOutput "3" "Matched ignored season ID [${itemSeasonId}] — skipping"
            continue
        fi
        if isIgnored "${ratingKey}" "${ignoreEpisodes[@]}"; then
            printOutput "3" "Matched ignored item rating key [${ratingKey}] — skipping"
            continue
        fi

        plexArr+=("${ratingKey}")
        titleArr["${ratingKey}"]="${prettyTitle}"
        itemLibraryArr["${ratingKey}"]="${libName}"
        printOutput "4" "Added item to metadata refresh queue"
    done < <(yq -p xml '(.MediaContainer.Video // [] | ([] + .) | .[] | ((."+@ratingKey" // "") + "\u001f" + (."+@title" // "") + "\u001f" + (."+@type" // "") + "\u001f" + (."+@librarySectionID" // "") + "\u001f" + (."+@grandparentRatingKey" // "") + "\u001f" + (."+@parentRatingKey" // "") + "\u001f" + (."+@grandparentTitle" // "") + "\u001f" + (."+@parentIndex" // "") + "\u001f" + (."+@index" // "") + "\u001f" + (."+@year" // "")))' <<<"${apiBody}")
done

declare -a msgPlainArr=()
declare -a msgHtmlArr=()
declare -a msgDiscordArr=()

if [[ "${#plexArr[@]}" -gt 0 ]]; then
    printOutput "3" "Detected ${#plexArr[@]} item(s) in Plex under a \"TBA/TBD\" title"
    for ratingKey in "${plexArr[@]}"; do
        libName="${itemLibraryArr[${ratingKey}]}"
        prettyTitle="${titleArr[${ratingKey}]}"
        printOutput "3" "Processing: [${libName}] ${prettyTitle}"

        if ! plexRequest "PUT" "/library/metadata/${ratingKey}/refresh" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
            printOutput "1" "Unable to issue refresh for rating key [${ratingKey}] (HTTP ${apiHttpCode})"
            continue
        fi

        # Plex has no command-status endpoint like Sonarr, so wait briefly before re-checking
        sleep "${refreshWaitSeconds}"

        if ! plexRequest "GET" "/library/metadata/${ratingKey}" || ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
            printOutput "1" "Unable to retrieve refreshed metadata for rating key [${ratingKey}] (HTTP ${apiHttpCode})"
            continue
        fi

        newTitle="$(yq -p xml '.MediaContainer.Video."+@title" // ""' <<<"${apiBody}")"
        if [[ -z "${newTitle}" || "${newTitle}" == "null" || "${newTitle^^}" =~ ^TB[AD]$ || "${newTitle,,}" =~ ^episode[[:space:]]+[0-9]+$ ]]; then
            printOutput "4" "No updated title available yet for [${libName}] ${prettyTitle} (got: ${newTitle:-empty})"
            continue
        fi

        escapedLib="$(htmlEscape "${libName}")"
        escapedPretty="$(htmlEscape "${prettyTitle}")"
        escapedNew="$(htmlEscape "${newTitle}")"
        msgPlainArr+=("[${libName}] Renamed ${prettyTitle} to: ${newTitle}")
        msgHtmlArr+=("[${escapedLib}] Renamed ${escapedPretty} to: <i>${escapedNew}</i>")
        msgDiscordArr+=("[${libName}] Renamed ${prettyTitle} to: *${newTitle}*")
        printOutput "3" "Renamed media item [${libName}] ${prettyTitle} to: ${newTitle}"
    done
else
    printOutput "4" "No items in queue to process"
fi

# Send notifications only if at least one item's title updated
if [[ "${#msgPlainArr[@]}" -gt 0 ]]; then
    if [[ -n "${telegramBotId}" && -n "${telegramChannelId[0]}" ]]; then
        printOutput "4" "Counted ${#msgHtmlArr[@]} Telegram notification line(s)"
        eventText="<b>Plex metadata update for $(htmlEscape "${serverName}")</b>${lineBreak}$(printf '%s\n' "${msgHtmlArr[@]}")"
        sendTelegramMessage "${eventText}"
    fi

    if [[ -n "${discordWebhook}" ]]; then
        printOutput "4" "Counted ${#msgDiscordArr[@]} Discord notification line(s)"
        eventText="**Plex metadata update for ${serverName}**${lineBreak}$(printf '%s\n' "${msgDiscordArr[@]}")"
        sendDiscordMessage "${eventText}"
    fi

    if [[ -n "${appriseUrl}" ]]; then
        printOutput "4" "Counted ${#msgPlainArr[@]} Apprise notification line(s)"
        sendAppriseMessage "Plex metadata update for ${serverName}" "$(printf '%s\n' "${msgPlainArr[@]}")"
    fi
fi

#############################
##       End of file       ##
#############################
cleanExit
