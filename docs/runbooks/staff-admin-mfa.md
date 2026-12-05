# Staff administrators: TOTP enrolment and the MFA switches (AA-1111 S2)

Decision: root ADR 0006c (tech lead S283 "admin MFA = TOTP", S285 "drop the WAF geo rule of the staff hosts once
admin MFA is enforced"). The WORKFORCE pool keeps MFA **optional** with TOTP only, no SMS (`accounts/aa365/identity.tf`,
postcondition). Each staff API refuses an administrator session whose access token's `amr` claim has no `otp` with
**403 `mfa_required`**, but only while its own switch is on:

| App | Who is checked | Switch (default off) | Where it is changed |
|---|---|---|---|
| CIS | `cis-admin`, or the owner flag | `cis.platform.admin_mfa_required` | CIS › Platform › Settings, CIS tab (maker-checker) |
| AA-Partner (CRM) | `crm-platform-admin`, `crm-ops`, `cis-admin` | `crm.platform.admin_mfa_required` | CIS › Platform › Settings, CRM tab (maker-checker) |
| Booking | `booking-admin` | `staff_admin_mfa_required` | Booking › Pricing › Policy, section "Staff sign-in" (two administrators) |

While a switch is off nothing is refused; every administrator session without the code is logged
`staff_admin_mfa_check outcome=would_refuse` (`satisfied` once the code was used), at most once per person every
10 minutes per API task. Desk roles, agency members and the Dev-only E2E identities are never checked.

Order (never change it): **1** merge the code with every switch off → **2** Terraform apply (pool, a no-op today) →
**3** every administrator enrols TOTP (section A) → **4** `staff-totp-check` shows `otp` (section B) → **5** turn the
three switches on (section C) → **6** merge the WAF PR that drops the geo rule for the staff hosts (section D).

## A. Enrol TOTP (each administrator, once; about 3 minutes)

**Self-service first (AA-1366, root ADR 0006d).** Once the CIS release with the Security page is live, a staff person
enrols on their own: CIS Admin › account menu › **Security** (or the "No authenticator yet? Set one up" link under the
`mfa_required` notice on the sign-in page) → **Confirm it's me** (a fresh sign-in) → scan the QR code (or type the setup
key) → type the 6-digit code → choose a password → **Turn on authenticator** → sign out and sign in again with password
+ code. The page also changes the password, replaces the authenticator (old phone needed for the fresh sign-in) and
removes it. Each change writes one row to CIS › Platform › Audit (`staff.security.*`). It needs the
`aws.cognito.signin.user.admin` scope on the `cis-admin` client (`self_service = true` in `identity.tf`), asked for only
on that fresh sign-in. The Dev-only E2E identities cannot change their sign-in settings there. The tool below stays the
path for a lost phone (`--rotate`), for someone without a working sign-in, and for the business owner if preferred.

