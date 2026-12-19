# awsenv

Run commands and scripts in Docker with the AWS CLI and session-manager-plugin pre-installed. Handles credentials, mounts directories, and installs packages as needed.

Install its wrapper scripts (`aws`, `aws_completer`, `session-manager-plugin`) to make Docker the only prerequisite on the host. awsenv provides cached package layers, TTY and pager handling, `AWS_*` environment variable forwarding, SSO support, and working-directory mounting.

## Features

- No local AWS CLI installation required
- Automatic AWS credentials handling (files and environment variables)
- AWS SSO authentication support
- Full terminal support (paging, colors, interactive sessions)
- Package caching via Docker image layers
- Custom package installation
- Directory mounting with read-only/read-write control
- Command location and symlink resolution

## Usage

```
Usage: awsenv.sh [OPTIONS] <command> [args...]

Optional:
  -p PACKAGE        Additional package to install (repeatable)
  -f FILE           File containing packages to install (one per line)
  -m MOUNT          Mount path as <local_path>:<docker_dir>[:(ro|rw)]
                    <local_path> may be a directory or a file
                    Default is read-write (rw) if not specified
                    Can be specified multiple times
  -h                Show this help message

Environment Variables:
  AWSENV_TTY            TTY allocation (always|never|auto, default: auto)
  AWSENV_AWS_DIR_MODE   Control AWS directory mount (ro|rw|auto, default: auto)
                        'auto' uses read-write for aws configure and sso
                        commands and for SSO or role profiles
  AWSENV_PWD_MODE       Control current directory mount (rw|ro|off, default: rw)

Examples:
  awsenv.sh aws s3 ls
  awsenv.sh -p vim ./my-script.sh
  awsenv.sh -f packages.txt ./ec2client.sh -t Environment=prod
  awsenv.sh -m $(pwd)/logs:/logs:ro -m /data:/mnt/data:rw ./process.sh
  AWSENV_TTY=never awsenv.sh aws ec2 describe-instances
  awsenv.sh aws configure sso
  awsenv.sh aws configure sso --use-device-code
  AWSENV_AWS_DIR_MODE=rw awsenv.sh aws s3 ls
  AWSENV_PWD_MODE=off awsenv.sh aws --version
```

## Installation

