# Credential rotation runbook

On-demand rotation for the three credential sets the pipeline depends on.
No automation by design: nothing in the cluster holds 1Password write
access. Commands never echo secret values — pipe `op read` straight into
consumers. Run from a machine with `op` (signed in), `mise`, and `gh`.

After any 1Password change, the runner pods pick it up via External
Secrets on its refresh interval; to force it immediately:

```bash
export KUBECONFIG=~/GIT/LukeEvansTech/talos-cluster/kubeconfig
kubectl annotate externalsecret -n actions-runner-system packer-vsphere-creds \
  force-sync=$(date +%s) --overwrite
```

(The runner registration secret uses ExternalSecret `packer-runner`; rotate
that one the same way after updating `github-codelooks` in 1Password.)

## 1. svc-packer vSphere SSO password

Constraints: SSO policy (domain `core.codelooks.com`) — max 20 chars, needs
upper/lower/digit/special.

```bash
# generate (16 chars + 4-char suffix = 20, policy-safe); never printed
NEW_PW="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 16)!Aa1"
export GOVC_URL="https://$(op read 'op://Talos/vsphere-packer/VSPHERE_ENDPOINT')"
export GOVC_USERNAME="$(op read 'op://Talos/vsphere-packer/VSPHERE_USERNAME')"
export GOVC_PASSWORD="$(op read 'op://Talos/vsphere-packer/VSPHERE_PASSWORD')"
export GOVC_INSECURE=true
mise exec "aqua:vmware/govmomi/govc@0.54.1" -- \
  govc sso.user.update -p "$NEW_PW" svc-packer
op item edit vsphere-packer --vault Talos "VSPHERE_PASSWORD=$NEW_PW"
unset NEW_PW
# verify: re-export GOVC_PASSWORD from op read, then `govc about`
```

Then force-sync the ExternalSecret (above) and dispatch a build to prove
the runner works:

```bash
gh workflow run build-templates --repo codelooks-com/packer-vsphere -f os=ubuntu-2404
```

## 2. BUILD\_\* credentials (in-guest packer user + Ansible SSH keypair)

Run this section from a checkout of this repository, with the tools from
`mise install` on the `PATH`. The `govc` commands need the four
`export GOVC_*` lines from section 1. Do the steps in order: a build takes
its values from both 1Password and `main`, so both must be up to date before
the rebuild.

### 2.1 Note the outgoing public keys

Step 2.7 compares deployed machines with this list.

```bash
git fetch origin main
op read 'op://Talos/vsphere-packer/BUILD_KEY' \
  | awk '{print $2}' > ~/.ssh/packer-retired-keys.txt
git show origin/main:ci/config/ansible.pkrvars.hcl \
  | awk -F'"' '/^ansible_key/ {print $2}' \
  | awk '{print $2}' >> ~/.ssh/packer-retired-keys.txt
cat ~/.ssh/packer-retired-keys.txt   # two lines, neither of them empty
```

If `~/.ssh/packer-ansible_ed25519` exists from the last rotation, move it and
its `.pub` aside before the next step; `ssh-keygen` writes to the same path.
Step 2.7 still needs the outgoing credentials to sign in to deployed machines.
Before you go on, confirm that you can get them from the item history of
`vsphere-packer` in 1Password.

### 2.2 Write the new credentials to 1Password

```bash
# password + its SHA-512 crypt for the autoinstall/kickstart user
NEW_PW="$(openssl rand -base64 18)"
NEW_HASH="$(openssl passwd -6 "$NEW_PW")"
op item edit vsphere-packer --vault Talos "BUILD_PASSWORD=$NEW_PW" \
  "BUILD_PASSWORD_ENCRYPTED=$NEW_HASH"
unset NEW_PW NEW_HASH

# ansible SSH keypair (public key -> BUILD_KEY, private -> escrow)
ssh-keygen -t ed25519 -N "" -C "packer-ansible" -f ~/.ssh/packer-ansible_ed25519
op item edit vsphere-packer --vault Talos \
  "BUILD_KEY=$(cat ~/.ssh/packer-ansible_ed25519.pub)"
op item edit vsphere-packer --vault Talos \
  "ANSIBLE_PRIVATE_KEY=$(cat ~/.ssh/packer-ansible_ed25519)"
```

