# ec2client

Connect to EC2 instances via SSH or SSM. Filter by tags, select interactively, and auto-connect with a single match.

## Features

- Multiple tag-based filtering with AND logic
- Auto-connects with single match
- SSH and SSM connection methods
- Works with private instances (SSM)
- Custom SSM commands
- Non-interactive selection (`-i`) and remote commands without a terminal

## Prerequisites

- **AWS CLI**
- **jq**
- **session-manager-plugin** 1.2.764.0 or later (SSM sessions)
- **SSH client** (`-c ssh`)
- **AWS credentials** with appropriate permissions
  - `ec2:DescribeInstances` for querying instances
  - `ssm:StartSession` and `ssmmessages:OpenDataChannel` (resource `arn:aws:ssm:*:*:session/*`) for SSM connections
  - `ssm:SendCommand` and `ssm:GetCommandInvocation` for non-interactive use

## Usage

```
Usage: ec2client.sh [OPTIONS]

Optional:
  -t TAG=VALUE      Tag filter (can be specified multiple times for AND logic)
  -i INDEX|ID       Select instance by 1-based list index or instance ID
  -c METHOD         Connection method (ssh or ssm, default: ssm)
  -u USER           SSH user (default: ec2-user)
  -k KEYFILE        SSH private key file path
  -A                Forward the SSH agent (-c ssh only)
  -s COMMAND        SSM command to execute (default: sh). When stdin is not a
                    terminal, runs COMMAND as root via SSM send-command, prints
                    its output, and exits with its status
  -h                Show this help message

Environment Variables:
  AWS_PROFILE              AWS profile
  AWS_REGION               AWS region
  AWS_DEFAULT_REGION       AWS region fallback if AWS_REGION not set
  AWS_ACCESS_KEY_ID        AWS access key ID
  AWS_SECRET_ACCESS_KEY    AWS secret access key
  AWS_SESSION_TOKEN        AWS session token for temporary credentials

Profile and region are resolved by the AWS CLI itself from the environment
variables above or from ~/.aws/config; this tool passes no --profile or
--region flags.

Examples:
  ec2client.sh
  ec2client.sh -t Environment=prod
  ec2client.sh -t Environment=prod -t Team=backend
  ec2client.sh -t Environment=prod -i i-0123456789abcdef0
  ec2client.sh -t Name=bastion -c ssh -k ~/.ssh/mykey.pem
  ec2client.sh -t Environment=staging -s "cd; bash -l"
```

## Connection Methods

### SSM (AWS Systems Manager Session Manager)

* Connects to instances **without public IP** addresses.
* Utilizes the AWS Systems Manager (SSM) service and the **SSM Agent** running on the instance.
* Requires the instance to have an **IAM role with the `AmazonSSMManagedInstanceCore` policy**.
* Starts a **POSIX shell** (default is `sh`, configurable with the `-s` flag).
* Requires the **`session-manager-plugin`** to be installed locally (handled automatically by `awsenv`).
* **Ideal for private VPC instances** with no direct internet access.

### SSH (Secure Shell)

* Connects using the standard Secure Shell protocol.
* Requires the instance to have a **public IP address**.
* Requires a **security group rule allowing inbound traffic on TCP Port 22**.
* Forwards the SSH agent only with `-A`.

## Non-interactive use

`-i INDEX|ID` skips the picker. A number selects by the 1-based menu position. Otherwise the value is an instance ID (`i-` followed by hex digits), matched exactly. An out-of-range index or unknown ID is an error.

When `-s` is given and stdin is not a terminal, ec2client does not start a session. It runs COMMAND with `ssm send-command` and the `AWS-RunShellScript` document, prints stdout and stderr, and exits with the remote command's exit status. `session-manager-plugin` is not used. `-s` is rejected with `-c ssh`.

```bash
# Run a command on a selected instance
./ec2client.sh -t Name=web -i 1 -s "df -h" </dev/null

# Select by instance ID
./ec2client.sh -t Environment=prod -i i-0123456789abcdef0 -s "uptime" </dev/null
```

Notes:
- The command runs as root, not `ssm-user`: the SSM Agent runs as root. Any principal allowed to send `AWS-RunShellScript` has root on the instance.
- ec2client waits with `aws ssm wait command-executed`, which polls every 5 seconds for up to 20 checks (about 100 seconds). If the command is still running, ec2client reports its status and prints the `aws ssm get-command-invocation` command to check later.
- `GetCommandInvocation` returns only the first 24,000 characters of stdout and 8,000 of stderr.

## Tag Filtering

`-t` takes the [same syntax as rdsclient](README-rdsclient.md#tag-filtering), with one addition: values **cannot** contain `,`. EC2 filters treat a comma inside a `Values=` field as a list separator (logical OR), which would contradict the exact-match AND semantics of `-t`.

## Examples

### Basic Usage

```
$ ./ec2client.sh -t Environment=production -t Lifecycle=managed
Searching for EC2 instances with 2 tag filters...

1. api-server-01 (i-0123456789abcdef0): 54.123.45.67
2. api-server-02 (i-0fedcba987654321): 54.123.45.68
3. worker-node-01 (i-0a1b2c3d4e5f67890): no-public-ip

Select instance (1-3): 3
Connecting to i-0a1b2c3d4e5f67890 via SSM...
```

### SSM Connection (Default)

```bash
# All running instances
./ec2client.sh

# Single tag filter
./ec2client.sh -t Environment=production

# Multiple tag filters (AND logic)
./ec2client.sh -t Environment=production -t Team=backend
./ec2client.sh -t Name=web -t Role=api -t Region=us-east-1
```

### SSH Connection

```bash
# With key file
./ec2client.sh -t Name=bastion -c ssh -k ~/.ssh/prod.pem

# Different user with multiple tags
./ec2client.sh -t Environment=prod -t Name=ubuntu-server -c ssh -u ubuntu

# Multiple tags for precise selection
./ec2client.sh -t Team=platform -t Role=bastion -t Environment=prod -c ssh
```

### Custom SSM Commands

```bash
# Start bash login shell
./ec2client.sh -t Name=web -s "bash -l"

# Multiple tags with custom command
./ec2client.sh -t Environment=prod -t Role=worker -s "cd /var/log; bash -l"

# Custom profile
./ec2client.sh -t Name=dev -s "cd; bash --rcfile ~/.custom_profile"
```

### Multiple Tag Combinations

```bash
# Value with equals sign
./ec2client.sh -t Team=backend-api -t Config=ssl=enabled

# Spaces in values
./ec2client.sh -t Team=backend-api -t Name='Production Web Server'
```

## Using with awsenv

If awsenv wrapper scripts are installed, ec2client works directly:

```bash
ec2client -t Environment=prod
```

To run ec2client inside an awsenv container (for environments without local AWS CLI), install openssh-clients for SSH support:

```bash
# Connect to EC2 via SSM with awsenv
awsenv ec2client -t Environment=staging

# Connect to EC2 via SSH with awsenv
# Note: For SSH, the key must be mounted into the container as shown below.
awsenv -p openssh-clients -m ~/.ssh/key.pem:/keys/key.pem:ro \
  ec2client -t Name=bastion -c ssh -k /keys/key.pem
```

**Note**: The awsenv image ships jq and session-manager-plugin, so SSM connections need no additional packages. SSH connections require the openssh-clients package.
