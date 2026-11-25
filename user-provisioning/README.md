# CSV User Provisioning

`create_users.sh` creates Linux user accounts from a CSV file. It validates the
whole file first, explains every command before it runs it, logs everything,
and runs in **dry-run mode by default**, so nothing changes unless you ask for it.

## Quick start

```bash
cd user-provisioning

# 1. Preview. Safe, needs no root, changes nothing.
./create_users.sh users.example.csv

# 2. Apply. Creates the users after you type "yes" at the prompt.
sudo ./create_users.sh --apply users.example.csv
```

Always run the dry-run first and read its output before you use `--apply`.

## CSV format

```csv
username,full_name,groups,shell
alice,Alice Johnson,devteam;qa,/bin/bash
bob,Bob Smith,devteam,
carol,Carol White,,/bin/sh
```

| Column      | Required | Rules |
|-------------|----------|-------|
| `username`  | yes | Lowercase letters, digits, `_` or `-`. Starts with a letter or `_`. Max 32 characters. |
| `full_name` | no  | Free text, but no `:` and no commas (commas separate the columns). |
| `groups`    | no  | Supplementary groups separated by `;`. Groups that don't exist yet are created. |
| `shell`     | no  | Must be listed in `/etc/shells` (or be `nologin`). Empty means `/bin/bash`. |

- The header row must match exactly.
- Blank lines and lines starting with `#` are ignored.
- Windows line endings and the byte-order mark that Excel adds are handled.
- Quoted fields (`"Smith, John"`) are **not** supported and are rejected with an error.

## Options

| Option | Meaning |
|--------|---------|
| `-n`, `--dry-run` | Show what would happen and change nothing. This is the default. |
| `-a`, `--apply` | Actually create the groups and users. Must be run as root. |
| `-y`, `--yes` | With `--apply`, skip the confirmation prompt (for automation). |
| `-l`, `--log FILE` | Log file to append to. Default: `./create_users.log`. |
| `-c`, `--credentials FILE` | Where temporary passwords are saved. Default: `./credentials_<timestamp>.txt`. |
| `-h`, `--help` | Show help. |

## How it works

The script runs in two phases.

**Phase 1: validate (never changes anything).** Each row is checked for:

- the right number of fields, and no quoting
- a valid username, full name, group names and shell
- **duplicates inside the CSV** (the same username twice is an error)
- **users that already exist on the system** (`getent passwd`): these rows are
  skipped with a warning, which makes re-running the script safe
- a group with the same name as the new user, which would make `useradd` fail

In `--apply` mode, **any invalid row stops the run before anything is changed.**
Fix the file and run it again. Applying half a file is how systems drift.

**Phase 2: create (or simulate).** For each valid user the script logs an
`EXPLAIN` line describing the command, then the exact command. In dry-run the
command is shown as `DRY-RUN would run:`. In apply mode it is shown as `RUN`
and then executed.

| Step | Command | Why |
|------|---------|-----|
| 1 | `groupadd devteam` | Create a missing supplementary group (once per run). |
| 2 | `useradd --create-home --shell /bin/bash --comment 'Alice Johnson' --groups devteam,qa alice` | Create the account and its home directory from `/etc/skel`. |
| 3 | `printf 'alice:<password>' \| chpasswd` | Set a random 16-character temporary password. It is passed on stdin, so it never appears in `ps` output or in the log. |
| 4 | `chage -d 0 alice` | Expire that password so the user must choose their own at first login. |
| 5 | (write to credentials file) | Save `user:password` to a file only root can read (mode `600`). |

**Rollback:** if step 3, 4 or 5 fails, the script runs `userdel --remove` on that
user, so you're never left with a half-configured account. Groups created in
step 1 are kept, because they're harmless and other users may already need them.

## Logging

Every line is timestamped and written to the terminal and to the log file:

```text
2026-11-24 19:35:53 [EXPLAIN] chage -d 0 marks the password as expired, so 'alice' must choose their own at first login.
2026-11-24 19:35:54 [DRY-RUN] would run: chage -d 0 alice
```

The levels are `INFO`, `EXPLAIN`, `DRY-RUN`, `RUN`, `WARN` and `ERROR`. `WARN` and
`ERROR` go to stderr. Passwords are never logged.

## Exit codes

| Code | Meaning |
|------|---------|
| `0` | Every row was created (or would be) or already existed. |
| `1` | At least one row was invalid or failed to be created. |
| `2` | Fatal error or abort: bad option, missing or bad CSV, not root, no confirmation, or invalid rows in `--apply` mode. |

## Safety features

- Dry-run is the default. You need `--apply` to change anything.
- `--apply` refuses to run unless you are root.
- `--apply` asks you to type `yes`. Without a terminal it refuses unless you pass `--yes`.
- The whole file is validated before any change is made.
- Re-running is idempotent: existing users are skipped, not modified.
- Temporary passwords are random, kept out of logs and the process list, expire at
  first login, and are stored in a mode-`600` file. **Hand them over securely and
  delete the credentials file afterwards.**

## Testing

```bash
bash user-provisioning/tests/run_tests.sh
```

The suite has 64 checks and needs no root. It replaces `useradd`, `groupadd`,
`userdel`, `chpasswd`, `chage` and `getent` with stub scripts that work on a fake
user database in a temporary directory. This lets it test the real `--apply`
path, rollback included, without touching your system. One test runs a dry-run
against the real system, which only reads `getent`, to check that the existing
`root` account is detected.

The suite covers argument handling, file and header checks, every row-validation
rule, duplicate detection, CRLF/BOM input, the root and confirmation gates,
creation, idempotent re-runs, password handling and rollback.

The test hook `CREATE_USERS_REQUIRE_ROOT=0` only skips the script's own root
check, so the stubs can run. It grants nothing: the real commands still need root.

## Trying it for real (safely)

Use a disposable machine, VM, container or WSL instance, never a shared server:

```bash
sudo ./create_users.sh --apply users.example.csv
getent passwd alice bob carol      # the accounts exist
id alice                           # alice is in devteam and qa
sudo chage -l alice                # "Password must be changed"

# Clean up
sudo userdel --remove alice; sudo userdel --remove bob; sudo userdel --remove carol
sudo groupdel devteam; sudo groupdel qa
rm -f credentials_*.txt
```

## Limitations

- No quoted CSV fields, so full names can't contain commas.
- It never modifies existing users: a changed group or shell in the CSV is not applied to an account that already exists.
- Accounts are local only (`/etc/passwd`). It is not for LDAP or Active Directory.
