#!/usr/bin/env bash
# Render out/<host>/nocloud/{user-data,meta-data} (subiquity autoinstall) + llama.env from CONFIG.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${CONFIG:-config.env}
set -a; source versions.env; source "$CONFIG"; set +a
[[ -n ${BOOT_DISK_SERIAL}${BOOT_DISK_MODEL} ]] || { echo "BOOT_DISK_SERIAL or BOOT_DISK_MODEL is required (refusing to guess a disk)" >&2; exit 1; }
[[ $NET_MODE == dhcp || -n $NET_MAC ]] || { echo "NET_MODE=static needs NET_MAC" >&2; exit 1; }
SSH_PUBKEY_FILE=$(eval echo "$SSH_PUBKEY_FILE")
[[ -f $SSH_PUBKEY_FILE && $SSH_PUBKEY_FILE == *.pub ]] || { echo "SSH_PUBKEY_FILE must be an existing .pub file" >&2; exit 1; }
O=out/$HOSTNAME; mkdir -p "$O/nocloud"
if [[ -z $PASSWORD ]]; then
  if [[ -f $O/credentials.txt ]]; then PASSWORD=$(sed -n 's/^password: //p' "$O/credentials.txt")
  else PASSWORD=$(openssl rand -base64 12); fi
fi
printf 'host: %s\nuser: %s\npassword: %s\n' "$HOSTNAME" "$USERNAME" "$PASSWORD" > "$O/credentials.txt"; chmod 600 "$O/credentials.txt"
export PW_HASH=$(openssl passwd -6 -salt "$(openssl rand -hex 8)" "$PASSWORD")
export SSH_KEYS=$(grep -v '^\s*$' "$SSH_PUBKEY_FILE")
cat > "$O/llama.env" <<EOT
# /etc/llama/llama.env (generated from $CONFIG)
MODEL_FILE=$MODEL_FILE
MODEL_URL=$MODEL_URL
MODEL_SHA256=$MODEL_SHA256
LLAMA_PORT=$LLAMA_PORT
LLAMA_CTX=$LLAMA_CTX
LLAMA_THREADS=$LLAMA_THREADS
LLAMA_EXTRA_ARGS="$LLAMA_EXTRA_ARGS"
LLAMA_GPU_PCI=$LLAMA_GPU_PCI
NUMA_MEM_POLICY=$NUMA_MEM_POLICY
EOT
python3 - "$O/nocloud/user-data" <<'PY'
import json, os, sys
e = os.environ
match = {}
if e.get("BOOT_DISK_SERIAL"): match["serial"] = e["BOOT_DISK_SERIAL"]
if e.get("BOOT_DISK_MODEL"):  match["model"] = e["BOOT_DISK_MODEL"]
eth = {"all-wired": {"match": {"name": "en*"}, "dhcp4": True, "optional": True}}
if e["NET_MODE"] == "static":
    eth = {"lan0": {"match": {"macaddress": e["NET_MAC"].lower()}, "set-name": "lan0",
                    "dhcp4": False, "addresses": [e["NET_ADDRESS"]],
                    "routes": [{"to": "default", "via": e["NET_GATEWAY"]}],
                    "nameservers": {"addresses": e["NET_DNS"].split()}},
           **eth}