It is also the path for **setting up again after a removal**. Removing the authenticator (on the page, a rolled-back
set-up, or this tool's own undo) leaves a random password nobody knows. Cognito then needs the previous password to set
a new one, and the pool has no self-service reset (account recovery `admin_only`, on purpose). So the page answers
"Your account has a password nobody knows" (`password_unknown`, audited as `staff.security.password_refused`) and
changes nothing. Run `staff-totp-enroll` below with the person (no `--rotate`: TOTP is off).


Run it **yourself, in your own terminal**, never through an agent: the setup key is printed once on the screen.
Needs an authenticator app on the phone (Google Authenticator, Microsoft Authenticator, 1Password, ...) and the AWS
admin profile with its MFA (the tool refuses any other account).

1. `aws sts get-caller-identity --profile aa365-sso --region us-west-1` (if the session is over: `aws sso login --sso-session aa-mgmt-sso --no-browser`).
2. `PY=/home/nghiep/projects/AA-Ecosys/apps/AA-CIS-App/.venv/bin/python`
3. `$PY /home/nghiep/projects/AA-Ecosys/infra/AA-CIS-Infra/tools/identity/workforce_bootstrap.py staff-totp-enroll --email <you>@adventure.asia`
4. Type a new password twice: at least **16** characters with an upper-case letter, a lower-case letter, a digit and a
   symbol. Save it in your password manager: from now on you sign in with **password + 6-digit code**; the e-mail code
   is no longer offered to you.
5. In the authenticator app: **+** → **Enter a setup key** → paste the `Setup key` line (or scan / open the
   `otpauth://` line) → name `AA Staff (dev)` → type **Time based**.
6. Type the 6-digit code the app shows. The tool says `mfa: TOTP enrolled, verified and preferred` and signs you out
   everywhere.

Someone else (the business owner): the tech lead runs step 3 with that person at the keyboard, or the person runs it on
their own machine with their own AWS access. Lost phone: rerun step 3 with `--rotate` (the old app entry stops).
If the tool stops before step 6 succeeds (codes refused, Ctrl-C, an error), it replaces the password you typed with
an unknown one (and, with `--rotate`, switches the old TOTP back on): nothing usable is left half done. Run step 3
again.

## B. Prove the claim (once, before any switch goes on)

1. `$PY /home/nghiep/projects/AA-Ecosys/infra/AA-CIS-Infra/tools/identity/workforce_bootstrap.py staff-totp-check --email <you>@adventure.asia`
2. Type the password, then the current 6-digit code.
3. Expect the last line `staff-totp-check: OK amr=["pwd", "otp", "mfa"]` (exit 0). `FAIL ... has no "otp"` means
   Amazon Cognito does not write the claim on this pool yet: **stop**, keep every switch off.
4. Sign in on <https://aa-cis.lumiguides.it.com/login> → **Sign in with company email** → choose the password →
   type the code. Then ask the agent to read the CIS log for `staff_admin_mfa_check outcome=satisfied` with your id
   (and Booking / CRM the same after opening <https://booking.lumiguides.it.com> and a CRM operations page).

## C. Turn the switches on (only after A and B for every administrator)

CIS: <https://aa-cis.lumiguides.it.com/admin/platform/settings?app=cis&key=cis.platform.admin_mfa_required>
→ open the setting → New value **On** → Reason `Every administrator has TOTP and staff-totp-check shows otp (AA-1111)`
→ Effective from: leave empty → tick **Approve it now** → **Save and approve** (while two-person approval is on, press
**Propose** and the second administrator presses **Approve**).

CRM: <https://aa-cis.lumiguides.it.com/admin/platform/settings?app=crm&key=crm.platform.admin_mfa_required>
→ the same clicks, New value **On**, the same reason.

Booking: <https://booking.lumiguides.it.com/pricing/policy> → section **Staff sign-in** → **Administrators need an
authenticator code** → **Change** → New value **Yes** → Takes effect on **today** → Reason
`Every administrator has TOTP and staff-totp-check shows otp (AA-1111)` → tick **Submit for approval now** → submit;
the **second Booking administrator** opens the same row and presses **Approve** (the maker never approves their own
version).

Check: sign out and in again with password + code: every page opens. Then the agent checks a session that used only an
e-mail code gets `403 {"detail": "mfa_required"}` (a Dev staff account without TOTP, never a real administrator).

## Recovery: forgotten password, lost authenticator (S303)

The WORKFORCE pool has no self-service recovery (account recovery `admin_only`, on purpose): no "Forgot password" link
and no backup codes, because either would let someone past the authenticator with the e-mail alone. A lost authenticator
is reset by a second administrator on CIS Platform › Staff (root ADR 0006e, AA-1373); everything else needs an AWS
administrator (today the tech lead).

**Reset sign-in (CIS Platform › Staff).** A platform owner other than the person: open
<https://aa-cis.lumiguides.it.com/admin/platform/staff> → click the person → **Manage access** → **Reset sign-in** →
first confirm the request really comes from that person (a call or face to face, not only an e-mail or chat) → Reason
(at least 20 characters, for example `Lost the phone with the authenticator app, confirmed by a call`) → **Reset
sign-in**. The CIS API turns the person's authenticator app off and signs them out on every device; the password does
not change. The person gets an e-mail notice, then signs in with the e-mail code and sets up a new authenticator on
**Security** (typing the current password there if they know it). Platform › Audit (filter `staff.security.`) shows
`staff.security.reset_by_admin` (who, whom, the reason) and later the person's `staff.security.totp_enrolled`; every
reset also pages (`aa-identity-dev-workforce-mfa-preference`). Nobody can reset their own sign-in, the break-glass
account is never reset there, and the answer "not set up on this server yet" means the AA-CIS-Infra grant is not
applied (nothing changed). From Booking: Staff → the person → **Open CIS → Platform → Staff**.

| Situation | What to do |
|---|---|
| Knows the password, phone still works, new phone | CIS Admin › **Security** › **Replace (new phone)** (the old phone gives the code for the fresh sign-in). |
| Lost the phone / the authenticator entry, knows the password | A second administrator: **Reset sign-in** on CIS Platform › Staff (above); the person signs in with the e-mail code and sets up a new authenticator on **Security** with their current password. |
| Forgot the password, authenticator still works | Section A step 3 with `--rotate` for that address: the person types a new password and adds a new authenticator entry. |
| Lost the phone / the authenticator entry and forgot the password, or no second administrator | Section A step 3 with `--rotate`. Fallback when the tool cannot run and the person knows the password: turn the authenticator off with `aws cognito-idp admin-set-user-mfa-preference --user-pool-id <pool> --username <username> --software-token-mfa-settings Enabled=false,PreferredMfa=false --profile aa365-sso --region us-west-1` (username from `aws cognito-idp list-users --user-pool-id <pool> --filter "email = \"<address>\"" --query "Users[0].Username" --output text --profile aa365-sso --region us-west-1`); the person then signs in with the e-mail code and sets up a new authenticator on **Security**. |
| No authenticator yet | Nothing to recover: the person signs in with the e-mail code. |
| The tech lead is locked out | The fallback command above from the tech lead's own terminal, or the break-glass account (root ADR 0006a). |

Never send a screenshot of the QR code or the setup key: whoever has it can produce the codes. If one was shared,
replace the authenticator again at once (S303).

## D. After the switches: the WAF geo rule

Merge the AA-CIS-Infra PR "drop the geo rule for the staff hosts" (it adds the staff hosts to `geo_exempt_hosts`),
then Terraform Apply Dev. Admin pages then open from any country (VPN on or off); MFA and Cognito protect them.

## Roll back

- One administrator locked out (lost phone): the tech lead runs section A step 3 for that address with `--rotate`.
- Everyone locked out: set the switch back to **Off** (CIS and CRM: Platform › Settings; Booking: Pricing › Policy;
  the break-glass account signs in with password + TOTP and holds `cis-admin` + `booking-admin`, root ADR 0006a).
- The pool setting itself never changes: TOTP stays optional for everyone else.
