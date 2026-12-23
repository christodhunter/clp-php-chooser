# patcher-lib.sh - pure text functions for clp-phpctl-patcher (no side effects, unit-testable).
# shellcheck shell=bash
# A "kind" selects marker syntax: nginx ("# BEGIN clp-php-chooser") or twig ("{# BEGIN clp-php-chooser #}").

# pl_test_mode -> 0 only while the root-owned marker /etc/clp-phpctl/test-mode exists (regular file, not a symlink, owner root,
# not group/other-writable; if it holds a pid, that process must be alive). Test hooks are inert otherwise (L8).
pl_test_mode() {
  local f=/etc/clp-phpctl/test-mode own mode pid
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  { read -r own mode; } < <(stat -c '%u %a' "$f" 2>/dev/null) || return 1
  [ "$own" = 0 ] || return 1
  [[ $mode =~ ^[0-7]+$ ]] && (( (8#$mode & 8#022) == 0 )) || return 1
  pid=$(head -c 16 "$f" 2>/dev/null | tr -dc '0-9')
  [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null
}
# pl_hook NAME [VALUE=1] -> 0 when test mode is on and $NAME equals VALUE
pl_hook() { [ "${!1:-}" = "${2:-1}" ] && pl_test_mode; }

# pl_nginx_err [MAX]: nginx output on stdin -> one log line without the [warn] lines, so that truncating it to MAX
# characters (default 300) cannot cut off the [emerg]/[error] that made it fail
pl_nginx_err() { grep -v '\[warn\]' | tr '\n' ' ' | cut -c1-"${1:-300}"; }
pl_begin() { case $1 in nginx) echo '# BEGIN clp-php-chooser' ;; twig) echo '{# BEGIN clp-php-chooser #}' ;; esac; }
pl_end()   { case $1 in nginx) echo '# END clp-php-chooser' ;; twig) echo '{# END clp-php-chooser #}' ;; esac; }

# pl_endsnl FILE -> prints 1 when the file ends with a newline (or is empty), else 0
pl_endsnl() { if [ -z "$(tail -c1 "$1")" ]; then echo 1; else echo 0; fi; }
pl_crlf()   { if grep -q $'\r' "$1"; then echo 1; else echo 0; fi; }

# pl_count_anchor FILE ANCHOR -> number of lines equal to ANCHOR (trailing CR ignored)
pl_count_anchor() {
  PL_A=$2 awk 'BEGIN{a=ENVIRON["PL_A"]} {l=$0; sub(/\r$/,"",l); if(l==a)n++} END{print n+0}' "$1"
}

# pl_marker_state FILE KIND -> none | ok | corrupt   (one BEGIN then one END, in that order, or neither)
pl_marker_state() {
  PL_B=$(pl_begin "$2") PL_E=$(pl_end "$2") awk '
    BEGIN{b=ENVIRON["PL_B"]; e=ENVIRON["PL_E"]}
    {l=$0; sub(/\r$/,"",l); sub(/^[ \t]+/,"",l)
     if(l==b){nb++; if(open||ne>=nb){bad=1}; open=1}
     else if(l==e){ne++; if(!open){bad=1}; open=0}}
    END{ if(bad||open||nb!=ne||nb>1) print "corrupt"; else if(nb==1) print "ok"; else print "none" }' "$1"
}

# pl_strip FILE KIND  -> file content without our marked block, bytes otherwise identical (stdout)
pl_strip() {
  local nl; nl=$(pl_endsnl "$1")
  PL_B=$(pl_begin "$2") PL_E=$(pl_end "$2") awk -v nl="$nl" '
    BEGIN{b=ENVIRON["PL_B"]; e=ENVIRON["PL_E"]}
    {l=$0; sub(/\r$/,"",l); t=l; sub(/^[ \t]+/,"",t)
     if(!skip && t==b){skip=1}
     if(!skip){ if(n++) printf "\n"; printf "%s", $0 }
     else if(t==e){skip=0}}
    END{ if(n && nl==1) printf "\n" }' "$1"
}

# pl_insert FILE KIND ANCHOR BLOCKFILE -> file with the block inserted before the (single) anchor line
pl_insert() {
  local nl crlf; nl=$(pl_endsnl "$1"); crlf=$(pl_crlf "$1")
  PL_A=$3 awk -v nl="$nl" -v crlf="$crlf" -v blk="$4" '
    BEGIN{a=ENVIRON["PL_A"]}
    {l=$0; sub(/\r$/,"",l)
     if(l==a){ while((getline x < blk)>0){ if(n++) printf "\n"; printf "%s%s", x, (crlf==1?"\r":"") } }
     if(n++) printf "\n"; printf "%s", $0 }
    END{ if(n && nl==1) printf "\n" }' "$1"
}

# pl_sha FILE
pl_sha() { sha256sum "$1" | awk '{print $1}'; }

# pl_json_esc STRING
pl_json_esc() { printf '%s' "$1" | tr '\n\r\t' '   ' | sed 's/\\/\\\\/g; s/"/\\"/g'; }
