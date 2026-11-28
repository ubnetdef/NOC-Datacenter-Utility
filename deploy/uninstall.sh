#!/usr/bin/env bash
set -euo pipefail
umask 077

stack_name="noc"
state_dir="/etc/noc-datacenter-utility"
state_file="${state_dir}/installer-state.json"
apache_site="/etc/apache2/sites-available/noc-dashboard.conf"
pam_service="/etc/pam.d/noc-management"
session_key="/etc/apache2/noc-session-key"
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
dry_run=false

if [[ "${1:-}" == "--dry-run" ]]; then
    dry_run=true
elif [[ $# -ne 0 ]]; then
    echo "Usage: sudo bash deploy/uninstall.sh [--dry-run]" >&2
    exit 2
fi

if [[ "${EUID}" -ne 0 ]]; then
    echo "Run the uninstaller as root: sudo bash deploy/uninstall.sh" >&2
    exit 1
fi

if [[ -L "${state_dir}" || -L "${state_file}" || ! -f "${state_file}" ]]; then
    echo "Cannot verify installer ownership: ${state_file} is missing; no cleanup was performed." >&2
    exit 1
fi
if ! python3 - "${state_file}" "${stack_name}" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as file:
        state = json.load(file)
except (OSError, UnicodeDecodeError, json.JSONDecodeError):
    raise SystemExit(1)
if not isinstance(state, dict) or state.get("format") != 1 or state.get("stack_name") != sys.argv[2]:
    raise SystemExit(1)
PY
then
    echo "Installer ownership state is invalid or belongs to a different stack; no cleanup was performed." >&2
    exit 1
fi
if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "Docker must be installed and running so the NOC stack can be inspected safely." >&2
    exit 1
fi

state_value() {
    local key="$1"
    if [[ ! -f "${state_file}" ]]; then
        return 0
    fi
    python3 - "${state_file}" "${key}" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as file:
    value = json.load(file).get(sys.argv[2])
if isinstance(value, bool):
    print(str(value).lower())
elif value is not None:
    print(value)
PY
}

state_list() {
    local key="$1"
    if [[ ! -f "${state_file}" ]]; then
        return 0
    fi
    python3 - "${state_file}" "${key}" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as file:
    values = json.load(file).get(sys.argv[2], [])
if isinstance(values, list):
    for value in values:
        if isinstance(value, str) and "\n" not in value and "\r" not in value:
            print(value)
PY
}

state_mapping_value() {
    local key="$1"
    local item="$2"
    python3 - "${state_file}" "${key}" "${item}" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as file:
    values = json.load(file).get(sys.argv[2], {})
if isinstance(values, dict):
    value = values.get(sys.argv[3])
    if isinstance(value, str) and "\n" not in value and "\r" not in value:
        print(value)
PY
}

state_mapping_entries() {
    local key="$1"
    python3 - "${state_file}" "${key}" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as file:
    values = json.load(file).get(sys.argv[2], {})
if isinstance(values, dict):
    for name, value in values.items():
        if (isinstance(name, str) and isinstance(value, str)
                and "\n" not in name and "\r" not in name
                and "\n" not in value and "\r" not in value):
            print(f"{name}\t{value}")
PY
}

docker_preexisting="$(state_value docker_preexisting)"
docker_preexisting_resources="$(state_value docker_preexisting_resources)"
docker_installed_by_setup="$(state_value docker_installed_by_setup)"
created_base_image_id="$(state_value created_base_image_id)"
swarm_initialized_by_setup="$(state_value swarm_initialized_by_setup)"
swarm_node_id="$(state_value swarm_node_id)"
swarm_label_created="$(state_value swarm_label_created_by_setup)"
repo_created_by_setup="$(state_value repo_created_by_setup)"
owned_repo_root="$(state_value repo_root)"
apache_site_preexisting="$(state_value apache_site_preexisting)"
apache_site_enabled_preexisting="$(state_value apache_site_enabled_preexisting)"
apache_site_enabled_by_setup="$(state_value apache_site_enabled_by_setup)"
apache_site_backup="$(state_value apache_site_backup)"
pam_service_sha256="$(state_value pam_service_sha256)"
apache_site_sha256="$(state_value apache_site_sha256)"
pam_service_preexisting="$(state_value pam_service_preexisting)"
pam_service_backup="$(state_value pam_service_backup)"
session_key_created="$(state_value session_key_created_by_setup)"
session_key_sha256="$(state_value session_key_sha256)"
created_admin_group="$(state_value created_admin_group)"
mapfile -t created_users < <(state_list created_os_users)
mapfile -t credential_secrets < <(state_list credential_secret_names)
mapfile -t credential_files < <(state_list credential_files)
mapfile -t apache_packages < <(state_list apache_packages_installed_by_setup)

if [[ "${owned_repo_root}" == /* && "${owned_repo_root}" != "/" ]]; then
    repo_root="${owned_repo_root}"
fi

swarm_state="$(docker info --format '{{.Swarm.LocalNodeState}}')"
if [[ "${swarm_state}" == "active" ]]; then
    if [[ "$(docker info --format '{{.Swarm.ControlAvailable}}')" != "true" ]]; then
        echo "Run this uninstaller on a Docker Swarm manager." >&2
        exit 1
    fi
fi

mapfile -t stack_services < <(docker stack services "${stack_name}" --format '{{.Name}}' 2>/dev/null || true)
for service in "${stack_services[@]}"; do
    if [[ "${service}" != "${stack_name}_status" && "${service}" != "${stack_name}_management" ]]; then
        echo "Stack ${stack_name} contains an unrecognized service (${service}); leaving it untouched." >&2
        exit 1
    fi
done

if [[ "${dry_run}" == true ]]; then
    echo "Dry run; no changes will be made."
    printf 'NOC stack: %s (%s service(s))\n' "${stack_name}" "${#stack_services[@]}"
    printf 'Installer-owned Docker: %s; pre-existing resources: %s\n' \
        "${docker_installed_by_setup:-unknown}" "${docker_preexisting_resources:-unknown}"
    printf 'Recorded credential secrets: %s\n' "${#credential_secrets[@]}"
    printf 'Recorded OS accounts: %s\n' "${#created_users[@]}"
    echo "Would remove only the NOC stack, its selected data, and marked NOC host configuration."
    exit 0
fi

echo "This removes the ${stack_name} NOC services and NOC-specific host configuration."
echo "Other Docker stacks, containers, volumes, images, and Linux accounts will be preserved."
read -r -p "Type REMOVE NOC DASHBOARD to continue: " confirmation
if [[ "${confirmation}" != "REMOVE NOC DASHBOARD" ]]; then
    echo "Uninstall cancelled; no changes made."
    exit 0
fi

purge_data=false
read -r -p "Also permanently delete rack inventory, local configs, credentials, and NOC secrets? Type DELETE NOC DATA: " purge_confirmation
if [[ "${purge_confirmation}" == "DELETE NOC DATA" ]]; then
    purge_data=true
fi

if ((${#stack_services[@]})); then
    echo "Removing only the NOC Swarm stack: ${stack_name}"
    docker stack rm "${stack_name}"
    services_removed=false
    for _ in $(seq 1 60); do
        remaining=0
        for service in "${stack_name}_status" "${stack_name}_management"; do
            if docker service inspect "${service}" >/dev/null 2>&1; then
                remaining=1
            fi
        done
        if [[ "${remaining}" -eq 0 ]]; then
            services_removed=true
            break
        fi
        sleep 2
    done
    if [[ "${services_removed}" != true ]]; then
        echo "NOC services are still stopping; leaving volumes, secrets, and host configuration untouched." >&2
        exit 1
    fi
fi

if [[ "${purge_data}" == true ]]; then
    swarm_volume="${stack_name}_rack_data"
    if [[ "${rack_volume_created_by_setup:-false}" == true ]] &&
        docker volume inspect "${swarm_volume}" >/dev/null 2>&1; then
        volume_users="$(docker ps -aq --filter "volume=${swarm_volume}")"
        if [[ -n "${volume_users}" ]]; then
            echo "Keeping ${swarm_volume}; a container still references it." >&2
        else
            service_uses_volume=false
            service_check_failed=false
            while IFS= read -r service; do
                [[ -n "${service}" ]] || continue
                service_mounts="$(docker service inspect "${service}" \
                    --format '{{range .Spec.TaskTemplate.ContainerSpec.Mounts}}{{println .Source}}{{end}}')" ||
                    service_check_failed=true
                if [[ "${service_mounts:-}" == *"${swarm_volume}"* ]]; then
                    while IFS= read -r mount_source; do
                        if [[ "${mount_source}" == "${swarm_volume}" ]]; then
                            service_uses_volume=true
                        fi
                    done <<< "${service_mounts}"
                fi
            done < <(docker service ls --format '{{.Name}}')
            if [[ "${service_check_failed}" == true ]]; then
                echo "Keeping ${swarm_volume}; service references could not be verified." >&2
            elif [[ "${service_uses_volume}" == true ]]; then
                echo "Keeping ${swarm_volume}; a Docker service references it." >&2
            else
                docker volume rm "${swarm_volume}" >/dev/null 2>&1 ||
                    echo "Keeping ${swarm_volume}; Docker reports it is in use."
            fi
        fi
    fi

    declare -A secrets_to_remove=()
    for secret in "${credential_secrets[@]}"; do
        if [[ "${secret}" =~ ^noc-device-credentials(-[A-Za-z0-9_.-]+)?$ ]]; then
            secrets_to_remove["${secret}"]=1
        fi
    done
    for secret in "${!secrets_to_remove[@]}"; do
        if docker secret inspect "${secret}" >/dev/null 2>&1; then
            if ! docker secret rm "${secret}"; then
                echo "Keeping ${secret}; another service still uses it." >&2
            fi
        fi
    done

    for config_name in status.json management.json; do
        config="${repo_root}/Configuration/${config_name}"
        expected_hash="$(state_mapping_value created_dashboard_config_hashes "${config_name}")"
        if [[ -n "${expected_hash}" && -f "${config}" && ! -L "${config}" ]]; then
            current_hash="$(sha256sum "${config}" | awk '{print $1}')"
            if [[ "${current_hash}" == "${expected_hash}" ]]; then
                rm -- "${config}"
            else
                echo "Keeping ${config}; it changed after setup." >&2
            fi
        fi
    done
    for credential_file in "${credential_files[@]}"; do
        case "${credential_file}" in
            "${state_dir}"/noc-device-credentials-*.json)
                if [[ -f "${credential_file}" && ! -L "${credential_file}" ]]; then
                    rm -- "${credential_file}"
                fi
                ;;
            *)
                echo "Skipping unrecognized credential-file path from the installer manifest." >&2
                ;;
        esac
    done
    if [[ -n "${created_base_image_id:-}" ]] &&
        [[ "$(docker image inspect --format '{{.Id}}' python:3.12-slim 2>/dev/null || true)" == "${created_base_image_id}" ]] &&
        [[ -z "$(docker ps -aq --filter ancestor=python:3.12-slim)" ]]; then
        docker image rm python:3.12-slim >/dev/null 2>&1 ||
            echo "Keeping the Python base image; Docker reports it is in use."
    fi

fi

while IFS=$'\t' read -r image image_id; do
    [[ -n "${image}" && -n "${image_id}" ]] || continue
    case "${image}" in
        noc-datacenter-utility-status:latest|noc-datacenter-utility-management:latest) ;;
        *)
            echo "Skipping unrecognized image from the installer manifest: ${image}" >&2
            continue
            ;;
    esac
    if [[ ! "${image_id}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        echo "Skipping invalid image ID from the installer manifest: ${image}" >&2
        continue
    fi
    current_image_id="$(docker image inspect --format '{{.Id}}' "${image}" 2>/dev/null || true)"
    if [[ "${current_image_id}" == "${image_id}" ]]; then
        if [[ -z "$(docker ps -aq --filter "ancestor=${image_id}")" ]]; then
            docker image rm "${image}" >/dev/null 2>&1 ||
                echo "Keeping ${image}; Docker reports it is in use."
        else
            echo "Keeping ${image}; a container still uses the installer-created image."
        fi
    fi
done < <(state_mapping_entries created_app_images)

restore_or_remove_site() {
    if [[ -L "${apache_site}" ]]; then
        echo "Preserving ${apache_site}; it is a symlink." >&2
        return
    fi
    [[ -f "${apache_site}" ]] || return
    current_hash="$(sha256sum "${apache_site}" | awk '{print $1}')"
    if [[ -n "${apache_site_sha256:-}" && "${current_hash}" != "${apache_site_sha256}" ]]; then
        echo "Preserving ${apache_site}; it has changed since setup." >&2
        return
    fi
    managed_noc=false
    if grep -Fq "NOC_PROXY_BINDING_VERSION=1" "${apache_site}" ||
        { grep -Fq "ServerName management.ubnetdef.org" "${apache_site}" &&
          grep -Fq "AuthPAMService noc-management" "${apache_site}" &&
          { grep -Fq "ProxyPass / http://127.0.0.1:8082/" "${apache_site}" ||
            grep -Fq "ProxyPass / http://127.0.0.1:8081/" "${apache_site}"; }; }; then
        managed_noc=true
    fi
    if [[ "${managed_noc}" != true ]]; then
        echo "Preserving ${apache_site}; it does not match the NOC proxy configuration." >&2
        return
    fi
    if [[ -n "${apache_site_backup:-}" &&
          "${apache_site_backup}" == /etc/apache2/sites-available/noc-dashboard.conf.backup-* &&
          -f "${apache_site_backup}" && ! -L "${apache_site_backup}" ]]; then
        cp -p -- "${apache_site_backup}" "${apache_site}"
        if [[ "${apache_site_enabled_preexisting:-false}" != true &&
              -L /etc/apache2/sites-enabled/noc-dashboard.conf ]]; then
            if command -v a2dissite >/dev/null 2>&1; then
                a2dissite noc-dashboard.conf >/dev/null 2>&1 ||
                    echo "The original Apache vhost was restored, but its enabled link could not be removed." >&2
            else
                echo "The original Apache vhost was restored, but its enabled link remains." >&2
            fi
        fi
        echo "Restored the original Apache vhost from its setup backup."
    elif [[ "${apache_site_preexisting:-false}" == true ]]; then
        echo "Preserving ${apache_site}; it predated setup and no safe backup is available." >&2
    else
        if [[ -L /etc/apache2/sites-enabled/noc-dashboard.conf ]]; then
            if ! command -v a2dissite >/dev/null 2>&1 ||
                ! a2dissite noc-dashboard.conf >/dev/null 2>&1; then
                echo "Preserving ${apache_site}; its enabled Apache link could not be removed." >&2
                return
            fi
        fi
        rm -- "${apache_site}"
        echo "Removed the NOC Apache vhost."
    fi
}

restore_or_remove_site

restore_or_remove_deployment_env() {
    deployment_env="${state_dir}/deployment.env"
    if [[ -L "${deployment_env}" ]]; then
        echo "Preserving ${deployment_env}; it is a symlink." >&2
        return
    fi
    [[ -f "${deployment_env}" ]] || return
    current_hash="$(sha256sum "${deployment_env}" | awk '{print $1}')"
    if [[ -z "${deployment_env_sha256:-}" || "${current_hash}" != "${deployment_env_sha256}" ]]; then
        echo "Preserving ${deployment_env}; it has changed since setup." >&2
        return
    fi
    if [[ -n "${deployment_env_backup:-}" &&
          "${deployment_env_backup}" == "${state_dir}"/deployment.env.backup-* &&
          -f "${deployment_env_backup}" && ! -L "${deployment_env_backup}" ]]; then
        cp -p -- "${deployment_env_backup}" "${deployment_env}"
        if [[ "${purge_data}" == true ]]; then
            rm -- "${deployment_env_backup}"
        fi
        echo "Restored the previous deployment settings."
    elif [[ "${deployment_env_preexisting:-false}" == true ]]; then
        echo "Preserving ${deployment_env}; it predates setup and no safe backup is available." >&2
    else
        rm -- "${deployment_env}"
        echo "Removed NOC deployment settings."
    fi
}

restore_or_remove_deployment_env

if [[ -f "${pam_service}" ]]; then
    if [[ -L "${pam_service}" ]]; then
        echo "Preserving ${pam_service}; it is a symlink." >&2
    else
    current_pam_hash="$(sha256sum "${pam_service}" | awk '{print $1}')"
    expected_pam="$(printf '%s\n' \
        'auth       include      common-auth' \
        'account    required     pam_succeed_if.so user ingroup noc-admin' \
        'account    include      common-account')"
    if [[ -n "${pam_service_sha256:-}" && "${current_pam_hash}" != "${pam_service_sha256}" ]]; then
        echo "Preserving ${pam_service}; it has changed since setup." >&2
    elif [[ -n "${pam_service_backup:-}" &&
            "${pam_service_backup}" == /etc/pam.d/noc-management.backup-* &&
            -f "${pam_service_backup}" ]] &&
        cmp -s "${pam_service}" <(printf '%s\n' "${expected_pam}"); then
        cp -p -- "${pam_service_backup}" "${pam_service}"
        echo "Restored the original PAM service file."
    elif cmp -s "${pam_service}" <(printf '%s\n' "${expected_pam}") &&
        [[ "${pam_service_preexisting:-false}" != true ]]; then
        rm -- "${pam_service}"
        echo "Removed the NOC PAM service file."
    else
        echo "Preserving ${pam_service}; it does not match the NOC PAM policy."
    fi
    fi
fi

if [[ "${session_key_created:-false}" == true && -f "${session_key}" && ! -L "${session_key}" ]]; then
    current_session_key_hash="$(sha256sum "${session_key}" | awk '{print $1}')"
    if [[ -z "${session_key_sha256:-}" || "${current_session_key_hash}" == "${session_key_sha256}" ]]; then
        rm -- "${session_key}"
    else
        echo "Preserving ${session_key}; it has changed since setup." >&2
    fi
fi

if [[ "${created_admin_group:-false}" == true && -z "${created_users[*]:-}" ]]; then
    if getent group noc-admin >/dev/null 2>&1 && [[ -z "$(getent group noc-admin | awk -F: '{print $4}')" ]]; then
        groupdel noc-admin
    fi
fi

if ((${#created_users[@]})); then
    printf 'Installer-created OS accounts (home directories will be retained): %s\n' "${created_users[*]}"
    read -r -p "Type DELETE NOC-CREATED USERS to remove these accounts: " users_confirmation
    if [[ "${users_confirmation}" == "DELETE NOC-CREATED USERS" ]]; then
        for user in "${created_users[@]}"; do
            if [[ "${user}" =~ ^[A-Za-z_][A-Za-z0-9_.-]{0,63}\$?$ && "${user}" != "root" ]] &&
                id "${user}" >/dev/null 2>&1; then
                userdel "${user}" || echo "Could not remove OS account ${user}; it may be in use."
            fi
        done
        if [[ "${created_admin_group:-false}" == true ]] &&
            getent group noc-admin >/dev/null 2>&1 &&
            [[ -z "$(getent group noc-admin | awk -F: '{print $4}')" ]]; then
            groupdel noc-admin
        fi
    else
        echo "Keeping installer-created OS accounts."
    fi
fi

if [[ "${swarm_label_created:-false}" == true && -n "${swarm_node_id:-}" &&
      "$(docker info --format '{{.Swarm.LocalNodeState}}')" == "active" ]] &&
    [[ -z "$(docker service ls -q 2>/dev/null || true)" ]]; then
    docker node update --label-rm noc_dashboard "${swarm_node_id}" >/dev/null 2>&1 || true
fi

if [[ "${purge_data}" == true && "${swarm_initialized_by_setup:-false}" == true ]] &&
    [[ -z "$(docker stack ls --format '{{.Name}}' 2>/dev/null | grep -Fxv "${stack_name}" || true)" ]] &&
    [[ -z "$(docker service ls -q 2>/dev/null || true)" ]] &&
    [[ -z "$(docker secret ls -q 2>/dev/null || true)" ]] &&
    [[ -z "$(docker config ls -q 2>/dev/null || true)" ]]; then
    docker swarm leave --force >/dev/null 2>&1 || true
fi

remaining_containers="$(docker ps -aq)"
remaining_services="$(docker service ls -q 2>/dev/null || true)"
remaining_stacks="$(docker stack ls --format '{{.Name}}' 2>/dev/null || true)"
remaining_volumes="$(docker volume ls -q)"
remaining_secrets="$(docker secret ls -q 2>/dev/null || true)"
remaining_configs="$(docker config ls -q 2>/dev/null || true)"
remaining_images="$(docker image ls --format '{{.Repository}}:{{.Tag}}' || true)"
remaining_custom_networks="$(
    docker network ls --format '{{.Name}}' |
        grep -Ev '^(bridge|host|none)$' || true
)"

can_remove_docker=false
docker_removed=false
docker_root="$(docker info --format '{{.DockerRootDir}}')"
if [[ "${docker_installed_by_setup:-false}" == true &&
      "${docker_preexisting:-true}" == false &&
      "${docker_root}" == "/var/lib/docker" ]]; then
    can_remove_docker=true
elif [[ "${docker_preexisting:-unknown}" == true &&
        "${docker_preexisting_resources:-unknown}" == "0" &&
        "${docker_root}" == "/var/lib/docker" ]]; then
    can_remove_docker=true
fi

if [[ "${can_remove_docker}" == true && -z "${remaining_containers}${remaining_services}${remaining_stacks}${remaining_volumes}${remaining_secrets}${remaining_configs}${remaining_images}${remaining_custom_networks}" ]]; then
    read -r -p "Docker has no remaining workloads. Type REMOVE DOCKER ENGINE to uninstall it and its data: " docker_confirmation
    if [[ "${docker_confirmation}" == "REMOVE DOCKER ENGINE" ]]; then
        for unit in docker.socket docker.service; do
            if systemctl is-active --quiet "${unit}" 2>/dev/null; then
                systemctl stop "${unit}"
            fi
            systemctl disable "${unit}" >/dev/null 2>&1 || true
        done
        installed_docker_packages=()
        for package in docker-ce docker-ce-cli docker-ce-rootless-extras docker.io \
            docker-buildx-plugin docker-compose-plugin docker-compose-v2 docker-compose containerd.io; do
            if dpkg-query -W -f='${db:Status-Abbrev}' "${package}" 2>/dev/null | grep -q '^ii'; then
                installed_docker_packages+=("${package}")
            fi
        done
        if ((${#installed_docker_packages[@]})); then
            DEBIAN_FRONTEND=noninteractive apt-get purge -y "${installed_docker_packages[@]}"
        fi
        for data_dir in /var/lib/docker /var/lib/containerd; do
            if [[ -L "${data_dir}" ]]; then
                echo "Preserving ${data_dir}; it is a symlink." >&2
            elif [[ -d "${data_dir}" ]] && mountpoint -q "${data_dir}"; then
                echo "Preserving ${data_dir}; it is a mount point." >&2
            elif [[ -d "${data_dir}" ]]; then
                rm -rf -- "${data_dir}"
            fi
        done
        if [[ -d /etc/docker ]]; then
            rmdir /etc/docker 2>/dev/null ||
                echo "Preserving /etc/docker because it contains host configuration."
        fi
        docker_removed=true
        echo "Removed Docker because it was installer-owned/empty and no other Docker resources remained."
    else
        echo "Keeping Docker."
    fi
else
    echo "Keeping Docker: it pre-existed with other resources, its ownership is unknown, or Docker resources remain."
fi

if ((${#apache_packages[@]})); then
    echo "Apache packages installed by NOC: ${apache_packages[*]}"
    echo "Apache packages are left installed to avoid disrupting other sites or host services."
fi

if [[ "${purge_data}" == true ]]; then
    if [[ "${repo_created_by_setup:-false}" == true &&
          "${owned_repo_root:-}" == "/opt/noc-datacenter-utility" &&
          -d "/opt/noc-datacenter-utility/.git" &&
          ! -L "/opt/noc-datacenter-utility" ]] &&
        ! mountpoint -q "/opt/noc-datacenter-utility"; then
        if [[ -z "$(git -C /opt/noc-datacenter-utility status --porcelain --ignored=matching)" ]]; then
            read -r -p "Type DELETE NOC CHECKOUT to remove /opt/noc-datacenter-utility: " repo_confirmation
            if [[ "${repo_confirmation}" == "DELETE NOC CHECKOUT" ]]; then
                rm -rf -- /opt/noc-datacenter-utility
            fi
        else
            echo "Keeping the checkout because it contains local, untracked, or ignored files."
        fi
    fi
fi

if [[ "${purge_data}" == true ]]; then
    state_cleanup_blocked=false
    for credential_file in "${credential_files[@]}"; do
        if [[ -e "${credential_file}" || -L "${credential_file}" ]]; then
            state_cleanup_blocked=true
        fi
    done
    for config_name in status.json management.json; do
        if [[ -e "${repo_root}/Configuration/${config_name}" ]]; then
            if [[ -n "$(state_mapping_value created_dashboard_config_hashes "${config_name}")" ]]; then
                state_cleanup_blocked=true
            fi
        fi
    done
    if [[ -e "${state_dir}/deployment.env" ]]; then
        state_cleanup_blocked=true
    fi
    if [[ -e "${apache_site}" || -e "${pam_service}" || -e "${session_key}" ]]; then
        state_cleanup_blocked=true
    fi
    for user in "${created_users[@]}"; do
        if id "${user}" >/dev/null 2>&1; then
            state_cleanup_blocked=true
        fi
    done
    if [[ "${repo_created_by_setup:-false}" == true &&
          -d "${owned_repo_root:-/nonexistent}" ]]; then
        state_cleanup_blocked=true
    fi
    if [[ "${docker_removed}" != true ]]; then
        for secret in "${credential_secrets[@]}"; do
            if docker secret inspect "${secret}" >/dev/null 2>&1; then
                state_cleanup_blocked=true
            fi
        done
        if [[ "${rack_volume_created_by_setup:-false}" == true ]] &&
            docker volume inspect "${stack_name}_rack_data" >/dev/null 2>&1; then
            state_cleanup_blocked=true
        fi
        while IFS=$'\t' read -r image image_id; do
            [[ -n "${image}" && -n "${image_id}" ]] || continue
            case "${image}" in
                noc-datacenter-utility-status:latest|noc-datacenter-utility-management:latest) ;;
                *) continue ;;
            esac
            [[ "${image_id}" =~ ^sha256:[0-9a-f]{64}$ ]] || continue
            if [[ "$(docker image inspect --format '{{.Id}}' "${image}" 2>/dev/null || true)" == "${image_id}" ]]; then
                state_cleanup_blocked=true
            fi
        done < <(state_mapping_entries created_app_images)
        if [[ -n "${created_base_image_id:-}" ]] &&
            docker image inspect "${created_base_image_id}" >/dev/null 2>&1; then
            state_cleanup_blocked=true
        fi
        if [[ "${swarm_initialized_by_setup:-false}" == true &&
              "$(docker info --format '{{.Swarm.LocalNodeState}}')" == "active" ]]; then
            state_cleanup_blocked=true
        fi
    fi
    if [[ "${state_cleanup_blocked}" == false ]]; then
        rm -- "${state_file}"
    else
        echo "Keeping ${state_file}; installer-owned or preserved NOC data still exists."
    fi
fi

if [[ -d "${state_dir}" ]]; then
    rmdir "${state_dir}" 2>/dev/null || echo "Kept ${state_dir}; it still contains files/data."
fi

echo "NOC uninstall finished. Review preserved Docker resources and OS accounts above."
