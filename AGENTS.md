# Repository Guidelines

## Project Structure

This repository contains deployment design documentation and deployment files for self-hosted ExtendDB. `README.md` is the project entry point. `architecture.md` describes the Ubuntu 24.04 deployment using rootless Podman, SQLite, and Cloudflare Tunnel. It contains configuration examples, initial setup and deployment steps, a scheduled backup procedure, and an acceptance checklist.

The repository places `extenddb-app.container`, `extenddb-cloudflared.container`, and `extenddb-app.network` under `quadlet/`. Quadlet manages both services from the first start. The backup user service and timer also live under `quadlet/` and use the `extenddb-` prefix. The backup script lives under `backup/`. The required root `Makefile` is the entry point for deployment and routine operations. Keep runtime data under `/home/svc-extenddb/extenddb/` on the deployment host.

## Development and Validation

Run `make help` from the repository root on the VPS as the management user. Use sections 5, 9, and 10 of `architecture.md` for setup, deployment, and backup.

- Use `make prepare`, `make secrets`, and `make init` for a fresh deployment.
- Use `make deploy` to install and start the Quadlet services. Check them with `make status` and `make logs`.
- Use `make backup-enable` to install the scheduled backup, and `make backup` to run it manually.

## Style and Configuration

ユーザーへの応答は、作業中の進捗報告と最終回答を含め、原則として日本語で書く。

Write architecture updates in Japanese to match the existing document. Use fenced code blocks with language tags, and consistent service names such as `extenddb` and `cloudflared`. Keep the Makefile, Quadlet definitions, and backup files aligned when changing image tags or mount paths.

Use `example.com` placeholders in examples. Keep credentials, tunnel tokens, private keys, and SQLite data outside Git. Preserve TLS certificate verification and SigV4 authentication in connection examples.

## Testing

Use section 11 of `architecture.md` for manual acceptance. For connection changes, check both valid and rejected requests. `aws --profile extenddb dynamodb list-tables` is a smoke test after the client tunnel is configured. For storage changes, verify data persists after restarting the Quadlet-managed ExtendDB service. Verify that the scheduled job captures SQLite and `extenddb.toml` in the same backup generation and that both can be restored. Keep Podman secrets outside the scheduled backup.

## Commits and Pull Requests

Git history contains only the initial commit. Use short, imperative subjects. In pull requests, summarize the affected deployment steps, link related issues when available, and record which acceptance checks were run and which remain pending.