### 2.3 Replace the committed public key

`BUILD_KEY` is the key of the `packer` account. The key of the `ansible`
account is `ansible_key` in `ci/config/ansible.pkrvars.hcl`, and builds read it
from `main`. Replace it with the new public key and open a pull request:

```bash
BRANCH="chore/rotate-ansible-key-$(date +%Y%m%d)"
git switch --no-track -c "$BRANCH" origin/main
NEW_KEY="$(cat ~/.ssh/packer-ansible_ed25519.pub)"
sed -i.bak "s|^ansible_key .*|ansible_key      = \"$NEW_KEY\"|" ci/config/ansible.pkrvars.hcl
rm ci/config/ansible.pkrvars.hcl.bak
git diff   # one changed line: ansible_key
git commit -m "chore: rotate the ansible public key" ci/config/ansible.pkrvars.hcl
git push -u origin "$BRANCH"
gh pr create --repo codelooks-com/packer-vsphere --base main --head "$BRANCH" \
  --title "chore: rotate the ansible public key" \
  --body "Replaces ansible_key in ci/config with the new public key."
```

When the `validate` check is green, merge it and confirm that `main` has the
new key:

```bash
gh pr merge "$BRANCH" --repo codelooks-com/packer-vsphere --squash
git fetch origin main
git show origin/main:ci/config/ansible.pkrvars.hcl \
  | grep -cF "$(awk '{print $2}' ~/.ssh/packer-ansible_ed25519.pub)"   # prints 1
```

### 2.4 Rebuild every line

If a `build-templates` run is in progress, let it finish. Force-sync
`packer-vsphere-creds` (above), then read the time of the last sync (UTC). It
must be from just now; step 2.5 compares against it:

```bash
kubectl get externalsecret -n actions-runner-system packer-vsphere-creds \
  -o jsonpath='{.status.refreshTime}{"\n"}'
```

`os=all` builds the lines that are enabled in `ci/matrix.json`:

```bash
gh workflow run build-templates --repo codelooks-com/packer-vsphere -f os=all
```

It skips the lines with `"enabled": false`, which are built on demand. List
them:

```bash
jq -r '.[] | select(.enabled | not) | .key' ci/matrix.json
```

Each line in that list needs its own run. Today that is `windows-server-2019`:

```bash
gh workflow run build-templates --repo codelooks-com/packer-vsphere -f os=windows-server-2019
```

Runs are serialized and GitHub keeps only one waiting, so dispatch a further
line only after the previous run has started.

If an on-demand template is no longer needed, delete it instead of rebuilding
it:

```bash
govc vm.destroy windows-server-2019-datacenter-dexp-main
```

### 2.5 Check the build date of every template

Each build writes its date into the notes of the template. List them all:

```bash
govc find / -type m -config.template true -name '*-main*' | while read -r vm; do
  govc vm.info -json "$vm" | jq -r --arg vm "$vm" \
    '"\([.virtualMachines[]?.config.annotation // "" | capture("Built on: (?<d>[^\n]+)").d][0] // "no build date")  \($vm)"'
done
```

Every line that you kept must be in the list, and every template without a
`-prev` suffix must have a build date later than the sync time from step 2.4.
If one is older, its build failed or did not run: dispatch that line again with
its `key` from `ci/matrix.json`. If one belongs to a line that is no longer in
`ci/matrix.json`, delete it with `govc vm.destroy`. Go on only when the list is
clean.

### 2.6 Test the new templates, then delete the `-prev` ones

Deploy a test clone from each rebuilt template and sign in with the new
credentials: on Linux as `packer` and as `ansible`, on Windows as `packer`.

The promote step keeps the previous template as `<base>-prev`. List them, and
check that the list holds nothing else:

```bash
govc find / -type m -config.template true -name '*-main-prev'
```

Then delete them:

```bash
govc find / -type m -config.template true -name '*-main-prev' | while read -r vm; do
  govc vm.destroy "$vm"
done
```

