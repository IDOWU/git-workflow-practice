#!/usr/bin/env bash
#
# Test suite for create_users.sh.
#
# It NEVER touches real accounts: useradd, groupadd, userdel, chpasswd, chage
# and getent are replaced by stub scripts that read and write a fake
# passwd/group database inside a temporary directory. Only one test uses the
# real system, and it runs in dry-run mode (read-only).
#
# Usage: bash user-provisioning/tests/run_tests.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../create_users.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
OUT=""
RC=0

# ---------------------------------------------------------------------------
# Stubs and fake database
# ---------------------------------------------------------------------------
make_stubs() {
  local s="$WORK/stubs"
  mkdir -p "$s"

  cat > "$s/getent" <<'EOF'
#!/usr/bin/env bash
db="$FAKE_DB/$1"
[[ -f "$db" ]] || exit 1
if grep -q "^$2:" "$db"; then grep "^$2:" "$db"; exit 0; fi
exit 2
EOF

  cat > "$s/useradd" <<'EOF'
#!/usr/bin/env bash
echo "useradd $*" >> "$FAKE_DB/calls.log"
user="${!#}"
if grep -q "^$user:" "$FAKE_DB/passwd"; then
  echo "useradd: user '$user' already exists" >&2; exit 9
fi
echo "$user:x:2000:2000::/home/$user:/bin/bash" >> "$FAKE_DB/passwd"
echo "$user:x:2000:" >> "$FAKE_DB/group"
EOF

  cat > "$s/groupadd" <<'EOF'
#!/usr/bin/env bash
echo "groupadd $*" >> "$FAKE_DB/calls.log"
echo "$1:x:3000:" >> "$FAKE_DB/group"
EOF

  cat > "$s/chpasswd" <<'EOF'
#!/usr/bin/env bash
IFS= read -r entry
echo "chpasswd ${entry%%:*}" >> "$FAKE_DB/calls.log"
if [[ "${FAIL_CHPASSWD:-0}" == 1 ]]; then echo "chpasswd: simulated failure" >&2; exit 1; fi
echo "$entry" >> "$FAKE_DB/shadow"
EOF

  cat > "$s/chage" <<'EOF'
#!/usr/bin/env bash
echo "chage $*" >> "$FAKE_DB/calls.log"
EOF

  cat > "$s/userdel" <<'EOF'
#!/usr/bin/env bash
echo "userdel $*" >> "$FAKE_DB/calls.log"
user="${!#}"
grep -v "^$user:" "$FAKE_DB/passwd" > "$FAKE_DB/passwd.tmp"
mv "$FAKE_DB/passwd.tmp" "$FAKE_DB/passwd"
EOF

  chmod +x "$s"/*
}

reset_db() {
  printf 'existing:x:1500:1500::/home/existing:/bin/bash\n' > "$WORK/passwd"
  printf 'staff:x:50:\nclash:x:1600:\n' > "$WORK/group"
  : > "$WORK/shadow"
  : > "$WORK/calls.log"
  rm -f "$WORK/test.log" "$WORK/creds.txt"
}

# run_stubbed args...  -> runs the script against the fake database.
# stdin is /dev/null so a confirmation prompt can never hang the tests.
run_stubbed() {
  OUT="$(cd "$WORK" && PATH="$WORK/stubs:$PATH" FAKE_DB="$WORK" \
    FAIL_CHPASSWD="${FAIL_CHPASSWD:-0}" CREATE_USERS_REQUIRE_ROOT=0 \
    bash "$SCRIPT" --log "$WORK/test.log" --credentials "$WORK/creds.txt" "$@" \
    < /dev/null 2>&1)"
  RC=$?
}

# ---------------------------------------------------------------------------
# Assertions
# ---------------------------------------------------------------------------
check() {
  local desc="$1"; shift
  if "$@"; then
    PASS=$((PASS + 1)); printf '  PASS  %s\n' "$desc"
  else
    FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$desc"
    printf '        --- script output ---\n%s\n        ---------------------\n' "$OUT" | sed 's/^/        /'
  fi
}
rc_is()        { [[ "$RC" -eq "$1" ]]; }
out_has()      { [[ "$OUT" == *"$1"* ]]; }
out_lacks()    { [[ "$OUT" != *"$1"* ]]; }
in_fake_db()   { grep -q "^$2:" "$WORK/$1"; }
no_mutations() { ! grep -qE '^(useradd|groupadd|userdel|chpasswd|chage) ' "$WORK/calls.log"; }
called()       { grep -qF "$1" "$WORK/calls.log"; }

write_csv() { cat > "$WORK/$1"; }

make_stubs

# ---------------------------------------------------------------------------
echo "Argument handling"
reset_db
run_stubbed --help
check "--help exits 0 and prints usage"         rc_is 0
check "--help mentions the expected header"     out_has "username,full_name,groups,shell"

run_stubbed
check "missing CSV argument exits 2"            rc_is 2

run_stubbed --apply --dry-run x.csv
check "--apply with --dry-run is rejected"      rc_is 2

run_stubbed --bogus x.csv
check "unknown option is rejected"              rc_is 2

# ---------------------------------------------------------------------------
echo "File validation"
reset_db
run_stubbed "$WORK/does-not-exist.csv"
check "missing file exits 2"                    rc_is 2
check "missing file explains why"               out_has "CSV file not found"

: > "$WORK/empty.csv"
run_stubbed "$WORK/empty.csv"
check "empty file exits 2"                      rc_is 2

write_csv badheader.csv <<'EOF'
user,name,groups,shell
alice,Alice,,/bin/bash
EOF
run_stubbed "$WORK/badheader.csv"
check "wrong header exits 2"                    rc_is 2
check "wrong header explains why"               out_has "unexpected CSV header"

write_csv headeronly.csv <<'EOF'
username,full_name,groups,shell
EOF
run_stubbed "$WORK/headeronly.csv"
check "header-only file exits 0 (nothing to do)" rc_is 0
check "header-only file says nothing to do"      out_has "Nothing to create"

# ---------------------------------------------------------------------------
echo "Dry-run (default mode)"
reset_db
write_csv valid.csv <<'EOF'
username,full_name,groups,shell
alice,Alice Johnson,devteam;qa,/bin/bash
bob,Bob Smith,devteam,
EOF
run_stubbed "$WORK/valid.csv"
check "dry-run exits 0"                          rc_is 0
check "dry-run runs NO mutating commands"        no_mutations
check "dry-run leaves the user database alone"   bash -c "! grep -q '^alice:' '$WORK/passwd'"
check "dry-run explains each command"            out_has "[EXPLAIN]"
check "dry-run shows the exact useradd command"  out_has "would run: useradd --create-home --shell /bin/bash --comment 'Alice Johnson' --groups devteam,qa alice"
check "dry-run plans group creation once"        bash -c "[[ \$(grep -c 'would run: groupadd devteam' <<< \"\$1\") -eq 1 ]]" _ "$OUT"
check "empty shell defaults to /bin/bash"        out_has "'bob' is valid (groups: devteam, shell: /bin/bash)"
check "dry-run summary"                          out_has "Would create: 2 | Skipped (already exist): 0 | Failed: 0"
check "log file was written"                     test -s "$WORK/test.log"

write_csv apostrophe.csv <<'EOF'
username,full_name,groups,shell
dan,Dan O'Brien,,/bin/bash
EOF
run_stubbed "$WORK/apostrophe.csv"
check "apostrophe in a name is quoted safely"    out_has "--comment 'Dan O'\\''Brien' dan"

# ---------------------------------------------------------------------------
echo "Row validation and duplicate checks"
reset_db
write_csv invalid.csv <<'EOF'
username,full_name,groups,shell
good,Good User,,/bin/bash
Bad.Name,Uppercase And Dot,,/bin/bash
good,Duplicate In File,,/bin/bash
existing,Already On System,,/bin/bash
clash,Group Name Taken,,/bin/bash
shelly,Bad Shell,,/bin/notashell
toofew,Missing Field,/bin/bash
"quoted",Quoted,,/bin/bash
colon,Bad:Name,,/bin/bash
badgrp,Bad Group,dev team,/bin/bash

# comment lines and blank lines are ignored
EOF
run_stubbed "$WORK/invalid.csv"
check "file with bad rows exits 1"               rc_is 1
check "invalid username rejected"                out_has "line 3: invalid username 'Bad.Name'"
check "duplicate inside CSV rejected"            out_has "line 4: duplicate username 'good' in CSV (first seen on line 2)"
check "existing system user skipped"             out_has "line 5: user 'existing' already exists - skipping"
check "username clashing with a group rejected"  out_has "line 6: a group named 'clash' already exists"
check "invalid shell rejected"                   out_has "line 7: shell '/bin/notashell'"
check "wrong field count rejected"               out_has "line 8: expected 4 comma-separated fields, found 3"
check "quoted fields rejected"                   out_has "line 9: quoted fields are not supported"
check "colon in full name rejected"              out_has "line 10: full_name for 'colon' must not contain ':'"
check "invalid group name rejected"              out_has "line 11: invalid group name 'dev team'"
check "comment line not treated as a row"        out_lacks "line 13"
check "summary counts are correct"               out_has "Would create: 1 | Skipped (already exist): 1 | Failed: 8"

run_stubbed --apply --yes "$WORK/invalid.csv"
check "apply refuses a file with invalid rows"   rc_is 2
check "apply refusal made no changes"            no_mutations

# ---------------------------------------------------------------------------
echo "Line endings"
reset_db
printf '\xEF\xBB\xBFusername,full_name,groups,shell\r\ndave,Dave Doe,,/bin/bash\r\nerin,Erin Roe,,/bin/bash' > "$WORK/windows.csv"
run_stubbed "$WORK/windows.csv"
check "CRLF + BOM + no final newline accepted"   rc_is 0
check "last line without newline is processed"   out_has "'erin' is valid"

# ---------------------------------------------------------------------------
echo "Apply mode safety gates"
reset_db
OUT="$(bash "$SCRIPT" --log "$WORK/test.log" --apply --yes "$WORK/valid.csv" 2>&1)"; RC=$?
check "apply as non-root exits 2"                rc_is 2
check "apply as non-root explains why"           out_has "must be run as root"

run_stubbed --apply "$WORK/valid.csv"
check "apply without a terminal or --yes exits 2" rc_is 2
check "...and asks for --yes"                    out_has "re-run with --yes"
check "...and made no changes"                   no_mutations

# ---------------------------------------------------------------------------
echo "Apply mode (stubbed system commands)"
reset_db
run_stubbed --apply --yes "$WORK/valid.csv"
check "apply exits 0"                            rc_is 0
check "alice created"                            in_fake_db passwd alice
check "bob created"                              in_fake_db passwd bob
check "missing groups created"                   in_fake_db group devteam
check "groupadd devteam ran only once"           bash -c "[[ \$(grep -c '^groupadd devteam' '$WORK/calls.log') -eq 1 ]]"
check "passwords expired with chage -d 0"        called "chage -d 0 alice"
check "credentials file is mode 600"             bash -c "[[ \$(stat -c %a '$WORK/creds.txt') == 600 ]]"
check "credentials match the password set"       bash -c "grep -Fxq \"\$(grep '^alice:' '$WORK/shadow')\" '$WORK/creds.txt'"
pw="$(grep '^alice:' "$WORK/shadow" | cut -d: -f2)"
check "password is 16 characters"                test "${#pw}" -eq 16
check "password never appears in the log"        bash -c "! grep -qF '$pw' '$WORK/test.log'"
check "password never appears in the output"     out_lacks "$pw"
check "apply summary"                            out_has "Created: 2 | Skipped (already exist): 0 | Failed: 0"

run_stubbed --apply --yes "$WORK/valid.csv"
check "re-running is idempotent (exit 0)"        rc_is 0
check "re-run skips both users"                  out_has "Created: 0 | Skipped (already exist): 2 | Failed: 0"

# ---------------------------------------------------------------------------
echo "Rollback on failure"
reset_db
FAIL_CHPASSWD=1 run_stubbed --apply --yes "$WORK/valid.csv"
check "failed password step exits 1"             rc_is 1
check "rollback ran userdel --remove"            called "userdel --remove alice"
check "rolled-back user is gone"                 bash -c "! grep -q '^alice:' '$WORK/passwd'"
check "no credentials saved for failed users"    bash -c "[[ ! -s '$WORK/creds.txt' ]]"

# ---------------------------------------------------------------------------
echo "Real system, dry-run only (read-only)"
write_csv real.csv <<'EOF'
username,full_name,groups,shell
root,Already Exists,,/bin/bash
zz_demo_user,Demo,,/bin/bash
EOF
OUT="$(bash "$SCRIPT" --log "$WORK/test.log" "$WORK/real.csv" 2>&1)"; RC=$?
check "real 'root' account detected as existing" out_has "user 'root' already exists"
check "new user would be created"                out_has "user 'zz_demo_user' would be created"
check "no real user was created"                 bash -c "! getent passwd zz_demo_user >/dev/null"

# ---------------------------------------------------------------------------
echo
echo "Results: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
