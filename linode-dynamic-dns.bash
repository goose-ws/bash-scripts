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
# This script updates DNS records (A and AAAA) via Linode's DNS Manager API v4.
# Primary use case is keeping dynamic DNS records current, including dynamic creation
# of missing records and optional cleanup of stale records when an address family is absent.

#############################
##        Changelog        ##
#############################
# 2026-12-17
# Fixed Telegram literal newline escaping, HTML escaping, and mapped &silent=true to disable_notification
# Fixed dead Linode API error/token validation and added automatic API pagination
# Fixed parent domain matching (anchored longest-suffix + apex domain support)
# Replaced string-interpolated POST/PUT JSON payloads with jq -n and unified A/AAAA sync logic
# Replaced .env host lookup with hostname regex so new records can be created dynamically
# Improved stale-record detection to require confirmed lack of route + healthy peer family
# Added printOutput levels 4-5, secret redaction, curl timeouts, and HTTP status checks on Apprise
# Hardened lockfile ownership, SIGTERM trap, and safe mktemp + syntax-checked self-update
# 2026-02-28
# Added Apprise notification support
# Added regex validation for IP address fetching
# Added dynamic record creation and stale record deletion
# Made IP lookup URL configurable
# 2026-02-23
# Fixed IPv6 support

#############################
##       Installation      ##
#############################
# 1. Download the script .bash file somewhere safe
# 2. Copy linode-dynamic-dns.env.example to linode-dynamic-dns.env in the same directory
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

depArr=("awk" "basename" "chmod" "cp" "curl" "date" "grep" "head" "jq" "md5sum" "mktemp" "ping" "printf" "realpath" "rm")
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
updateURL="https://raw.githubusercontent.com/goose-ws/bash-scripts/main/linode-dynamic-dns.bash"
lineBreak=$'\n\n'

# Safe defaults prior to loading .env
outputVerbosity="1"
lockAcquired="0"
updateCheck="No"
defaultTtl="300"
ipCheckUrl="https://icanhazip.com"

#############################
##    Standard Functions   ##
#############################
printOutput () {
    local level="${1}"
    local msg="${2}"
    local logLevel

    # Redact sensitive tokens if present in log output
    if [[ -n "${apiKey}" ]]; then
        msg="${msg//${apiKey}/[REDACTED_API_KEY]}"
    fi
    if [[ -n "${telegramBotId}" ]]; then
        msg="${msg//${telegramBotId}/[REDACTED_BOT_TOKEN]}"
    fi

    case "${level}" in
        0) logLevel="[reqrd]";; # Required
        1) logLevel="[error]";; # Errors
        2) logLevel="[info] ";; # Informational
        3) logLevel="[verb] ";; # Verbose
        4) logLevel="[debug]";; # Debug
        5) logLevel="[trace]";; # Trace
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

isValidIPv6 () {
    local ip="${1}"
    # Basic structural check: hex digits and colons only, at least two colons, at most one '::'
    if ! [[ "${ip}" =~ ^[0-9a-fA-F:]+$ ]] || [[ "${ip}" != *:*:* ]]; then
        return 1
    fi
    # Reject triple colons or multiple '::' compressions
    if [[ "${ip}" == *:::* ]]; then
        return 1
    fi
    local stripped="${ip#*::}"
    if [[ "${stripped}" != "${ip}" && "${stripped}" == *::* ]]; then
        return 1
    fi
    return 0
}

sendTelegramMessage () {
    # $1 = HTML text to send
    # $2 = Optional override channel (e.g., error channel)
    # Channel entries in telegramChannelId[] support optional query-string style modifiers:
    #   "-1001234567890&message_thread_id=42"
    #   "-1001234567890&silent=true"   (mapped to disable_notification=true)
    #   "-1001234567890&message_thread_id=42&silent=true"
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

    printOutput "2" "Telegram bot API key authenticated: $(jq -M -r '.result.username // "unknown"' <<<"${telegramOutput}" 2>/dev/null)"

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
                # Map friendly 'silent' modifier to Telegram Bot API's 'disable_notification'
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

        printOutput "2" "Telegram channel authenticated: $(jq -M -r '.result.title // .result.username // .result.id' <<<"${telegramOutput}" 2>/dev/null)"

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
            printOutput "2" "Telegram message sent successfully"
        fi
    done
}

sendAppriseMessage () {
    local bodyText="${1}"
    if [[ -z "${appriseUrl}" ]]; then
        return 0
    fi

    local payload response httpCode body curlExitCode
    payload="$(jq -n --arg body "${bodyText}" --arg title "Dynamic DNS Update" '{title: $title, body: $body}')"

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
        printOutput "2" "Apprise message sent successfully (HTTP ${httpCode})"
    else
        printOutput "1" "Apprise returned HTTP ${httpCode}: ${body}"
        return 1
    fi
}

