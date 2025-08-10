#!/usr/bin/env bash
set -euo pipefail


# --- Config ------------------------------------------------------------------
VM_PROFILE="default"                         # Colima profile name
SSH_HOST_ALIAS="colima"                      # SSH alias to create/update
ANSIBLE_GROUP="colima_group"                 # Ansible group name
TARGET_USER="mturilli"                       # Linux dev user inside the VM
ANSIBLE_DIR="ansible"                        # Where to write inventory/roles
LOCAL_PUBKEY="${HOME}/.ssh/id_ed25519.pub"   # Your macOS public key
# -----------------------------------------------------------------------------


# --- Helpers -----------------------------------------------------------------
backup_if_exists() {
  local f="$1"
  if [[ -f "$f" ]]; then
    mv "$f" "${f}.bak-$(date +%Y%m%d%H%M%S)"
  fi
}

need() {
  command -v "$1" >/dev/null || { echo "Missing: $1" >&2; exit 1; };
}

normalize() {
  sed 's/"//g' "$1" | awk '{print tolower($1), $2}';
}


# --- Checks ------------------------------------------------------------------
need colima; need awk; need sed; need python3; need ssh; need base64


# --- Steps -------------------------------------------------------------------
# --- 1) Ensure Colima up -----------------------------------------------------
echo "[1/8] Ensuring Colima profile '${VM_PROFILE}' is up..."
colima start --profile "$VM_PROFILE" >/dev/null || true


# --- 2) Parse SSH details ----------------------------------------------------
echo "[2/8] Reading SSH details from 'colima ssh-config'..."
cfg_tmp="$(mktemp)"
colima ssh-config --profile "$VM_PROFILE" > "$cfg_tmp"

SSH_HOSTNAME="$(normalize "$cfg_tmp" | awk '$1=="hostname"{print $2; exit}')"
SSH_PORT="$(normalize "$cfg_tmp" | awk '$1=="port"{print $2; exit}')"
SSH_BOOT_USER="$(normalize "$cfg_tmp" | awk '$1=="user"{print $2; exit}')"
COLIMA_IDENTITY_RAW="$(normalize "$cfg_tmp" | awk '$1=="identityfile"{print $2; exit}')"
rm -f "$cfg_tmp"

if [[ -z "${SSH_HOSTNAME}" || -z "${SSH_PORT}" || -z "${SSH_BOOT_USER}" ]]; then
  echo "❌ Could not parse colima ssh-config (HostName/Port/User)." >&2
  exit 1
fi

echo "  -> Host: ${SSH_HOSTNAME}, Port: ${SSH_PORT}, User: ${SSH_BOOT_USER}"
[[ -n "${COLIMA_IDENTITY_RAW}" ]] && echo "  -> Colima identity: ${COLIMA_IDENTITY_RAW}"


# --- 3) Ensure local key -----------------------------------------------------
echo "[3/8] Ensuring you have a local SSH key (${LOCAL_PUBKEY%*.pub})..."
if [[ ! -f "${LOCAL_PUBKEY}" ]]; then
  ssh-keygen -t ed25519 -N "" -C "${USER}@${HOSTNAME}-mac" -f "${LOCAL_PUBKEY%*.pub}"
fi
LOCAL_PRIVKEY="${LOCAL_PUBKEY%*.pub}"


# --- 4) Bootstrap user/authorized_keys inside VM -----------------------------
echo "[4/8] Bootstrap inside the VM (ensure ${TARGET_USER}, ~/.bashrc, macOS pubkey, sudo+docker groups)..."
# 4/8 — bootstrap inside the VM
PUBKEY_B64="$(base64 < "${LOCAL_PUBKEY}" | tr -d '\n')"

colima ssh --profile "${VM_PROFILE}" -- bash -s -- "${TARGET_USER}" "${PUBKEY_B64}" <<'EOF'
set -euo pipefail

TARGET_USER="$1"
PUBKEY_B64="$2"

