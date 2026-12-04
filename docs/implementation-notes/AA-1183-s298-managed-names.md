# AA-1183 follow-up (S298, lane l3) — the drift check knows AWS-generated secret names

Since AA-1182 (S297) RDS manages the master password of `aa-cis-dev-db` in a Secrets Manager secret that AWS names
`rds!db-<uuid>`. The root register (public) records it by the placeholder `rds!db-<id> (master user secret of
aa-cis-dev-db)`, so `tools/secrets/register_check.py` reported the live name as UNREGISTERED and the row as MISSING.

## Decisions

- **A placeholder table, `MANAGED_NAMES`**, placeholder -> regular expression of the live names (`rds!db-` + a UUID,
  case-insensitive). A register row whose name is the placeholder, alone or followed by a space and a note, stands for
  one live name of that pattern. The same table lives in the root repo's `tools/security/secrets_register.py` (the
  weekly rotation check and the register validator); both are tested with the same invented names.
- **Pairing per store**: the placeholder rows that must exist (keep, pending-x1, open-item) take live names first, and
  live names before names scheduled for deletion; then the other rows (a deleted row that still gets one is
  STILL-PRESENT). A live name left over is UNREGISTERED.
- **Never print the live name**: every diff line prints the register row (the placeholder); an unpaired live name prints
  as `rds!db-<id>`, with the count when there are several. CI logs of this repo are public.

## Changed

- `tools/secrets/register_check.py`: `MANAGED_NAMES`, `managed_placeholder()`, `managed_live()`, `_pair_managed()`,
  `compare()` pairs before checking and masks unregistered generated names.
- `tools/secrets/tests/test_register_check.py`: seven cases (match, missing, unregistered and masked, second live name,
  scheduled for deletion preferred last, only a scheduled name, deleted row still present) plus the helpers.

## Tradeoffs

- A copy of the table here rather than importing the root module: this tool runs from this repo's CI and reads the root
  register as a file only (no root code on the path). Two copies of one line, kept equal by the docstrings and tests.

## Should know

- Run against the real register (root branch of the same lane) with an invented inventory of every live Secrets
  Manager row plus one `rds!db-<uuid>`: `diff = 0`.
