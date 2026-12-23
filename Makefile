.DEFAULT_GOAL := help

service_user := svc-extenddb
service_home := /home/$(service_user)
base := $(service_home)/extenddb
backup_reader := $(shell id -u)
service_uid = $$(id -u $(service_user))
quadlet_dir = /etc/containers/systemd/users/$(service_uid)
user_unit_dir := $(service_home)/.config/systemd/user

podman = sudo -H -u $(service_user) /bin/sh -c 'cd "$$1" && shift && exec "$$@"' sh \
  "$(service_home)" env XDG_RUNTIME_DIR=/run/user/$(service_uid) podman
systemctl = sudo systemctl --user --machine=$(service_user)@.host
extenddb_image = $(shell sed -n 's/^Image=//p' quadlet/extenddb-app.container)
services := extenddb-app.service extenddb-cloudflared.service

ORIGIN_CA_FILE ?= origin-ca-ecc.pem
export TLS_CERT TLS_KEY TUNNEL_TOKEN_FILE ORIGIN_CA_FILE

.PHONY: help create-user prepare download-origin-ca secrets init edit-config deploy status stop restart logs rotate-tls backup-enable backup-disable backup

help:
	@printf '%s\n' \
	  'make create-user    Create the service user if it does not exist' \
	  'make prepare        Enable linger and prepare data directories' \
	  'make download-origin-ca  Download and install the Cloudflare Origin ECC root CA' \
	  'make secrets        Register missing Podman secrets from TLS_CERT, TLS_KEY, TUNNEL_TOKEN_FILE' \
	  'make init           Initialize a new SQLite deployment' \
	  'make edit-config    Edit the generated ExtendDB config' \
	  'make deploy         Install Quadlet units and start or restart services' \
	  'make status         Check service and container status' \
	  'make stop           Stop both services' \
	  'make restart        Reload installed Quadlet definitions and restart both services' \
	  'make logs           Show recent logs from both containers' \
	  'make rotate-tls     Replace the Origin CA pair from TLS_CERT and TLS_KEY, then restart ExtendDB' \
	  'make backup-enable  Install the backup job, run it once, and enable its timer' \
	  'make backup-disable Stop and disable the backup timer' \
	  'make backup         Run the installed backup job now'

create-user:
	@if ! getent passwd $(service_user) >/dev/null; then \
	  sudo useradd --create-home --home-dir $(service_home) \
	    --user-group --shell /usr/sbin/nologin $(service_user); \
	fi
	id $(service_user)

prepare:
	sudo loginctl enable-linger $(service_user)
	sudo systemctl start user@$(service_uid).service
	sudo install -d -o $(service_user) -g $(service_user) -m 0700 $(base) $(base)/data
	$(podman) unshare mkdir -p -m 0700 $(base)/data/config $(base)/data/sqlite
	$(podman) unshare chown 65532:65532 $(base)/data/config $(base)/data/sqlite

download-origin-ca:
	@set -eu; \
	test -n "$$ORIGIN_CA_FILE"; \
	test ! -d "$$ORIGIN_CA_FILE"; \
	temp=$$(mktemp -- "$$ORIGIN_CA_FILE.XXXXXX"); \
	trap 'rm -f -- "$$temp"' EXIT; \
	curl --fail --silent --show-error --location --proto '=https' \
	  --output "$$temp" https://developers.cloudflare.com/ssl/static/origin_ca_ecc_root.pem; \
	openssl x509 -in "$$temp" -noout; \
	mv -- "$$temp" "$$ORIGIN_CA_FILE"; \
	sudo install -o root -g root -m 0644 -- "$$ORIGIN_CA_FILE" "$(base)/data/config/origin-ca-ecc.pem"; \
	printf 'Installed Cloudflare Origin ECC root CA at %s\n' "$(base)/data/config/origin-ca-ecc.pem"