# Ensure groups
getent group sudo   >/dev/null || sudo groupadd sudo
getent group docker >/dev/null || sudo groupadd docker

# Ensure user exists; don’t fight if it’s already logged in
if id -u "${TARGET_USER}" >/dev/null 2>&1; then
  sudo usermod -s /bin/bash -aG sudo,docker "${TARGET_USER}" || true
else
  sudo useradd -m -s /bin/bash -G sudo,docker "${TARGET_USER}"
fi

# Resolve actual home from passwd
HOME_DIR="$(getent passwd "${TARGET_USER}" | cut -d: -f6 || true)"
[[ -n "$HOME_DIR" ]] || HOME_DIR="/home/${TARGET_USER}"

# Ensure home and .bashrc exist
sudo install -d -m 0755 -o "${TARGET_USER}" -g "${TARGET_USER}" "${HOME_DIR}"
if [[ ! -f "${HOME_DIR}/.bashrc" ]]; then
  if [[ -f /etc/skel/.bashrc ]]; then
    sudo -u "${TARGET_USER}" cp /etc/skel/.bashrc "${HOME_DIR}/.bashrc"
  else
    sudo -u "${TARGET_USER}" touch "${HOME_DIR}/.bashrc"
  fi
fi

# Install your macOS public key idempotently
TMPKEY="$(mktemp)"
echo "${PUBKEY_B64}" | base64 -d > "${TMPKEY}"
sudo install -d -m 0700 -o "${TARGET_USER}" -g "${TARGET_USER}" "${HOME_DIR}/.ssh"
sudo touch "${HOME_DIR}/.ssh/authorized_keys"
sudo chmod 600 "${HOME_DIR}/.ssh/authorized_keys"
if ! sudo grep -Fxq "$(cat "${TMPKEY}")" "${HOME_DIR}/.ssh/authorized_keys"; then
  sudo bash -c "cat '${TMPKEY}' >> '${HOME_DIR}/.ssh/authorized_keys'"
fi
sudo chown "${TARGET_USER}:${TARGET_USER}" "${HOME_DIR}/.ssh/authorized_keys"
rm -f "${TMPKEY}"

# StrictModes-friendly
sudo chmod 0755 "${HOME_DIR}"

# Optional: passwordless sudo
echo "${TARGET_USER} ALL=(ALL) NOPASSWD:ALL" | sudo tee /etc/sudoers.d/90-${TARGET_USER}-nopasswd >/dev/null
sudo chmod 440 /etc/sudoers.d/90-${TARGET_USER}-nopasswd
EOF


# --- 5) Write SSH alias that uses your macOS key -----------------------------
echo "[5/8] Add/Update SSH alias '${SSH_HOST_ALIAS}'..."
mkdir -p "${HOME}/.ssh"
SSH_CONFIG="${HOME}/.ssh/config"
touch "${SSH_CONFIG}"
if grep -qE "^[[:space:]]*Host[[:space:]]+${SSH_HOST_ALIAS}[[:space:]]*$" "${SSH_CONFIG}"; then
  awk -v tgt="^\\s*Host\\s+${SSH_HOST_ALIAS}\\s*\$" '
    BEGIN {skip=0}
    $0 ~ tgt {skip=1; next}
    skip && $0 ~ /^\s*Host\s+/ {skip=0}
    !skip {print}
  ' "${SSH_CONFIG}" > "${SSH_CONFIG}.tmp" && mv "${SSH_CONFIG}.tmp" "${SSH_CONFIG}"
fi
cat >> "${SSH_CONFIG}" <<EOF

Host ${SSH_HOST_ALIAS}
  HostName ${SSH_HOSTNAME}
  Port ${SSH_PORT}
  User ${TARGET_USER}
  IdentitiesOnly yes
  IdentityFile ${LOCAL_PRIVKEY}
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
  ServerAliveInterval 30
  ServerAliveCountMax 3
EOF