linodeRequest () {
    # Usage: linodeRequest <METHOD> <URL> [JSON_BODY]
    # Sets global: apiBody, apiHttpCode
    local method="${1}"
    local url="${2}"
    local body="${3}"
    local rawResponse curlExitCode

    if [[ -n "${body}" ]]; then
        rawResponse="$(curl -skL --connect-timeout 10 --max-time 30 \
            -X "${method}" \
            -H "Authorization: Bearer ${apiKey}" \
            -H "Content-Type: application/json" \
            -d "${body}" \
            -w $'\n%{http_code}' \
            "${url}" 2>&1)"
    else
        rawResponse="$(curl -skL --connect-timeout 10 --max-time 30 \
            -X "${method}" \
            -H "Authorization: Bearer ${apiKey}" \
            -w $'\n%{http_code}' \
            "${url}" 2>&1)"
    fi
    curlExitCode="${?}"

    if [[ "${curlExitCode}" -ne 0 ]]; then
        printOutput "1" "Curl (${method} ${url}) returned exit code ${curlExitCode}: ${rawResponse}"
        apiBody="${rawResponse}"
        apiHttpCode="000"
        return 1
    fi

    apiHttpCode="${rawResponse##*$'\n'}"
    apiBody="${rawResponse%$'\n'*}"
    return 0
}

