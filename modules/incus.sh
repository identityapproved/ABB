# shellcheck shell=bash

readonly INCUS_BRIDGE="incusbr0"
readonly INCUS_BRIDGE_CIDR="10.77.0.1/24"  # sanitizer:allow
readonly INCUS_POOL="default"
readonly INCUS_FW_ZONE="incus"
readonly DOCKER_DAEMON_JSON="/etc/docker/daemon.json"

ensure_incus_idmap() {
  local file
  for file in /etc/subuid /etc/subgid; do
    if ! grep -q '^root:' "${file}" 2>/dev/null; then
      echo 'root:1000000:1000000000' >> "${file}"
      log_info "Added root id range to ${file} for Incus."
    fi
  done
}

ensure_incus_storage() {
  local driver="dir"
  incus storage show "${INCUS_POOL}" >/dev/null 2>&1 && { log_info "Incus storage pool ${INCUS_POOL} present."; return 0; }
  mkdir -p /var/lib/incus
  [[ "$(findmnt -no FSTYPE --target /var/lib/incus 2>/dev/null)" == "btrfs" ]] && driver="btrfs"
  if incus storage create "${INCUS_POOL}" "${driver}" source="/var/lib/incus/storage-pools/${INCUS_POOL}" >/dev/null; then
    log_info "Created Incus storage pool ${INCUS_POOL} (${driver})."
  else
    log_warn "Failed to create Incus storage pool ${INCUS_POOL}."
    return 1
  fi
}

ensure_incus_network() {
  incus network show "${INCUS_BRIDGE}" >/dev/null 2>&1 && { log_info "Incus network ${INCUS_BRIDGE} present."; return 0; }
  if ip route show to match "${INCUS_BRIDGE_CIDR%/*}" | grep -qv '^default'; then
    log_warn "${INCUS_BRIDGE_CIDR} overlaps an existing route; not creating ${INCUS_BRIDGE}."
    return 1
  fi
  if incus network create "${INCUS_BRIDGE}" ipv4.address="${INCUS_BRIDGE_CIDR}" ipv4.nat=true ipv6.address=none >/dev/null; then
    log_info "Created Incus network ${INCUS_BRIDGE} (${INCUS_BRIDGE_CIDR})."
  else
    log_warn "Failed to create Incus network ${INCUS_BRIDGE}."
    return 1
  fi
}

ensure_incus_profile() {
  local devices
  devices="$(incus profile device list default 2>/dev/null)"
  if ! grep -qx root <<<"${devices}"; then
    incus profile device add default root disk path=/ pool="${INCUS_POOL}" >/dev/null || log_warn "Failed to add root disk to Incus default profile."
  fi
  if ! grep -qx eth0 <<<"${devices}"; then
    incus profile device add default eth0 nic network="${INCUS_BRIDGE}" name=eth0 >/dev/null || log_warn "Failed to add eth0 to Incus default profile."
  fi
}

# Boxes run untrusted code: the bridge gets its own zone (DHCP/DNS to the host only) and one
# policy out to the internet, never the trusted zone (host listeners, tailnet peers).
ensure_incus_firewalld() {
  local zone="${INCUS_FW_ZONE}" default_zone current rule
  command_exists firewall-cmd || return 0
  systemctl is-active --quiet firewalld.service || { log_warn "firewalld inactive; rerun utilities once it runs (${INCUS_BRIDGE} gets no DHCP/DNS until then)."; return 0; }
  default_zone="$(fw_default_zone)"
  if [[ -z "${default_zone}" || "${default_zone}" == "trusted" ]]; then
    log_warn "firewalld default zone is '${default_zone:-unknown}'; refusing to build the ${zone} zone on it."
    return 1
  fi

  if ! fw_zone_exists "${zone}"; then
    firewall-cmd --permanent --new-zone="${zone}" >/dev/null || { log_warn "Failed to create firewalld zone ${zone}."; return 1; }
    log_info "Created firewalld zone ${zone}."
  fi
  firewall-cmd --permanent --zone="${zone}" --add-service=dhcp >/dev/null 2>&1 || true
  firewall-cmd --permanent --zone="${zone}" --add-service=dns >/dev/null 2>&1 || true
  # Docker loads br_netfilter, so box-to-box traffic on the bridge reaches firewalld too.
  firewall-cmd --permanent --zone="${zone}" --remove-forward >/dev/null 2>&1 || true
  # Mirror network-access's sshd reject rules so its lockdown check holds for this zone.
  while IFS= read -r rule; do
    [[ -n "${rule}" ]] || continue
    firewall-cmd --permanent --zone="${zone}" --query-rich-rule="${rule}" >/dev/null 2>&1 ||
      firewall-cmd --permanent --zone="${zone}" --add-rich-rule="${rule}" >/dev/null 2>&1 || true
  done < <(firewall-cmd --permanent --zone="${default_zone}" --list-rich-rules 2>/dev/null)

  current="$(firewall-cmd --permanent --get-zone-of-interface="${INCUS_BRIDGE}" 2>/dev/null || true)"
  if [[ "${current}" != "${zone}" ]]; then
    firewall-cmd --permanent --zone="${zone}" --change-interface="${INCUS_BRIDGE}" >/dev/null ||
      { log_warn "Failed to move ${INCUS_BRIDGE} into zone ${zone}."; return 1; }
    log_info "Moved ${INCUS_BRIDGE} from zone '${current:-none}' to ${zone}."
  fi

  ensure_fw_policy abb-incus-out ACCEPT -1 "${zone}" "${default_zone}" ||
    { log_warn "Failed to create firewalld policy abb-incus-out."; return 1; }
  firewall-cmd --reload >/dev/null 2>&1 || { log_warn "Failed to reload firewalld."; return 1; }
  log_info "${INCUS_BRIDGE}: zone ${zone} (DHCP/DNS to host), abb-incus-out to ${default_zone}."
}

