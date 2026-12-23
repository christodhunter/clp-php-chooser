#!/usr/bin/env bash
# Test mode switch (L8). The production code ignores every test hook and path override (CLP_PHPCTL_TEST_*, CLP_PATCHER_TEST_*,
# CLP_PHPCTL_{STATE,LOG,LOCK,CONF,HELPER_CONF,SURY_FPR_FILE,BLOCK_FILE}, helper.conf test_pause_after) unless the root-owned
# marker /etc/clp-phpctl/test-mode exists. The marker holds the pid of the process that owns it; once that process is gone the
# marker no longer counts, so a forgotten one cannot leave hooks on. run-all.sh creates it for the whole run and removes it at
# the end; a single suite started by hand creates it for its own lifetime (and it expires with it).
TESTMODE_FILE=/etc/clp-phpctl/test-mode
testmode_on() {
  local p
  p=""; [ -f "$TESTMODE_FILE" ] && p=$(tr -dc 0-9 <"$TESTMODE_FILE" 2>/dev/null | head -c 12)
  if [ -f "$TESTMODE_FILE" ] && [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then return 0; fi
  install -d -m 750 /etc/clp-phpctl
  printf '%s\n' "$$" >"$TESTMODE_FILE"; chown root:root "$TESTMODE_FILE"; chmod 644 "$TESTMODE_FILE"
}
testmode_off() { rm -f "$TESTMODE_FILE"; }