See the [main README](README.md#installation-details) for wrapper script installation.

## How It Works

**Image Caching**: Generates unique Docker images based on package combinations. Images are reused on subsequent runs with the same build recipe.

- Images are named `awsenv-cli:<tag>`, where `<tag>` is a `cksum` checksum of the generated Dockerfile. A change to the base image reference, package list, or build steps builds a new image; new upstream releases are picked up only after the image is removed.
- The build pulls the current base image and fails if session-manager-plugin is older than `SMP_MIN_VERSION` in `awsenv.sh`.
- Superseded images remain until removed: `docker image ls awsenv-cli`, then `docker image rm`.

**AWS Credentials**: Mounts `$HOME/.aws` to `/root/.aws` with automatic read-only/read-write mode detection, and forwards every environment variable whose name starts with `AWS_` (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_REGION`, `AWS_PROFILE`, `AWS_PAGER`, `AWS_ENDPOINT_URL*`, `AWS_CA_BUNDLE`, `AWS_MAX_ATTEMPTS`, `AWS_RETRY_MODE`, `AWS_ROLE_ARN`, `AWS_WEB_IDENTITY_TOKEN_FILE`, etc.) that is set and non-empty. In `auto` mode, `aws configure` and `aws sso login`/`logout` commands, and `aws` commands using an SSO or role profile, receive write access for credential caching.

**Note**: `AWS_CONFIG_FILE`, `AWS_SHARED_CREDENTIALS_FILE`, `AWS_CA_BUNDLE`, and `AWS_WEB_IDENTITY_TOKEN_FILE` hold host filesystem paths. Forwarding the variable does not make the file available inside the container — mount the referenced path explicitly with `-m` (e.g. `-m $AWS_WEB_IDENTITY_TOKEN_FILE:$AWS_WEB_IDENTITY_TOKEN_FILE:ro`) if the command needs it.

**Working Directory**: The current directory is mounted into the container at the same path and set as the working directory, so commands can read and write files relative to `$(pwd)` without an explicit `-m`. Controlled by `AWSENV_PWD_MODE` (`rw` by default, or `ro`/`off`).

**Command Resolution**: Built-in commands (`aws`, `aws_completer`, `session-manager-plugin`) use container versions. Other commands are located on host, symlinks resolved (up to 40 levels), and mounted into container.

**Package Files**: One package per line. `#` at the start of a line or after whitespace begins a comment; blank lines are ignored.

**Terminal Handling**: Standard input is always attached. With `AWSENV_TTY=auto`, a pseudo-TTY is allocated only when stdin and stdout are both terminals, so captured and piped output stays clean and the AWS CLI pager stays off. Set `AWSENV_TTY=never` in scripts whose AWS output must not be paged even when run from a terminal. `TERM`, `COLORTERM`, `COLUMNS`, `LINES`, `PAGER`, `LANG`, and `LC_*` are forwarded.

## Examples

### AWS Commands

```bash
./awsenv.sh aws ec2 describe-instances
./awsenv.sh aws s3 sync s3://bucket ./local
./awsenv.sh aws ssm start-session --target i-1234567890abcdef0
```

### AWS SSO Authentication

```bash
# Interactive browser-based authentication
./awsenv.sh aws configure sso

# Device code authentication (for environments with restricted browser access)
./awsenv.sh aws configure sso --use-device-code

# Re-authenticate existing SSO profile
./awsenv.sh aws sso login --profile my-sso-profile
```

Without `--use-device-code`, `aws configure sso` and `aws sso login` run with `--network host` to receive the browser's OAuth callback. Where Docker does not support host networking, pass `--use-device-code`, which needs no local callback port:

```bash
./awsenv.sh aws configure sso --use-device-code
```

### Local Scripts

```bash
./awsenv.sh ./generate-reports.sh
```

### Package Installation

```bash
# Single package
./awsenv.sh -p jq ./process-data.sh

# Multiple packages
./awsenv.sh -p vim -p htop -p curl ./debug.sh
```

### Package Files

Create `packages.txt`:
```
vim
jq
curl
htop
```

Use with:
```bash
./awsenv.sh -f packages.txt ./deploy.sh
```

### Directory and File Mounting

`-m` accepts either a directory or a single file as `<local_path>`:

```bash
# Read-only
./awsenv.sh -m $(pwd)/config:/config:ro ./process.sh

# Read-write (explicit or default)
./awsenv.sh -m $(pwd)/data:/data:rw ./transform.sh
./awsenv.sh -m $(pwd)/output:/output ./generate.sh

# Multiple mounts
./awsenv.sh -m $(pwd)/input:/input:ro \
            -m $(pwd)/output:/output:rw \
            ./pipeline.sh

# Mounting a single file (e.g. an SSH key for ec2client -c ssh)
./awsenv.sh -m ~/.ssh/key.pem:/keys/key.pem:ro ec2client -t Name=bastion -c ssh -k /keys/key.pem
```

The current directory is already mounted by default (see **Working Directory** above); `-m` is for mounting *other* paths.

### Complex Commands

```bash
# Special characters preserved
aws ssm start-session --target i-123456 \
  --document-name AWS-StartInteractiveCommand \
  --parameters '{"command":["cd /var/log; bash -l"]}'

# Complex queries
aws ec2 describe-instances \
  --query 'Reservations[].Instances[].[InstanceId,State.Name]' \
  --output table
```

## Integration with Other Tools

ec2client and rdsclient work seamlessly when AWS CLI is available, whether via local installation or awsenv wrapper scripts:

```bash
# Direct usage with wrapper scripts installed
ec2client -t Environment=prod -t Team=backend
rdsclient -t Application=api -t Environment=staging

# Or with explicit awsenv.sh
./awsenv.sh ./ec2client.sh -t Environment=prod
./awsenv.sh -p openssh-clients ./ec2client.sh -t Name=bastion -c ssh
```

**Important**: rdsclient cannot be run inside awsenv (`./awsenv.sh ./rdsclient.sh`) as it creates Docker-in-Docker issues. Use wrapper script installation instead.