# --- 6) Materialize Ansible from scaffold (always overwrite) -----------------
echo "[6/8] Prepare Ansible project in ${ANSIBLE_DIR}..."
mkdir -p "${ANSIBLE_DIR}"/{group_vars,roles/{base,sysctl,python,direnv,git}/tasks}

# --- inventory.ini ------------------------------------------------------------
backup_if_exists "${ANSIBLE_DIR}/inventory.ini"
cat > "${ANSIBLE_DIR}/inventory.ini" <<EOF
[${ANSIBLE_GROUP}]
${SSH_HOST_ALIAS} ansible_host=${SSH_HOSTNAME} \
                  ansible_port=${SSH_PORT} \
                  ansible_user=${TARGET_USER} \
                  ansible_ssh_private_key_file=${LOCAL_PRIVKEY} \
                  ansible_python_interpreter=/usr/bin/python3
EOF

# --- group_vars --------------------------------------------------------------
backup_if_exists "${ANSIBLE_DIR}/group_vars/${ANSIBLE_GROUP}.yml"
cat > "${ANSIBLE_DIR}/group_vars/${ANSIBLE_GROUP}.yml" <<EOF
linux_user: ${TARGET_USER}
packages_common:
  - git
  - ca-certificates
  - openssh-client
  - build-essential
  - pkg-config
  - python3
  - python3-venv
  - python3-pip
  - python3-dev
  - tmux
  - ripgrep
  - fd-find
  - curl
  - jq
  - docker-compose-plugin
inotify:
  max_user_watches: 524288
  max_user_instances: 512
safe_git_dirs:
  - /Users/${TARGET_USER}/github
  - /Users/${TARGET_USER}/datasets
EOF


# --- site.yml ----------------------------------------------------------------
backup_if_exists "${ANSIBLE_DIR}/site.yml"
cat > "${ANSIBLE_DIR}/site.yml" <<EOF
- hosts: ${ANSIBLE_GROUP}
  become: true
  vars_files:
    - group_vars/${ANSIBLE_GROUP}.yml
  roles:
    - base
    - sysctl
    - python
    - direnv
    - git
EOF


# --- Roles --------------------------------------------------------------------
# --- base/tasks/main.yml ------------------------------------------------------
backup_if_exists "${ANSIBLE_DIR}/roles/base/tasks/main.yml"
cat > "${ANSIBLE_DIR}/roles/base/tasks/main.yml" <<'EOF'
- name: Ensure user exists
  user:
    name: "{{ linux_user }}"
    shell: /bin/bash
    state: present
- name: Add user to sudo and docker
  user:
    name: "{{ linux_user }}"
    groups: ["sudo", "docker"]
    append: true
- name: Install base packages
  apt:
    name: "{{ packages_common }}"
    update_cache: true
    state: present
EOF

# --- sysctl/tasks/main.yml ---------------------------------------------------
backup_if_exists "${ANSIBLE_DIR}/roles/sysctl/tasks/main.yml"
cat > "${ANSIBLE_DIR}/roles/sysctl/tasks/main.yml" <<'EOF'
- name: Bump inotify limits
  copy:
    dest: /etc/sysctl.d/60-inotify.conf
    content: |
      fs.inotify.max_user_watches={{ inotify.max_user_watches }}
      fs.inotify.max_user_instances={{ inotify.max_user_instances }}
- name: Reload sysctl
  command: sysctl --system
EOF

# --- python/tasks/main.yml ---------------------------------------------------
backup_if_exists "${ANSIBLE_DIR}/roles/python/tasks/main.yml"
cat > "${ANSIBLE_DIR}/roles/python/tasks/main.yml" <<'EOF'
- name: Install uv (user scope)
  become: false
  ansible.builtin.shell: |
    set -e
    command -v uv >/dev/null 2>&1 && exit 0
    curl -LsSf https://astral.sh/uv/install.sh | sh
    if ! grep -q 'export PATH="$HOME/.local/bin:$PATH"' ~/.bashrc; then
      echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
    fi
  args:
    executable: /bin/bash
  become_user: "{{ linux_user }}"