# Podman 4.9 requires a pipe when reading secret data from stdin.
secrets rotate-tls: SHELL := /bin/bash

secrets:
	@set -euo pipefail; \
	for file in "$$TLS_CERT" "$$TLS_KEY" "$$TUNNEL_TOKEN_FILE"; do \
	  case "$$file" in /*) ;; *) printf '%s\n' 'Set TLS_CERT, TLS_KEY and TUNNEL_TOKEN_FILE to absolute paths.' >&2; exit 1;; esac; \
	  test -f "$$file" && test -r "$$file" && test -s "$$file" || { printf 'Unreadable or empty secret file: %s\n' "$$file" >&2; exit 1; }; \
	done; \
	set -- extenddb_tls_cert "$$TLS_CERT" extenddb_tls_key "$$TLS_KEY" extenddb_tunnel_token "$$TUNNEL_TOKEN_FILE"; \
	while [ "$$#" -gt 0 ]; do \
	  if ! $(podman) secret inspect "$$1" >/dev/null 2>&1; then \
	    cat -- "$$2" | $(podman) secret create --driver=file "$$1" -; \
	  fi; \
	  shift 2; \
	done
	$(podman) secret ls

init: quadlet/extenddb-app.container
	@sudo test ! -e $(base)/data/config/extenddb.toml -a ! -e $(base)/data/sqlite/extenddb.sqlite || { printf '%s\n' 'Existing config or database found. Initialization stopped.' >&2; exit 1; }
	$(podman) run --rm --network=none \
	  -v $(base)/data/config:/var/lib/extenddb \
	  -v $(base)/data/sqlite:/var/lib/extenddb-sqlite \
	  --secret extenddb_tls_cert,type=mount,target=/var/lib/extenddb/.extenddb/tls/cert.pem,uid=65532,gid=65532,mode=0444 \
	  --secret extenddb_tls_key,type=mount,target=/var/lib/extenddb/.extenddb/tls/key.pem,uid=65532,gid=65532,mode=0400 \
	  $(extenddb_image) init --backend sqlite --bind-addr 0.0.0.0 \
	  --sqlite-path /var/lib/extenddb-sqlite/extenddb.sqlite
	sudo sed -i '/^\[server\]$$/,/^\[/s/^# region = "us-east-1"/region = "ap-northeast-1"/' \
	  $(base)/data/config/extenddb.toml
	@sudo grep -q '^region = "ap-northeast-1"' $(base)/data/config/extenddb.toml

edit-config:
	sudoedit $(base)/data/config/extenddb.toml

deploy: quadlet/extenddb-app.network quadlet/extenddb-app.container quadlet/extenddb-cloudflared.container
	sudo test -s $(base)/data/config/extenddb.toml -a -s $(base)/data/sqlite/extenddb.sqlite
	$(podman) secret inspect extenddb_tls_cert extenddb_tls_key extenddb_tunnel_token >/dev/null
	sudo install -d -o root -g root -m 0755 $(quadlet_dir)
	sudo install -C -o root -g root -m 0644 \
	  quadlet/extenddb-app.network quadlet/extenddb-app.container quadlet/extenddb-cloudflared.container $(quadlet_dir)/
	$(systemctl) daemon-reload
	$(systemctl) restart $(services)
	$(systemctl) --no-pager status $(services)

status:
	$(systemctl) --no-pager status $(services)
	$(podman) ps

stop:
	$(systemctl) stop $(services)

restart:
	$(systemctl) daemon-reload
	$(systemctl) restart $(services)

logs:
	$(podman) logs --tail 100 extenddb
	$(podman) logs --tail 100 extenddb-cloudflared

rotate-tls:
	@set -euo pipefail; \
	for file in "$$TLS_CERT" "$$TLS_KEY"; do \
	  case "$$file" in /*) ;; *) printf '%s\n' 'Set TLS_CERT and TLS_KEY to absolute paths.' >&2; exit 1;; esac; \
	  test -f "$$file" && test -r "$$file" && test -s "$$file" || { printf 'Unreadable or empty TLS file: %s\n' "$$file" >&2; exit 1; }; \
	done; \
	umask 077; \
	work=$$(mktemp -d); \
	trap 'rm -f -- "$$work/cert.pem" "$$work/key.pem"; rmdir -- "$$work"' EXIT; \
	openssl x509 -in "$$TLS_CERT" -checkend 0 -noout; \
	cert_public=$$(openssl x509 -in "$$TLS_CERT" -pubkey -noout); \
	key_public=$$(openssl pkey -in "$$TLS_KEY" -passin pass: -pubout); \
	test "$$cert_public" = "$$key_public" || { printf '%s\n' 'TLS certificate and private key do not match.' >&2; exit 1; }; \
	$(podman) secret inspect --showsecret --format '{{.SecretData}}' extenddb_tls_cert > "$$work/cert.pem"; \
	$(podman) secret inspect --showsecret --format '{{.SecretData}}' extenddb_tls_key > "$$work/key.pem"; \
	openssl x509 -in "$$work/cert.pem" -noout; \
	openssl pkey -in "$$work/key.pem" -passin pass: -noout; \
	restart_attempted=no; \
	if cat -- "$$TLS_CERT" | $(podman) secret create --replace --driver=file extenddb_tls_cert - >/dev/null \
	    && cat -- "$$TLS_KEY" | $(podman) secret create --replace --driver=file extenddb_tls_key - >/dev/null; then \
	  restart_attempted=yes; \
	  if $(systemctl) restart extenddb-app.service; then exit 0; fi; \
	fi; \
	printf '%s\n' 'TLS rotation failed. Restoring the previous secrets.' >&2; \
	restored=yes; \
	cat -- "$$work/cert.pem" | $(podman) secret create --replace --driver=file extenddb_tls_cert - >/dev/null || restored=no; \
	cat -- "$$work/key.pem" | $(podman) secret create --replace --driver=file extenddb_tls_key - >/dev/null || restored=no; \
	if [ "$$restored" = yes ] && [ "$$restart_attempted" = yes ]; then \
	  $(systemctl) restart extenddb-app.service || restored=no; \
	fi; \
	if [ "$$restored" = no ]; then printf '%s\n' 'Automatic rollback failed. Restore both secrets from the previous PEM files.' >&2; fi; \
	exit 1

backup-enable: backup/backup.sh quadlet/extenddb-backup.service quadlet/extenddb-backup.timer
	@test -x /usr/bin/sqlite3 && test -x /usr/bin/setfacl || { echo 'Run: sudo apt install sqlite3 acl' >&2; exit 1; }
	@test "$(backup_reader)" -gt 0 || { echo 'Run make backup-enable without sudo' >&2; exit 1; }
	sudo -H -u $(service_user) setfacl -m u:$(backup_reader):--x $(service_home) $(base) $(base)/data
	sudo -H -u $(service_user) /bin/sh -s -- $(backup_reader) --grant-existing < backup/backup.sh
	sudo install -o root -g root -m 0644 backup/backup.sh $(base)/backup.sh
	sudo -H -u $(service_user) mkdir -p $(user_unit_dir)
	sed 's/@READER_UID@/$(backup_reader)/g' quadlet/extenddb-backup.service | sudo -H -u $(service_user) tee $(user_unit_dir)/extenddb-backup.service >/dev/null
	sudo -H -u $(service_user) tee $(user_unit_dir)/extenddb-backup.timer < quadlet/extenddb-backup.timer >/dev/null
	$(systemctl) daemon-reload
	$(systemctl) start extenddb-backup.service
	$(systemctl) enable --now extenddb-backup.timer
	$(systemctl) list-timers extenddb-backup.timer

backup-disable:
	$(systemctl) disable --now extenddb-backup.timer

backup:
	$(systemctl) start extenddb-backup.service
