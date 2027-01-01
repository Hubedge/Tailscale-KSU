function redacted(line, lowered) {
    lowered = tolower(line)
    if (lowered ~ /(private[a-z_-]*key|privkey:|nodekey:|tskey-|authorization|bearer[ :]|token[" =:]|password[" =:]|secret[" =:]|authurl)/)
        return "[REDACTED sensitive log entry]"
    gsub(/(https?|socks5):\/\/[^[:space:]"<>]+/, "[REDACTED_URL]", line)
    return substr(line, 1, 2048)
}
function write_line(text) {
    if (size + length(text) + 1 > limit) {
        close(destination)
        printf "%s", "" > destination
        close(destination)
        size = 0
    }
    print text >> destination
    if (persistent) fflush(destination)
    else close(destination)
    size += length(text) + 1
}
function flush_repeats(    notice) {
    if (!repeats) return
    notice = last_stamp "[repeated " repeats " more " (repeats == 1 ? "time" : "times") "]"
    # Keep the cause in recent log tails during a long run or a rollover.
    if (repeats >= repeat_limit || size + length(notice) + 1 > limit)
        notice = substr(notice " " previous, 1, 2048)
    write_line(notice)
    repeats = 0
}
BEGIN {
    limit = 262144
    repeat_limit = 100
    if (initial_size ~ /^[0-9]+$/) size = initial_size + 0
    else if (destination != "") {
        # Fall back to counting only when file metadata was unavailable.
        while ((getline old < destination) > 0) size += length(old) + 1
        close(destination)
    }
}
{
    line = redacted($0)
    if (destination == "") { print line; next }
    if (persistent) {
        # Ignore the leading log timestamp only. Compare sanitized text so
        # neither the saved message nor a rollover notice can contain secrets.
        message = line
        sub(/^[0-9][0-9][0-9][0-9][\/-][0-9][0-9][\/-][0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9](\.[0-9]+)? /, "", message)
        if (NR > 1 && "x" message == "x" previous) {
            last_stamp = substr(line, 1, length(line) - length(message))
            if (++repeats >= repeat_limit) flush_repeats()
            next
        }
        flush_repeats()
        previous = message
    }
    write_line(line)
}
END { flush_repeats() }
