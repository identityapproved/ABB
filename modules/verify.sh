# shellcheck shell=bash

final_verification() {
  log_info "Verification summary:"

  if command_exists pacman; then
    if ! pacman -Q tree tealdeer ripgrep fd zsh bat htop iftop >/dev/null 2>&1; then
      log_warn "One or more core packages are missing. Review pacman output above."
    fi
  fi

  if [[ -n "${PACKAGE_MANAGER}" ]] && command_exists "${PACKAGE_MANAGER}"; then
    if ! run_as_user "${PACKAGE_MANAGER} --version" >/dev/null 2>&1; then
      run_as_user "${PACKAGE_MANAGER} -V" >/dev/null 2>&1 || log_warn "${PACKAGE_MANAGER} version check failed."
    fi
  else
    log_warn "Configured package manager '${PACKAGE_MANAGER:-unset}' not detected on PATH."
  fi

  if run_as_user "command -v pdtm" >/dev/null 2>&1; then
    run_as_user "pdtm --version" >/dev/null 2>&1 || log_warn "pdtm version check failed."
  else
    log_warn "pdtm not detected for ${NEW_USER}."
  fi

  command_exists masscan >/dev/null 2>&1 || log_warn "masscan not detected. Re-run 'abb-setup.sh tools' to install it via pacman."
  if run_as_user "command -v feroxbuster" >/dev/null 2>&1; then
    run_as_user "feroxbuster --version" >/dev/null 2>&1 || true
  else
    log_warn "feroxbuster not detected. Re-run 'abb-setup.sh tools' to install it."
  fi

  command_exists trufflehog >/dev/null 2>&1 || log_warn "trufflehog CLI not detected. Re-run 'abb-setup.sh tools' to install it."

  command_exists amass >/dev/null 2>&1 || log_warn "amass binary not detected. Re-run 'abb-setup.sh tools' or install via pacman."

  if [[ "${USE_MONITORING}" == "true" && "${ENABLE_SYSTEM_MONITORING}" == "true" ]]; then
    command_exists auditctl >/dev/null 2>&1 || log_warn "auditctl not detected despite system monitoring selection."
    if systemd_available && ! systemctl is-active --quiet auditd.service; then
      log_warn "auditd service is not active."
    fi
  fi

  if tailscale_access_mode; then
    if ! command_exists tailscale; then
      log_warn "tailscale not detected despite ${NETWORK_ACCESS_MODE} mode."
    else
      if systemd_available && ! systemctl is-active --quiet tailscaled.service; then
        log_warn "tailscaled service is not active."
      fi
      if [[ "$(wanted_tailscale_ssh)" == "true" ]]; then
        tailscale_runssh_enabled || log_warn "Tailscale SSH is off despite tailscale-ssh mode."
      else
        tailscale_runssh_enabled && log_warn "Tailscale SSH is still on despite tailscale-sshd mode."
      fi
    fi
  fi

  if command_exists sshd; then
    ABB_SSH_PORTS=("${SSH_PORT:-22}")
    [[ "$(sshd_effective_ports | tr '\n' ' ')" == "${SSH_PORT:-22} " ]] || log_warn "sshd listens on $(sshd_effective_ports | tr '\n' ' '), expected ${SSH_PORT:-22}."
    sshd_hardening_is_effective || log_warn "sshd hardening (key-only, no root, AllowUsers ${NEW_USER}, forwarding $(sshd_forwarding_value)) is not fully effective."
    if tailscale_access_mode && [[ "${PUBLIC_SSH_LOCKDOWN}" == "true" ]]; then
      tailscale_lockdown_already_applied || log_warn "Public SSH lockdown expected but SSH is still reachable outside tailscale0."
    fi
  fi

  if [[ "${USE_VPN}" == "true" ]] && command_exists pacman && ! pacman -Q wireguard-tools openresolv openvpn >/dev/null 2>&1; then
    log_warn "VPN packages missing despite USE_VPN=true. Re-run 'abb-setup.sh vpn'."
  fi

  if [[ "${CONTAINER_ENGINE}" == "docker" ]] && command_exists firewall-cmd; then
    local policy
    for policy in abb-docker-out abb-docker-isolate abb-docker-inbound; do
      firewall-cmd --permanent --info-policy="${policy}" >/dev/null 2>&1 ||
        log_warn "firewalld policy ${policy} missing; rerun 'abb-setup.sh utilities'."
    done
    [[ "$(firewall-cmd --permanent --zone=docker --get-target 2>/dev/null)" == "ACCEPT" ]] &&
      log_warn "docker zone target is ACCEPT; containers can reach every host listener."
  fi

  if [[ "${INSTALL_INCUS}" == "true" ]]; then
    if ! command_exists incus; then
      log_warn "incus not detected despite selection."
    else
      systemd_available && ! systemctl is-active --quiet incus.socket && log_warn "incus.socket is not active."
      id -nG "${NEW_USER}" | grep -qw incus-admin || log_warn "${NEW_USER} is not in incus-admin."
      # incus-admin is root-equivalent: it reaches every container as root.
      local m member extra=()
      IFS=, read -ra member <<<"$(getent group incus-admin | cut -d: -f4)"
      for m in "${member[@]}"; do [[ "${m}" == "${NEW_USER}" ]] || extra+=("${m}"); done
      ((${#extra[@]} == 0)) || log_warn "incus-admin has members besides ${NEW_USER} (root-equivalent): ${extra[*]}"
      [[ -z "$(incus config get core.https_address 2>/dev/null)" ]] ||
        log_warn "Incus API listens on the network (core.https_address); unset it to keep it on the local socket."
      if command_exists firewall-cmd; then
        [[ "$(firewall-cmd --permanent --get-zone-of-interface="${INCUS_BRIDGE}" 2>/dev/null)" == "${INCUS_FW_ZONE}" ]] ||
          log_warn "${INCUS_BRIDGE} is not in firewalld zone ${INCUS_FW_ZONE}; rerun 'abb-setup.sh utilities'."
        firewall-cmd --permanent --info-policy=abb-incus-out >/dev/null 2>&1 ||
          log_warn "firewalld policy abb-incus-out missing; containers get no internet."
      fi
      [[ -d /sys/module/wireguard ]] ||
        log_warn "wireguard kernel module not loaded; wg inside Incus containers will fail."
    fi
  fi

  case "${NODE_MANAGER}" in
    fnm)
      run_as_user "command -v fnm" >/dev/null 2>&1 || log_warn "fnm not detected despite selection."
      ;;
    nvm)
      run_as_user "[[ -s ~/.nvm/nvm.sh ]]" >/dev/null 2>&1 || log_warn "nvm directory not found for ${NEW_USER}."
      ;;
  esac

  run_as_user "command -v go >/dev/null 2>&1 && go version" || log_warn "Go runtime not found for ${NEW_USER}"
  run_as_user "pipx list" || log_warn "pipx list failed."

  if [[ -f "${INSTALLED_TRACK_FILE}" ]]; then
    log_info "Installed tools recorded in ${INSTALLED_TRACK_FILE}"
  fi
  log_info "Provisioning log: ${LOG_FILE}"
}

run_task_verify() {
  ensure_user_context
  ensure_package_manager_ready
  final_verification
}