T = "/target"
P = "/cdrom/thumper"
late = [
  f"mkdir -p {T}/opt {T}/etc/llama {T}/var/lib/llama/models",
  f"tar -xzf {P}/llama-thumper.tar.gz -C {T}/opt",
  f"install -m 0755 {P}/files/llama-numa-launch {P}/files/llama-fetch-model {P}/files/thumper-readonly-root {P}/files/thumper-firstboot {T}/usr/local/sbin/",
  f"install -m 0644 {P}/files/llama-server.service {P}/files/thumper-firstboot.service {T}/etc/systemd/system/",
  f"install -m 0644 {P}/llama.env {T}/etc/llama/llama.env",
  f"sh -c 'if [ -f {P}/models/{e['MODEL_FILE']} ]; then cp {P}/models/{e['MODEL_FILE']} {T}/var/lib/llama/models/; fi'",
  "curtin in-target -- useradd --system --home-dir /var/lib/llama --shell /usr/sbin/nologin --groups video,render llama",
  "curtin in-target -- chown -R llama:llama /var/lib/llama",
  f"sh -c 'echo \"{e['USERNAME']} ALL=(ALL) NOPASSWD:ALL\" > {T}/etc/sudoers.d/90-{e['USERNAME']}; chmod 0440 {T}/etc/sudoers.d/90-{e['USERNAME']}'",
  f"sed -i -e 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT={e['GRUB_TIMEOUT']}/' -e 's/^GRUB_TIMEOUT_STYLE=.*/GRUB_TIMEOUT_STYLE=menu/' -e 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT=\"quiet\"/' {T}/etc/default/grub",
  "curtin in-target -- update-grub",
  "curtin in-target -- systemctl set-default multi-user.target",
  "curtin in-target -- systemctl enable nvidia-persistenced.service llama-server.service thumper-firstboot.service",
  "curtin in-target -- sh -c 'apt-get -y purge snapd modemmanager multipath-tools || true'",
  "curtin in-target -- sh -c 'systemctl disable motd-news.timer apport.service || true'",
  # wait-online: any one wired port up is enough (others are optional)
  f"sh -c 'mkdir -p {T}/etc/systemd/system/systemd-networkd-wait-online.service.d && printf \"[Service]\\nExecStart=\\nExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any --timeout=20\\n\" > {T}/etc/systemd/system/systemd-networkd-wait-online.service.d/any.conf'",
]
if e.get("READONLY_ROOT") == "1":
    late.append(f"sh -c 'echo overlayroot=\\\"tmpfs:swap=0,recurse=0\\\" > {T}/etc/overlayroot.local.conf'")
ai = {
  "version": 1,
  "interactive-sections": [],
  "locale": e["LOCALE"],
  "keyboard": {"layout": e["KEYBOARD"]},
  "timezone": e["TIMEZONE"],
  "refresh-installer": {"update": False},
  "source": {"id": "ubuntu-server-minimal", "search_drivers": False},
  "kernel": {"package": "linux-generic"},
  "drivers": {"install": False},
  "codecs": {"install": False},
  "oem": {"install": False},
  "updates": "security",
  "identity": {"hostname": e["HOSTNAME"], "username": e["USERNAME"],
               "realname": e["REALNAME"], "password": e["PW_HASH"]},
  "ssh": {"install-server": True, "allow-pw": False,
          "authorized-keys": e["SSH_KEYS"].splitlines()},
  "network": {"version": 2, "ethernets": eth},
  "storage": {"layout": {"name": "direct", "match": match},
              "swap": {"size": int(e["SWAP_MB"]) * 1024 * 1024}},
  "packages": ["linux-modules-nvidia-%s-generic" % e["NVIDIA_BRANCH"],
               "nvidia-headless-no-dkms-%s" % e["NVIDIA_BRANCH"],
               "nvidia-utils-%s" % e["NVIDIA_BRANCH"],
               "numactl", "libgomp1", "overlayroot", "curl", "pciutils", "smartmontools", "lm-sensors"],
  "late-commands": late,
  "shutdown": "poweroff",
}
with open(sys.argv[1], "w") as f:
    f.write("#cloud-config\n# generated by gen-autoinstall.sh - do not edit\n")
    f.write(json.dumps({"autoinstall": ai}, indent=2) + "\n")
PY
printf 'instance-id: %s-llm\n' "$HOSTNAME" > "$O/nocloud/meta-data"
python3 -c 'import json,sys;t=open(sys.argv[1]).read().split("\n",2)[2];json.loads(t)' "$O/nocloud/user-data"
echo "[autoinstall] $O/nocloud/user-data"
