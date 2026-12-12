# kitchen-ec2

[![Gem Version](https://badge.fury.io/rb/kitchen-ec2.svg)](https://badge.fury.io/rb/kitchen-ec2)
[![Test](https://github.com/test-kitchen/kitchen-ec2/actions/workflows/lint.yml/badge.svg)](https://github.com/test-kitchen/kitchen-ec2/actions/workflows/lint.yml)

A [Test Kitchen](https://kitchen.ci/) driver that creates and destroys [Amazon EC2](https://aws.amazon.com/ec2/) instances, so you can test your cookbooks and infrastructure code on real AWS machines. It uses the [AWS SDK for Ruby](https://docs.aws.amazon.com/sdk-for-ruby/v3/api/) to talk to EC2.

The driver applies sensible defaults wherever it can: if you only specify a platform, it will find a suitable AMI, pick a free-tier instance type, create a security group, and manage an SSH key for you.

> This documentation uses [Cinc Workstation](https://cinc.sh/) and the `cinc` commands throughout. Everything here works identically with Chef Workstation — see [Using with Chef](#using-with-chef).

## Requirements

- Ruby 4.0 or later
- An [AWS account](https://aws.amazon.com/) and credentials
- The [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/installing.html), which is the easiest way to configure those credentials

There are no other system requirements. The IAM user or role you use needs, at
minimum, permission to manage the lifecycle of an EC2 instance, plus any other
components your `kitchen.yml` touches (security groups, key pairs, dedicated
hosts). The managed policy `arn:aws:iam::aws:policy/AmazonEC2FullAccess` is a
permissive starting point; tailor a tighter one to your own requirements.

> **Cost warning:** this driver launches real, billable EC2 instances. Always
> run `cinc kitchen destroy` when you are finished, and check the EC2 console if
> a run fails partway through.

## Installation

This driver ships as part of [Cinc Workstation](https://cinc.sh/start/workstation/). If you have Cinc Workstation installed, there is nothing else to install.

To install it into a standalone Ruby:

```sh
gem install kitchen-ec2
```

Or with Bundler, add it to your `Gemfile`:

```ruby
gem "kitchen-ec2"
```

...then run `bundle install`.

## Authentication

Credentials are never set in `kitchen.yml`. The driver hands resolution to the
AWS SDK's standard credential chain, so anything the AWS CLI can authenticate
with works here too:

- The standard `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and
  `AWS_SESSION_TOKEN` environment variables
- A profile in the shared credentials file, named with
  `shared_credentials_profile` or `AWS_PROFILE`
- An instance profile or container role, when running on AWS

Naming a profile explicitly takes precedence over the environment variables;
with no profile named, the environment variables win.

The simplest setup is to run the AWS CLI configuration wizard once:

```sh
aws configure
```

There are no `aws_access_key_id`, `aws_secret_access_key` or
`aws_session_token` driver options. They were removed, and setting one now
stops the run:

```text
aws_access_key_id is no longer a valid config option, please use
ENV['AWS_ACCESS_KEY_ID'] or ~/.aws/credentials.
```

Use the environment or a profile instead.

## Quick Start

Because the driver defaults so much, a working `kitchen.yml` can be very small:

```yaml
---
driver:
  name: ec2

provisioner:
  name: cinc_infra

verifier:
  name: cinc_auditor

platforms:
  - name: ubuntu-22.04
  - name: amazon-2023

suites:
  - name: default
    run_list:
      - recipe[my_cookbook::default]
```

Then run the full test cycle:

```sh
cinc kitchen test
```

Or step through it:

```sh
cinc kitchen create    # launch the EC2 instance
cinc kitchen converge  # apply your cookbook
cinc kitchen verify    # run your tests
cinc kitchen destroy   # terminate the instance
```

## What the driver does for you

If you do not specify them, the driver will:

- **Find an AMI** matching the platform name, searching the official owner for that distribution
- **Pick an instance type**, defaulting to the free-tier `t3.micro` for HVM images, or `t4g.micro` for arm64 ones
- **Create a security group** in the target VPC allowing inbound access on the transport's port, deleted on `destroy`
- **Create an SSH key pair**, deleted on `destroy`
- **Tag the instance** with `created-by: test-kitchen`

Set the corresponding options below to take control of any of these.

## Configuration

All options below are set under the `driver:` key in `kitchen.yml`.

### Credentials and region

| Option | Default | Description |
| --- | --- | --- |
| `region` | `$AWS_REGION`, else `"us-east-1"` | AWS region to launch in. |
| `availability_zone` | *AWS chooses* | Availability zone. A bare letter such as `a` is expanded against `region`, so `a` becomes `us-east-1a`. |
| `shared_credentials_profile` | `$AWS_PROFILE` | Named profile in the shared AWS credentials file. |
| `http_proxy` | `$HTTPS_PROXY`, else `$HTTP_PROXY` | Proxy used for AWS API calls. |
| `ssl_verify_peer` | `true` | Verify TLS certificates on AWS API calls. |
| `retry_limit` | `3` | Number of times the AWS SDK retries a failed API call. |

### Image

| Option | Default | Description |
| --- | --- | --- |
| `image_id` | *searched from platform* | Exact AMI ID to launch. Skips image search entirely. |
| `image_search` | `nil` | Hash of EC2 image filters used to find an AMI, overriding the platform's built-in search. |

Either the platform name must be one the driver knows how to search for, or you
must set `image_id` or `image_search`.

The login user is detected from the platform, so it usually does not need
setting. To override it, set it on the **transport**, not the driver:

```yaml
transport:
  username: ec2-user
```

`driver.username` was removed; setting it stops the run with an error pointing
at `transport.username`.

### Instance

| Option | Default | Description |
| --- | --- | --- |
| `instance_type` | `"t3.micro"`, or `"t4g.micro"` for an arm64 image (HVM) | EC2 instance type. |
| `ebs_optimized` | `false` | Launch as EBS-optimized. |
| `delete_on_termination` | `true` | Delete the root volume when the instance terminates. |
| `block_device_mappings` | *from AMI* | Array of block device mapping hashes, for sizing the root volume or attaching extra volumes. |
| `iam_profile_name` | `nil` | Name of an IAM instance profile to attach. |
| `user_data` | *unset* | User data for the instance, given as a string or a path to a file. |
| `tags` | `{"created-by" => "test-kitchen"}` | Tags applied to the instance. |
| `tenancy` | `"default"` | Instance tenancy: `default`, `dedicated`, or `host`. |
| `instance_initiated_shutdown_behavior` | `nil` | `stop` or `terminate`, when the guest itself shuts down. |
| `metadata_options` | *AWS default* | Hash configuring the instance metadata service, e.g. to require IMDSv2. |
| `licenses` | *unset* | Array of `{license_configuration_arn: ...}` hashes for License Manager. |
| `placement` | *unset* | Hash of placement options: `affinity`, `availability_zone`, `group_id`, `group_name`, `host_id`, `host_resource_group_arn`, `partition_number`, `tenancy`. |

### Networking

| Option | Default | Description |
| --- | --- | --- |
| `subnet_id` | *default VPC subnet* | Subnet to launch into. |
| `subnet_filter` | `nil` | Hash (or array of hashes) of filters used to find a subnet, instead of naming one. |
| `security_group_ids` | *created automatically* | Array of security group IDs to attach. |
| `security_group_filter` | `nil` | Hash (or array of hashes) of filters used to find security groups. |
| `security_group_cidr_ip` | `"0.0.0.0/0"` | CIDR allowed inbound on the auto-created security group. Narrow this on shared accounts. |
| `associate_public_ip` | *subnet default* | Assign a public IP address. |
| `associate_ipv6` | `nil` | Assign an IPv6 address. |
| `private_ip_address` | `nil` | Specific private IP to assign. |
| `interface` | *auto* | Which address to connect to: `dns`, `public`, `private`, or `private_dns`. |
| `elastic_network_interface_id` | `nil` | ID of an existing ENI to attach after creation. |
| `network_interface_count` | `nil` | Number of network interfaces to create at launch, rather than attaching an existing one after creation. Additional interfaces inherit the primary interface's subnet and security groups, with no public IP. Must be a whole number of 1 or more. |
| `network_interfaces` | `nil` | Array of override hashes, one per interface beyond the primary, for cases `network_interface_count` can't cover (e.g. a specific subnet or private IP per interface). Sets the interface count itself, so `network_interface_count` may be omitted; if both are set they must agree (count = entries + 1). |
| `elastic_ip` | `false` | At the top level, names the primary interface's Elastic IP; inside a `network_interfaces` entry, that interface's own. `true` allocates and releases one for you; a String (allocation ID or public IP) associates an existing one and leaves it alone on destroy. Never inherited by an interface that did not ask for one. AWS will not auto-assign a public IP (`associate_public_ip`) to any interface once more than one is present, so this is how a multi-interface instance gets one at all. |

### SSH key

| Option | Default | Description |
| --- | --- | --- |
| `aws_ssh_key_id` | `$AWS_SSH_KEY_ID` | Name of an existing EC2 key pair. If unset, a temporary key pair is created and deleted on destroy. |
| `aws_ssh_key_type` | `"rsa"` | Key type used when creating a temporary key pair, `rsa` or `ed25519`. |

### Spot instances

| Option | Default | Description |
| --- | --- | --- |
| `spot_price` | `nil` | Maximum spot price. Set to `on-demand` to bid the on-demand price. Enables a spot request. |
| `spot_wait` | `60` | Seconds to wait for a spot request to be fulfilled. |
| `block_duration_minutes` | `nil` | Duration for a fixed-duration spot instance, in minutes. |

### Dedicated hosts

| Option | Default | Description |
| --- | --- | --- |
| `allocate_dedicated_host` | `false` | Allocate a dedicated host before launching. |
| `deallocate_dedicated_host` | `false` | Release the dedicated host on destroy. |

#### macOS

The `macos` platform resolves Amazon's Mac AMIs, which run only on dedicated
Mac hosts. Both an instance type and a dedicated host are required, and neither
is defaulted for you, because a Mac host has a **24-hour minimum allocation**
and bills for the whole of it:

```yaml
platforms:
  - name: macos
    driver:
      instance_type: mac2.metal   # mac1.metal for the x86_64 images
      availability_zone: us-east-1a
      tenancy: host
      allocate_dedicated_host: true
      deallocate_dedicated_host: true
```

Append an architecture to select between the Apple silicon and Intel images:
`macos-arm64` (the default, `mac2.metal`) or `macos-x86_64` (`mac1.metal`).

### Connectivity

For a full explanation of Session Manager, including its IAM requirements and why you might prefer it, see [docs/ssm-session-manager.md](docs/ssm-session-manager.md).

| Option | Default | Description |
| --- | --- | --- |
| `use_ssm_session_manager` | `false` | Connect through AWS Systems Manager Session Manager instead of opening SSH or RDP ports. |
| `ssm_session_manager_document_name` | `nil` | SSM document to use for the session. |
| `use_instance_connect` | `false` | Use EC2 Instance Connect to push a temporary SSH key. |
| `instance_connect_endpoint_id` | `nil` | EC2 Instance Connect Endpoint ID, for reaching instances with no public IP. |
| `instance_connect_max_tunnel_duration` | `3600` | Maximum tunnel duration in seconds for Instance Connect. |

### Waiting and retries

| Option | Default | Description |
| --- | --- | --- |
| `retryable_tries` | `60` | Number of times to poll for the instance to become ready. |
| `retryable_sleep` | `5` | Seconds between readiness polls. |
| `skip_cost_warning` | `false` | Suppress the warning printed about incurring AWS charges. |

## Transport options

The driver supports three ways of reaching an instance:

- **SSH / WinRM** (default) — traditional network access, requiring an open port
- **EC2 Instance Connect** — temporary SSH keys pushed through the AWS API, optionally via an endpoint so no public IP is needed
- **SSM Session Manager** — access through Systems Manager, with no inbound ports at all and full session auditing

Session Manager is documented in detail in [docs/ssm-session-manager.md](docs/ssm-session-manager.md).

## Examples

### Pinning the AMI and instance type

```yaml
driver:
  name: ec2
  region: us-west-2
  image_id: ami-0abcdef1234567890
  instance_type: m6i.large
```

### Searching for an AMI

```yaml
driver:
  name: ec2
  region: us-west-2
  image_search:
    owner-id: "099720109477"
    name: "ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"
```

### Launching into a specific VPC subnet

```yaml
driver:
  name: ec2
  region: us-west-2
  subnet_id: subnet-0abcdef1234567890
  security_group_ids:
    - sg-0abcdef1234567890
  associate_public_ip: true
```

### Launching with a second network interface

A second interface, in the same subnet and security groups as the primary
one, with no public IP:

```yaml
driver:
  name: ec2
  region: us-west-2
  network_interface_count: 2
```

For a second interface in a specific subnet, or with its own private IP,
override just that one interface instead:

```yaml
driver:
  name: ec2
  region: us-west-2
  network_interfaces:
    - subnet_id: subnet-0abcdef1234567890
      private_ip_address: 10.0.2.5
```

A second interface means AWS will not auto-assign a public IP to either one
(see `associate_public_ip` above), so if the transport needs to reach the
instance and the subnet has no NAT/VPN path out, the primary interface needs
an Elastic IP instead:

```yaml
driver:
  name: ec2
  region: us-west-2
  elastic_ip: true
  network_interface_count: 2
```

That allocates a fresh address and releases it again on destroy. To reuse a
specific, already-allocated address instead -- and leave it alone when the
instance is destroyed -- name it directly, by allocation ID or public IP:

```yaml
driver:
  name: ec2
  region: us-west-2
  elastic_ip: eipalloc-0123456789abcdef0
  network_interface_count: 2
```

If EC2 loses the response to an association request for a borrowed Elastic IP,
`kitchen destroy` reports the allocation, interface and observed association
IDs when ownership is uncertain. Check those IDs against your AWS records.
After manually reconciling the association, remove its matching allocation and
interface pair from `pending_elastic_ip_associations` in the instance's Kitchen
state file and rerun destroy.

`elastic_ip` works the same way inside a `network_interfaces` entry, to put
the address on an additional interface instead of the primary one:

```yaml
driver:
  name: ec2
  region: us-west-2
  network_interfaces:
    - elastic_ip: true
```

### Finding the subnet by tag instead of naming it

```yaml
driver:
  name: ec2
  region: us-west-2
  subnet_filter:
    tag: Environment
    value: test
```

### Resizing the root volume

```yaml
driver:
  name: ec2
  block_device_mappings:
    - device_name: /dev/sda1
      ebs:
        volume_type: gp3
        volume_size: 50
        delete_on_termination: true
```

### Spot instances

```yaml
driver:
  name: ec2
  instance_type: m6i.large
  spot_price: on-demand
  spot_wait: 120
```

### No inbound ports, via Session Manager

```yaml
driver:
  name: ec2
  use_ssm_session_manager: true
  iam_profile_name: kitchen-ssm-instance-profile
  associate_public_ip: false
```

### Requiring IMDSv2

```yaml
driver:
  name: ec2
  metadata_options:
    http_tokens: required
    http_put_response_hop_limit: 1
    instance_metadata_tags: enabled
```

### Tagging for cost tracking

```yaml
driver:
  name: ec2
  tags:
    created-by: test-kitchen
    owner: platform-team
    cost-center: "1234"
```

### Checking whether instances are still running

`kitchen list` reports the last action Test Kitchen took, which is not the same
as what is still running in EC2. `--live` asks EC2 instead:

```sh
cinc kitchen list --live
```

```text
Instance             Driver  ...  Last Action  Last Error  Live Status
default-ubuntu-2404  Ec2     ...  Created      <None>      running
```

The two columns disagreeing is the point: an instance terminated in the
console, reaped by an account policy, or orphaned by a run that was killed
part-way through still leaves a state file saying `Created`. Those show as
`terminated` or `not_found`, and `kitchen destroy` clears the stale state.

`stopped` counts as live — the instance still exists, still bills for its EBS
volumes, and still needs a `destroy`.

Add `--probe` to also open a transport connection, and `--json` for the full
report including the instance ID and the time EC2 was asked:

```sh
cinc kitchen list --live --json
```

Both flags require Test Kitchen 4.

### Windows platforms not named `windows-*`

Test Kitchen infers a platform's `shell_type` from its **name**, not from `os_type`.
A Windows platform whose name does not begin with `windows` is treated as a Bourne
shell host, and the run fails partway through converge with a message that points
nowhere near the cause, such as `Cannot create ... because a file or directory with
the same name already exists`.

Set `shell_type` explicitly whenever the name does not start with `windows`:

```yaml
platforms:
  - name: tr-windows-2016
    os_type: windows
    shell_type: powershell
    driver:
      image_id: ami-0123456789abcdef0
```

The driver checks for this before launching anything and stops with an explanation,
so you are not billed for an instance that cannot converge.

## Using with Chef

This driver is not tied to Cinc. The examples above use Cinc Workstation and the `cinc_infra` provisioner, but the driver works exactly the same with [Chef Workstation](https://www.chef.io/downloads/tools/workstation) — run `kitchen` instead of `cinc kitchen`, and use `chef_infra` instead of `cinc_infra`:

```yaml
provisioner:
  name: chef_infra

verifier:
  name: inspec
```

No driver configuration changes are needed.

## Export a provisioned instance as a private AMI

Use `kitchen publish INSTANCE` after verifying an instance, or
`kitchen build INSTANCE` to recreate, verify, publish, and clean up in one
command. With Test Kitchen 4.2.1, use `kitchen package INSTANCE` to export a
provisioned instance.

Use a Linux HVM instance with the EC2 cloud-init datasource, support for
cloud-init identity reset, and an SSH key login with passwordless sudo. The
instance must be on-demand with default tenancy, one EBS root disk, one VPC
network interface, and no instance store.

```yaml
driver:
  name: ec2
  ami_export:
    name: app-image-v1
    description: Application release image
    timeout: 1800
```

Choose the source through the driver's usual platform search, `image_search`,
or `image_id`. The standard platform searches use their publisher filters
for Ubuntu, Amazon Linux, RHEL and other supported platforms. Export reads the
AMI of the actual instance. STS and Inspector use the same AWS session as
EC2, including the driver's AWS profile, Region and connection settings.

Set an explicit AMI name that is unused in the account and Region.
`description` is optional EC2 metadata and may be up to 255 characters.
The copy uses the source subnet, security groups and existing on-disk SSH
access. It
launches without source user data or an instance profile. Keep the source
reachable over SSH so Kitchen can check it after a restart. You can connect
through an EC2 Instance Connect Endpoint. Session Manager transport requires
an instance profile on the copy and is unsupported for AMI export.

Kitchen verifies that the SSH session reached the disposable copy before it
changes the guest. It removes standard OpenSSH authorisation files under
`/home` and `/root` and host keys under `/etc/ssh`, resets machine identity,
and cleans cloud-init's instance state. The base image must regenerate host
keys and install the supplied launch key on first boot. Use
`cleanup` to remove build-only packages and files from the copy. The exporter
detects the guest's package manager before sending its cleanup command. It
supports dpkg (Debian and Ubuntu), RPM
(including Amazon Linux, Fedora, RHEL and SUSE), APK (Alpine), and pacman
(Arch). The Linux guest still needs to meet the AMI export requirements above.

```yaml
driver:
  name: ec2
  ami_export:
    name: app-image-v1
    cleanup:
      packages: [cinc]
      paths:
        - /var/tmp/kitchen-build
        - /etc/cinc
```

Package and path lists default to empty. Use package names as recorded by the
guest's package manager. APK also removes dependencies that are no longer
needed. Keep runtime packages and files out of these lists. Include any
additional build credentials and files your project creates, and verify the
application on a fresh instance from the published AMI.
Use a new AMI name when changing cleanup for an image that already exists.

Kitchen tags the resources it creates so it can identify them during retries
and cleanup. Override any of these defaults under `ownership_tags` to match
your account's tag conventions and IAM policy. Tag keys and role values
must be distinct within their respective groups and cannot contain wildcard
characters.

```yaml
driver:
  name: ec2
  ami_export:
    name: app-image-v1
    ownership_tags:
      export_id_key: "test-kitchen:export-id"
      role_key: "test-kitchen:export-role"
      artifact: artifact
      source_copy: source-copy
      lock: lock
```

The driver shuts the prepared copy down before taking its image. It restarts
a running source once EC2 has started its root snapshot and leaves a stopped
source stopped.

The export identity needs EC2 describes for instances, instance types,
subnets, images, snapshots, volumes and key pairs. Allow `StopInstances`
and `StartInstances` for source restoration, `RunInstances` and
`TerminateInstances` for the copy, and `CreateImage`, `CreateTags`,
`DeregisterImage`, `DeleteSnapshot`, and `DeleteVolume` for image creation
and copy cleanup. The export also creates and deletes a uniquely named EC2
key pair as an account-and-Region source lock. Its private key is discarded.
The caller identity is checked with STS. If the root disk is encrypted, the
same KMS key must permit the snapshot, copy volume and launch operations,
including any grant required by EBS. The permissions needed to boot a fresh
instance apply independently to the consumer.

Kitchen prints the AMI ID and an `aws ec2 describe-images` command when EC2
acknowledges the image. It waits for availability and cleanup before reporting
the AMI ready. Use the exact ID as `driver.image_id` with a fresh EC2 key pair.
Set `transport.username` explicitly if the custom AMI name does not identify
the actual platform.
The AMI and its backing snapshot remain in the account after destroying the
source. Retire the image through EC2 and remove backing snapshots after
checking whether another AMI still uses them.

If publication fails during `kitchen build`, retry with `kitchen publish INSTANCE`
on the retained verified source. Repeating `build` replaces the source and
selects a different journal. Run `kitchen destroy INSTANCE` after success.
For a standalone export, repeat the original publish or package command.
Keep the name, description, ownership tags and cleanup settings unchanged.

If EC2 may have accepted a capture, a running source can remain stopped
until Kitchen confirms the root snapshot. Resume promptly. If snapshot
ownership changes, check the recorded ID and restore the original tags
only after verifying ownership. A copy that may have booted since preparation
cannot be used for a new capture. Kitchen reconciles a submitted image
request by its original name and ID. If the request remains uncertain, check
EC2 before intervening. If an older export is still waiting for
guest preparation, use the driver version that started it to recover it.
Keep the export journal under
`.kitchen/ec2-exports/` alongside the project. If an export failed
definitively, request another attempt with a new name. Keep the journal
while recovery is pending. It identifies the resources that Kitchen can
safely reconcile and the source lock it can release.

## Scan a published AMI with Amazon Inspector

Enable the post-publish hook under `driver.ami_export`. The setting defaults
to `false`. It applies to `kitchen publish` and the publish step in
`kitchen build` on Test Kitchen versions that provide those commands.

```yaml
driver:
  name: ec2
  ami_export:
    name: app-image-v1
    inspector_scan: true
```

Kitchen starts one on-demand scan of the finished private AMI and waits up to
30 minutes for it to succeed. On success it reports the scan ID and how to
open the findings. Finding severity is for the caller to evaluate before
sharing the AMI. A failed or incomplete scan fails the publish command and
leaves the private AMI available for investigation. Keep the export journal
and retry the same publish to resume an in-progress scan without requesting
another one. Amazon Inspector charges per scan.

For a requested scan, the journal stays in `scanning` until Inspector reports
success. A rejected scan records `scan_failed`. Only `ready` signals handoff.
For older journals, check `inspector_scan_complete` before relying on a
previously recorded `ready` value when a scan was requested.

The AWS identity used by the driver needs `inspector2:StartOnDemandScan`
and `inspector2:GetOnDemandScanStatus`. The start API also checks
`iam:CreateServiceLinkedRole` for `ami.inspector2.amazonaws.com`, including
when the AMI Inspector service-linked role already exists. Use
`ec2:GetImageFindings` to read findings.
The AMI and its backing snapshots must be owned by the caller's account.
See [Amazon Inspector on-demand AMI scans](https://docs.aws.amazon.com/inspector/latest/user/machine-image-on-demand.html).

## Contributing

Bug reports and pull requests are welcome on [GitHub](https://github.com/test-kitchen/kitchen-ec2). See [CONTRIBUTING.md](CONTRIBUTING.md) for development setup, how to run the tests, and the release process.

## License

Licensed under the Apache License, Version 2.0. See [LICENSE](https://github.com/test-kitchen/kitchen-ec2/blob/main/LICENSE) for details.

### AMI release status

With a version of Test Kitchen that provides `kitchen publish status`, inspect an
AMI after sharing it:

```sh
kitchen publish status default-ubuntu --artifact-id=ami-0123456789abcdef0
```

The report uses the driver's configured AWS profile and region. It reads
EC2 image metadata, launch permissions, and findings, plus Inspector
on-demand scan history. It groups findings by the packages Inspector
identifies and links to CVE records for follow-up. Use a profile
with `ec2:DescribeImages`, `ec2:DescribeImageAttribute`,
`ec2:GetImageFindings`, and `inspector2:ListOnDemandScans` access.
The report uses only read APIs. Add `--json` to see the structured report,
including any scores and timestamps Inspector returned. Inspector's AMI
findings may list only a subset of affected packages and omit fixed versions.
Use the linked advisories for the full remediation details.