EOF

# --- direnv/tasks/main.yml ---------------------------------------------------
backup_if_exists "${ANSIBLE_DIR}/roles/direnv/tasks/main.yml"
cat > "${ANSIBLE_DIR}/roles/direnv/tasks/main.yml" <<'EOF'
- name: Read passwd entry for linux_user
  ansible.builtin.command: getent passwd {{ linux_user }}
  register: pwent
  changed_when: false

- name: Split passwd line into fields
  ansible.builtin.set_fact:
    pw_fields: "{{ (pwent.stdout | string).split(':') }}"

- name: Derive linux_home from fields (index 5) or fallback
  ansible.builtin.set_fact:
    linux_home: "{{ pw_fields[5] | default('/home/' + linux_user, true) }}"

# (Optional) Make sure the home dir exists (usually created already)
- name: Ensure home directory exists
  ansible.builtin.file:
    path: "{{ linux_home }}"
    state: directory
    owner: "{{ linux_user }}"
    group: "{{ linux_user }}"
    mode: "0755"

- name: Install direnv
  ansible.builtin.apt:
    name: direnv
    state: present
    update_cache: yes

- name: Ensure ~/.bashrc exists
  ansible.builtin.file:
    path: "{{ linux_home }}/.bashrc"
    state: touch
    owner: "{{ linux_user }}"
    group: "{{ linux_user }}"
    mode: "0644"

- name: Ensure direnv hook in ~/.bashrc
  ansible.builtin.lineinfile:
    path: "{{ linux_home }}/.bashrc"
    line: 'eval "$(direnv hook bash)"'
    insertafter: EOF
    state: present
    owner: "{{ linux_user }}"
    group: "{{ linux_user }}"
    mode: "0644"

- name: Configure ~/.direnvrc with layout helper
  ansible.builtin.copy:
    dest: "{{ linux_home }}/.direnvrc"
    owner: "{{ linux_user }}"
    group: "{{ linux_user }}"
    mode: "0644"
    content: |
      export DIRENV_LAYOUT_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/direnv/venvs"
      layout_python_venv () {
        layout python python3
        if [ -n "$VIRTUAL_ENV" ] && [ -d "$PWD" ]; then
          ln -sfn "$VIRTUAL_ENV" "$PWD/.venv"
        fi
      }
EOF

# --- git/tasks/main.yml ---------------------------------------------------
backup_if_exists "${ANSIBLE_DIR}/roles/git/tasks/main.yml"
cat > "${ANSIBLE_DIR}/roles/git/tasks/main.yml" <<'EOF'
- name: Mark mounted paths as safe git directories
  become: false
  become_user: "{{ linux_user }}"
  loop: "{{ safe_git_dirs }}"
  command: git config --global --add safe.directory {{ item }}
  changed_when: false
EOF


# --- 7) Create a local Ansible venv -----------------------------------------
echo "[7/8] Create a local Ansible venv..."
cd "${ANSIBLE_DIR}"
python3 -m venv .ansible >/dev/null 2>&1 || true
source .ansible/bin/activate
pip install --upgrade pip >/dev/null
pip install -q ansible



# --- 8) Sanity-checks ------------------------------------------------------
echo "[8/8] Sanity-check SSH and run playbook..."
if ! ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
         -o IdentitiesOnly=yes \
         -p "${SSH_PORT}" -i "${LOCAL_PRIVKEY}" \
         "${TARGET_USER}@${SSH_HOSTNAME}" true 2>/dev/null; then
  echo "❌ Unable to SSH as ${TARGET_USER}@${SSH_HOSTNAME}:${SSH_PORT}" >&2
  exit 1
fi


# --- Playbook -------------------------------------------------------------
ansible-playbook -i inventory.ini site.yml

echo
echo "✅ Done!"
echo "Now you can:"
echo "  • ssh ${SSH_HOST_ALIAS}"
echo "  • VS Code → Remote-SSH → ${SSH_HOST_ALIAS}"