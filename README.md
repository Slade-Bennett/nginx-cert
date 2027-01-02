<p align="center">
  <img src="assets/banner.png" alt="Nginx Cert: HTTPS for your home lab, from your own CA" width="100%">
</p>

<p align="center">
  <a href="nginx-cert.sh"><img src="https://img.shields.io/badge/dynamic/regex?url=https%3A%2F%2Fraw.githubusercontent.com%2FSlade-Bennett%2Fnginx-cert%2Fmain%2Fnginx-cert.sh&search=%5EVERSION%3D%22(%5B0-9.%5D%2B)%22&replace=%241&flags=m&label=version&labelColor=2b3034&color=237a3a" alt="Current version"></a>
  <img src="https://img.shields.io/badge/for-Nginx%20%7C%20OpenSSL-237a3a?labelColor=2b3034" alt="For Nginx and OpenSSL">
  <a href="https://github.com/Slade-Bennett/nginx-cert/actions/workflows/tests.yml"><img src="https://img.shields.io/github/actions/workflow/status/Slade-Bennett/nginx-cert/tests.yml?branch=main&label=tests&labelColor=2b3034" alt="Tests status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/Slade-Bennett/nginx-cert?labelColor=2b3034&color=237a3a" alt="License"></a>
</p>

Nginx Cert gives the services in your home lab a proper name and HTTPS, without browser warnings. One command creates a certificate signed by your own certificate authority (CA), sets up Nginx to pass visitors on to the service, and can renew it all by itself.

## Install

Run this as root on the server that runs Nginx:

```bash
curl -fsSL https://raw.githubusercontent.com/Slade-Bennett/nginx-cert/main/nginx-cert.sh -o /usr/local/bin/nginx-cert && chmod +x /usr/local/bin/nginx-cert
```

To update to a newer version, run it again. Your sites and settings are kept.

