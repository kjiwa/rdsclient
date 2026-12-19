# rdsclient

[![CI](https://github.com/kjiwa/rdsclient/actions/workflows/ci.yml/badge.svg)](https://github.com/kjiwa/rdsclient/actions/workflows/ci.yml)

Connect to any RDS or Aurora database with one command. rdsclient discovers databases by tag, detects how to authenticate (IAM, Secrets Manager, or password prompt), launches the right client for the engine in Docker, and connects over SSL (except Oracle) — no stored passwords, no local database clients.

![rdsclient demo](demo/demo.gif)

## Why

Connecting to a database in AWS usually means looking up the endpoint in the console, checking which authentication it uses, generating an IAM token or fetching a secret by hand, and keeping psql, mysql, sqlplus, or sqlcmd installed locally. rdsclient collapses all of that into:

```
$ rdsclient -t Environment=production
Searching for databases with Environment=production...

1. [RDS] standalone-postgres (postgres): standalone-postgres.abc123.us-east-2.rds.amazonaws.com
2. [Cluster] analytics-cluster (aurora-postgresql): analytics-cluster.cluster-abc123.us-east-2.rds.amazonaws.com
3. [Cluster] analytics-cluster (aurora-postgresql): analytics-cluster.cluster-ro-abc123.us-east-2.rds.amazonaws.com
4. [Cluster] multiaz-postgres-cluster (postgres): multiaz-postgres-cluster.cluster-def456.us-east-2.rds.amazonaws.com

Select database (1-4): 2
Found database: analytics-cluster (analytics-cluster.cluster-abc123.us-east-2.rds.amazonaws.com:5432/analytics)
Auto-detecting authentication method...
Generating IAM authentication token...
Connecting to analytics-cluster as admin...
```

With a single match it connects immediately — no prompt.

## Features

- Tag-based discovery with AND logic (`-t Environment=prod -t Application=api`)
- Non-interactive use: `-i` selects a database by index or identifier, `-c SQL` runs one statement and exits
- Authentication auto-detection: IAM → Secrets Manager → interactive password prompt
- Standalone RDS instances, Aurora clusters (reader/writer endpoints), and Multi-AZ DB clusters
- Database clients run in Docker — nothing to install locally
- SSL/TLS on by default (except Oracle)
- Passwords are never stored, logged, or exposed in process argv
- Single POSIX shell script (sh, dash, bash, zsh) depending only on the AWS CLI, jq, and Docker

## Quick Start

Prerequisites: Docker, the AWS CLI, jq, and AWS credentials with the [required permissions](README-rdsclient.md#prerequisites).

Don't have the AWS CLI installed? Install the bundled [awsenv](README-awsenv.md) wrapper scripts and the only prerequisites are Docker and jq — see [Also Included](#also-included).

```bash
git clone https://github.com/kjiwa/rdsclient.git
cd rdsclient

# Run directly
./rdsclient.sh -t Environment=staging

# Or install system-wide (also installs awsenv, ec2client, and AWS CLI wrappers)
sudo ./install.sh -d /usr/local/bin -c bash

# Or per-user, no sudo
./install.sh -d ~/.local/bin -c bash
export PATH="$HOME/.local/bin:$PATH"
```

The [rdsclient reference](README-rdsclient.md) covers options, [supported databases](README-rdsclient.md#supported-databases), [authentication methods](README-rdsclient.md#authentication-methods), and [tag syntax](README-rdsclient.md#tag-filtering).

## Also Included

Two companion tools live in this repo, sharing the same design: single POSIX script, tag-based UX, stub-tested.

- **[awsenv](README-awsenv.md)** — run the AWS CLI (and your own scripts) in Docker with credentials, SSO, TTY handling, and package installation managed for you. Installing its wrapper scripts (`aws`, `aws_completer`, `session-manager-plugin`) leaves Docker and jq as all rdsclient needs on the host.
- **[ec2client](README-ec2client.md)** — connect to EC2 instances via SSM or SSH with the same `-t Tag=Value` filtering and interactive picker as rdsclient, plus `-i` selection and remote commands without a terminal.

## Installation Details

The install script copies all three tools to the target directory without the `.sh` extension, creates AWS CLI wrapper scripts (`aws`, `aws_completer`, `session-manager-plugin`) backed by awsenv, and optionally configures bash or zsh completion.

```bash
sudo ./install.sh -d /usr/local/bin -c bash   # system-wide
./install.sh -d ~/.local/bin -c zsh           # per-user
```

Manual installation of the scripts alone:

```bash
sudo cp rdsclient.sh /usr/local/bin/rdsclient
sudo cp ec2client.sh /usr/local/bin/ec2client
sudo cp awsenv.sh /usr/local/bin/awsenv
sudo chmod +x /usr/local/bin/{rdsclient,ec2client,awsenv}
```

The AWS CLI wrappers come from [install.sh](install.sh). Each follows symlinks to itself and runs the `awsenv` in the wrapper's directory. A symlink must keep the wrapper's name.

For completion, `install.sh -c bash` or `-c zsh` adds the needed lines to `~/.bashrc` or `~/.zshrc`.

To uninstall:

```bash
sudo rm -f /usr/local/bin/{awsenv,ec2client,rdsclient,aws,aws_completer,session-manager-plugin}
```

## Testing

A fixture-based test suite in [tests/](tests/) stubs `aws`, `docker`, `ssh`, and `session-manager-plugin`, so it never touches real AWS accounts or Docker. It also runs shellcheck, shfmt, `dash -n`, and drift checks for shared code and usage text; it needs shellcheck, shfmt, dash, and jq:

```bash
./tests/run.sh
```

Two checks reach the network and stay out of `./tests/run.sh`. `tests/check-images.sh` (Docker, curl, jq) confirms that every image the scripts name resolves without a registry login and that the SQL Server client image builds; CI runs it on every pull request. `tests/check-pins.sh` (gh, jq) compares the go-sqlcmd pin with the latest release. A weekly workflow runs both and tracks what they find in one issue.

In the root scripts, which stay standalone, a non-shell program longer than one line is a `readonly` quoted constant; data reaches it through the language's own parameters, never by shell interpolation. Under `tests/`, such a program has its own file. The one-language CI check does not see inside the constants.

The demo GIF above is generated from the same stub harness — see [demo/](demo/).

## Support & Maintenance

Maintained on a best-effort basis. Issues and PRs are welcome; responses are not guaranteed. Bug reports that follow the issue template are far more likely to be acted on. CI must pass before anything merges.

## License

[MIT](LICENSE)