Until the next build of a line there is no rollback template for it. Run the
check from step 2.5 once more: every date is now later than the rotation.

### 2.7 Update the machines that are already deployed

A rebuild does not change machines that were cloned earlier. Do this on every
machine that was deployed from a template built before the rotation. First make
sure that you have another way to sign in as an administrator.

**Linux, `ansible` account:** add the new public key to
`/home/ansible/.ssh/authorized_keys`, confirm that it opens a session, then
remove the lines with a key from `~/.ssh/packer-retired-keys.txt`.

**Linux, `packer` account:** remove the account if nothing on the machine uses
it. Run on the machine, signed in as another user:

```bash
sudo userdel -r packer
sudo rm -f /etc/sudoers.d/packer
```

If the account has to stay, replace its key in
`/home/packer/.ssh/authorized_keys` in the same way and set the new password:

```bash
op read 'op://Talos/vsphere-packer/BUILD_PASSWORD_ENCRYPTED' | sed 's/^/packer:/' \
  | ssh -i ~/.ssh/packer-ansible_ed25519 ansible@<vm> 'sudo chpasswd -e'
```

Confirm from your own machine. The first command prints the keys that remain
and then `0` for the retired ones; it reports a missing file if you removed the
`packer` account. The second prints nothing for a removed account, or the date
of the password change:

```bash
ssh -i ~/.ssh/packer-ansible_ed25519 ansible@<vm> \
  'sudo cat /home/ansible/.ssh/authorized_keys /home/packer/.ssh/authorized_keys' \
  | tee /dev/stderr | grep -cFf ~/.ssh/packer-retired-keys.txt
ssh -i ~/.ssh/packer-ansible_ed25519 ansible@<vm> \
  'getent passwd packer >/dev/null && sudo chage -l packer | head -n 1'
```

**Windows:** the build sets the same password on `packer` and on the built-in
`Administrator`. Remove `packer` if nothing on the machine uses it, and set a
new password on `Administrator`. If `packer` has to stay, set its password with
`Set-LocalUser` too. In an elevated PowerShell on the machine:

```powershell
Remove-LocalUser -Name packer
Set-LocalUser -Name Administrator -Password (Read-Host -AsSecureString)
```

Confirm that `packer` is gone, or that `PasswordLastSet` is later than the
rotation for each account that is left:

```powershell
Get-LocalUser | Select-Object Name, Enabled, PasswordLastSet
```

The rotation is complete when every deployed machine passes its check. Then
delete `~/.ssh/packer-retired-keys.txt` and any key pair you moved aside in
step 2.1.

## 3. GitHub App key (codelooks-arc-runner, App ID 4009320)

Web actions (the `gh` token lacks `admin:org`):

1. `github.com` → Settings → Developer settings → GitHub Apps →
   `codelooks-arc-runner` → generate a NEW private key (a `.pem` downloads).
1. Store it in 1Password (check the field label first):

```bash
op item get github-codelooks --vault Talos --format json \
  | jq -r '.fields[].label'
op item edit github-codelooks --vault Talos \
  "ACTIONS_RUNNER_PRIVATE_KEY=$(cat ~/Downloads/codelooks-arc-runner.*.private-key.pem)"
```

1. Force-sync the runner-registration ExternalSecret:

```bash
export KUBECONFIG=~/GIT/LukeEvansTech/talos-cluster/kubeconfig
kubectl annotate externalsecret -n actions-runner-system packer-runner \
  force-sync=$(date +%s) --overwrite
```

1. Wait for a runner pod to register (dispatch any job), THEN revoke the
   old key in the same App settings page. Delete the local `.pem`.

## Old-ISO cleanup (housekeeping, not a credential)

After an ISO bump lands on `main` and `upload-isos` has staged the new ISO
(both automated by `check-iso-updates`), delete the old one:

```bash
govc datastore.ls -ds vsanDatastore 'iso/linux/<os>/<ver>/amd64'
govc datastore.rm -ds vsanDatastore 'iso/linux/<os>/<ver>/amd64/<old-file>.iso'
```

A crashed upload may also leave a `.partial` object next to the ISO —
safe to delete the same way.