You need Nginx with the `sites-available` and `sites-enabled` folders that Debian and Ubuntu use, OpenSSL, and [your own CA](#creating-a-ca).

<p align="center">
  <img src="assets/demo.gif" alt="nginx-cert setting up one site, then a list of sites, then showing all certificates" width="820">
</p>

## Setting up a site

Give it the name you want to type in the browser, and where the service runs:

```bash
nginx-cert uptimekuma.lan 10.0.0.50:3001
```

Then point `uptimekuma.lan` at the **Nginx server** in your DNS, such as Pi-hole. Don't point it at the service itself.

Services that already use HTTPS, such as Proxmox, need `https://` in front:

```bash
nginx-cert pve.lan https://10.0.0.10:8006
```

Add extra names or IP addresses with `--san`:

```bash
nginx-cert nextcloud.lan 10.0.0.52:80 --san cloud.lan,files.lan
```

Run `nginx-cert` without anything else and it asks you for each part.

> [!TIP]
> Names that end in `.local` can be slow or fail on Apple devices and Linux, which reserve them for something else. Use `.lan` or `.home.arpa`.

## Setting up many sites at once

Put them in a text file, one per line: the name, the target, and any extra names.

```
# name           target                    extra names
uptimekuma.lan   10.0.0.50:3001
nextcloud.lan    10.0.0.52:80             cloud.lan,files.lan
pve.lan          https://10.0.0.10:8006
```

```bash
nginx-cert --file sites.txt --dry-run    # show what it would do
nginx-cert --file sites.txt
```

The whole file is checked before anything changes. Sites that already exist are skipped, so you can add a line and run it again.

## Renewing

```bash
nginx-cert --list            # every certificate and when it expires
nginx-cert --renew           # renew the ones that expire within 30 days
nginx-cert --schedule        # check for that every day
```

Your Nginx configs are never touched by a renewal, so changes you made there are safe.

> [!NOTE]
> Upgrading from version 2? Run `nginx-cert --renew` once. It replaces the older certificates, which iPhones and Macs reject.

### When your CA is about to expire

No certificate works after its CA expires, so `nginx-cert` warns you well ahead. To give the CA a new end date:

```bash
nginx-cert --renew-ca
```

It keeps the same key, so your sites keep working. Before the old end date, install the new `/etc/local-ca/rootCA.crt` on every device that trusts your CA. Both work until then.

## All options

| Option | What it does |
|---|---|
| `--san <names>` | Extra names or IP addresses for a site, separated by commas |
| `-f`, `--file <list>` | Sets up every site in a file. `-` reads from another command |
| `-l`, `--list` | Shows every certificate and when it expires |
| `--renew [name...]` | Renews what is about to expire, or the sites you name |
| `--renew-ca` | Gives the CA a new end date |
| `--schedule [on\|off\|status]` | Checks for certificates to renew every day |
| `-n`, `--dry-run` | Shows what would happen, changes nothing |
| `-y`, `--yes` | Doesn't ask, also when that replaces an existing site |
| `-V`, `--version` | Shows the version |
| `-h`, `--help` | Shows the help |

`-d <name>` and `-p <target>` from version 2 still work.

## If something goes wrong

Every run is all or nothing. If Nginx rejects the result, the disk fills up, or you press Ctrl+C, everything goes back to how it was. If the server loses power halfway, the next run puts things back first.

When you replace a site, its old Nginx config is saved in `/var/backups/nginx-cert`.

<details>
<summary><b>"Your Nginx config already has a problem"</b></summary>

Something else in your Nginx setup is broken, so nothing was changed. The message shows the file. If it is a site you no longer need, turn it off and try again:

```bash
rm /etc/nginx/sites-enabled/broken.lan
```

</details>

<details>
<summary><b>The browser still shows a warning</b></summary>

The device doesn't trust your CA yet. Install `/etc/local-ca/rootCA.crt` on it. Firefox may need it added separately, under **Settings > Privacy & Security > Certificates**.

</details>

<details>
<summary><b>"502 Bad Gateway"</b></summary>

Nginx works, but the service doesn't answer. Check the address and port, and whether the service needs `https://` in front.

</details>

<details>
<summary><b>An IP address shows another site's certificate</b></summary>

Browsers don't tell Nginx which site they want when you open an IP address, so it shows the first one. Add `default_server` to the `listen 443` line of the site that should answer.

</details>

## Creating a CA

Do this once. The key it creates can sign a certificate for any website, so keep it private.

```bash
mkdir -p /etc/local-ca/private && chmod 700 /etc/local-ca/private
openssl req -x509 -newkey rsa:4096 -nodes -sha256 -days 3650 -subj "/CN=Homelab CA" \
  -keyout /etc/local-ca/private/rootCA.key -out /etc/local-ca/rootCA.crt
```

Then install `/etc/local-ca/rootCA.crt` on every device that should trust your sites. Never copy the `.key` file anywhere.

If the key is ever stolen, remove the CA from all your devices, create a new one with these commands, install that, and run `nginx-cert --renew`. It replaces every certificate the old CA signed.

## Settings

The defaults suit most home labs. To change one, put it in `/etc/nginx-cert.conf`:

```bash
ORG="Slade Services"
DAYS_VALID=365
```

<details>
<summary><b>All settings</b></summary>

| Setting | Default | What it sets |
|---|---|---|
| `ORG`, `STATE`, `COUNTRY` | `Homelab`, `Homelab`, `US` | The owner shown in each certificate |
| `DAYS_VALID` | `825` | Days a certificate lasts. 825 is the most Apple devices accept |
| `RENEW_DAYS` | `30` | Renew when fewer days than this are left |
| `CA_DAYS` | `3650` | Days the CA lasts after `--renew-ca` |
| `KEY_TYPE` | `ec` | `ec`, or `rsa` for very old devices |
| `MAX_UPLOAD` | `0` | Largest upload, such as `500m` or `10g`. `0` is no limit |
| `HSTS` | `yes` | Tells browsers to only use HTTPS for a site |
| `CA_DIR` | `/etc/local-ca` | Where the CA and certificates are |
| `SITES_AVAILABLE`, `SITES_ENABLED` | `/etc/nginx/sites-available`, `/etc/nginx/sites-enabled` | Where Nginx keeps its sites |

Upload limit and HSTS apply to sites you set up from then on.

</details>

## Removing a site

```bash
rm /etc/nginx/sites-enabled/old.lan /etc/nginx/sites-available/old.lan
rm -r /etc/local-ca/issued/old.lan
nginx -t && systemctl reload nginx
```

## Uninstall

```bash
nginx-cert --schedule off
rm /usr/local/bin/nginx-cert
rm -rf /etc/nginx-cert.conf /var/lib/nginx-cert /var/backups/nginx-cert
```

Your sites and certificates keep working until they expire.

## Development

The tests use the real OpenSSL and stand-ins for Nginx and systemd, in temporary folders. They need no root and change nothing on your machine. You need [Bats](https://github.com/bats-core/bats-core) and `shellcheck`.

```bash
shellcheck nginx-cert.sh tests/mocks/*
bats tests/
```

GitHub Actions runs the same checks on every push, and the `Jenkinsfile` runs them in my home lab.
