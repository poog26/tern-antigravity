# Optional Nushell wrapper for Tern's Antigravity plugin.
# Source this from your Nushell config.nu if you want `agy` inside Tern
# to open the native `antigravity.chat` plugin block (use `^agy` for the raw CLI).

def --wrapped agy [...args: string] {
    if ($env.TERN_EXE? | is-not-empty) and ($args | is-empty) {
        # Trigger Tern's native Antigravity plugin command when inside Tern
        ^$env.TERN_EXE ctl plugins run plugin.antigravity.new_chat
    } else {
        ^agy ...$args
    }
}
