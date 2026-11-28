# UBNetDef infrastructure dashboards

Two Docker services provide a public website-status page and a private
infrastructure management dashboard. The management hostname uses a branded
Apache/PAM sign-in page backed by authorized Linux accounts and must remain
restricted to the VPN/private network.

## Install

On a clean Debian/Ubuntu application host that can reach the BMC/light-out
network, install the small download prerequisites and run the installer:

```sh
sudo apt-get update
sudo apt-get install -y ca-certificates curl
curl -fsSLo /tmp/noc-setup.sh \
  https://raw.githubusercontent.com/ubnetdef/NOC-Datacenter-Utility/main/deploy/setup.sh
sudo bash /tmp/noc-setup.sh
sudo rm -f /tmp/noc-setup.sh
```

The installer installs Docker Engine 28+ and Compose from Docker's official
Debian/Ubuntu repository, clones the project to
`/opt/noc-datacenter-utility`, and launches the interactive setup wizard. It
refuses repositories whose history still contains the legacy
`Configuration/config.json`; revoke any old webhook and clean the remote history
before installing.

The wizard checks the route to your proxy, derives a default application bind
address, creates missing local configuration files, and asks for:

- Management usernames to authorize. The wizard can create missing Linux
  accounts and prompt you to set their passwords; the web login uses those OS
  credentials.
- The proxy's source IP as seen by the application host (use its private/VPN IP
  when NAT changes the source), plus the application-host IP/interface the
  proxy can reach. It derives a default bind address from the host route.
- Read-only Redfish, SNMP v2c, or IPMI credential profiles. Passwords and
  communities are entered without echo and stored in a root-only file under
  `/etc/noc-datacenter-utility/`; a versioned Docker Swarm secret is mounted
  only in the management container.

To run from an already-cloned checkout, use `sudo bash deploy/setup.sh`.
On setup retries, Apache is started if it is stopped and reloaded if already
running.

The branded sign-in page is backed by PAM and the `noc-admin` group. Successful
logins use an encrypted, secure session cookie that expires after eight hours;
the management pages include a sign-out link.

Enter the profile name printed by the wizard, plus the private BMC IP, in each
device's editor. Never enter device passwords in the UI or commit them.

The management host uses its own Linux routing table to reach BMCs. The
installer does not ask for a sample BMC or test devices; add their IPs and
credential profiles in the dashboard after install. Swarm services use host
networking and are pinned to this application host. SSH is for administering
that host; no SSH tunnel or device-side SSH is used. The wizard does not
configure network interfaces, routes, or firewalls. BMC ports (Redfish HTTPS
443, SNMP UDP 161, and IPMI UDP 623) are separate from the website ports.

Status listens on the selected application-host address at TCP 8080.
Management listens at TCP 8081 through the application host's Apache/PAM
front end; the management container itself remains loopback-only on TCP 8082.
The setup wizard does not ask for an application-host TLS certificate. The
external proxy terminates public TLS and routes to:

- `http://<app-host-ip>:8080` for status.
- `http://<app-host-ip>:8081` for management. Apache/PAM checks both the proxy
  source IP and the authorized OS account; it forwards internally to loopback
  port 8082.

Use a public TLS certificate valid for both hostnames on the external proxy.
Restrict management there to VPN/private clients, preserve `Host` and session
cookies, and apply rate limiting. Restrict application-host ports 8080/8081 at
the host/network firewall to the proxy. Do not expose the management container
or port 8082. Local loopback access is still available to trusted host users and
Docker administrators. The proxy-to-application hop is plain HTTP, so keep it
on a trusted private network and never send it across the public Internet; the
management login password traverses that internal hop.

## Operation

- Status: `https://status.ubnetdef.org`
- Management: `https://management.ubnetdef.org` (encrypted session after Linux-account login)
- Open **Rack designer** from management to add devices, configure ports, and
  edit front/rear rack views.
- Discovery uses read-only Redfish, SNMP v2c, or IPMI against one saved private
  address. Available identity, CPU/memory, drive, PSU, and interface details
  are filled into editable fields; missing data is listed for manual entry.
- Successful discovery enrolls a 30-second heartbeat. UI data refreshes every
  five seconds. Network, hardware, resource, and service alarms clear when
  subsequent checks report recovery; resolved alarms remain in history.
- Telemetry depends on what each vendor/protocol reports. CPU/memory thresholds
  are not invented. SNMP v2c is unencrypted; use it only on a trusted network.
- Catalog drawings are schematic, not guaranteed service-tag-accurate. Confirm
  the actual chassis, drive-bay variant, cable layout, and optional hardware.

## Configuration and data

`Configuration/dashboard.example.json` is copied to ignored local files:
`Configuration/status.json` and `Configuration/management.json`. Keep the
public status file free of device inventory; the setup wizard rejects devices
there. The management UI stores rack inventory in the Docker `rack_data` volume.
Back up this private volume consistently and do not run `docker compose down -v`
unless you intend to delete its data.

Website checks run every 60 seconds by default; device polling runs every 30
seconds; the UI refreshes every five seconds. Configure services in the local
JSON files. Add and maintain physical device inventory in the management UI.

## Update an installed Swarm deployment

Run on the application host from a clean Git branch with an upstream:

```sh
sudo bash deploy/update.sh
```

The script fast-forwards the checkout, rebuilds images, redeploys using the
currently mounted credential secret, forces service restarts, and checks both
local APIs. If it finds a missing/old Apache bind config, it prompts for the
proxy and app-host addresses, updates Apache/PAM and the deployment settings,
then redeploys without rotating device credentials. It does not replace
inventory or dashboard configuration. Keep old versioned secrets until rollback
is no longer needed.

## Uninstall

Review the proposed cleanup first, then run the interactive uninstaller:

```sh
sudo bash deploy/uninstall.sh --dry-run
sudo bash deploy/uninstall.sh
```

Run it on the application host where setup created
`/etc/noc-datacenter-utility/installer-state.json`; without that ownership
manifest, the uninstaller stops without changing anything.

It requires the installer's ownership manifest and removes only the `noc` stack,
unchanged NOC Apache/PAM settings, and images/configuration recorded as created
by setup. It never stops local Compose projects. It asks separately before
deleting installer-created rack data, local configuration, credential files and
secrets, installer-created OS accounts, the cloned checkout, or Docker itself.
Changed or pre-existing files, volumes, secrets, images, accounts, and services
are preserved. Home directories are kept if an installer-created account is
removed.

Docker is removed only when setup recorded it as newly installed or as
pre-existing and empty, the Docker data root is the standard location, and no
Docker containers, services, stacks, volumes, secrets, configs, images, or
custom networks remain. If ownership or data-root location is uncertain, Docker
and its data are preserved. The external reverse proxy, firewall rules, DNS,
and common host prerequisites are not removed.

## Local development

```sh
cp Configuration/dashboard.example.json Configuration/status.json
cp Configuration/dashboard.example.json Configuration/management.json
docker compose up -d --build
```

The local Compose ports bind to loopback (`8080` and `8081`). Compose does not
mount the Swarm credential secret or configure Apache/PAM. Its management
container enables a test-only login (`admin` / `admin`) so the sign-in and
sign-out flow can be exercised locally. These fixed credentials are for local
testing only. The ports are loopback-only by default; never expose this test
deployment publicly or reuse these credentials.

Real device discovery and OS-account authentication require the Linux setup
above. The Swarm production stack does not enable the test credentials.

Run tests with:

```sh
python -m unittest discover -s tests
node --check web/rack.js
node --check web/management.js
```