# Unprivileged boxes cannot load modules; wg inside them (and gluetun's kernel wg) needs it on the host.
ensure_incus_wireguard_module() {
  local conf="/etc/modules-load.d/abb-wireguard.conf"
  modinfo wireguard >/dev/null 2>&1 || { log_info "No wireguard kernel module; boxes fall back to userspace wg if any."; return 0; }
  modprobe wireguard 2>/dev/null || log_warn "Failed to load the wireguard kernel module."
  if [[ "$(cat "${conf}" 2>/dev/null)" != "wireguard" ]]; then
    echo wireguard > "${conf}"
    log_info "wireguard kernel module loads at boot (${conf})."
  fi
}

# Docker sets the iptables FORWARD policy to DROP, which blackholes Incus container traffic.
ensure_docker_forward_no_drop() {
  local tmp
  command_exists docker || return 0
  if [[ -f "${DOCKER_DAEMON_JSON}" ]] && jq -e '."ip-forward-no-drop" == true' "${DOCKER_DAEMON_JSON}" >/dev/null 2>&1; then
    log_info "Docker already keeps the FORWARD policy (ip-forward-no-drop)."
    return 0
  fi
  mkdir -p "$(dirname "${DOCKER_DAEMON_JSON}")"
  tmp="$(mktemp)"
  if [[ -s "${DOCKER_DAEMON_JSON}" ]]; then
    jq '. + {"ip-forward-no-drop": true}' "${DOCKER_DAEMON_JSON}" > "${tmp}" || { rm -f "${tmp}"; log_warn "Unable to parse ${DOCKER_DAEMON_JSON}; set ip-forward-no-drop manually."; return 1; }
  else
    printf '{\n  "ip-forward-no-drop": true\n}\n' > "${tmp}"
  fi
  install -m 0644 "${tmp}" "${DOCKER_DAEMON_JSON}"
  rm -f "${tmp}"
  log_warn "Restarting Docker to apply ip-forward-no-drop; running containers restart per their restart policy."
  systemctl restart docker.service || log_warn "Docker restart failed; review 'journalctl -u docker'."
  # A restart does not undo a DROP policy Docker already set.
  command_exists iptables && iptables -P FORWARD ACCEPT || true
  log_info "Docker no longer drops forwarded traffic."
}

install_incus() {
  [[ "${INSTALL_INCUS}" == "true" ]] || return 0
  pacman_install_packages incus
  ensure_incus_idmap
  enable_unit "incus.socket" "Incus socket" || true
  groupadd -f incus-admin >/dev/null 2>&1 || true
  if usermod -aG incus-admin "${NEW_USER}" >/dev/null 2>&1; then
    log_info "Added ${NEW_USER} to incus-admin (takes effect on next login)."
  else
    log_warn "Failed to add ${NEW_USER} to incus-admin."
  fi
  if ! incus info >/dev/null 2>&1; then
    log_warn "Incus daemon not reachable; skipping storage/network/profile setup."
    return 0
  fi
  ensure_incus_storage || true
  ensure_incus_network || true
  ensure_incus_profile
  ensure_incus_firewalld || true
  ensure_incus_wireguard_module
  ensure_docker_forward_no_drop || true
  append_installed_tool "incus"
}
