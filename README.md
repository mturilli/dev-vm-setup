# dev-vm-setup

A reproducible development VM setup using **Colima** (for macOS) and **Ansible** for provisioning.

This project automates the creation and configuration of a lightweight Linux VM running inside Colima, ready for development work.

---

## Features

- **Colima VM bootstrap** with a dedicated non-root user (`mturilli` by default)
- **SSH key setup** for passwordless login from macOS
- **Base packages** installation
- **Docker & sudo** access for the target user
- **System tuning** (`inotify` limits, etc.)
- **Python tooling** with [uv](https://github.com/astral-sh/uv)
- **direnv** installation and shell integration
- Idempotent **Ansible roles** for repeatable configuration

---

## Requirements

- **macOS** with:
  - [Colima](https://github.com/abiosoft/colima) installed
  - [Docker](https://docs.docker.com/desktop/install/mac/) CLI tools
  - [Ansible](https://www.ansible.com/) installed locally
- A working SSH key (`~/.ssh/id_ed25519`)

---

## Colima configuration

Colima’s configuration is managed via [Chezmoi](https://www.chezmoi.io/)
The config files live in `~/.config/colima` and are tracked in [my Chezmoi dotfiles repo](https://github.com/mturilli/dotfiles).
For compatibility with tools expecting `~/.colima`, a symlink is created.

---

## Usage

```bash
# Start the setup (idempotent)
./setup.sh
```

The script will:
1. Start (or reuse) the Colima profile
2. Retrieve SSH connection details
3. Ensure your SSH key exists
4. Create the VM user, add to `sudo` and `docker` groups
5. Install your macOS public key into the VM
6. Prepare and run the Ansible playbook

---

## SSH Access

Once setup is complete:

```bash
ssh colima
```

This alias is automatically created to connect to the VM.

---

## Customization

You can customize:
- The target user in `setup.sh` (`TARGET_USER`)
- Installed packages in `roles/base/tasks/main.yml`
- System tuning parameters in `roles/sysctl/tasks/main.yml`

---

## Troubleshooting

- If you get `Permission denied (publickey)`:
  - Check `~/.ssh/id_ed25519.pub` exists
  - Ensure it matches the VM’s `~/.ssh/authorized_keys`
- If provisioning fails midway:
  - Stop and delete the VM:
    ```bash
    colima stop && colima delete
    ```
  - Run `./setup.sh` again

---

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE) for details.