linodeGetAllPages () {
    # Fetches all pages from a paginated Linode v4 collection endpoint.
    # Outputs a combined JSON array of .data items to stdout.
    local baseUrl="${1}"
    local sep="?"
    [[ "${baseUrl}" == *\?* ]] && sep="&"

    local page=1
    local totalPages=1
    local combined="[]"

    while [[ "${page}" -le "${totalPages}" ]]; do
        if ! linodeRequest "GET" "${baseUrl}${sep}page=${page}&page_size=500"; then
            return 1
        fi
        if ! jq -e . > /dev/null 2>&1 <<<"${apiBody}"; then
            printOutput "1" "Linode API returned non-JSON response (HTTP ${apiHttpCode})"
            return 1
        fi
        if [[ "${apiHttpCode}" == "401" ]] || [[ "$(jq -r '.errors[0].reason // empty' <<<"${apiBody}")" == "Invalid Token" ]]; then
            badExit "8" "Access denied using Linode API key (Invalid Token)"
        fi
        if ! [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
            local errReason
            errReason="$(jq -r '.errors[0].reason // "Unknown API error"' <<<"${apiBody}")"
            printOutput "1" "Linode API error (HTTP ${apiHttpCode}): ${errReason}"
            return 1
        fi

        totalPages="$(jq -r '.pages // 1' <<<"${apiBody}")"
        combined="$(jq -s '.[0] + (.[1].data // [])' <(printf '%s' "${combined}") <(printf '%s' "${apiBody}"))"
        page=$((page + 1))
    done

    printf '%s\n' "${combined}"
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
hasDefaultRoute () {
    # $1 = "4" or "6"
    if ! command -v ip > /dev/null 2>&1; then
        return 0 # Cannot verify absence of route; err on the side of caution
    fi
    [[ -n "$(ip -"${1}" route show default 2>/dev/null)" ]]
}

syncRecord () {
    local domainId="${1}"
    local domainName="${2}"
    local searchName="${3}"
    local fqdn="${4}"
    local recType="${5}"      # "A" or "AAAA"
    local ipStatus="${6}"     # "valid", "missing", or "skip"
    local localAddr="${7}"
    local recordsJson="${8}"

    local -a recIds=()
    readarray -t recIds < <(jq -M -r --arg name "${searchName}" --arg type "${recType}" \
        '.[] | select(.name == $name and .type == $type) | .id' <<<"${recordsJson}")

    printOutput "4" "Found [${#recIds[@]}] ${recType} record(s) for ${fqdn} [${recIds[*]}]"

    if [[ "${#recIds[@]}" -gt 1 ]]; then
        printOutput "1" "Found multiple ${recType} records for ${fqdn} (${#recIds[@]} matches, IDs: ${recIds[*]}) — skipping"
        return 1
    fi

    if [[ "${ipStatus}" == "skip" ]]; then
        printOutput "2" "Skipping ${recType} processing for ${fqdn} due to IP lookup failure"
        return 0
    fi

    local payload existingTarget existingName existingTtl recId

    # Case 1: Valid local IP, no existing DNS record -> Create
    if [[ "${ipStatus}" == "valid" && "${#recIds[@]}" -eq 0 ]]; then
        printOutput "2" "No ${recType} record found for ${fqdn}. Creating record targeting ${localAddr}"
        payload="$(jq -n \
            --arg type "${recType}" \
            --arg name "${searchName}" \
            --arg target "${localAddr}" \
            --argjson ttl "${defaultTtl}" \
            '{type: $type, name: $name, target: $target, ttl_sec: $ttl}')"

        if linodeRequest "POST" "https://api.linode.com/v4/domains/${domainId}/records" "${payload}" \
            && [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]] \
            && jq -e '.id' > /dev/null 2>&1 <<<"${apiBody}"; then
            printOutput "2" "Created ${recType} record for ${fqdn} -> ${localAddr}"
            msgArr+=("${recType} record for ${fqdn} created -> ${localAddr}")
            htmlArr+=("${recType} record for <code>${fqdn}</code> created"$'\n'"New record: <code>${localAddr}</code>")
        else
            printOutput "1" "Failed to create ${recType} record for ${fqdn} (HTTP ${apiHttpCode}): ${apiBody}"
            msgArr+=("${recType} record for ${fqdn} failed to create")
            htmlArr+=("${recType} record for <code>${fqdn}</code> <b>failed to create</b>")
        fi
        return 0
    fi

    # Case 2: Confirmed missing address family, existing DNS record -> Delete stale record
    if [[ "${ipStatus}" == "missing" && "${#recIds[@]}" -eq 1 ]]; then
        recId="${recIds[0]}"
        existingTarget="$(jq -M -r --argjson id "${recId}" '.[] | select(.id == $id) | .target' <<<"${recordsJson}")"
        printOutput "2" "No local ${recType} address available for ${fqdn}; deleting stale record (was ${existingTarget})"

        if linodeRequest "DELETE" "https://api.linode.com/v4/domains/${domainId}/records/${recId}" \
            && [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]]; then
            printOutput "2" "Deleted stale ${recType} record for ${fqdn} (was ${existingTarget})"
            msgArr+=("Stale ${recType} record for ${fqdn} deleted (was ${existingTarget})")
            htmlArr+=("Stale ${recType} record for <code>${fqdn}</code> deleted"$'\n'"Old record: <code>${existingTarget}</code>")
        else
            printOutput "1" "Failed to delete stale ${recType} record for ${fqdn} (HTTP ${apiHttpCode}): ${apiBody}"
            msgArr+=("Stale ${recType} record for ${fqdn} failed to delete")
            htmlArr+=("Stale ${recType} record for <code>${fqdn}</code> <b>failed to delete</b>")
        fi
        return 0
    fi

    # Case 3: Valid local IP and existing DNS record -> Compare & Update if changed
    if [[ "${ipStatus}" == "valid" && "${#recIds[@]}" -eq 1 ]]; then
        recId="${recIds[0]}"
        existingTarget="$(jq -M -r --argjson id "${recId}" '.[] | select(.id == $id) | .target' <<<"${recordsJson}")"
        printOutput "2" "Existing ${recType} target for ${fqdn}: ${existingTarget}"
        printOutput "3" "Record ID: ${recId}"

        if [[ "${existingTarget,,}" == "${localAddr,,}" ]]; then
            printOutput "2" "Assigned ${recType} address matches DNS record, skipping update"
            return 0
        fi

        printOutput "2" "Assigned ${recType} address differs from DNS record, issuing update"
        existingName="$(jq -M -r --argjson id "${recId}" '.[] | select(.id == $id) | .name' <<<"${recordsJson}")"
        existingTtl="$(jq -M -r --argjson id "${recId}" '.[] | select(.id == $id) | .ttl_sec' <<<"${recordsJson}")"

        payload="$(jq -n \
            --arg name "${existingName}" \
            --arg target "${localAddr}" \
            --argjson ttl "${existingTtl}" \
            '{name: $name, target: $target, ttl_sec: $ttl}')"

        if linodeRequest "PUT" "https://api.linode.com/v4/domains/${domainId}/records/${recId}" "${payload}" \
            && [[ "${apiHttpCode}" =~ ^2[0-9][0-9]$ ]] \
            && [[ "$(jq -M -r '.target // empty' <<<"${apiBody}" 2>/dev/null | tr '[:upper:]' '[:lower:]')" == "${localAddr,,}" ]]; then
            printOutput "2" "${recType} record for ${fqdn} updated: ${existingTarget} -> ${localAddr}"
            msgArr+=("${recType} record for ${fqdn} updated: ${existingTarget} -> ${localAddr}")
            htmlArr+=("${recType} record for <code>${fqdn}</code> updated"$'\n'"Old record: <code>${existingTarget}</code>"$'\n'"New record: <code>${localAddr}</code>")
        else
            printOutput "1" "${recType} record for ${fqdn} failed to update (HTTP ${apiHttpCode}): ${apiBody}"
            msgArr+=("${recType} record for ${fqdn} failed to update")
            htmlArr+=("${recType} record for <code>${fqdn}</code> <b>failed to update</b>")
        fi
        return 0
    fi

    printOutput "2" "Skipping ${recType} for ${fqdn} (no local address and no existing record)"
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
apiKey="${apiKey//$'\r'/}"
telegramBotId="${telegramBotId//$'\r'/}"
telegramBotId="${telegramBotId//$'\n'/}"

varFail="0"
if ! [[ "${updateCheck,,}" =~ ^(yes|no|true|false)$ ]]; then
    echo "Option to check for updates not valid. Assuming No."
    updateCheck="No"
fi
if ! [[ "${outputVerbosity}" =~ ^[0-5]$ ]]; then
    echo "Invalid output verbosity defined. Assuming level 1 (Errors only)"
    outputVerbosity="1"
fi
if [[ -z "${ipCheckUrl}" ]]; then
    ipCheckUrl="https://icanhazip.com"
elif ! [[ "${ipCheckUrl}" =~ ^https?:// ]]; then
    printOutput "1" "Invalid ipCheckUrl: ${ipCheckUrl} (must start with http:// or https://)"
    varFail="1"
fi
if ! [[ "${defaultTtl}" =~ ^[0-9]+$ ]]; then
    printOutput "2" "Invalid defaultTtl [${defaultTtl}], defaulting to 300"
    defaultTtl="300"
fi
if [[ -z "${apiKey}" ]] || ! [[ "${apiKey}" =~ ^[[:alnum:]_-]+$ ]]; then
    printOutput "1" "API key appears to be missing or invalid"
    varFail="1"
fi
if [[ "${#recordNames[@]}" -eq 0 ]]; then
    printOutput "1" "No DNS records are configured in recordNames"
    varFail="1"
else
    for rec in "${recordNames[@]}"; do
        recClean="${rec%.}"
        if ! [[ "${recClean}" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; then
            printOutput "1" "Invalid DNS record name: ${rec}"
            varFail="1"
        fi
    done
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
                sendTelegramMessage "An updated version of <code>${0##*/}</code> is available" "${telegramErrorChannel}"
            fi
        else
            printOutput "3" "No new updates available"
        fi
    else
        printOutput "3" "Unable to check remote version"
    fi
fi

#############################
##         Payload         ##
#############################
printOutput "2" "Verifying internet connectivity"
if ! ping -w 5 -c 1 "api.linode.com" > /dev/null 2>&1 \
    && ! curl -sI --connect-timeout 5 --max-time 10 "https://api.linode.com/v4/" > /dev/null 2>&1; then
    badExit "6" "Internet appears to be offline"
else
    printOutput "3" "Internet connectivity verified"
fi

# Detect external IPv4 address
v4addr=""
v4status="skip"
rawV4="$(curl -m 15 -fsSL4 "${ipCheckUrl}" 2>&1)"
curlV4Exit="${?}"
rawV4="${rawV4//$'\r'/}"
rawV4="${rawV4//$'\n'/}"
if [[ "${curlV4Exit}" -eq 0 && -n "${rawV4}" ]]; then
    if isValidIPv4 "${rawV4}"; then
        v4addr="${rawV4}"
        v4status="valid"
        printOutput "3" "Detected assigned IPv4 address: ${v4addr}"
    else
        printOutput "1" "Retrieved IPv4 address is invalid: ${rawV4}"
    fi
else
    printOutput "3" "IPv4 lookup unsuccessful (curl exit ${curlV4Exit})"
fi

# Detect external IPv6 address
v6addr=""
v6status="skip"
rawV6="$(curl -m 15 -fsSL6 "${ipCheckUrl}" 2>&1)"
curlV6Exit="${?}"
rawV6="${rawV6//$'\r'/}"
rawV6="${rawV6//$'\n'/}"
if [[ "${curlV6Exit}" -eq 0 && -n "${rawV6}" ]]; then
    if isValidIPv6 "${rawV6}"; then
        v6addr="${rawV6}"
        v6status="valid"
        printOutput "3" "Detected assigned IPv6 address: ${v6addr}"
    else
        printOutput "1" "Retrieved IPv6 address is invalid: ${rawV6}"
    fi
else
    printOutput "3" "IPv6 lookup unsuccessful (curl exit ${curlV6Exit})"
fi

if [[ "${v4status}" != "valid" && "${v6status}" != "valid" ]]; then
    badExit "7" "Unable to determine local IPv4 or IPv6 address (is ${ipCheckUrl} down?)"
fi

# Only mark an address family as genuinely 'missing' (eligible for stale record deletion)
# when the other family succeeded AND this host has no default route for the missing family.
if [[ "${v4status}" == "skip" && "${v6status}" == "valid" ]] && ! hasDefaultRoute "4"; then
    v4status="missing"
    printOutput "3" "Confirmed no default IPv4 route; stale A records will be removed"
fi
if [[ "${v6status}" == "skip" && "${v4status}" == "valid" ]] && ! hasDefaultRoute "6"; then
    v6status="missing"
    printOutput "3" "Confirmed no default IPv6 route; stale AAAA records will be removed"
fi

# Retrieve all domains in Linode DNS Manager
domainsJson="$(linodeGetAllPages "https://api.linode.com/v4/domains")" || badExit "9" "Failed to retrieve domains from Linode API"
domainCount="$(jq 'length' <<<"${domainsJson}")"
if [[ "${domainCount}" -eq 0 ]]; then
    badExit "10" "No domains found in Linode DNS Manager"
fi

declare -A domains=()
while IFS=$'\t' read -r domId domName; do
    [[ -n "${domId}" ]] && domains["${domId}"]="${domName}"
done < <(jq -M -r '.[] | "\(.id)\t\(.domain)"' <<<"${domainsJson}")

# Cache fetched record sets per domain ID so multiple records in the same zone only query once
declare -A recordsCache=()
declare -a msgArr=()
declare -a htmlArr=()

for rawRec in "${recordNames[@]}"; do
    fqdn="${rawRec%.}"
    fqdnLower="${fqdn,,}"
    printOutput "2" "Processing: ${fqdn}"

    # Find the most specific (longest) matching parent zone
    matchedDomId=""
    matchedDomName=""
    for domId in "${!domains[@]}"; do
        domLower="${domains[${domId}],,}"
        if [[ "${fqdnLower}" == "${domLower}" || "${fqdnLower}" == *".${domLower}" ]]; then
            if [[ "${#domLower}" -gt "${#matchedDomName}" ]]; then
                matchedDomId="${domId}"
                matchedDomName="${domLower}"
            fi
        fi
    done

    if [[ -z "${matchedDomId}" ]]; then
        printOutput "1" "No matching parent domain found in Linode for ${fqdn} — skipping"
        continue
    fi

    printOutput "2" "Matched ${fqdn} to parent domain ${domains[${matchedDomId}]}"
    printOutput "3" "Domain ID: ${matchedDomId}"

    if [[ -z "${recordsCache[${matchedDomId}]+x}" ]]; then
        recordsCache["${matchedDomId}"]="$(linodeGetAllPages "https://api.linode.com/v4/domains/${matchedDomId}/records")" \
            || { printOutput "1" "Failed to fetch records for ${domains[${matchedDomId}]} — skipping"; continue; }
    fi

    if [[ "${fqdnLower}" == "${matchedDomName}" ]]; then
        searchName=""
    else
        searchName="${fqdnLower%.${matchedDomName}}"
    fi

    syncRecord "${matchedDomId}" "${domains[${matchedDomId}]}" "${searchName}" "${fqdn}" "A"    "${v4status}" "${v4addr}" "${recordsCache[${matchedDomId}]}"
    syncRecord "${matchedDomId}" "${domains[${matchedDomId}]}" "${searchName}" "${fqdn}" "AAAA" "${v6status}" "${v6addr}" "${recordsCache[${matchedDomId}]}"
done

# Send consolidated notifications if any changes/errors occurred
if [[ "${#msgArr[@]}" -gt 0 ]]; then
    msgString="$(printf '%s\n' "${msgArr[@]}")"

    if [[ -n "${telegramBotId}" && -n "${telegramChannelId[0]}" ]]; then
        htmlString="<b>Dynamic DNS Update</b>"
        for block in "${htmlArr[@]}"; do
            htmlString+="${lineBreak}${block}"
        done
        sendTelegramMessage "${htmlString}"
    fi

    if [[ -n "${appriseUrl}" ]]; then
        sendAppriseMessage "${msgString}"
    fi
fi

#############################
##       End of file       ##
#############################
cleanExit